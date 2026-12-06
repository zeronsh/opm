package opm

import "core:fmt"
import "core:os"
import "core:strings"

MANIFEST_FILE :: "odin.toml"
LOCK_FILE :: "odin.lock"

Dep_Kind :: enum u8 {
	Git,
	Path,
}

Ref_Kind :: enum u8 {
	Default, // the remote's default branch
	Version, // semantic version tag (minimum version under MVS)
	Branch,
	Rev, // exact commit
	Tag, // non-semver tag, treated as an exact pin
}

// Pkg_Pick selects one exported package of a dependency and names it in the
// lib: collection (`packages = ["http"]` or `packages = { web = "http" }`).
Pkg_Pick :: struct {
	name:   string, // lib:<name>
	export: string, // name in the dependency's [exports]
}

// Export is one entry of a package's [exports]: a package inside the
// repository published under lib:<name>.
Export :: struct {
	name: string,
	path: string, // relative to the package root, forward slashes ("" = the root)
}

Dependency :: struct {
	alias:    string, // key in [dependencies]; becomes lib:<alias> unless the dependency has [exports]
	module:   string, // canonical module path, e.g. github.com/zeronsh/zgx
	kind:     Dep_Kind,
	git:      string, // fetch URL (may contain credentials: never print raw)
	subdir:   string, // monorepo subdirectory
	path:     string, // absolute local path (kind == .Path)
	ref_kind: Ref_Kind,
	ref:      string,
	version:  Semver,
	packages: [dynamic]Pkg_Pick, // selection from the dependency's [exports] (empty = all)
	line:     int,
}

Collection :: struct {
	name: string,
	path: string, // relative to the package root, forward slashes
}

Manifest :: struct {
	file:        string, // absolute path, or a label for remote manifests
	dir:         string, // absolute package directory ("" for remote)
	name:        string,
	version:     string,
	module:      string,
	deps:        [dynamic]Dependency,
	overrides:   [dynamic]Dependency,
	collections: [dynamic]Collection,
	build_src:   string,
	build_flags: [dynamic]string,
	members:     [dynamic]string,
	workspace:   bool,
	toolchain:   Toolchain_Spec, // honoured for the root project only
	exports:     [dynamic]Export,
	text:        string,
}

RESERVED_COLLECTIONS :: [?]string{"core", "base", "vendor", "shared", "pkg", "lib", "libs"}

// parse_manifest parses odin.toml. `dir` is the package directory for local
// packages, or "" for manifests read from a git snapshot (remote packages may
// not use path dependencies or overrides).
parse_manifest :: proc(text: string, label: string, dir: string) -> (m: Manifest, ok: bool) {
	m.file = label
	m.dir = dir
	m.text = text
	root, terr, tok := toml_parse(text)
	if !tok {
		errorf("%s:%d: %s", label, terr.line, terr.msg)
		return m, false
	}
	local := dir != ""

	if pkg, has := toml_get_table(root, "package"); has {
		m.name, _ = toml_get_string(pkg, "name")
		m.version, _ = toml_get_string(pkg, "version")
		m.module, _ = toml_get_string(pkg, "module")
		if m.module != "" && !is_valid_module_path(m.module) {
			errorf("%s:%d: invalid module path %q", label, toml_line_of(pkg, "module"), m.module)
			return m, false
		}
	} else if v, has_v := toml_get(root, "package"); has_v {
		errorf("%s: [package] must be a table, found %s", label, toml_type_name(v))
		return m, false
	}
	if m.name == "" && local {
		m.name = sanitize_identifier(os.base(dir))
	}

	if deps, has := toml_get_table(root, "dependencies"); has {
		for alias in deps.keys {
			d, dok := parse_dependency(alias, deps.values[alias], label, toml_line_of(deps, alias), dir)
			if !dok do return m, false
			append(&m.deps, d)
		}
	}

	if ov, has := toml_get_table(root, "overrides"); has && local {
		for key in ov.keys {
			d, dok := parse_dependency(key, ov.values[key], label, toml_line_of(ov, key), dir, is_override = true)
			if !dok do return m, false
			append(&m.overrides, d)
		}
	}

	if cols, has := toml_get_table(root, "collections"); has {
		for name in cols.keys {
			line := toml_line_of(cols, name)
			p, is_s := cols.values[name].(string)
			if !is_s {
				errorf("%s:%d: collection %q must be a path string", label, line, name)
				return m, false
			}
			if !is_identifier(name) {
				errorf("%s:%d: collection name %q is not a valid identifier", label, line, name)
				return m, false
			}
			for r in RESERVED_COLLECTIONS {
				if name == r {
					errorf("%s:%d: collection name %q is reserved", label, line, name)
					return m, false
				}
			}
			rel := to_slash(p)
			if rel == "." || rel == "./" do rel = "."
			else {
				rel = strings.trim_prefix(rel, "./")
				rel = strings.trim_suffix(rel, "/")
			}
			if !is_safe_relpath(rel) {
				errorf("%s:%d: collection %q path %q must be a relative path inside the package", label, line, name, p)
				return m, false
			}
			append(&m.collections, Collection{name, rel})
		}
	}

	if ev, has := toml_get(root, "exports"); has {
		ex, is_t := ev.(^Toml_Table)
		if !is_t {
			errorf("%s:%d: [exports] must be a table: name = \"./path\"", label, toml_line_of(root, "exports"))
			return m, false
		}
		for name in ex.keys {
			line := toml_line_of(ex, name)
			p, is_s := ex.values[name].(string)
			if !is_s {
				errorf("%s:%d: export %q must be a path string, e.g. %s = \"./%s\"", label, line, name, name, name)
				return m, false
			}
			if !is_identifier(name) || is_windows_reserved(name) {
				errorf("%s:%d: export name %q must be a valid Odin identifier (it becomes lib:%s)", label, line, name, name)
				return m, false
			}
			rel := strings.trim_suffix(to_slash(p), "/")
			for strings.has_prefix(rel, "./") do rel = rel[2:]
			if rel == "." do rel = ""
			if rel != "" && !is_safe_relpath(rel) {
				errorf("%s:%d: export %q path %q must be a relative path inside the package", label, line, name, p)
				return m, false
			}
			append(&m.exports, Export{name, rel})
		}
	}

	if b, has := toml_get_table(root, "build"); has {
		if s, has_s := toml_get_string(b, "src"); has_s {
			if !is_safe_relpath(to_slash(s)) && s != "." {
				errorf("%s:%d: [build] src must be a relative path inside the package", label, toml_line_of(b, "src"))
				return m, false
			}
			m.build_src = to_slash(s)
		}
		if arr, has_a := toml_get_array(b, "flags"); has_a {
			for item in arr.items {
				s, is_s := item.(string)
				if !is_s {
					errorf("%s:%d: [build] flags must be strings", label, toml_line_of(b, "flags"))
					return m, false
				}
				append(&m.build_flags, s)
			}
		}
	}

	// Remote manifests may not choose an executable: [toolchain] is ignored.
	if local {
		if tv, has := toml_get(root, "toolchain"); has {
			tt, is_t := tv.(^Toml_Table)
			if !is_t {
				errorf("%s:%d: toolchain must be a table: [toolchain] version = \"...\"", label, toml_line_of(root, "toolchain"))
				return m, false
			}
			spec, sok := parse_toolchain_table(tt, label, toml_line_of(root, "toolchain"))
			if !sok do return m, false
			m.toolchain = spec
		}
	}

	if ws, has := toml_get_table(root, "workspace"); has && local {
		m.workspace = true
		if arr, has_a := toml_get_array(ws, "members"); has_a {
			for item in arr.items {
				s, is_s := item.(string)
				if !is_s || !is_safe_relpath(strings.trim_suffix(to_slash(s), "/*")) {
					errorf("%s:%d: workspace members must be relative paths", label, toml_line_of(ws, "members"))
					return m, false
				}
				append(&m.members, to_slash(s))
			}
		}
	}
	return m, true
}

@(private = "file")
DEP_KEYS :: [?]string{"git", "version", "branch", "rev", "tag", "path", "subdir", "module", "packages"}

parse_dependency :: proc(alias: string, v: Toml_Value, label: string, line: int, dir: string, is_override := false) -> (d: Dependency, ok: bool) {
	d.alias = alias
	d.line = line
	local := dir != ""
	loc := fmt.tprintf("%s:%d", label, line)

	if !is_override && (!is_identifier(alias) || is_windows_reserved(alias)) {
		errorf("%s: dependency name %q must be a valid Odin identifier (it becomes lib:%s)", loc, alias, alias)
		hintf("rename it, e.g. %s = {{ ... }}", sanitize_identifier(alias))
		return d, false
	}

	git, version, branch, rev, tag, path, subdir, module: string
	switch val in v {
	case string:
		spec, sok := parse_dep_spec(val)
		if !sok {
			errorf("%s: cannot parse dependency %q (expected \"host/owner/repo@version\")", loc, val)
			return d, false
		}
		git, subdir = spec.git, spec.subdir
		switch spec.ref_kind {
		case .Version:
			version = spec.ref
		case .Branch:
			branch = spec.ref
		case .Rev:
			rev = spec.ref
		case .Tag:
			tag = spec.ref
		case .Default:
		}
	case ^Toml_Table:
		for k in val.keys {
			known := false
			for dk in DEP_KEYS do if k == dk do known = true
			if !known {
				errorf("%s: unknown key %q in dependency %q", loc, k, alias)
				return d, false
			}
			if k == "packages" {
				if !parse_packages(&d, val.values[k], loc, alias) do return d, false
				continue
			}
			if _, is_s := val.values[k].(string); !is_s {
				errorf("%s: %q in dependency %q must be a string", loc, k, alias)
				return d, false
			}
		}
		git, _ = toml_get_string(val, "git")
		version, _ = toml_get_string(val, "version")
		branch, _ = toml_get_string(val, "branch")
		rev, _ = toml_get_string(val, "rev")
		tag, _ = toml_get_string(val, "tag")
		path, _ = toml_get_string(val, "path")
		subdir, _ = toml_get_string(val, "subdir")
		module, _ = toml_get_string(val, "module")
	case i64, f64, bool, ^Toml_Array:
		errorf("%s: dependency %q must be a table like {{ git = \"...\", version = \"v1.0.0\" }}", loc, alias)
		return d, false
	}

	n_refs := int(version != "") + int(branch != "") + int(rev != "") + int(tag != "")
	if n_refs > 1 {
		errorf("%s: dependency %q may specify only one of version, branch, rev or tag", loc, alias)
		return d, false
	}
	switch {
	case version != "":
		sv, sok := semver_parse(version)
		if !sok {
			errorf("%s: %q is not a valid semantic version (expected e.g. v1.2.3)", loc, version)
			return d, false
		}
		d.ref_kind = .Version
		d.version = sv
		d.ref = semver_string(sv)
	case branch != "":
		if !is_safe_refname(branch) {
			errorf("%s: invalid branch name %q", loc, branch)
			return d, false
		}
		d.ref_kind = .Branch
		d.ref = branch
	case rev != "":
		if !is_hex(rev) || len(rev) < 7 || len(rev) > 64 {
			errorf("%s: rev %q must be a commit hash (at least 7 hex characters)", loc, rev)
			return d, false
		}
		d.ref_kind = .Rev
		d.ref = strings.to_lower(rev)
	case tag != "":
		if !is_safe_refname(tag) {
			errorf("%s: invalid tag name %q", loc, tag)
			return d, false
		}
		d.ref_kind = .Tag
		d.ref = tag
	}

	if subdir != "" {
		subdir = strings.trim_suffix(strings.trim_prefix(to_slash(subdir), "./"), "/")
		if !is_safe_relpath(subdir) {
			errorf("%s: subdir %q must be a relative path inside the repository", loc, subdir)
			return d, false
		}
		d.subdir = subdir
	}

	if path != "" && local {
		d.kind = .Path
		p := path
		if !os.is_absolute_path(p) do p = join(dir, from_slash(p))
		d.path = clean(p)
		if d.ref_kind != .Default && git == "" {
			errorf("%s: path dependency %q cannot specify a version without git", loc, alias)
			return d, false
		}
	} else if git != "" {
		d.kind = .Git
		d.git = normalize_git_url(git)
		if url_has_password(d.git) {
			warnf("%s: the URL for %q embeds credentials; prefer a git credential helper or SSH keys", loc, alias)
		}
	} else if path != "" {
		errorf("%s: path dependency %q is not allowed in a remote package (add a git source alongside path)", loc, alias)
		return d, false
	} else if is_override {
		// Override that only changes the version/ref of an existing requirement.
		d.kind = .Git
	} else {
		errorf("%s: dependency %q needs a `git` or `path` source", loc, alias)
		return d, false
	}

	if module != "" && !local {
		// A remote package must not be able to claim another module's
		// identity for its dependencies (that would let it substitute code
		// for any module in the graph).
		errorf("%s: dependency %q sets `module`, which is only allowed in local packages", loc, alias)
		return d, false
	}
	if !local && d.kind == .Git && (strings.has_prefix(strings.to_lower(d.git, context.temp_allocator), "file:") || os.is_absolute_path(d.git) || strings.has_prefix(d.git, ".")) {
		errorf("%s: dependency %q uses a local git source (%s), which is not allowed in a remote package", loc, alias, d.git)
		return d, false
	}
	if module != "" {
		if !is_valid_module_path(module) {
			errorf("%s: invalid module path %q", loc, module)
			return d, false
		}
		d.module = module
	} else if d.git != "" {
		m, mok := module_from_url(d.git, d.subdir)
		if !mok {
			errorf("%s: cannot derive a module path from %q; set module = \"host/owner/name\"", loc, redact_url(d.git))
			return d, false
		}
		d.module = m
	}
	if is_override && d.module == "" && strings.contains(alias, "/") {
		d.module = alias
	}
	return d, true
}

// parse_packages reads `packages = ["http", "nbio"]` (select exports) or
// `packages = { web = "http" }` (select and rename).
@(private = "file")
parse_packages :: proc(d: ^Dependency, v: Toml_Value, loc, alias: string) -> bool {
	bad :: proc(loc, alias: string) -> bool {
		errorf("%s: packages in dependency %q must be a list of export names, e.g. [\"http\"], or a table renaming them, e.g. {{ web = \"http\" }}", loc, alias)
		return false
	}
	add :: proc(d: ^Dependency, name, export, loc: string) -> bool {
		if !is_identifier(name) || is_windows_reserved(name) || !is_identifier(export) {
			errorf("%s: %q is not a valid package name (it becomes lib:%s)", loc, name, name)
			return false
		}
		for p in d.packages do if p.name == name {
			errorf("%s: lib:%s is selected twice", loc, name)
			return false
		}
		append(&d.packages, Pkg_Pick{name, export})
		return true
	}
	#partial switch x in v {
	case ^Toml_Array:
		if len(x.items) == 0 do return bad(loc, alias)
		for item in x.items {
			s, is_s := item.(string)
			if !is_s do return bad(loc, alias)
			if !add(d, s, s, loc) do return false
		}
	case ^Toml_Table:
		if len(x.keys) == 0 do return bad(loc, alias)
		for k in x.keys {
			s, is_s := x.values[k].(string)
			if !is_s do return bad(loc, alias)
			if !add(d, k, s, loc) do return false
		}
	case:
		return bad(loc, alias)
	}
	return true
}

is_hex :: proc(s: string) -> bool {
	if s == "" do return false
	for c in transmute([]byte)s {
		switch c {
		case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F':
		case:
			return false
		}
	}
	return true
}

// is_safe_refname rejects anything that could be interpreted as an option or
// a revision expression by git.
is_safe_refname :: proc(s: string) -> bool {
	if s == "" || s[0] == '-' || len(s) > 255 do return false
	if strings.contains(s, "..") || strings.contains(s, "@{") || strings.has_suffix(s, ".lock") do return false
	for c in transmute([]byte)s {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '.', '-', '_', '/', '+':
		case:
			return false
		}
	}
	return true
}

// --- dependency specs (`opm add` and string shorthand) ---------------------

Dep_Spec :: struct {
	git:      string,
	subdir:   string,
	ref_kind: Ref_Kind,
	ref:      string,
}

KNOWN_HOSTS :: [?]string{"github.com", "gitlab.com", "codeberg.org", "bitbucket.org", "git.sr.ht"}

// parse_dep_spec parses "github.com/owner/repo[/subdir][@ref]" or a full git
// URL with an optional "@ref" suffix.
parse_dep_spec :: proc(s: string) -> (spec: Dep_Spec, ok: bool) {
	str := strings.trim_space(s)
	if str == "" do return {}, false
	// Split off @ref: the last '@' after the last '/' (so git@host: works).
	last_slash := strings.last_index_any(str, "/:")
	if at := strings.last_index_byte(str, '@'); at > last_slash && at >= 0 {
		ref := str[at + 1:]
		str = str[:at]
		if ref == "" do return {}, false
		if _, vok := semver_parse(ref); vok {
			spec.ref_kind = .Version
			sv, _ := semver_parse(ref)
			spec.ref = semver_string(sv)
		} else if is_hex(ref) && len(ref) >= 7 && len(ref) <= 64 {
			spec.ref_kind = .Rev
			spec.ref = strings.to_lower(ref)
		} else {
			if !is_safe_refname(ref) do return {}, false
			spec.ref_kind = .Branch
			spec.ref = ref
		}
	}
	if strings.contains(str, "://") || is_scp_like(str) || os.is_absolute_path(str) {
		spec.git = normalize_git_url(str)
		return spec, true
	}
	// host/owner/repo[/subdir...]
	parts := strings.split(strings.trim_suffix(str, "/"), "/", context.temp_allocator)
	if len(parts) < 3 do return {}, false
	host := strings.to_lower(parts[0])
	known := false
	for h in KNOWN_HOSTS do if host == h do known = true
	repo_parts := 3
	if !known {
		// Unknown hosts: assume host/owner/repo; use the subdir key for more.
		repo_parts = 3
	}
	repo := strings.join(parts[:repo_parts], "/", context.temp_allocator)
	spec.git = fmt.aprintf("https://%s", strings.trim_suffix(repo, ".git"))
	if len(parts) > repo_parts {
		spec.subdir = strings.join(parts[repo_parts:], "/")
		if !is_safe_relpath(spec.subdir) do return {}, false
	}
	return spec, true
}

is_scp_like :: proc(s: string) -> bool {
	// user@host:path or host:path (but not C:\path and not URLs)
	if strings.contains(s, "://") do return false
	colon := strings.index_byte(s, ':')
	if colon <= 1 do return false
	slash := strings.index_byte(s, '/')
	return slash < 0 || colon < slash
}

normalize_git_url :: proc(s: string) -> string {
	str := strings.trim_space(s)
	if strings.contains(str, "://") || is_scp_like(str) || os.is_absolute_path(str) {
		return strings.clone(str)
	}
	return fmt.aprintf("https://%s", str)
}

// module_from_url derives the canonical module path from a git URL:
//   https://github.com/zeronsh/zgx(.git)  -> github.com/zeronsh/zgx
//   git@github.com:zeronsh/zgx.git        -> github.com/zeronsh/zgx
//   ssh://git@host:22/team/x.git          -> host/team/x
//   file:///abs/path or /abs/path         -> file/abs/path
module_from_url :: proc(url: string, subdir: string) -> (string, bool) {
	host, path: string
	u := url
	if i := strings.index(u, "://"); i >= 0 {
		scheme := strings.to_lower(u[:i])
		rest := u[i + 3:]
		if scheme == "file" {
			host = "file"
			path = rest
		} else {
			slash := strings.index_byte(rest, '/')
			authority := slash >= 0 ? rest[:slash] : rest
			path = slash >= 0 ? rest[slash + 1:] : ""
			if at := strings.last_index_byte(authority, '@'); at >= 0 do authority = authority[at + 1:]
			if c := strings.index_byte(authority, ':'); c >= 0 do authority = authority[:c]
			host = authority
		}
	} else if is_scp_like(u) {
		colon := strings.index_byte(u, ':')
		authority := u[:colon]
		path = u[colon + 1:]
		if at := strings.last_index_byte(authority, '@'); at >= 0 do authority = authority[at + 1:]
		host = authority
	} else if os.is_absolute_path(u) {
		host = "file"
		path = u
	} else {
		return "", false
	}
	path = to_slash(path)
	if len(path) >= 2 && path[1] == ':' do path = fmt.tprintf("%c%s", path[0], path[2:]) // C:/x -> C/x
	path = strings.trim(path, "/")
	path = strings.trim_suffix(path, ".git")
	path = strings.trim_suffix(path, "/")
	m := fmt.aprintf("%s/%s", strings.to_lower(host), path)
	if subdir != "" do m = fmt.aprintf("%s/%s", m, subdir)
	if !is_valid_module_path(m) do return "", false
	return m, true
}

url_has_password :: proc(url: string) -> bool {
	i := strings.index(url, "://")
	if i < 0 do return false
	scheme := strings.to_lower(url[:i])
	if scheme != "http" && scheme != "https" do return false
	rest := url[i + 3:]
	slash := strings.index_byte(rest, '/')
	authority := slash >= 0 ? rest[:slash] : rest
	return strings.contains_rune(authority, '@')
}

@(private = "file")
userinfo_end :: proc(rest: string) -> int {
	slash := strings.index_byte(rest, '/')
	authority := slash >= 0 ? rest[:slash] : rest
	return strings.last_index_byte(authority, '@')
}

// redact_url hides any userinfo in http(s) URLs before printing.
redact_url :: proc(url: string) -> string {
	if !url_has_password(url) do return url
	i := strings.index(url, "://")
	rest := url[i + 3:]
	return fmt.tprintf("%s://***@%s", url[:i], rest[userinfo_end(rest) + 1:])
}

// strip_credentials removes userinfo from http(s) URLs (used for odin.lock).
strip_credentials :: proc(url: string) -> string {
	if !url_has_password(url) do return url
	i := strings.index(url, "://")
	rest := url[i + 3:]
	return fmt.aprintf("%s://%s", url[:i], rest[userinfo_end(rest) + 1:])
}

// --- format-preserving edits of odin.toml ----------------------------------

@(private = "file")
Line :: struct {
	text:   string, // without line ending
	header: string, // non-empty for [table] header lines
}

@(private = "file")
split_lines :: proc(text: string) -> [dynamic]Line {
	lines: [dynamic]Line
	rest := text
	for len(rest) > 0 {
		nl := strings.index_byte(rest, '\n')
		l: string
		if nl < 0 {
			l = rest
			rest = ""
		} else {
			l = rest[:nl]
			rest = rest[nl + 1:]
		}
		l = strings.trim_suffix(l, "\r")
		append(&lines, Line{text = l, header = header_name(l)})
	}
	return lines
}

@(private = "file")
header_name :: proc(l: string) -> string {
	t := strings.trim_space(l)
	if !strings.has_prefix(t, "[") do return ""
	if hash := strings.index_byte(t, '#'); hash >= 0 do t = strings.trim_space(t[:hash])
	t = strings.trim_prefix(t, "[")
	t = strings.trim_prefix(t, "[")
	t = strings.trim_suffix(t, "]")
	t = strings.trim_suffix(t, "]")
	return strings.trim_space(t)
}

@(private = "file")
line_key :: proc(l: string) -> string {
	t := strings.trim_space(l)
	eq := strings.index_byte(t, '=')
	if eq < 0 || strings.has_prefix(t, "#") do return ""
	k := strings.trim_space(t[:eq])
	if len(k) >= 2 && (k[0] == '"' || k[0] == '\'') && k[len(k) - 1] == k[0] do k = k[1:len(k) - 1]
	return k
}

@(private = "file")
join_lines :: proc(lines: []Line) -> string {
	b := strings.builder_make()
	for l in lines {
		strings.write_string(&b, l.text)
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}

// manifest_set_entry inserts or replaces `key = value` in [section].
manifest_set_entry :: proc(text: string, section: string, key: string, value: string) -> string {
	lines := split_lines(text)
	new_line := fmt.aprintf("%s = %s", toml_key(key), value)
	start := -1
	for l, i in lines do if l.header == section {start = i; break}
	if start < 0 {
		// Drop trailing blank lines, then append the section.
		for len(lines) > 0 && strings.trim_space(lines[len(lines) - 1].text) == "" do pop(&lines)
		if len(lines) > 0 do append(&lines, Line{text = ""})
		append(&lines, Line{text = fmt.aprintf("[%s]", section), header = section})
		append(&lines, Line{text = new_line})
		return join_lines(lines[:])
	}
	end := len(lines)
	for i in start + 1 ..< len(lines) do if lines[i].header != "" {end = i; break}
	last_content := start
	for i in start + 1 ..< end {
		if line_key(lines[i].text) == key {
			lines[i].text = new_line
			return join_lines(lines[:])
		}
		if strings.trim_space(lines[i].text) != "" do last_content = i
	}
	inject_at(&lines, last_content + 1, Line{text = new_line})
	return join_lines(lines[:])
}

// manifest_remove_entry removes `key = ...` from [section] (or a
// [section.key] table). Returns false if not found.
manifest_remove_entry :: proc(text: string, section: string, key: string) -> (string, bool) {
	lines := split_lines(text)
	sub := fmt.tprintf("%s.%s", section, key)
	in_section := false
	for i := 0; i < len(lines); i += 1 {
		l := lines[i]
		if l.header != "" {
			in_section = l.header == section
			if l.header == sub || l.header == fmt.tprintf("%s.%s", section, toml_quote(key, context.temp_allocator)) {
				end := len(lines)
				for j in i + 1 ..< len(lines) do if lines[j].header != "" {end = j; break}
				remove_range(&lines, i, end)
				return join_lines(lines[:]), true
			}
			continue
		}
		if in_section && line_key(l.text) == key {
			ordered_remove(&lines, i)
			return join_lines(lines[:]), true
		}
	}
	return text, false
}

// dependency_toml renders a dependency as an inline TOML table.
dependency_toml :: proc(d: Dependency, rel_path := "") -> string {
	b := strings.builder_make()
	strings.write_string(&b, "{ ")
	first := true
	field :: proc(b: ^strings.Builder, first: ^bool, k, v: string) {
		if !first^ do strings.write_string(b, ", ")
		first^ = false
		fmt.sbprintf(b, "%s = %s", k, toml_quote(v, context.temp_allocator))
	}
	if d.kind == .Path {
		field(&b, &first, "path", rel_path)
	} else {
		field(&b, &first, "git", d.git)
	}
	if d.subdir != "" do field(&b, &first, "subdir", d.subdir)
	switch d.ref_kind {
	case .Version:
		field(&b, &first, "version", d.ref)
	case .Branch:
		field(&b, &first, "branch", d.ref)
	case .Rev:
		field(&b, &first, "rev", d.ref)
	case .Tag:
		field(&b, &first, "tag", d.ref)
	case .Default:
	}
	strings.write_string(&b, " }")
	return strings.to_string(b)
}
