package opm

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

Sync_Options :: struct {
	locked:     bool, // never modify odin.lock; fail if it is stale
	offline:    bool,
	force:      bool, // re-resolve even if the lock looks current
	update_all: bool,
	update:     map[string]bool,
	update_toolchain: bool,
	quiet:      bool,
}

// ensure_ready brings the project to a buildable state: odin.lock matches the
// manifests, every locked snapshot is in the cache, .opm/ collections are
// generated and the warm-build state file is written. Returns the active
// graph (odin.lock plus local links).
ensure_ready :: proc(p: ^Project, opts: Sync_Options) -> (active: Lock, ok: bool) {
	p.cache.offline = opts.offline
	if !cache_ensure_dirs(p.cache) do return {}, false
	git_env() // initialise before any worker threads start
	// .opm is generated and recursively cleaned. If it were a symlink (e.g.
	// committed by a malicious repository) cleanup would act on its target.
	if fi, err := os.stat_do_not_follow_links(p.opm_dir, context.temp_allocator); err == nil && fi.type != .Directory {
		errorf("%s exists but is not a directory (it may be a symlink); refusing to use it", p.opm_dir)
		hintf("delete it; opm regenerates %s/ automatically", OPM_DIR)
		return {}, false
	}
	os.make_directory_all(p.opm_dir)
	write_file_if_changed(join(p.opm_dir, ".gitignore"), "*\n")

	// Shared lock on the cache: `opm gc` takes it exclusively, so it can
	// never delete objects a running sync is about to link.
	clock, cok := file_lock(join(p.cache.root, "gc.lock"), shared = true)
	if !cok do return {}, false
	defer file_unlock(&clock)

	plock, lok := file_lock(join(p.opm_dir, "lock"))
	if !lok do return {}, false
	defer file_unlock(&plock)

	// The compiler first: it is independent of the package graph, and a
	// project whose toolchain cannot be installed should fail fast.
	inst, tc_changed, tok := sync_toolchain(p, opts)
	if !tok do return {}, false
	p.toolchain = inst

	inputs := compute_inputs(p)
	updating := opts.update_all || len(opts.update) > 0
	stale := !p.has_lock || p.lock.inputs != inputs || !lock_is_consistent(&p.lock)

	if stale || opts.force || updating {
		if opts.locked {
			if !p.has_lock {
				errorf("%s is missing and --locked was given", LOCK_FILE)
			} else {
				errorf("%s is out of date with %s and --locked was given", LOCK_FILE, MANIFEST_FILE)
			}
			hintf("run `opm sync` and commit the updated %s", LOCK_FILE)
			return {}, false
		}
		if !git_available() {
			errorf("git is required to resolve dependencies but was not found in PATH")
			return {}, false
		}
		ropts := Resolve_Options {
			floors     = p.has_lock ? &p.lock : nil,
			update_all = opts.update_all,
			update     = opts.update,
			quiet      = opts.quiet,
		}
		g: Lock
		rok: bool
		if updating {
			g, rok = resolve_update(p, ropts)
		} else {
			g, rok = resolve(p, ropts)
		}
		if !rok do return {}, false
		if !install_graph(p, &g) do return {}, false
		g.inputs = inputs
		g.toolchain = p.lock.toolchain
		g.has_toolchain = p.lock.has_toolchain
		old := p.has_lock ? &p.lock : nil
		report_changes(old, &g)
		p.lock = g
		p.has_lock = true
		tc_changed = true
	} else {
		if !install_graph(p, &p.lock) do return {}, false
	}
	if tc_changed {
		text := write_lock_string(&p.lock, p.root)
		if text != p.lock_text {
			if !write_file_atomic(join(p.root, LOCK_FILE), text) do return {}, false
			p.lock_text = text
		}
		p.has_lock = true
	}

	active = p.lock
	if len(p.links) > 0 {
		for module, path in p.links {
			if lock_find(&p.lock, module) == nil {
				warnf("link for %s is unused: it is not part of the dependency graph", module)
			}
			if !dir_exists(path) {
				errorf("linked directory %s for %s does not exist", path, module)
				hintf("run `opm unlink %s`", module)
				return {}, false
			}
		}
		g, rok := resolve(p, Resolve_Options{floors = &p.lock, use_links = true, quiet = true})
		if !rok do return {}, false
		if !install_graph(p, &g) do return {}, false
		active = g
	}

	if !generate_collections(p, &active) do return {}, false
	// A member that was once used standalone may have its own state; it must
	// not shadow the workspace state on the warm path.
	for m in p.members {
		stale_state := join(m.dir, OPM_DIR, "state")
		if file_exists(stale_state) do os.remove(stale_state)
	}
	cache_register_project(p.cache, p.root)
	return active, true
}

report_changes :: proc(old: ^Lock, g: ^Lock) {
	for pkg in g.packages {
		if pkg.source != .Git do continue
		prev := lock_find(old, pkg.module)
		if prev == nil {
			status("Locking", "%s %s", pkg.module, ref_display(pkg))
		} else if prev.commit != pkg.commit || prev.ref != pkg.ref {
			status("Updating", "%s %s -> %s", pkg.module, ref_display(prev^), ref_display(pkg))
		}
	}
	if old == nil do return
	for pkg in old.packages {
		if pkg.source == .Git && lock_find(g, pkg.module) == nil {
			status("Removing", "%s %s", pkg.module, ref_display(pkg))
		}
	}
}

// --- installation -------------------------------------------------------------

Vendor_Index :: struct {
	present: bool,
	hashes:  map[string]string, // module -> hash
}

load_vendor :: proc(p: ^Project) -> Vendor_Index {
	v: Vendor_Index
	text, ok := read_file(join(p.root, VENDOR_DIR, VENDOR_INDEX))
	if !ok do return v
	t, _, tok := toml_parse(text)
	if !tok do return v
	v.present = true
	for k in t.keys do if s, is_s := t.values[k].(string); is_s && is_valid_module_path(k) do v.hashes[k] = s
	return v
}

// Vendored packages live at opm_vendor/<module>/<package-name>/ for the same
// import-name reason as cache objects.
vendor_dir_for :: proc(p: ^Project, module: string) -> string {
	return named_subdir(join(p.root, VENDOR_DIR, from_slash(module)), module)
}

// package_dir returns where a package's sources live on disk.
package_dir :: proc(p: ^Project, pkg: ^Lock_Package, vendor: ^Vendor_Index) -> string {
	if pkg.source != .Git do return pkg.path
	if vendor != nil && vendor.present {
		if h, has := vendor.hashes[pkg.module]; has && h == pkg.hash {
			return vendor_dir_for(p, pkg.module)
		}
	}
	return object_pkg_dir(p.cache, pkg.hash, pkg.module)
}

Install_Task :: struct {
	cache: ^Cache,
	pkg:   ^Lock_Package,
	ok:    bool,
}

install_graph :: proc(p: ^Project, g: ^Lock) -> bool {
	vendor := load_vendor(p)
	tasks: [dynamic]Install_Task
	for &pkg in g.packages {
		if pkg.source != .Git do continue
		if vendor.present {
			if h, has := vendor.hashes[pkg.module]; has && h == pkg.hash && pkg.hash != "" do continue
		}
		if pkg.hash != "" && object_exists(p.cache, pkg.hash) do continue
		append(&tasks, Install_Task{cache = p.cache, pkg = &pkg})
	}
	if len(tasks) == 0 do return true
	if !git_available() {
		errorf("git is required to download %d package(s) but was not found in PATH", len(tasks))
		return false
	}
	start := time.tick_now()
	parallel_for(tasks[:], proc(t: ^Install_Task) {
		repo := cache_repo(t.cache, t.pkg.git)
		h, ok := cache_install(t.cache, repo, t.pkg.commit, t.pkg.subdir, t.pkg.hash, t.pkg.module)
		if ok {
			if t.pkg.hash == "" do t.pkg.hash = h
			status("Installed", "%s %s", t.pkg.module, ref_display(t.pkg^))
		}
		t.ok = ok
	})
	ok := true
	for t in tasks do ok &= t.ok
	if ok do verbose("installed %d package(s) in %v", len(tasks), time.tick_since(start))
	return ok
}

// --- collections ----------------------------------------------------------------

Collection_Entry :: struct {
	name: string,
	path: string,
	from: string,
}

compute_collections :: proc(p: ^Project, g: ^Lock) -> (cols: [dynamic]Collection_Entry, ok: bool) {
	append(&cols, Collection_Entry{"pkg", join(p.opm_dir, "pkg"), "opm"})
	append(&cols, Collection_Entry{"lib", join(p.opm_dir, "lib"), "opm"})
	// `libs:` is the name used by opm < 0.3; it maps to the same directory,
	// so both spellings resolve to the same package on every platform.
	append(&cols, Collection_Entry{"libs", join(p.opm_dir, "lib"), "opm"})
	vendor := load_vendor(p)
	ok = true
	for &pkg in g.packages {
		base := pkg.source == .Git ? join(p.opm_dir, "pkg", from_slash(pkg.module)) : pkg.path
		_ = vendor
		for c in pkg.collections {
			full := c.path == "." ? base : join(base, from_slash(c.path))
			dup := false
			for e in cols {
				if e.name != c.name do continue
				dup = true
				if e.path != full {
					errorf("collection %q is defined twice:\n    %s -> %s\n    %s -> %s", c.name, e.from, e.path, pkg.module, full)
					hintf("collection names are global to the build; rename one of them")
					ok = false
				}
			}
			if !dup do append(&cols, Collection_Entry{c.name, full, pkg.module})
		}
	}
	return
}

lib_target_label :: proc(module, path: string) -> string {
	return path == "" ? module : fmt.tprintf("%s (%s)", module, path)
}

// generate_collections (re)creates .opm/pkg and .opm/lib as directories of
// links into the cache, then writes the warm-build state.
generate_collections :: proc(p: ^Project, g: ^Lock) -> bool {
	vendor := load_vendor(p)

	// Every lib:<name> must refer to exactly one package.
	Owner :: struct {
		module, path: string,
	}
	owners := make(map[string]Owner, context.temp_allocator)
	for pkg in g.packages {
		for a in pkg.aliases {
			if o, has := owners[a.name]; has && (o.module != pkg.module || o.path != a.path) {
				errorf("lib:%s refers to two different packages:\n    %s\n    %s", a.name, lib_target_label(o.module, o.path), lib_target_label(pkg.module, a.path))
				hintf("pick another name for one of them in odin.toml, e.g.\n      dep = {{ git = \"...\", version = \"...\", packages = {{ other_%s = \"%s\" }} }}\n    or rename the dependency key of a plain dependency", a.name, a.name)
				return false
			}
			owners[a.name] = Owner{pkg.module, a.path}
		}
	}
	mods: [dynamic]string
	for pkg in g.packages do if pkg.source != .Root do append(&mods, pkg.module)
	slice.sort(mods[:])
	for i in 1 ..< max(len(mods), 1) {
		if i >= len(mods) do break
		if strings.has_prefix(mods[i], fmt.tprintf("%s/", mods[i - 1])) {
			errorf("module paths %s and %s are nested; opm cannot lay out both under pkg:", mods[i - 1], mods[i])
			hintf("depend on the parent module only, or set an explicit module path")
			return false
		}
	}
	cols, cok := compute_collections(p, g)
	if !cok do return false

	stage := join(p.opm_dir, fmt.tprintf("stage-%s", random_suffix()))
	defer safe_remove_all(stage)
	stage_pkg := join(stage, "pkg")
	stage_libs := join(stage, "lib")
	os.make_directory_all(stage_pkg)
	os.make_directory_all(stage_libs)

	targets: [dynamic]string
	lib_links := make(map[string]Lib_Link, context.temp_allocator)
	exported: [dynamic]string
	for &pkg in g.packages {
		if pkg.source == .Root do continue
		target := package_dir(p, &pkg, &vendor)
		if !dir_exists(target) {
			errorf("sources for %s are missing (%s)", pkg.module, target)
			return false
		}
		append(&targets, target)
		link := join(stage_pkg, from_slash(pkg.module))
		os.make_directory_all(parent_dir(link))
		if !make_dir_link(target, link) {
			errorf("cannot create link %s -> %s", link, target)
			when ODIN_OS == .Windows do hintf("enable Developer Mode or run from a drive that supports junctions")
			return false
		}
		for a in pkg.aliases {
			dir := a.path == "" ? target : join(target, from_slash(a.path))
			if !dir_exists(dir) {
				errorf("%s exports lib:%s from %s/, but that directory does not exist in it", pkg.module, a.name, a.path)
				return false
			}
			if a.path != "" && a.name != a.path[strings.last_index_byte(a.path, '/') + 1:] {
				verbose("lib:%s is directory %s of %s; Odin releases before dev-2026-12 name the import after the directory, so `import %s \"lib:%s\"` is the portable spelling", a.name, a.path, pkg.module, a.name, a.name)
			}
			lib_links[a.name] = Lib_Link{dir = dir, module = pkg.module, root = target}
			if a.path != "" do append(&exported, a.name)
		}
	}
	// Siblings that exported packages reach with relative imports.
	if !add_implicit_lib_links(&lib_links, exported[:]) do return false
	for name, l in lib_links {
		if !make_dir_link(l.dir, join(stage_libs, name)) {
			errorf("cannot create link for lib:%s", name)
			return false
		}
	}

	// Swap the staged directories into place.
	safe_remove_all(join(p.opm_dir, "libs")) // layout of opm < 0.3
	for name in ([]string{"pkg", "lib"}) {
		dst := join(p.opm_dir, name)
		old := join(p.opm_dir, fmt.tprintf("old-%s-%s", name, random_suffix()))
		if file_exists(dst) || is_link(dst) do rename_dir(dst, old)
		if !rename_dir(join(stage, name), dst) {
			errorf("cannot update %s", dst)
			return false
		}
		safe_remove_all(old)
	}
	return write_state(p, g, cols[:], targets[:])
}

// --- warm-build state -------------------------------------------------------------

STATE_MAGIC :: "opm-state 4"

fingerprint_line :: proc(b: ^strings.Builder, path: string) {
	fmt.sbprintf(b, "f\t%s\t%s\n", recorded_fingerprint(path), path)
}

write_state :: proc(p: ^Project, g: ^Lock, cols: []Collection_Entry, targets: []string) -> bool {
	b := strings.builder_make()
	strings.write_string(&b, STATE_MAGIC)
	strings.write_byte(&b, '\n')
	fmt.sbprintf(&b, "root\t%s\n", p.root)
	fmt.sbprintf(&b, "cache\t%s\n", p.cache.root)
	key, kok := ensure_state_key(p.cache.root)
	if !kok do return false
	fmt.sbprintf(&b, "key\t%s\n", key)
	// Inputs whose change requires the slow path.
	fingerprint_line(&b, join(p.root, MANIFEST_FILE))
	fingerprint_line(&b, join(p.root, LOCK_FILE))
	fingerprint_line(&b, links_file(p))
	fingerprint_line(&b, join(p.root, VENDOR_DIR, VENDOR_INDEX))
	for m in p.members do fingerprint_line(&b, join(m.dir, MANIFEST_FILE))
	for dir in p.member_globs do fingerprint_line(&b, dir)
	for pkg in g.packages {
		if pkg.source == .Path do fingerprint_line(&b, join(pkg.path, MANIFEST_FILE))
	}
	for t in targets do fmt.sbprintf(&b, "e\t%s\n", t)
	if p.toolchain.exe != "" {
		fmt.sbprintf(&b, "e\t%s\n", p.toolchain.exe)
		fmt.sbprintf(&b, "t\t%s\t%s\n", p.toolchain.exe, p.toolchain.root)
	}
	for c in cols do fmt.sbprintf(&b, "c\t%s\t%s\n", c.name, c.path)
	write_pkg :: proc(b: ^strings.Builder, m: ^Manifest) {
		src := m.build_src != "" ? clean(join(m.dir, from_slash(m.build_src))) : ""
		fmt.sbprintf(b, "p\t%s\t%s\t%s", m.dir, src, m.name)
		for f in m.build_flags do fmt.sbprintf(b, "\t%s", f)
		strings.write_byte(b, '\n')
	}
	write_pkg(&b, &p.manifest)
	for &m in p.members do write_pkg(&b, &m)
	return write_file_if_changed(join(p.opm_dir, "state"), strings.to_string(b))
}
