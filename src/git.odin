package opm

// Git access through the installed `git` executable. All repositories are
// bare mirrors under <cache>/git; working trees are never checked out.
// Snapshots are extracted from raw blobs (ls-tree + cat-file --batch), so
// they are unaffected by autocrlf, .gitattributes filters or hooks and hash
// identically on every platform.

import "core:crypto/sha2"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"

Repo :: struct {
	url:          string, // fetch URL (may embed credentials: never print)
	display:      string, // redacted URL for messages
	id:           string,
	dir:          string,
	mu:           sync.Mutex,
	fetched:      bool, // fetched during this run
	fetch_failed: bool,
	tags_loaded:  bool,
	tags:         map[string]string, // tag -> peeled commit
}

git_env :: proc() -> []string {
	if g_git_env != nil do return g_git_env
	env, _ := os.environ(context.allocator)
	out: [dynamic]string
	for e in env {
		// Never let an outer git invocation (hooks, IDEs) redirect our repos.
		if strings.has_prefix(e, "GIT_DIR=") || strings.has_prefix(e, "GIT_WORK_TREE=") || strings.has_prefix(e, "GIT_INDEX_FILE=") || strings.has_prefix(e, "GIT_OBJECT_DIRECTORY=") || strings.has_prefix(e, "GIT_TERMINAL_PROMPT=") {
			continue
		}
		append(&out, e)
	}
	// Concurrent fetches must never block on an interactive prompt. Private
	// repositories use the developer's credential helpers and SSH config.
	append(&out, "GIT_TERMINAL_PROMPT=0")
	g_git_env = out[:]
	return g_git_env
}

@(private = "file")
git :: proc(dir: string, args: ..string) -> (Cmd_Result, bool) {
	cmd: [dynamic]string
	append(&cmd, "git", "-c", "core.hooksPath=" + DEV_NULL, "-c", "core.fsmonitor=false", "-c", "gc.auto=0", "-c", "maintenance.auto=false")
	if dir != "" do append(&cmd, "--git-dir", dir)
	append(&cmd, ..args)
	if g_verbose {
		shown := make([]string, len(args), context.temp_allocator)
		for a, i in args do shown[i] = redact_url(a)
		verbose("git %s", strings.join(shown, " ", context.temp_allocator))
	}
	res, ok := run_cmd(cmd[:], capture = true, env = git_env())
	return res, ok
}

git_available :: proc() -> bool {
	res, ok := git("", "--version")
	return ok && res.code == 0
}

// git_tag_commit returns the commit a remote tag points to (peeling
// annotated tags) without fetching the repository.
git_tag_commit :: proc(url, tag: string) -> (commit: string, ok: bool) {
	ref := strings.concatenate({"refs/tags/", tag})
	res, rok := git("", "ls-remote", "--tags", "--end-of-options", url, ref, strings.concatenate({ref, "^{}"}))
	if !rok || res.code != 0 {
		errorf("cannot list tags of %s: %s", redact_url(url), strings.trim_space(res.stderr))
		return "", false
	}
	for line in strings.split_lines(res.stdout, context.temp_allocator) {
		tab := strings.index_byte(line, '\t')
		if tab < 0 do continue
		name := line[tab + 1:]
		if name == ref && commit == "" do commit = strings.clone(line[:tab])
		if strings.has_suffix(name, "^{}") do commit = strings.clone(line[:tab])
	}
	if commit == "" {
		errorf("tag %s does not exist in %s", tag, redact_url(url))
		return "", false
	}
	return commit, true
}

repo_init :: proc(r: ^Repo) -> bool {
	if file_exists(join(r.dir, "HEAD")) do return true
	parent := parent_dir(r.dir)
	os.make_directory_all(parent)
	tmp := fmt.tprintf("%s.init-%s", r.dir, random_suffix())
	res, ok := git("", "init", "--bare", "--quiet", tmp)
	if !ok || res.code != 0 {
		errorf("git init failed: %s", strings.trim_space(res.stderr))
		return false
	}
	if os.rename(tmp, r.dir) != nil {
		safe_remove_all(tmp)
		if !file_exists(join(r.dir, "HEAD")) {
			errorf("cannot create %s", r.dir)
			return false
		}
	}
	return true
}

// repo_fetch fetches all branches and tags (once per run).
repo_fetch :: proc(r: ^Repo) -> bool {
	sync.guard(&r.mu)
	if r.fetched do return true
	if r.fetch_failed do return false
	if !repo_init(r) {
		r.fetch_failed = true
		return false
	}
	lk, lok := file_lock(strings.concatenate({r.dir, ".lock"}))
	if !lok {
		r.fetch_failed = true
		return false
	}
	defer file_unlock(&lk)
	status("Fetching", "%s", r.display)
	args := [?]string{"fetch", "--quiet", "--force", "--prune", "--no-tags", "--no-write-fetch-head", "--end-of-options", r.url, "+refs/heads/*:refs/heads/*", "+refs/tags/*:refs/tags/*", "+HEAD:refs/opm/HEAD"}
	res, ok := git(r.dir, ..args[:])
	if ok && res.code != 0 {
		// Repositories with an unborn/detached HEAD: retry without HEAD.
		res, ok = git(r.dir, ..args[:len(args) - 1])
	}
	if !ok || res.code != 0 {
		r.fetch_failed = true
		msg := strings.trim_space(res.stderr)
		msg, _ = strings.replace_all(msg, r.url, r.display)
		errorf("failed to fetch %s\n%s", r.display, msg)
		if strings.contains(msg, "terminal prompts disabled") || strings.contains(msg, "Authentication failed") || strings.contains(msg, "Permission denied") {
			hintf("private repositories use your git credentials: configure a credential helper or SSH key (`git ls-remote %s` should work without prompting)", r.display)
		}
		return false
	}
	r.fetched = true
	r.tags_loaded = false
	return true
}

repo_exists :: proc(r: ^Repo) -> bool {
	return file_exists(join(r.dir, "HEAD"))
}

repo_load_tags :: proc(r: ^Repo) -> bool {
	sync.guard(&r.mu)
	if r.tags_loaded do return true
	clear(&r.tags)
	if !repo_exists(r) {
		r.tags_loaded = true
		return true
	}
	res, ok := git(r.dir, "for-each-ref", "--format=%(refname:strip=2)%09%(objectname)%09%(*objectname)", "refs/tags")
	if !ok || res.code != 0 do return false
	for line in strings.split_lines(res.stdout, context.temp_allocator) {
		if line == "" do continue
		f := strings.split(line, "\t", context.temp_allocator)
		if len(f) < 2 do continue
		commit := len(f) >= 3 && f[2] != "" ? f[2] : f[1]
		r.tags[strings.clone(f[0])] = strings.clone(commit)
	}
	r.tags_loaded = true
	return true
}

// repo_find_version finds the tag for a semantic version, honouring Go-style
// prefixed tags for monorepo subdirectories ("libs/foo/v1.2.3").
repo_find_version :: proc(r: ^Repo, v: Semver, subdir: string) -> (tag: string, commit: string, ok: bool) {
	repo_load_tags(r)
	s := semver_string(v, context.temp_allocator)
	candidates: [dynamic]string
	if subdir != "" do append(&candidates, fmt.tprintf("%s/%s", subdir, s), fmt.tprintf("%s/%s", subdir, s[1:]))
	append(&candidates, s, s[1:])
	for c in candidates {
		if commit, found := r.tags[c]; found do return strings.clone(c), commit, true
	}
	return "", "", false
}

// repo_versions lists semantic versions available (for `opm add`/`update`).
repo_versions :: proc(r: ^Repo, subdir: string) -> [dynamic]Semver {
	repo_load_tags(r)
	out: [dynamic]Semver
	prefix := subdir != "" ? fmt.tprintf("%s/", subdir) : ""
	for tag in r.tags {
		name := tag
		if prefix != "" {
			if !strings.has_prefix(tag, prefix) do continue
			name = tag[len(prefix):]
		} else if strings.contains(tag, "/") {
			continue
		}
		if v, ok := semver_parse(name); ok do append(&out, v)
	}
	if prefix != "" && len(out) == 0 {
		// Monorepos may also tag the whole repository.
		for tag in r.tags {
			if strings.contains(tag, "/") do continue
			if v, ok := semver_parse(tag); ok do append(&out, v)
		}
	}
	slice.sort_by(out[:], proc(a, b: Semver) -> bool {return semver_compare(a, b) < 0})
	return out
}

// repo_resolve resolves a ref expression to a full commit hash.
repo_resolve :: proc(r: ^Repo, expr: string) -> (string, bool) {
	if !repo_exists(r) do return "", false
	res, ok := git(r.dir, "rev-parse", "--verify", "--quiet", "--end-of-options", strings.concatenate({expr, "^{commit}"}, context.temp_allocator))
	if !ok || res.code != 0 do return "", false
	c := strings.trim_space(res.stdout)
	if !is_hex(c) do return "", false
	return strings.clone(c), true
}

repo_has_commit :: proc(r: ^Repo, commit: string) -> bool {
	c, ok := repo_resolve(r, commit)
	return ok && strings.has_prefix(c, commit)
}

// repo_read_file reads a file at a commit. found=false when it does not exist.
repo_read_file :: proc(r: ^Repo, commit: string, path: string) -> (data: string, found: bool) {
	res, ok := git(r.dir, "cat-file", "blob", "--end-of-options", fmt.tprintf("%s:%s", commit, path))
	if !ok || res.code != 0 do return "", false
	return res.stdout, true
}

Snapshot_File :: struct {
	path: string,
	oid:  string,
	exec: bool,
	data: []byte,
}

// repo_export writes the tree of `commit` (optionally a subdirectory) into
// `dest` and returns its content hash.
// `scratch` holds the temporary object list; it must not be inside `dest`
// (on Windows, a concurrently spawned git process may inherit the list's
// handle, which would block renaming `dest`).
repo_export :: proc(r: ^Repo, commit: string, subdir: string, dest: string, scratch: string) -> (hash: string, ok: bool) {
	treeish := subdir == "" ? strings.concatenate({commit, "^{tree}"}, context.temp_allocator) : fmt.tprintf("%s:%s", commit, subdir)
	res, rok := git(r.dir, "ls-tree", "-r", "-z", "--full-tree", "--end-of-options", treeish)
	if !rok || res.code != 0 {
		if subdir != "" {
			errorf("%s: directory %q does not exist at commit %s", r.display, subdir, short_commit(commit))
		} else {
			errorf("%s: cannot list commit %s: %s", r.display, short_commit(commit), strings.trim_space(res.stderr))
		}
		return "", false
	}
	files: [dynamic]Snapshot_File
	lower_seen := make(map[string]string, context.temp_allocator)
	for entry in strings.split(res.stdout, "\x00", context.temp_allocator) {
		if entry == "" do continue
		tab := strings.index_byte(entry, '\t')
		if tab < 0 do continue
		meta := strings.fields(entry[:tab], context.temp_allocator)
		path := entry[tab + 1:]
		if len(meta) != 3 do continue
		mode, kind, oid := meta[0], meta[1], meta[2]
		if kind == "commit" {
			warnf("%s: ignoring git submodule %q (submodules are not supported)", r.display, path)
			continue
		}
		if kind != "blob" do continue
		if !is_safe_relpath(path) || strings.contains(path, ":") {
			errorf("%s: refusing unsafe path %q in commit %s", r.display, path, short_commit(commit))
			return "", false
		}
		for seg in strings.split(path, "/", context.temp_allocator) {
			reserved := false
			when ODIN_OS == .Windows {reserved = is_windows_reserved(seg)}
			if reserved || seg == ".git" {
				errorf("%s: refusing reserved path %q in commit %s", r.display, path, short_commit(commit))
				return "", false
			}
		}
		low := strings.to_lower(path, context.temp_allocator)
		if other, dup := lower_seen[low]; dup {
			errorf("%s: paths %q and %q differ only by case; this cannot be extracted portably", r.display, other, path)
			return "", false
		}
		lower_seen[low] = path
		append(&files, Snapshot_File{path = strings.clone(path), oid = strings.clone(oid), exec = mode == "100755"})
	}

	// Stream every blob in one `git cat-file --batch` invocation.
	if len(files) > 0 {
		list := strings.builder_make()
		for f in files do fmt.sbprintf(&list, "%s\n", f.oid)
		os.make_directory_all(dest)
		list_path := join(scratch, fmt.tprintf("oids-%s", random_suffix()))
		if os.write_entire_file(list_path, strings.to_string(list)) != nil {
			errorf("cannot write %s", list_path)
			return "", false
		}
		// The handle must be inheritable for the child to read it on Windows.
		in_f, oerr := os.open(list_path, {.Read, .Inheritable})
		if oerr != nil {
			errorf("cannot open %s: %v", list_path, oerr)
			return "", false
		}
		cmd := [?]string{"git", "-c", "core.hooksPath=" + DEV_NULL, "--git-dir", r.dir, "cat-file", "--batch"}
		cres, cok := run_cmd(cmd[:], capture = true, env = git_env(), stdin = in_f)
		os.close(in_f)
		os.remove(list_path)
		if !cok || cres.code != 0 {
			errorf("%s: git cat-file failed: %s", r.display, strings.trim_space(cres.stderr))
			return "", false
		}
		out := cres.stdout
		pos := 0
		for &f in files {
			nl := strings.index_byte(out[pos:], '\n')
			if nl < 0 {
				errorf("%s: git cat-file returned truncated output (%d of %d objects)", r.display, len(files), len(files))
				return "", false
			}
			header := strings.fields(out[pos:pos + nl], context.temp_allocator)
			pos += nl + 1
			if len(header) != 3 || header[0] != f.oid || header[1] != "blob" {
				errorf("%s: unexpected cat-file output for %s", r.display, f.path)
				return "", false
			}
			size, sok := strconv.parse_int(header[2], 10)
			if !sok || pos + size > len(out) {
				errorf("%s: git cat-file returned malformed output for %s", r.display, f.path)
				return "", false
			}
			f.data = transmute([]byte)out[pos:pos + size]
			pos += size + 1
		}
	}

	slice.sort_by(files[:], proc(a, b: Snapshot_File) -> bool {return a.path < b.path})
	for f in files {
		full := join(dest, from_slash(f.path))
		os.make_directory_all(parent_dir(full))
		// Cache entries are immutable: files are created read-only so that
		// "go to definition" edits cannot silently corrupt the shared cache.
		perm := os.Permissions_Read_All
		if f.exec do perm += os.Permissions_Execute_All
		if err := os.write_entire_file(full, f.data, perm); err != nil {
			errorf("cannot write %s: %v", full, err)
			return "", false
		}
	}
	return hash_snapshot(files[:]), true
}

// hash_snapshot must stay byte-for-byte consistent with hash_tree.
hash_snapshot :: proc(files: []Snapshot_File) -> string {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	header := "opm-tree-v1\n"
	sha2.update(&ctx, transmute([]byte)header)
	for f in files {
		line := fmt.tprintf("%s\x00%d\x00", f.path, len(f.data))
		sha2.update(&ctx, transmute([]byte)line)
		sha2.update(&ctx, f.data)
	}
	sum: [32]byte
	sha2.final(&ctx, sum[:])
	return fmt.aprintf("sha256-%s", string(hex.encode(sum[:], context.temp_allocator)))
}
