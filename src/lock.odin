package opm

import "core:fmt"
import "core:slice"
import "core:strings"

LOCK_VERSION :: 1

Pkg_Source :: enum u8 {
	Root, // the project (or workspace) root package
	Member, // workspace member
	Path, // local path dependency
	Git,
}

PKG_SOURCE_NAMES := [Pkg_Source]string {
	.Root   = "root",
	.Member = "member",
	.Path   = "path",
	.Git    = "git",
}

// Lock_Package is one node of a resolved dependency graph. The same type is
// used for odin.lock and for the "active" graph (which includes local links).
Lock_Package :: struct {
	module:      string,
	name:        string, // display name (root/member/path packages)
	source:      Pkg_Source,
	git:         string,
	subdir:      string,
	path:        string, // absolute in memory, relative to the root on disk
	ref_kind:    Ref_Kind,
	ref:         string,
	commit:      string,
	hash:        string,
	aliases:     [dynamic]Lib_Name, // names in the lib: collection
	deps:        [dynamic]string,
	collections: [dynamic]Collection,
	linked:      bool, // overridden by `opm link` (never written to odin.lock)
}

// Lib_Name is a lib:<name> entry pointing at `path` inside a package ("" =
// the package root). Root entries are written to odin.lock as `aliases`,
// entries for exported subpackages as `exports`.
Lib_Name :: struct {
	name: string,
	path: string,
}

Lock :: struct {
	version:       int,
	inputs:        string,
	packages:      [dynamic]Lock_Package,
	toolchain:     Lock_Toolchain,
	has_toolchain: bool,
}

lock_find :: proc(l: ^Lock, module: string) -> ^Lock_Package {
	if l == nil do return nil
	for &p in l.packages do if p.module == module do return &p
	return nil
}

lock_find_alias :: proc(l: ^Lock, name: string) -> ^Lock_Package {
	if l == nil do return nil
	for &p in l.packages {
		if p.module == name do return &p
	}
	for &p in l.packages {
		for a in p.aliases do if a.name == name do return &p
	}
	for &p in l.packages {
		if p.source != .Git && p.name == name do return &p
	}
	// Last path segment of a module ("rivet" for github.com/acme/rivet).
	for &p in l.packages {
		if p.module[strings.last_index_byte(p.module, '/') + 1:] == name do return &p
	}
	return nil
}

ref_display :: proc(p: Lock_Package) -> string {
	switch p.source {
	case .Root, .Member:
		return p.name != "" && p.name != p.module ? fmt.tprintf("(%s)", p.name) : ""
	case .Path:
		return p.linked ? fmt.tprintf("(linked: %s)", p.path) : fmt.tprintf("(path: %s)", p.path)
	case .Git:
	}
	switch p.ref_kind {
	case .Version:
		return p.ref
	case .Branch:
		return fmt.tprintf("%s@%s", p.ref, short_commit(p.commit))
	case .Tag:
		return fmt.tprintf("%s (%s)", p.ref, short_commit(p.commit))
	case .Rev, .Default:
		return short_commit(p.commit)
	}
	return ""
}

parse_lock :: proc(text: string, root_dir: string, label: string) -> (l: Lock, ok: bool) {
	t, terr, tok := toml_parse(text)
	if !tok {
		errorf("%s:%d: %s", label, terr.line, terr.msg)
		return l, false
	}
	v, _ := toml_get_int(t, "version")
	l.version = int(v)
	if l.version != LOCK_VERSION {
		errorf("%s: unsupported lockfile version %d (this opm understands version %d)", label, l.version, LOCK_VERSION)
		return l, false
	}
	l.inputs, _ = toml_get_string(t, "inputs")
	if tt, has_tc := toml_get_table(t, "toolchain"); has_tc {
		l.toolchain = parse_lock_toolchain(tt, label) or_return
		l.has_toolchain = true
	}
	arr, has := toml_get_array(t, "package")
	if !has do return l, true
	for item in arr.items {
		pt, is_t := item.(^Toml_Table)
		if !is_t do continue
		p: Lock_Package
		p.module, _ = toml_get_string(pt, "module")
		p.name, _ = toml_get_string(pt, "name")
		src, _ := toml_get_string(pt, "source")
		found := false
		for name, k in PKG_SOURCE_NAMES do if name == src {p.source = k; found = true}
		if !found || !is_valid_module_path(p.module) {
			errorf("%s: invalid package entry %q", label, p.module)
			return l, false
		}
		p.git, _ = toml_get_string(pt, "git")
		p.subdir, _ = toml_get_string(pt, "subdir")
		if rel, has_path := toml_get_string(pt, "path"); has_path {
			p.path = clean(join(root_dir, from_slash(rel)))
		}
		if s, has_v := toml_get_string(pt, "version"); has_v {p.ref_kind = .Version; p.ref = s}
		if s, has_b := toml_get_string(pt, "branch"); has_b {p.ref_kind = .Branch; p.ref = s}
		if s, has_r := toml_get_string(pt, "rev"); has_r {p.ref_kind = .Rev; p.ref = s}
		if s, has_t := toml_get_string(pt, "tag"); has_t {p.ref_kind = .Tag; p.ref = s}
		p.commit, _ = toml_get_string(pt, "commit")
		p.hash, _ = toml_get_string(pt, "hash")
		if p.source == .Git {
			if !is_hex(p.commit) || !strings.has_prefix(p.hash, "sha256-") || !is_hex(p.hash[7:]) || len(p.hash) != 71 {
				errorf("%s: package %s has an invalid commit or hash", label, p.module)
				return l, false
			}
			if p.subdir != "" && !is_safe_relpath(p.subdir) {
				errorf("%s: package %s has an invalid subdir", label, p.module)
				return l, false
			}
		}
		if a, has_a := toml_get_array(pt, "aliases"); has_a {
			for x in a.items do if s, is_s := x.(string); is_s && is_identifier(s) do append(&p.aliases, Lib_Name{name = s})
		}
		if a, has_a := toml_get_array(pt, "exports"); has_a {
			for x in a.items {
				et, is_t := x.(^Toml_Table)
				if !is_t do continue
				e: Lib_Name
				e.name, _ = toml_get_string(et, "name")
				e.path, _ = toml_get_string(et, "path")
				if !is_identifier(e.name) || (e.path != "" && !is_safe_relpath(e.path)) {
					errorf("%s: package %s has an invalid export entry", label, p.module)
					return l, false
				}
				append(&p.aliases, e)
			}
		}
		if a, has_a := toml_get_array(pt, "dependencies"); has_a {
			for x in a.items do if s, is_s := x.(string); is_s do append(&p.deps, s)
		}
		if a, has_a := toml_get_array(pt, "collections"); has_a {
			for x in a.items {
				ct, is_ct := x.(^Toml_Table)
				if !is_ct do continue
				c: Collection
				c.name, _ = toml_get_string(ct, "name")
				c.path, _ = toml_get_string(ct, "path")
				if is_identifier(c.name) && (c.path == "." || is_safe_relpath(c.path)) do append(&p.collections, c)
			}
		}
		append(&l.packages, p)
	}
	return l, true
}

// sort_lock orders packages deterministically: root first, then members,
// then everything else by module path.
sort_lock :: proc(l: ^Lock) {
	slice.sort_by(l.packages[:], proc(a, b: Lock_Package) -> bool {
		if a.source == .Root || b.source == .Root do return a.source == .Root && b.source != .Root
		return a.module < b.module
	})
	for &p in l.packages {
		slice.sort(p.deps[:])
		slice.sort_by(p.aliases[:], proc(a, b: Lib_Name) -> bool {return a.name < b.name})
		slice.sort_by(p.collections[:], proc(a, b: Collection) -> bool {return a.name < b.name})
	}
}

write_lock_string :: proc(l: ^Lock, root_dir: string) -> string {
	sort_lock(l)
	b := strings.builder_make()
	strings.write_string(&b, "# This file is generated by opm. Do not edit it by hand.\n")
	fmt.sbprintf(&b, "version = %d\n", LOCK_VERSION)
	fmt.sbprintf(&b, "inputs = %s\n", toml_quote(l.inputs, context.temp_allocator))
	q :: proc(s: string) -> string {return toml_quote(s, context.temp_allocator)}
	list :: proc(b: ^strings.Builder, key: string, items: []string) {
		if len(items) == 0 do return
		fmt.sbprintf(b, "%s = [", key)
		for s, i in items {
			if i > 0 do strings.write_string(b, ", ")
			strings.write_string(b, q(s))
		}
		strings.write_string(b, "]\n")
	}
	for p in l.packages {
		if p.linked do continue
		strings.write_string(&b, "\n[[package]]\n")
		fmt.sbprintf(&b, "module = %s\n", q(p.module))
		if p.name != "" && p.source != .Git do fmt.sbprintf(&b, "name = %s\n", q(p.name))
		fmt.sbprintf(&b, "source = %s\n", q(PKG_SOURCE_NAMES[p.source]))
		if p.source == .Git {
			fmt.sbprintf(&b, "git = %s\n", q(strip_credentials(p.git)))
			if p.subdir != "" do fmt.sbprintf(&b, "subdir = %s\n", q(p.subdir))
		} else {
			rel := relative_to(root_dir, p.path)
			fmt.sbprintf(&b, "path = %s\n", q(rel))
		}
		switch p.ref_kind {
		case .Version:
			fmt.sbprintf(&b, "version = %s\n", q(p.ref))
		case .Branch:
			fmt.sbprintf(&b, "branch = %s\n", q(p.ref))
		case .Rev:
			fmt.sbprintf(&b, "rev = %s\n", q(p.ref))
		case .Tag:
			fmt.sbprintf(&b, "tag = %s\n", q(p.ref))
		case .Default:
		}
		if p.source == .Git {
			fmt.sbprintf(&b, "commit = %s\n", q(p.commit))
			fmt.sbprintf(&b, "hash = %s\n", q(p.hash))
		}
		roots: [dynamic]string
		for a in p.aliases do if a.path == "" do append(&roots, a.name)
		list(&b, "aliases", roots[:])
		has_exports := false
		for a in p.aliases do if a.path != "" do has_exports = true
		if has_exports {
			strings.write_string(&b, "exports = [")
			first := true
			for a in p.aliases {
				if a.path == "" do continue
				if !first do strings.write_string(&b, ", ")
				first = false
				fmt.sbprintf(&b, "{{ name = %s, path = %s }}", q(a.name), q(a.path))
			}
			strings.write_string(&b, "]\n")
		}
		list(&b, "dependencies", p.deps[:])
		if len(p.collections) > 0 {
			strings.write_string(&b, "collections = [")
			for c, i in p.collections {
				if i > 0 do strings.write_string(&b, ", ")
				fmt.sbprintf(&b, "{{ name = %s, path = %s }}", q(c.name), q(c.path))
			}
			strings.write_string(&b, "]\n")
		}
	}
	if l.has_toolchain do write_lock_toolchain(&b, &l.toolchain)
	return strings.to_string(b)
}
