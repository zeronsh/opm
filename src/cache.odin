package opm

// Global, immutable, content-addressed source cache shared by all projects:
//
//   <cache>/git/<id>          bare git mirrors (fetch cache)
//   <cache>/objects/<sha256>  extracted package snapshots, named by content hash
//   <cache>/index/<key>       (commit, subdir) -> content hash
//   <cache>/projects/<key>    registered project roots (for `opm gc`)
//   <cache>/tmp/              staging area; entries are renamed into place
//
// Objects are written to tmp/ and atomically renamed into objects/, so
// concurrent installs of the same snapshot are safe: the loser discards its
// copy. Object names are verified content hashes, so a corrupted or partial
// object can never be installed under a valid name.

import "core:crypto"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"

Cache :: struct {
	root:     string,
	git:      string,
	objects:  string,
	index:    string,
	tmp:      string,
	projects: string,
	repos:    map[string]^Repo,
	repos_mu: sync.Mutex,
	offline:  bool,
}

cache_root :: proc() -> string {
	if v, ok := os.lookup_env("OPM_CACHE", context.allocator); ok && v != "" do return absolute(v)
	when ODIN_OS == .Windows {
		if v, ok := os.lookup_env("LOCALAPPDATA", context.allocator); ok && v != "" do return join(v, "opm", "cache")
	}
	if v, ok := os.lookup_env("XDG_CACHE_HOME", context.allocator); ok && v != "" do return join(v, "opm")
	home := home_dir()
	return join(home, ".cache", "opm")
}

home_dir :: proc() -> string {
	when ODIN_OS == .Windows {
		if v, ok := os.lookup_env("USERPROFILE", context.allocator); ok do return v
	}
	if v, ok := os.lookup_env("HOME", context.allocator); ok do return v
	return "."
}

g_cache: ^Cache

// cache_open returns the process-wide cache (one set of repo states, so a
// repository is fetched at most once per opm invocation).
cache_open :: proc() -> ^Cache {
	if g_cache != nil do return g_cache
	c := new(Cache)
	g_cache = c
	c.root = cache_root()
	c.git = join(c.root, "git")
	c.objects = join(c.root, "objects")
	c.index = join(c.root, "index")
	c.tmp = join(c.root, "tmp")
	c.projects = join(c.root, "projects")
	return c
}

cache_ensure_dirs :: proc(c: ^Cache) -> bool {
	for d in ([]string{c.git, c.objects, c.index, c.tmp, c.projects}) {
		if err := os.make_directory_all(d); err != nil && !dir_exists(d) {
			errorf("cannot create cache directory %s: %v", d, err)
			return false
		}
	}
	return true
}

repo_id :: proc(url: string) -> string {
	key := strings.trim_suffix(strings.trim_suffix(strip_credentials(url), "/"), ".git")
	base := os.base(key)
	if i := strings.last_index_any(base, ":/\\"); i >= 0 do base = base[i + 1:]
	return fmt.aprintf("%s-%s", sanitize_identifier(base), sha256_hex_string(key, context.temp_allocator)[:16])
}

cache_repo :: proc(c: ^Cache, url: string) -> ^Repo {
	id := repo_id(url)
	sync.guard(&c.repos_mu)
	if r, ok := c.repos[id]; ok do return r
	r := new(Repo)
	r.url = strings.clone(url)
	r.display = strings.clone(redact_url(url))
	r.id = id
	r.dir = join(c.git, id)
	r.tags = make(map[string]string)
	c.repos[id] = r
	return r
}

// Objects are laid out as objects/<sha256>/<package-name>/. Odin derives the
// default import name of a package from the *resolved* directory name, and
// both pkg: and libs: imports must resolve to one real directory so that
// their types unify. Naming that directory after the package's declared
// `package` clause makes `import "libs:zsp"` and
// `import "pkg:github.com/zeronsh/zeron-state-protocol"` both import `zsp`.
object_dir :: proc(c: ^Cache, hash: string) -> string {
	return join(c.objects, strings.trim_prefix(hash, "sha256-"))
}

object_exists :: proc(c: ^Cache, hash: string) -> bool {
	if hash == "" do return false
	return dir_exists(object_dir(c, hash))
}

// object_pkg_dir returns the package directory inside an object.
object_pkg_dir :: proc(c: ^Cache, hash: string, module: string) -> string {
	return named_subdir(object_dir(c, hash), module)
}

// named_subdir finds the single package-named directory inside `dir`.
named_subdir :: proc(dir: string, module: string) -> string {
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return join(dir, module_basename_ident(module))
	names: [dynamic]string
	for e in entries do if e.type == .Directory && !strings.has_prefix(e.name, ".") do append(&names, e.name)
	if len(names) == 1 do return join(dir, names[0])
	want := module_basename_ident(module)
	for n in names do if n == want do return join(dir, n)
	if len(names) > 0 {
		slice.sort(names[:])
		return join(dir, names[0])
	}
	return join(dir, want)
}

module_basename_ident :: proc(module: string) -> string {
	name := sanitize_identifier(module[strings.last_index_byte(module, '/') + 1:])
	if is_windows_reserved(name) do name = strings.concatenate({name, "_"})
	return name
}

// package_clause_name finds the `package <name>` declaration of a file.
package_clause_name :: proc(src: string) -> (string, bool) {
	s := strings.trim_prefix(src, "\xef\xbb\xbf")
	i := 0
	for i < len(s) {
		c := s[i]
		switch {
		case c == ' ' || c == '\t' || c == '\r' || c == '\n':
			i += 1
		case strings.has_prefix(s[i:], "//") || c == '#':
			for i < len(s) && s[i] != '\n' do i += 1
		case strings.has_prefix(s[i:], "/*"):
			depth := 0
			for i < len(s) {
				if strings.has_prefix(s[i:], "/*") {depth += 1; i += 2}
				else if strings.has_prefix(s[i:], "*/") {depth -= 1; i += 2; if depth == 0 do break}
				else do i += 1
			}
		case strings.has_prefix(s[i:], "package"):
			i += len("package")
			for i < len(s) && (s[i] == ' ' || s[i] == '\t') do i += 1
			start := i
			for i < len(s) && (s[i] == '_' || (s[i] >= 'a' && s[i] <= 'z') || (s[i] >= 'A' && s[i] <= 'Z') || (s[i] >= '0' && s[i] <= '9')) do i += 1
			name := s[start:i]
			return name, is_identifier(name)
		case:
			return "", false
		}
	}
	return "", false
}

// snapshot_package_name picks the directory name for a snapshot: the package
// clause of its top-level .odin files, else the module's last path segment.
snapshot_package_name :: proc(root: string, module: string) -> string {
	entries, err := os.read_all_directory_by_path(root, context.temp_allocator)
	if err == nil {
		names: [dynamic]string
		for e in entries do if e.type == .Regular && strings.has_suffix(e.name, ".odin") do append(&names, e.name)
		slice.sort(names[:])
		for n in names {
			if text, ok := read_file(join(root, n)); ok {
				if name, nok := package_clause_name(text); nok && name != "main" && !is_windows_reserved(name) do return strings.clone(name)
			}
		}
	}
	return module_basename_ident(module)
}

@(private = "file")
index_path :: proc(c: ^Cache, commit, subdir: string) -> string {
	key := sha256_hex_string(fmt.tprintf("%s\x00%s", commit, subdir), context.temp_allocator)[:40]
	return join(c.index, key)
}

index_get :: proc(c: ^Cache, commit, subdir: string) -> (string, bool) {
	data, ok := read_file(index_path(c, commit, subdir))
	if !ok do return "", false
	h := strings.trim_space(data)
	if !strings.has_prefix(h, "sha256-") do return "", false
	return h, true
}

index_put :: proc(c: ^Cache, commit, subdir, hash: string) {
	write_file_atomic(index_path(c, commit, subdir), hash)
}

// cache_install ensures the snapshot (commit, subdir) of `repo` exists in the
// object store. If expected_hash is set, the snapshot must match it exactly.
cache_install :: proc(c: ^Cache, r: ^Repo, commit, subdir, expected_hash: string, module: string) -> (hash: string, ok: bool) {
	if expected_hash != "" && object_exists(c, expected_hash) do return expected_hash, true
	if h, found := index_get(c, commit, subdir); found && object_exists(c, h) {
		if expected_hash != "" && h != expected_hash {
			report_hash_mismatch(module, commit, expected_hash, h)
			return "", false
		}
		return h, true
	}
	if !repo_has_commit(r, commit) {
		if c.offline {
			errorf("%s: commit %s is not in the cache and --offline was given", module, short_commit(commit))
			return "", false
		}
		if !repo_fetch(r) do return "", false
		if !repo_has_commit(r, commit) {
			errorf("%s: commit %s no longer exists in %s", module, short_commit(commit), r.display)
			return "", false
		}
	}
	tmp := join(c.tmp, fmt.tprintf("x-%s", random_suffix()))
	content := join(tmp, "content")
	h, eok := repo_export(r, commit, subdir, content, c.tmp)
	if !eok {
		safe_remove_all(tmp)
		return "", false
	}
	if expected_hash != "" && h != expected_hash {
		safe_remove_all(tmp)
		report_hash_mismatch(module, commit, expected_hash, h)
		return "", false
	}
	name := snapshot_package_name(content, module)
	if !rename_dir(content, join(tmp, name)) {
		safe_remove_all(tmp)
		errorf("cannot stage %s", module)
		return "", false
	}
	final := object_dir(c, h)
	if !rename_dir(tmp, final) {
		// Another process installed the same object concurrently (or the same
		// content exists under another name): keep whatever is there.
		if !dir_exists(join(final, name)) {
			os.rename(join(tmp, name), join(final, name))
		}
		safe_remove_all(tmp)
		if !dir_exists(final) {
			errorf("cannot install %s into the cache", module)
			return "", false
		}
	}
	index_put(c, commit, subdir, h)
	return h, true
}

report_hash_mismatch :: proc(module, commit, expected, got: string) {
	errorf("content hash mismatch for %s at %s\n  expected (odin.lock): %s\n  got:                 %s", module, short_commit(commit), expected, got)
	hintf("the upstream content changed for a locked commit, or the cache is corrupted. Run `opm verify`; if you trust the new content, run `opm update %s`", module)
}

cache_register_project :: proc(c: ^Cache, root: string) {
	p := join(c.projects, sha256_hex_string(root, context.temp_allocator)[:24])
	write_file_if_changed(p, root)
}

// --- state key ------------------------------------------------------------------

// The state key is a per-user secret proving a .opm/state file was written
// by this user's opm (see fast.odin). It lives in the cache, readable by the
// owner only.

read_state_key :: proc(cache_root: string) -> (string, bool) {
	data, err := os.read_entire_file(join(cache_root, "state-key"), context.temp_allocator)
	if err != nil do return "", false
	key := strings.trim_space(string(data))
	return key, len(key) == 64
}

ensure_state_key :: proc(cache_root: string) -> (string, bool) {
	if key, ok := read_state_key(cache_root); ok do return strings.clone(key), true
	raw: [32]byte
	crypto.rand_bytes(raw[:])
	key := string(hex.encode(raw[:], context.allocator))
	path := join(cache_root, "state-key")
	tmp := fmt.tprintf("%s.tmp-%s", path, random_suffix())
	f, err := os.open(tmp, {.Write, .Create, .Trunc}, {.Read_User, .Write_User})
	if err != nil {
		errorf("cannot create %s: %v", path, err)
		return "", false
	}
	os.write_string(f, key)
	os.close(f)
	// Another process may have created the key concurrently: keep the first.
	if !file_exists(path) do os.rename(tmp, path)
	os.remove(tmp)
	if k, ok := read_state_key(cache_root); ok do return strings.clone(k), true
	errorf("cannot create %s", path)
	return "", false
}

constant_time_equal :: proc(a, b: string) -> bool {
	if len(a) != len(b) do return false
	d: u8
	for i in 0 ..< len(a) do d |= a[i] ~ b[i]
	return d == 0
}
