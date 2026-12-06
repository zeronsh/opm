package opm

// Dependency resolution: Minimal Version Selection (MVS).
//
// The requirement graph is explored breadth-first over (module, ref) nodes.
// For each module the selected version is the maximum of all required
// versions within one compatibility group (same major version: v0.x, v1.x...). Requirements
// from different groups, different branches or different commit pins are an
// explicit error; the root package may resolve them with [overrides].
//
// The previous odin.lock acts as a set of minimum versions ("floors"), so
// resolution never upgrades anything implicitly, and branch dependencies stay
// pinned to their locked commit until `opm update`.

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

Req :: struct {
	dep:        Dependency, // effective dependency (links/overrides applied)
	from:       string, // requiring module
	from_key:   string, // node key of the requiring module ("" for root/local)
	from_label: string,
	overridden: bool,
	linked:     bool,
	floor:      bool,
}

Child :: struct {
	alias:    string,
	module:   string,
	packages: []Pkg_Pick,
	line:     int,
}

Node :: struct {
	module:   string,
	key:      string,
	dep:      Dependency,
	source:   Pkg_Source,
	commit:   string,
	hash:     string,
	dir:      string,
	manifest: Manifest,
	children: [dynamic]Child,
	label:    string,
	linked:   bool,
}

Mod :: struct {
	module:     string,
	reqs:       [dynamic]Req,
	nodes:      map[string]^Node,
	floor_done: bool,
	selected:   ^Node,
	local:      bool,
}

Resolve_Options :: struct {
	floors:     ^Lock,
	use_links:  bool,
	update_all: bool,
	update:     map[string]bool,
	targets:    map[string]Semver,
	quiet:      bool,
}

Resolver :: struct {
	p:                ^Project,
	c:                ^Cache,
	opts:             Resolve_Options,
	mods:             map[string]^Mod,
	order:            [dynamic]string,
	queue:            [dynamic]Req,
	ok:               bool,
	member_by_module: map[string]^Manifest,
	override_by_mod:  map[string]Dependency,
}

resolve :: proc(p: ^Project, opts: Resolve_Options) -> (graph: Lock, ok: bool) {
	r := Resolver {
		p    = p,
		c    = p.cache,
		opts = opts,
		ok   = true,
	}
	if !opts.quiet do status("Resolving", "dependency graph")

	locals := local_packages(p)
	for lp in locals {
		if lp.source == .Member do r.member_by_module[lp.module] = lp.manifest
	}
	if !collect_overrides(&r) do return {}, false

	// Seed with the root package and workspace members.
	for lp in locals {
		mod := get_mod(&r, lp.module)
		mod.local = true
		n := new(Node)
		n.module = lp.module
		n.key = fmt.aprintf("p:%s", lp.manifest.dir)
		n.source = lp.source
		n.dir = lp.manifest.dir
		n.manifest = lp.manifest^
		n.label = lp.source == .Root ? fmt.aprintf("%s (root)", lp.manifest.name) : fmt.aprintf("%s (workspace member)", lp.manifest.name)
		mod.nodes[n.key] = n
		mod.selected = n
		add_children(&r, n)
	}

	for len(r.queue) > 0 && r.ok {
		layer := r.queue
		r.queue = {}
		prefetch(&r, layer[:])
		for req in layer {
			if !r.ok do break
			process(&r, req)
		}
	}
	if !r.ok do return {}, false

	for module in r.order {
		mod := r.mods[module]
		if !mod.local do select(mod)
	}
	reachable := reachability(&r)
	if !verify_selection(&r, reachable) do return {}, false
	if !check_cycles(&r, reachable) do return {}, false
	g := build_graph(&r, reachable)
	return g, r.ok
}

@(private = "file")
get_mod :: proc(r: ^Resolver, module: string) -> ^Mod {
	if m, ok := r.mods[module]; ok do return m
	m := new(Mod)
	m.module = module
	r.mods[module] = m
	append(&r.order, module)
	return m
}

@(private = "file")
collect_overrides :: proc(r: ^Resolver) -> bool {
	for o in r.p.manifest.overrides {
		module := ""
		if strings.contains(o.alias, "/") {
			module = o.alias
		} else {
			for lp in local_packages(r.p) {
				for d in lp.manifest.deps {
					if d.alias == o.alias {
						module = d.module
						if d.kind == .Path && module == "" do module = local_identity(d.path, d.alias)
					}
				}
			}
		}
		if module == "" {
			errorf("%s:%d: override %q does not match a direct dependency; use the full module path as the key", r.p.manifest.file, o.line, o.alias)
			return false
		}
		r.override_by_mod[module] = o
	}
	return true
}

// local_identity determines the module path of a local package directory.
local_identity :: proc(dir: string, fallback: string) -> string {
	if text, ok := read_file(join(dir, MANIFEST_FILE)); ok {
		if m, mok := parse_manifest(text, join(dir, MANIFEST_FILE), dir); mok {
			return local_module_id(&m)
		}
	}
	return fmt.aprintf("local/%s", sanitize_identifier(fallback != "" ? fallback : os.base(dir)))
}

// effective applies (in order) local links, root overrides and workspace
// member substitution to a declared dependency.
@(private = "file")
effective :: proc(r: ^Resolver, d: Dependency) -> (eff: Dependency, overridden: bool, linked: bool, ok: bool) {
	eff = d
	if eff.kind == .Path && eff.module == "" {
		eff.module = local_identity(eff.path, os.base(eff.path))
	}
	if r.opts.use_links {
		if path, has := r.p.links[eff.module]; has {
			eff.kind = .Path
			eff.path = path
			eff.ref_kind = .Default
			eff.ref = ""
			return eff, true, true, true
		}
	}
	if o, has := r.override_by_mod[eff.module]; has {
		overridden = true
		if o.kind == .Path {
			eff.kind = .Path
			eff.path = o.path
			eff.ref_kind = .Default
			eff.ref = ""
		} else {
			if o.git != "" {
				eff.git = o.git
				eff.subdir = o.subdir
			}
			if eff.git == "" {
				errorf("override for %s needs a git source", eff.module)
				return eff, false, false, false
			}
			eff.kind = .Git
			if o.ref_kind != .Default || o.git != "" {
				eff.ref_kind = o.ref_kind
				eff.ref = o.ref
				eff.version = o.version
			}
		}
	}
	if eff.kind == .Git && !overridden {
		if mm, is_member := r.member_by_module[eff.module]; is_member {
			eff.kind = .Path
			eff.path = mm.dir
			eff.ref_kind = .Default
			eff.ref = ""
		}
	}
	return eff, overridden, false, true
}

@(private = "file")
add_children :: proc(r: ^Resolver, n: ^Node) {
	for d in n.manifest.deps {
		eff, ov, ln, ok := effective(r, d)
		if !ok {
			r.ok = false
			return
		}
		append(&n.children, Child{d.alias, eff.module, d.packages[:], d.line})
		from_key := n.source == .Root || n.source == .Member ? "" : n.key
		append(&r.queue, Req{dep = eff, from = n.module, from_key = from_key, from_label = n.label, overridden = ov, linked = ln})
	}
}

@(private = "file")
node_key :: proc(d: Dependency) -> string {
	if d.kind == .Path do return fmt.aprintf("p:%s", d.path)
	switch d.ref_kind {
	case .Version:
		return fmt.aprintf("v:%s", d.ref)
	case .Branch:
		return fmt.aprintf("b:%s", d.ref)
	case .Rev:
		return fmt.aprintf("r:%s", d.ref)
	case .Tag:
		return fmt.aprintf("t:%s", d.ref)
	case .Default:
	}
	return "d:"
}

@(private = "file")
// floor_pkg returns the locked entry for a module. With same_source, only
// when it came from the same git source: a changed source (e.g. an override
// pointing at a fork) must never reuse the commit locked for the old source,
// but the locked *version* still acts as a minimum.
floor_pkg :: proc(r: ^Resolver, d: Dependency, same_source := true) -> ^Lock_Package {
	fp := lock_find(r.opts.floors, d.module)
	if fp == nil || fp.source != .Git || fp.subdir != d.subdir do return nil
	if same_source && strip_credentials(fp.git) != strip_credentials(d.git) do return nil
	return fp
}

@(private = "file")
refreshing :: proc(r: ^Resolver, module: string) -> bool {
	return r.opts.update_all || module in r.opts.update
}

ref_desc :: proc(d: Dependency) -> string {
	if d.kind == .Path do return fmt.tprintf("path %s", d.path)
	switch d.ref_kind {
	case .Version:
		return d.ref
	case .Branch:
		return fmt.tprintf("branch %s", d.ref)
	case .Rev:
		return fmt.tprintf("rev %s", d.ref)
	case .Tag:
		return fmt.tprintf("tag %s", d.ref)
	case .Default:
	}
	return "default branch"
}

// commit_for determines the commit for a git dependency. With allow_fetch
// false it reports need_fetch instead of touching the network.
@(private = "file")
commit_for :: proc(r: ^Resolver, d: Dependency, allow_fetch: bool) -> (commit: string, need_fetch: bool, ok: bool) {
	repo := cache_repo(r.c, d.git)
	fp := floor_pkg(r, d)
	refresh := refreshing(r, d.module)
	can_fetch := allow_fetch && !r.c.offline

	switch d.ref_kind {
	case .Version:
		if fp != nil && fp.ref_kind == .Version && fp.ref == d.ref do return fp.commit, false, true
		if repo_exists(repo) {
			if _, c, found := repo_find_version(repo, d.version, d.subdir); found do return c, false, true
		}
		if !allow_fetch do return "", true, true
		if can_fetch && !repo.fetched {
			if !repo_fetch(repo) do return "", false, false
			if _, c, found := repo_find_version(repo, d.version, d.subdir); found do return c, false, true
		}
		if r.c.offline && !repo.fetched {
			errorf("%s %s is not in the cache and --offline was given", d.module, d.ref)
			return "", false, false
		}
		errorf("version %s of %s not found in %s", d.ref, d.module, repo.display)
		vs := repo_versions(repo, d.subdir)
		if len(vs) > 0 {
			names: [dynamic]string
			for v, i in vs do if i >= len(vs) - 8 do append(&names, semver_string(v, context.temp_allocator))
			hintf("available versions: %s", strings.join(names[:], ", ", context.temp_allocator))
		} else {
			hintf("the repository has no semantic version tags; depend on a branch or rev instead")
		}
		return "", false, false

	case .Branch, .Default:
		if fp != nil && fp.ref_kind == d.ref_kind && fp.ref == d.ref && !refresh && fp.commit != "" {
			return fp.commit, false, true
		}
		ref := d.ref_kind == .Branch ? fmt.tprintf("refs/heads/%s", d.ref) : "refs/opm/HEAD"
		if !repo.fetched {
			if !allow_fetch do return "", !r.c.offline, true
			if can_fetch {
				if !repo_fetch(repo) do return "", false, false
			}
		}
		if c, found := repo_resolve(repo, ref); found {
			if !repo.fetched && r.c.offline do warnf("%s: using cached %s (offline)", d.module, ref_desc(d))
			return c, false, true
		}
		errorf("%s not found in %s", ref_desc(d), repo.display)
		return "", false, false

	case .Rev:
		if fp != nil && strings.has_prefix(fp.commit, d.ref) do return fp.commit, false, true
		if c, found := repo_resolve(repo, d.ref); found && strings.has_prefix(c, d.ref) do return c, false, true
		if !allow_fetch do return "", !r.c.offline, true
		if can_fetch && !repo.fetched {
			if !repo_fetch(repo) do return "", false, false
			if c, found := repo_resolve(repo, d.ref); found && strings.has_prefix(c, d.ref) do return c, false, true
		}
		errorf("commit %s of %s not found in %s", d.ref, d.module, repo.display)
		return "", false, false

	case .Tag:
		if fp != nil && fp.ref_kind == .Tag && fp.ref == d.ref && !refresh do return fp.commit, false, true
		if repo_exists(repo) {
			repo_load_tags(repo)
			if c, found := repo.tags[d.ref]; found do return c, false, true
		}
		if !allow_fetch do return "", !r.c.offline, true
		if can_fetch && !repo.fetched {
			if !repo_fetch(repo) do return "", false, false
			repo_load_tags(repo)
			if c, found := repo.tags[d.ref]; found do return c, false, true
		}
		errorf("tag %s of %s not found in %s", d.ref, d.module, repo.display)
		return "", false, false
	}
	return "", false, false
}

// prefetch fetches, concurrently, every repository this BFS layer needs from
// the network.
@(private = "file")
prefetch :: proc(r: ^Resolver, layer: []Req) {
	if r.c.offline do return
	seen := make(map[string]bool, context.temp_allocator)
	repos: [dynamic]^Repo
	for req in layer {
		if req.dep.kind != .Git do continue
		_, need, _ := commit_for(r, req.dep, false)
		if !need do continue
		repo := cache_repo(r.c, req.dep.git)
		if repo.fetched || repo.id in seen do continue
		seen[repo.id] = true
		append(&repos, repo)
	}
	if len(repos) > 1 {
		parallel_for(repos[:], proc(repo: ^^Repo) {repo_fetch(repo^)})
	}
}

@(private = "file")
process :: proc(r: ^Resolver, req: Req) {
	d := req.dep
	mod := get_mod(r, d.module)
	append(&mod.reqs, req)
	key := node_key(d)
	if key in mod.nodes do return

	n := new(Node)
	n.module = d.module
	n.key = key
	n.dep = d
	n.linked = req.linked

	if d.kind == .Path {
		if !dir_exists(d.path) {
			errorf("%s: path dependency %q points to %s, which does not exist", req.from_label, d.alias, d.path)
			r.ok = false
			return
		}
		n.source = .Path
		if _, is_member := r.member_by_module[d.module]; is_member do n.source = .Member
		n.dir = d.path
		if file_exists(join(d.path, MANIFEST_FILE)) {
			m, ok := load_manifest_file(d.path)
			if !ok {
				r.ok = false
				return
			}
			n.manifest = m
		} else {
			n.manifest = Manifest{dir = d.path, name = sanitize_identifier(os.base(d.path))}
		}
		n.label = fmt.aprintf("%s (%s)", d.module, req.linked ? "linked" : "path")
		mod.nodes[key] = n
		add_children(r, n)
		return
	}

	commit, _, ok := commit_for(r, d, true)
	if !ok {
		if req.from_label != "" do hintf("required by %s", req.from_label)
		r.ok = false
		return
	}
	n.source = .Git
	n.commit = commit
	n.label = fmt.aprintf("%s@%s", d.module, d.ref_kind == .Version ? d.ref : short_commit(commit))

	// Read the dependency's manifest: from the object store when possible
	// (no git subprocess), otherwise straight from the git mirror.
	if fp := floor_pkg(r, d); fp != nil && fp.commit == commit do n.hash = fp.hash
	if n.hash == "" || !object_exists(r.c, n.hash) {
		if h, found := index_get(r.c, commit, d.subdir); found && object_exists(r.c, h) do n.hash = h
	}
	text: string
	has_manifest := false
	if n.hash != "" && object_exists(r.c, n.hash) {
		text, has_manifest = read_file(join(object_pkg_dir(r.c, n.hash, d.module), MANIFEST_FILE))
	} else {
		repo := cache_repo(r.c, d.git)
		if !repo_has_commit(repo, commit) {
			if r.c.offline || !repo_fetch(repo) || !repo_has_commit(repo, commit) {
				errorf("%s: commit %s is not available%s", d.module, short_commit(commit), r.c.offline ? " offline" : "")
				r.ok = false
				return
			}
		}
		path := d.subdir == "" ? MANIFEST_FILE : fmt.tprintf("%s/%s", d.subdir, MANIFEST_FILE)
		text, has_manifest = repo_read_file(repo, commit, path)
	}
	if has_manifest {
		m, mok := parse_manifest(text, fmt.aprintf("%s/%s", n.label, MANIFEST_FILE), "")
		if !mok {
			r.ok = false
			return
		}
		n.manifest = m
	}
	mod.nodes[key] = n
	add_children(r, n)

	// Minimum versions from odin.lock and `opm update` targets.
	if d.ref_kind == .Version && !mod.floor_done && !req.overridden {
		mod.floor_done = true
		group := semver_compat_key(d.version, context.temp_allocator)
		add_floor :: proc(r: ^Resolver, req: Req, v: Semver, label: string) {
			fd := req.dep
			fd.version = v
			fd.ref = semver_string(v)
			append(&r.queue, Req{dep = fd, from = label, from_label = label, floor = true})
		}
		if fp := floor_pkg(r, d, same_source = false); fp != nil && fp.ref_kind == .Version && !refreshing(r, d.module) {
			if fv, fok := semver_parse(fp.ref); fok && semver_compat_key(fv, context.temp_allocator) == group && semver_compare(fv, d.version) > 0 {
				add_floor(r, req, fv, LOCK_FILE)
			}
		}
		if t, has := r.opts.targets[d.module]; has && semver_compat_key(t, context.temp_allocator) == group && semver_compare(t, d.version) > 0 {
			add_floor(r, req, t, "opm update")
		}
	}
}

@(private = "file")
select :: proc(mod: ^Mod) {
	best: ^Node
	for req in mod.reqs {
		n := mod.nodes[node_key(req.dep)]
		if n == nil do continue
		if req.overridden {
			mod.selected = n
			return
		}
		if best == nil {
			best = n
			continue
		}
		rank :: proc(n: ^Node) -> int {
			if n.dep.kind == .Path do return 4
			switch n.dep.ref_kind {
			case .Version:
				return 3
			case .Branch:
				return 2
			case .Rev, .Tag:
				return 1
			case .Default:
			}
			return 0
		}
		rb, rn := rank(best), rank(n)
		if rn > rb {
			best = n
		} else if rn == rb && rn == 3 && semver_compare(n.dep.version, best.dep.version) > 0 {
			best = n
		}
	}
	mod.selected = best
}

@(private = "file")
reachability :: proc(r: ^Resolver) -> map[string]bool {
	seen := make(map[string]bool)
	stack: [dynamic]string
	for module in r.order {
		if r.mods[module].local {
			seen[module] = true
			append(&stack, module)
		}
	}
	for len(stack) > 0 {
		m := pop(&stack)
		n := r.mods[m].selected
		if n == nil do continue
		for ch in n.children {
			if ch.module in seen do continue
			seen[ch.module] = true
			append(&stack, ch.module)
		}
	}
	return seen
}

// verify_selection checks every requirement that is part of the final graph
// against the selected version and reports incompatibilities.
@(private = "file")
verify_selection :: proc(r: ^Resolver, reachable: map[string]bool) -> bool {
	ok := true
	for module in r.order {
		if !(module in reachable) do continue
		mod := r.mods[module]
		if mod.local do continue
		sel := mod.selected
		if sel == nil do continue
		active: [dynamic]Req
		for req in mod.reqs {
			if req.floor {
				// A floor only constrains its own compatibility group; after a
				// major-version change it is simply obsolete.
				if sel.dep.ref_kind == .Version && semver_compat_key(req.dep.version, context.temp_allocator) == semver_compat_key(sel.dep.version, context.temp_allocator) {
					append(&active, req)
				}
				continue
			}
			parent, has_parent := r.mods[req.from]
			if !has_parent || !(req.from in reachable) do continue
			if req.from_key != "" && (parent.selected == nil || parent.selected.key != req.from_key) do continue
			append(&active, req)
		}
		bad := false
		for req in active {
			d := req.dep
			if req.overridden || sel.dep.kind == .Path && d.kind != .Path do continue
			if d.ref_kind == .Default && d.kind == .Git do continue
			switch {
			case sel.dep.kind == .Path:
				bad |= d.path != sel.dep.path
			case sel.dep.ref_kind == .Version:
				bad |= d.ref_kind != .Version || semver_compat_key(d.version, context.temp_allocator) != semver_compat_key(sel.dep.version, context.temp_allocator)
			case sel.dep.ref_kind == .Branch:
				bad |= d.ref_kind != .Branch || d.ref != sel.dep.ref
			case:
				n := mod.nodes[node_key(d)]
				bad |= n == nil || n.commit != sel.commit
			}
		}
		if bad {
			ok = false
			kind := "conflicting"
			if sel.dep.ref_kind == .Version do kind = "incompatible"
			errorf("%s requirements for %s:", kind, module)
			for req in active {
				fmt.eprintf("    %-22s required by %s\n", ref_desc(req.dep), req.from_label)
			}
			if sel.dep.ref_kind == .Version {
				hintf("a module can only be used at one major version per build.\n      Pin one explicitly in the root odin.toml:\n\n      [overrides]\n      %s = {{ version = \"%s\" }}\n", toml_quote(module, context.temp_allocator), sel.dep.ref)
			} else {
				hintf("pin one source explicitly in the root odin.toml:\n\n      [overrides]\n      %s = {{ %s }}\n", toml_quote(module, context.temp_allocator), sel.dep.ref_kind == .Branch ? fmt.tprintf("branch = %q", sel.dep.ref) : fmt.tprintf("rev = %q", sel.commit))
			}
		}
	}
	return ok
}

@(private = "file")
check_cycles :: proc(r: ^Resolver, reachable: map[string]bool) -> bool {
	Color :: enum u8 {
		White,
		Gray,
		Black,
	}
	color := make(map[string]Color, context.temp_allocator)
	path: [dynamic]string
	found_cycle := false

	visit :: proc(r: ^Resolver, m: string, color: ^map[string]Color, path: ^[dynamic]string, found: ^bool) {
		if found^ do return
		color[m] = .Gray
		append(path, m)
		n := r.mods[m].selected
		if n != nil {
			seen := make(map[string]bool, context.temp_allocator)
			for ch in n.children {
				if ch.module in seen do continue
				seen[ch.module] = true
				c := color[ch.module] or_else .White
				if c == .Gray {
					start := 0
					for x, i in path do if x == ch.module do start = i
					cycle: [dynamic]string
					for x in path[start:] do append(&cycle, x)
					append(&cycle, ch.module)
					errorf("dependency cycle detected:\n    %s", strings.join(cycle[:], "\n -> ", context.temp_allocator))
					hintf("Odin does not allow import cycles; break the cycle by moving shared code into a separate package")
					found^ = true
					return
				}
				if c == .White do visit(r, ch.module, color, path, found)
				if found^ do return
			}
		}
		pop(path)
		color[m] = .Black
	}
	for module in r.order {
		if !(module in reachable) do continue
		if (color[module] or_else .White) == .White do visit(r, module, &color, &path, &found_cycle)
		if found_cycle do return false
	}
	return true
}

@(private = "file")
build_graph :: proc(r: ^Resolver, reachable: map[string]bool) -> Lock {
	g: Lock
	g.version = LOCK_VERSION
	aliases := make(map[string][dynamic]Lib_Name, context.temp_allocator)
	add_name :: proc(aliases: ^map[string][dynamic]Lib_Name, module: string, e: Lib_Name) {
		list := aliases[module]
		for a in list do if a == e do return
		append(&list, e)
		aliases[module] = list
	}
	for module in r.order {
		if !(module in reachable) do continue
		n := r.mods[module].selected
		// lib:<name> entries are an application convenience: only local
		// packages (root, members, path/linked packages) define them, so a
		// library's dependency names can never clash with the application's.
		if n.source == .Git do continue
		for ch in n.children {
			dep := r.mods[ch.module].selected
			exports := dep.manifest.exports[:]
			loc := fmt.tprintf("%s:%d", n.manifest.file, ch.line)
			if len(exports) == 0 {
				// A plain dependency is one package, named by its key.
				if len(ch.packages) > 0 {
					errorf("%s: %s has no [exports], so `packages` cannot select from it", loc, ch.module)
					hintf("remove `packages`; the dependency is imported as lib:%s", ch.alias)
					r.ok = false
					continue
				}
				add_name(&aliases, ch.module, Lib_Name{name = ch.alias})
				continue
			}
			if len(ch.packages) == 0 {
				for e in exports do add_name(&aliases, ch.module, Lib_Name{e.name, e.path})
				continue
			}
			for pick in ch.packages {
				found := false
				for e in exports do if e.name == pick.export {
					add_name(&aliases, ch.module, Lib_Name{pick.name, e.path})
					found = true
				}
				if !found {
					names: [dynamic]string
					for e in exports do append(&names, e.name)
					errorf("%s: %s does not export a package named %q (it exports: %s)", loc, ch.module, pick.export, strings.join(names[:], ", ", context.temp_allocator))
					r.ok = false
				}
			}
		}
	}
	for module in r.order {
		if !(module in reachable) do continue
		n := r.mods[module].selected
		pkg := Lock_Package {
			module   = module,
			source   = n.source,
			commit   = n.commit,
			hash     = n.hash,
			path     = n.dir,
			linked   = n.linked,
		}
		if n.source != .Git do pkg.name = n.manifest.name
		if n.source == .Git {
			pkg.git = n.dep.git
			pkg.subdir = n.dep.subdir
			pkg.ref_kind = n.dep.ref_kind
			pkg.ref = n.dep.ref
		}
		seen := make(map[string]bool, context.temp_allocator)
		for ch in n.children {
			if ch.module in seen do continue
			seen[ch.module] = true
			append(&pkg.deps, ch.module)
		}
		if list, has := aliases[module]; has do for a in list do append(&pkg.aliases, a)
		for c in n.manifest.collections do append(&pkg.collections, c)
		append(&g.packages, pkg)
	}
	sort_lock(&g)
	return g
}

// latest_compatible returns the newest version in the same compatibility
// group as `v` (pre-releases only if v is a pre-release).
latest_compatible :: proc(repo: ^Repo, subdir: string, v: Semver) -> (Semver, bool) {
	group := semver_compat_key(v, context.temp_allocator)
	best := v
	found := false
	for cand in repo_versions(repo, subdir) {
		if cand.pre != "" && v.pre == "" do continue
		if semver_compat_key(cand, context.temp_allocator) != group do continue
		if semver_compare(cand, best) > 0 {
			best = cand
			found = true
		}
	}
	return best, found
}

// resolve_update re-resolves while moving the selected modules (or all) to
// their newest compatible versions / branch heads.
resolve_update :: proc(p: ^Project, opts: Resolve_Options) -> (Lock, bool) {
	o := opts
	g, ok := resolve(p, o)
	if !ok do return {}, false
	for _ in 0 ..< 8 {
		changed := false
		repos: [dynamic]^Repo
		for pkg in g.packages {
			if pkg.source != .Git || pkg.ref_kind != .Version do continue
			if !(o.update_all || pkg.module in o.update) do continue
			append(&repos, cache_repo(p.cache, pkg.git))
		}
		if !p.cache.offline do parallel_for(repos[:], proc(repo: ^^Repo) {repo_fetch(repo^)})
		for pkg in g.packages {
			if pkg.source != .Git || pkg.ref_kind != .Version do continue
			if !(o.update_all || pkg.module in o.update) do continue
			cur, _ := semver_parse(pkg.ref)
			repo := cache_repo(p.cache, pkg.git)
			if latest, found := latest_compatible(repo, pkg.subdir, cur); found {
				if prev, has := o.targets[pkg.module]; !has || semver_compare(prev, latest) != 0 {
					o.targets[pkg.module] = latest
					changed = true
				}
			}
		}
		if !changed do break
		o.quiet = true
		g, ok = resolve(p, o)
		if !ok do return {}, false
	}
	return g, true
}

// lock_is_consistent checks that a parsed lockfile forms a closed graph.
lock_is_consistent :: proc(l: ^Lock) -> bool {
	mods := make(map[string]bool, context.temp_allocator)
	for p in l.packages do mods[p.module] = true
	for p in l.packages {
		for d in p.deps do if !(d in mods) do return false
	}
	return true
}

graph_modules_sorted :: proc(g: ^Lock) -> []string {
	out: [dynamic]string
	for p in g.packages do append(&out, p.module)
	slice.sort(out[:])
	return out[:]
}
