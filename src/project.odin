package opm

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

OPM_DIR :: ".opm"
VENDOR_DIR :: "opm_vendor"
VENDOR_INDEX :: "opm-vendor.toml"

Project :: struct {
	root:      string, // project / workspace root (holds odin.lock and .opm)
	manifest:  Manifest,
	members:   [dynamic]Manifest,
	member_globs: [dynamic]string, // directories whose listing defines members
	current:   string, // package directory the command was invoked from
	lock:      Lock,
	has_lock:  bool,
	lock_text: string,
	links:     map[string]string, // module -> absolute local path
	cache:     ^Cache,
	opm_dir:   string,
	toolchain: Installed_Toolchain, // pinned compiler (empty: odin from PATH)
}

find_manifest_dir :: proc(start: string) -> (string, bool) {
	d := start
	for {
		if file_exists(join(d, MANIFEST_FILE)) do return d, true
		p := parent_dir(d)
		if p == d || p == "" do return "", false
		d = p
	}
}

load_manifest_file :: proc(dir: string) -> (Manifest, bool) {
	file := join(dir, MANIFEST_FILE)
	text, ok := read_file(file)
	if !ok {
		errorf("cannot read %s", file)
		return {}, false
	}
	return parse_manifest(text, file, dir)
}

local_module_id :: proc(m: ^Manifest) -> string {
	if m.module != "" do return m.module
	return fmt.aprintf("local/%s", m.name)
}

load_project :: proc(cwd: string) -> (^Project, bool) {
	dir, found := find_manifest_dir(cwd)
	if !found {
		errorf("could not find %s in %s or any parent directory", MANIFEST_FILE, cwd)
		hintf("run `opm init` to create a new package")
		return nil, false
	}
	p := new(Project)
	p.current = dir
	m, ok := load_manifest_file(dir)
	if !ok do return nil, false

	// Is this package a member of an enclosing workspace?
	root_dir := dir
	root_m := m
	if !m.workspace {
		up := parent_dir(dir)
		search: for up != "" {
			if text, has := read_file(join(up, MANIFEST_FILE)); has && strings.contains(text, "[workspace]") {
				wm, wok := parse_manifest(text, join(up, MANIFEST_FILE), up)
				if !wok do return nil, false
				if wm.workspace {
					members, _ := expand_members(up, wm.members[:])
					for mem in members {
						if mem == dir {
							root_dir = up
							root_m = wm
							break search
						}
					}
				}
			}
			next := parent_dir(up)
			if next == up do break
			up = next
		}
	}
	p.root = root_dir
	p.manifest = root_m
	p.opm_dir = join(root_dir, OPM_DIR)

	if p.manifest.workspace {
		members, globs := expand_members(root_dir, p.manifest.members[:])
		p.member_globs = globs
		for md in members {
			if md == root_dir do continue
			mm, mok := load_manifest_file(md)
			if !mok do return nil, false
			if mm.workspace {
				errorf("%s: nested workspaces are not supported", mm.file)
				return nil, false
			}
			if len(mm.overrides) > 0 {
				warnf("%s: [overrides] are only honoured in the workspace root", mm.file)
			}
			if mm.toolchain.set {
				warnf("%s: [toolchain] is only honoured in the workspace root", mm.file)
			}
			append(&p.members, mm)
		}
	}

	lock_path := join(root_dir, LOCK_FILE)
	if text, lok := read_file(lock_path); lok {
		l, pok := parse_lock(text, root_dir, lock_path)
		if !pok do return nil, false
		p.lock = l
		p.has_lock = true
		p.lock_text = text
	}
	load_links(p)
	p.cache = cache_open()
	return p, true
}

// expand_members expands workspace member patterns ("libs/*" or "apps/cli").
expand_members :: proc(root: string, patterns: []string) -> (dirs: [dynamic]string, globs: [dynamic]string) {
	for pat in patterns {
		if strings.has_suffix(pat, "/*") {
			base := join(root, from_slash(strings.trim_suffix(pat, "/*")))
			append(&globs, base)
			record_fingerprint(base)
			entries, err := os.read_all_directory_by_path(base, context.allocator)
			if err != nil do continue
			names: [dynamic]string
			for e in entries do if e.type == .Directory do append(&names, strings.clone(e.name))
			slice.sort(names[:])
			for n in names {
				d := join(base, n)
				if file_exists(join(d, MANIFEST_FILE)) do append(&dirs, d)
			}
		} else {
			d := clean(join(root, from_slash(pat)))
			if file_exists(join(d, MANIFEST_FILE)) {
				append(&dirs, d)
			} else {
				warnf("workspace member %q has no %s", pat, MANIFEST_FILE)
			}
		}
	}
	return
}

// --- links (local development overrides, never committed) ------------------

links_file :: proc(p: ^Project) -> string {
	return join(p.opm_dir, "links.toml")
}

load_links :: proc(p: ^Project) {
	p.links = make(map[string]string)
	text, ok := read_file(links_file(p))
	if !ok do return
	t, terr, tok := toml_parse(text)
	if !tok {
		warnf("%s:%d: %s (ignoring links)", links_file(p), terr.line, terr.msg)
		return
	}
	for k in t.keys {
		if v, is_s := t.values[k].(string); is_s && is_valid_module_path(k) {
			p.links[k] = v
		}
	}
}

save_links :: proc(p: ^Project) -> bool {
	os.make_directory_all(p.opm_dir)
	keys: [dynamic]string
	for k in p.links do append(&keys, k)
	slice.sort(keys[:])
	b := strings.builder_make()
	strings.write_string(&b, "# Local development links (opm link / opm unlink). Not committed.\n")
	for k in keys do fmt.sbprintf(&b, "%s = %s\n", toml_quote(k), toml_quote(p.links[k]))
	if len(keys) == 0 {
		os.remove(links_file(p))
		return true
	}
	return write_file_atomic(links_file(p), strings.to_string(b))
}

// --- local packages ----------------------------------------------------------

Local_Package :: struct {
	manifest: ^Manifest,
	source:   Pkg_Source,
	module:   string,
}

local_packages :: proc(p: ^Project) -> [dynamic]Local_Package {
	out: [dynamic]Local_Package
	append(&out, Local_Package{&p.manifest, .Root, local_module_id(&p.manifest)})
	for &m in p.members do append(&out, Local_Package{&m, .Member, local_module_id(&m)})
	return out
}

// compute_inputs hashes everything that determines dependency resolution, in
// a machine-independent form. odin.lock stores it; a mismatch means the lock
// is stale and must be re-resolved.
compute_inputs :: proc(p: ^Project) -> string {
	b := strings.builder_make()
	strings.write_string(&b, "opm-inputs-v1\n")
	write_manifest :: proc(b: ^strings.Builder, p: ^Project, m: ^Manifest, kind: string) {
		fmt.sbprintf(b, "%s %s %s %s\n", kind, relative_to(p.root, m.dir), m.name, m.module)
		for d in m.deps do write_dep(b, p, "dep", d)
		for d in m.overrides do write_dep(b, p, "override", d)
		for c in m.collections do fmt.sbprintf(b, "collection %s %s\n", c.name, c.path)
		for mem in m.members do fmt.sbprintf(b, "member %s\n", mem)
		for e in m.exports do fmt.sbprintf(b, "export %s %s\n", e.name, e.path)
	}
	write_dep :: proc(b: ^strings.Builder, p: ^Project, tag: string, d: Dependency) {
		path := d.kind == .Path ? relative_to(p.root, d.path) : ""
		fmt.sbprintf(b, "%s %s|%s|%d|%s|%s|%s|%d|%s", tag, d.alias, d.module, int(d.kind), strip_credentials(d.git), d.subdir, path, int(d.ref_kind), d.ref)
		for pk in d.packages do fmt.sbprintf(b, "|%s=%s", pk.name, pk.export)
		strings.write_byte(b, '\n')
	}
	write_manifest(&b, p, &p.manifest, "root")
	for &m in p.members do write_manifest(&b, p, &m, "member")
	if p.has_lock {
		paths: [dynamic]string
		for pkg in p.lock.packages do if pkg.source == .Path do append(&paths, pkg.path)
		slice.sort(paths[:])
		for path in paths {
			if !file_exists(join(path, MANIFEST_FILE)) {
				fmt.sbprintf(&b, "path %s (no manifest: %v)\n", relative_to(p.root, path), dir_exists(path))
				continue
			}
			text, _ := read_file(join(path, MANIFEST_FILE))
			m, ok := parse_manifest(text, join(path, MANIFEST_FILE), path)
			if !ok {
				fmt.sbprintf(&b, "path %s invalid\n", relative_to(p.root, path))
				continue
			}
			write_manifest(&b, p, &m, "path")
		}
	}
	return fmt.aprintf("sha256-%s", sha256_hex_string(strings.to_string(b), context.temp_allocator))
}
