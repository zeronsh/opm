package opm

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

// --- shared flag handling ----------------------------------------------------------

Flags :: struct {
	positional: [dynamic]string,
	values:     map[string]string,
	bools:      map[string]bool,
}

// parse_flags parses --name value / --name=value / --switch. `value_flags`
// lists flags that take a value.
parse_flags :: proc(args: []string, value_flags: []string, bool_flags: []string) -> (f: Flags, ok: bool) {
	i := 0
	for i < len(args) {
		a := args[i]
		i += 1
		if !strings.has_prefix(a, "-") || a == "-" {
			append(&f.positional, a)
			continue
		}
		name := strings.trim_left(a, "-")
		val := ""
		has_val := false
		if eq := strings.index_byte(name, '='); eq >= 0 {
			val = name[eq + 1:]
			name = name[:eq]
			has_val = true
		}
		is_value := false
		for v in value_flags do if v == name do is_value = true
		is_bool := false
		for b in bool_flags do if b == name do is_bool = true
		switch {
		case is_value:
			if !has_val {
				if i >= len(args) {
					errorf("flag --%s needs a value", name)
					return f, false
				}
				val = args[i]
				i += 1
			}
			f.values[name] = val
		case is_bool:
			f.bools[name] = true
		case:
			errorf("unknown flag %s", a)
			return f, false
		}
	}
	return f, true
}

current_dir :: proc() -> string {
	d, _ := os.get_working_directory(context.allocator)
	return d
}

open_project :: proc() -> (^Project, bool) {
	return load_project(current_dir())
}

// --- build commands ------------------------------------------------------------------

// cmd_compile implements build/run/test/check. The compiler arguments are
// forwarded untouched; opm only adds collection flags (and -out for the
// default target). opm's own flags (--locked, --offline) are only recognised
// before a `--` separator.
cmd_compile :: proc(cmd: string, args: []string) -> int {
	forwarded: [dynamic]string
	opts: Sync_Options
	passthrough := false
	for a in args {
		if !passthrough {
			switch a {
			case "--":
				passthrough = true
			case "--locked":
				opts.locked = true
				continue
			case "--offline":
				opts.offline = true
				continue
			}
		}
		append(&forwarded, a)
	}
	if argv, ok := fast_prepare(cmd, forwarded[:]); ok {
		return exec_replace(argv)
	}
	p, ok := open_project()
	if !ok do return 1
	opts.quiet = false
	if _, rok := ensure_ready(p, opts); !rok do return 1
	argv, fok := fast_prepare(cmd, forwarded[:])
	if !fok {
		errorf("internal error: generated state for %s is not usable", p.root)
		return 1
	}
	return exec_replace(argv)
}

// --- init --------------------------------------------------------------------------------

cmd_init :: proc(args: []string) -> int {
	f, fok := parse_flags(args, {}, {"lib"})
	if !fok do return 1
	cwd := current_dir()
	if len(f.positional) > 0 {
		target := absolute(f.positional[0])
		os.make_directory_all(target)
		cwd = target
	}
	manifest := join(cwd, MANIFEST_FILE)
	if file_exists(manifest) {
		errorf("%s already exists", manifest)
		return 1
	}
	name := sanitize_identifier(os.base(cwd))
	has_odin := false
	if entries, err := os.read_all_directory_by_path(cwd, context.allocator); err == nil {
		for e in entries do if strings.has_suffix(e.name, ".odin") do has_odin = true
	}
	b := strings.builder_make()
	fmt.sbprintf(&b, "[package]\nname = %s\nversion = \"0.1.0\"\n", toml_quote(name))
	create_src := !has_odin && !dir_exists(join(cwd, "src"))
	if create_src && !f.bools["lib"] do strings.write_string(&b, "\n[build]\nsrc = \"src\"\n")
	strings.write_string(&b, "\n[dependencies]\n")
	if !write_file_atomic(manifest, strings.to_string(b)) do return 1

	if create_src {
		src := join(cwd, f.bools["lib"] ? name : "src")
		os.make_directory_all(src)
		if f.bools["lib"] {
			_ = os.write_entire_file(join(src, fmt.tprintf("%s.odin", name)), fmt.tprintf("package %s\n\nhello :: proc() -> string {{\n\treturn \"hello from %s\"\n}}\n", name, name))
		} else {
			_ = os.write_entire_file(join(src, "main.odin"), "package main\n\nimport \"core:fmt\"\n\nmain :: proc() {\n\tfmt.println(\"Hello from opm!\")\n}\n")
		}
	}
	gi := join(cwd, ".gitignore")
	existing, _ := read_file(gi)
	if !strings.contains(existing, ".opm") {
		sep := existing != "" && !strings.has_suffix(existing, "\n") ? "\n" : ""
		_ = os.write_entire_file(gi, fmt.tprintf("%s%s.opm/\n", existing, sep))
	}
	status("Created", "package %s (%s)", name, cwd)
	return 0
}

// --- add / remove ------------------------------------------------------------------

current_manifest :: proc(p: ^Project) -> ^Manifest {
	if p.current == p.root do return &p.manifest
	for &m in p.members do if m.dir == p.current do return &m
	return &p.manifest
}

cmd_add :: proc(args: []string) -> int {
	f, fok := parse_flags(args, {"name", "n", "branch", "rev", "tag", "subdir", "path", "module"}, {"offline"})
	if !fok do return 1
	if len(f.positional) == 0 && !("path" in f.values) {
		errorf("usage: opm add <host/owner/repo[@version]> [--name alias] [--branch b | --rev r | --tag t] [--subdir dir]\n       opm add --path <dir> [--name alias]")
		return 1
	}
	p, ok := open_project()
	if !ok do return 1
	p.cache.offline = f.bools["offline"]
	m := current_manifest(p)
	name := f.values["name"] or_else (f.values["n"] or_else "")

	d: Dependency
	rel_path := ""
	if path, has := f.values["path"]; has {
		d.kind = .Path
		d.path = absolute(path)
		if !dir_exists(d.path) {
			errorf("%s is not a directory", d.path)
			return 1
		}
		d.module = local_identity(d.path, os.base(d.path))
		rel_path = relative_to(m.dir, d.path)
		if name == "" do name = sanitize_identifier(os.base(d.path))
	} else {
		spec, sok := parse_dep_spec(f.positional[0])
		if !sok {
			errorf("cannot parse %q; expected e.g. github.com/owner/repo@v1.2.3", f.positional[0])
			return 1
		}
		d.kind = .Git
		d.git = spec.git
		d.subdir = spec.subdir
		d.ref_kind = spec.ref_kind
		d.ref = spec.ref
		if s, has := f.values["subdir"]; has do d.subdir = strings.trim(to_slash(s), "/")
		if d.subdir != "" && !is_safe_relpath(d.subdir) {
			errorf("invalid subdir %q", d.subdir)
			return 1
		}
		if b, has := f.values["branch"]; has {d.ref_kind = .Branch; d.ref = b}
		if r, has := f.values["rev"]; has {d.ref_kind = .Rev; d.ref = strings.to_lower(r)}
		if t, has := f.values["tag"]; has {d.ref_kind = .Tag; d.ref = t}
		if (d.ref_kind == .Branch || d.ref_kind == .Tag) && !is_safe_refname(d.ref) {
			errorf("invalid ref %q", d.ref)
			return 1
		}
		if mod, has := f.values["module"]; has {
			d.module = mod
		} else {
			mod2, mok := module_from_url(d.git, d.subdir)
			if !mok {
				errorf("cannot derive a module path from %s; pass --module", redact_url(d.git))
				return 1
			}
			d.module = mod2
		}
		if !is_valid_module_path(d.module) {
			errorf("invalid module path %q", d.module)
			return 1
		}
		if d.ref_kind == .Default {
			// Pick the newest stable version, if the repository has any.
			if !cache_ensure_dirs(p.cache) do return 1
			git_env()
			repo := cache_repo(p.cache, d.git)
			if !p.cache.offline {
				if !repo_fetch(repo) do return 1
			}
			vs := repo_versions(repo, d.subdir)
			best_i := -1
			for v, i in vs do if v.pre == "" do best_i = i
			if best_i < 0 && len(vs) > 0 do best_i = len(vs) - 1
			if best_i >= 0 {
				d.ref_kind = .Version
				d.ref = semver_string(vs[best_i])
			}
		}
		if name == "" {
			base := d.module[strings.last_index_byte(d.module, '/') + 1:]
			name = sanitize_identifier(base)
		}
	}
	if !is_identifier(name) {
		errorf("alias %q is not a valid Odin identifier; pass --name", name)
		return 1
	}
	d.alias = name
	for existing in m.deps {
		if existing.alias == name && existing.module != d.module && existing.module != "" {
			errorf("dependency %q already refers to %s", name, existing.module)
			hintf("choose another alias with --name")
			return 1
		}
	}
	old_text := m.text
	new_text := manifest_set_entry(old_text, "dependencies", name, dependency_toml(d, rel_path))
	if !write_file_atomic(m.file, new_text) do return 1

	p2, ok2 := open_project()
	if ok2 {
		_, ok2 = ensure_ready(p2, Sync_Options{offline = f.bools["offline"]})
	}
	if !ok2 {
		write_file_atomic(m.file, old_text)
		errorf("could not add %s; %s was left unchanged", name, os.base(m.file))
		return 1
	}
	pkg := lock_find(&p2.lock, d.module)
	ver := pkg != nil ? ref_display(pkg^) : ref_desc(d)
	status("Added", "%s %s", d.module, ver)
	if !g_quiet {
		fmt.eprintf("\n    import %s \"libs:%s\"\n    import %s \"pkg:%s\"\n\n", name, name, name, d.module)
	}
	return 0
}

cmd_remove :: proc(args: []string) -> int {
	f, fok := parse_flags(args, {}, {"offline"})
	if !fok do return 1
	if len(f.positional) == 0 {
		errorf("usage: opm remove <name>...")
		return 1
	}
	p, ok := open_project()
	if !ok do return 1
	m := current_manifest(p)
	text := m.text
	for name in f.positional {
		key := ""
		for d in m.deps do if d.alias == name || d.module == name do key = d.alias
		if key == "" {
			errorf("%s has no dependency named %q", m.file, name)
			return 1
		}
		removed: bool
		text, removed = manifest_remove_entry(text, "dependencies", key)
		if !removed {
			errorf("could not find the entry for %q in %s", key, m.file)
			return 1
		}
		status("Removing", "%s", key)
	}
	if !write_file_atomic(m.file, text) do return 1
	p2, ok2 := open_project()
	if !ok2 do return 1
	if _, rok := ensure_ready(p2, Sync_Options{offline = f.bools["offline"]}); !rok do return 1
	return 0
}

// --- update / sync -----------------------------------------------------------------

cmd_update :: proc(args: []string) -> int {
	f, fok := parse_flags(args, {}, {"offline", "toolchain"})
	if !fok do return 1
	p, ok := open_project()
	if !ok do return 1
	opts := Sync_Options{offline = f.bools["offline"]}
	if f.bools["toolchain"] {
		if !p.manifest.toolchain.set {
			errorf("%s has no [toolchain] to update", p.manifest.file)
			hintf("pin one with `opm toolchain use <version>`")
			return 1
		}
		opts.update_toolchain = true
	}
	if f.bools["toolchain"] && len(f.positional) == 0 {
		// Only the compiler.
	} else if len(f.positional) == 0 {
		opts.update_all = true
	} else {
		if !p.has_lock {
			if _, rok := ensure_ready(p, Sync_Options{offline = opts.offline}); !rok do return 1
		}
		for name in f.positional {
			pkg := lock_find_alias(&p.lock, name)
			if pkg == nil {
				errorf("no dependency named %q in %s", name, LOCK_FILE)
				return 1
			}
			opts.update[pkg.module] = true
		}
	}
	before := p.lock_text
	if _, rok := ensure_ready(p, opts); !rok do return 1
	if p.lock_text == before do status("Finished", "everything is up to date")
	return 0
}

cmd_sync :: proc(args: []string) -> int {
	f, fok := parse_flags(args, {}, {"locked", "offline", "frozen"})
	if !fok do return 1
	p, ok := open_project()
	if !ok do return 1
	start := time.tick_now()
	g, rok := ensure_ready(p, Sync_Options{locked = f.bools["locked"] || f.bools["frozen"], offline = f.bools["offline"] || f.bools["frozen"]})
	if !rok do return 1
	n := 0
	for pkg in g.packages do if pkg.source != .Root do n += 1
	status("Synced", "%d package(s) in %.0fms", n, time.duration_milliseconds(time.tick_since(start)))
	return 0
}

// --- tree / why --------------------------------------------------------------------

pkg_label :: proc(pkg: ^Lock_Package) -> string {
	if pkg.source == .Root || pkg.source == .Member {
		return fmt.tprintf("%s %s", pkg.name, pkg.source == .Member ? "(member)" : "")
	}
	return fmt.tprintf("%s %s", pkg.module, ref_display(pkg^))
}

cmd_tree :: proc(args: []string) -> int {
	f, fok := parse_flags(args, {"depth"}, {"offline", "locked"})
	if !fok do return 1
	p, ok := open_project()
	if !ok do return 1
	g, rok := ensure_ready(p, Sync_Options{offline = f.bools["offline"], locked = f.bools["locked"], quiet = true})
	if !rok do return 1
	printed := make(map[string]bool)
	walk :: proc(g: ^Lock, module: string, prefix: string, last: bool, top: bool, printed: ^map[string]bool) {
		pkg := lock_find(g, module)
		if pkg == nil do return
		label := pkg_label(pkg)
		repeat := module in printed && len(pkg.deps) > 0
		if top {
			fmt.println(label)
		} else {
			fmt.printf("%s%s%s%s\n", prefix, last ? "└── " : "├── ", label, repeat ? " (*)" : "")
		}
		if repeat do return
		printed[module] = true
		child_prefix := top ? "" : strings.concatenate({prefix, last ? "    " : "│   "})
		for d, i in pkg.deps {
			walk(g, d, child_prefix, i == len(pkg.deps) - 1, false, printed)
		}
	}
	for pkg in g.packages {
		if pkg.source == .Root || pkg.source == .Member {
			walk(&g, pkg.module, "", true, true, &printed)
		}
	}
	return 0
}

cmd_why :: proc(args: []string) -> int {
	f, fok := parse_flags(args, {}, {"offline"})
	if !fok do return 1
	if len(f.positional) != 1 {
		errorf("usage: opm why <name|module>")
		return 1
	}
	p, ok := open_project()
	if !ok do return 1
	g, rok := ensure_ready(p, Sync_Options{offline = f.bools["offline"], quiet = true})
	if !rok do return 1
	target := lock_find_alias(&g, f.positional[0])
	if target == nil {
		errorf("%q is not part of the dependency graph", f.positional[0])
		return 1
	}
	paths: [dynamic][]string
	stack: [dynamic]string
	dfs :: proc(g: ^Lock, module, target: string, stack: ^[dynamic]string, paths: ^[dynamic][]string) {
		if len(paths) >= 50 do return
		for s in stack do if s == module do return
		append(stack, module)
		defer pop(stack)
		if module == target {
			append(paths, slice.clone(stack[:]))
			return
		}
		pkg := lock_find(g, module)
		if pkg == nil do return
		for d in pkg.deps do dfs(g, d, target, stack, paths)
	}
	for pkg in g.packages {
		if pkg.source == .Root || pkg.source == .Member do dfs(&g, pkg.module, target.module, &stack, &paths)
	}
	fmt.printf("%s\n", pkg_label(target))
	if len(target.aliases) > 0 do fmt.printf("  imported as: libs:%s, pkg:%s\n", strings.join(target.aliases[:], ", libs:"), target.module)
	for path in paths {
		parts: [dynamic]string
		for m in path {
			pk := lock_find(&g, m)
			append(&parts, pk.source == .Root || pk.source == .Member ? pk.name : fmt.tprintf("%s %s", m, ref_display(pk^)))
		}
		fmt.printf("  %s\n", strings.join(parts[:], " -> "))
	}
	return 0
}

// --- link / unlink ------------------------------------------------------------------

cmd_link :: proc(args: []string) -> int {
	f, fok := parse_flags(args, {}, {"offline"})
	if !fok do return 1
	p, ok := open_project()
	if !ok do return 1
	if len(f.positional) == 0 {
		if len(p.links) == 0 {
			fmt.println("no links")
			return 0
		}
		keys: [dynamic]string
		for k in p.links do append(&keys, k)
		slice.sort(keys[:])
		for k in keys do fmt.printf("%s -> %s\n", k, p.links[k])
		return 0
	}
	if len(f.positional) != 2 {
		errorf("usage: opm link <name|module> <dir>")
		return 1
	}
	if !p.has_lock {
		if _, rok := ensure_ready(p, Sync_Options{offline = f.bools["offline"], quiet = true}); !rok do return 1
	}
	name, dir := f.positional[0], absolute(f.positional[1])
	module := ""
	if pkg := lock_find_alias(&p.lock, name); pkg != nil do module = pkg.module
	else if is_valid_module_path(name) && strings.contains(name, "/") do module = name
	if module == "" {
		errorf("%q is not a dependency of this project", name)
		return 1
	}
	if !dir_exists(dir) {
		errorf("%s is not a directory", dir)
		return 1
	}
	if text, has := read_file(join(dir, MANIFEST_FILE)); has {
		if lm, mok := parse_manifest(text, join(dir, MANIFEST_FILE), dir); mok && lm.module != "" && lm.module != module {
			warnf("%s declares module %q, not %q", dir, lm.module, module)
		}
	}
	if pkg_name := snapshot_package_name(dir, module); pkg_name != os.base(dir) {
		warnf("directory %q declares package %q: Odin names imports after the directory, so `import \"libs:...\"` will be named %q while linked", os.base(dir), pkg_name, os.base(dir))
		hintf("clone it into a directory named %q, or import it with an explicit name", pkg_name)
	}
	p.links[module] = dir
	if !save_links(p) do return 1
	if _, rok := ensure_ready(p, Sync_Options{offline = f.bools["offline"], quiet = true}); !rok {
		delete_key(&p.links, module)
		save_links(p)
		return 1
	}
	status("Linked", "%s -> %s", module, dir)
	return 0
}

cmd_unlink :: proc(args: []string) -> int {
	f, fok := parse_flags(args, {}, {"offline", "all"})
	if !fok do return 1
	p, ok := open_project()
	if !ok do return 1
	if f.bools["all"] {
		clear(&p.links)
	} else {
		if len(f.positional) == 0 {
			errorf("usage: opm unlink <name|module> | --all")
			return 1
		}
		for name in f.positional {
			module := name
			if !(module in p.links) {
				if pkg := lock_find_alias(&p.lock, name); pkg != nil do module = pkg.module
			}
			if !(module in p.links) {
				errorf("%q is not linked", name)
				return 1
			}
			delete_key(&p.links, module)
			status("Unlinked", "%s", module)
		}
	}
	if !save_links(p) do return 1
	if _, rok := ensure_ready(p, Sync_Options{offline = f.bools["offline"], quiet = true}); !rok do return 1
	return 0
}

// --- env ------------------------------------------------------------------------------

cmd_env :: proc(args: []string) -> int {
	f, fok := parse_flags(args, {}, {"flags", "json", "ols", "offline"})
	if !fok do return 1
	p, ok := open_project()
	if !ok do return 1
	g, rok := ensure_ready(p, Sync_Options{offline = f.bools["offline"], quiet = true})
	if !rok do return 1
	cols, _ := compute_collections(p, &g)
	switch {
	case f.bools["flags"]:
		for c in cols do fmt.printf("-collection:%s=%s\n", c.name, c.path)
	case f.bools["json"]:
		b := strings.builder_make()
		fmt.sbprintf(&b, "{{\n  \"root\": %s,\n  \"cache\": %s,\n", json_str(p.root), json_str(p.cache.root))
		if p.toolchain.exe != "" do fmt.sbprintf(&b, "  \"odin\": %s,\n  \"odin_root\": %s,\n", json_str(p.toolchain.exe), json_str(p.toolchain.root))
		strings.write_string(&b, "  \"collections\": [\n")
		for c, i in cols {
			fmt.sbprintf(&b, "    {{ \"name\": %s, \"path\": %s }}%s\n", json_str(c.name), json_str(c.path), i < len(cols) - 1 ? "," : "")
		}
		strings.write_string(&b, "  ]\n}\n")
		fmt.print(strings.to_string(b))
	case f.bools["ols"]:
		return write_ols(p, cols[:])
	case:
		if p.toolchain.exe != "" {
			fmt.printf("ODIN=%s\n", p.toolchain.exe)
			fmt.printf("ODIN_ROOT=%s\n", p.toolchain.root)
		}
		fmt.printf("OPM_ROOT=%s\n", p.root)
		fmt.printf("OPM_CACHE=%s\n", p.cache.root)
		fmt.printf("OPM_LOCK=%s\n", join(p.root, LOCK_FILE))
		parts: [dynamic]string
		for c in cols do append(&parts, fmt.tprintf("%s=%s", c.name, c.path))
		fmt.printf("ODIN_COLLECTIONS=%s\n", strings.join(parts[:], LIST_SEP))
		fmt.printf("ODIN_FLAGS=")
		for c, i in cols do fmt.printf("%s-collection:%s=%s", i > 0 ? " " : "", c.name, c.path)
		fmt.println()
	}
	return 0
}

json_str :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	json_write_string(&b, s)
	return strings.to_string(b)
}

json_write_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for r in s {
		switch r {
		case '"':
			strings.write_string(b, "\\\"")
		case '\\':
			strings.write_string(b, "\\\\")
		case '\n':
			strings.write_string(b, "\\n")
		case '\t':
			strings.write_string(b, "\\t")
		case '\r':
			strings.write_string(b, "\\r")
		case:
			if r < 0x20 {
				fmt.sbprintf(b, "\\u%04x", int(r))
			} else {
				strings.write_rune(b, r)
			}
		}
	}
	strings.write_byte(b, '"')
}

// write_ols merges the collections into ols.json (OLS language server),
// preserving every other setting.
write_ols :: proc(p: ^Project, cols: []Collection_Entry) -> int {
	path := join(p.root, "ols.json")
	root: json.Object
	if text, ok := read_file(path); ok {
		v, err := json.parse_string(text, .JSON5)
		if err != nil {
			errorf("cannot parse %s: %v", path, err)
			return 1
		}
		obj, is_obj := v.(json.Object)
		if !is_obj {
			errorf("%s must contain a JSON object", path)
			return 1
		}
		root = obj
	} else {
		root = make(json.Object)
		root["$schema"] = json.String("https://raw.githubusercontent.com/DanielGavin/ols/master/misc/ols.schema.json")
	}
	ours := make(map[string]bool, context.temp_allocator)
	for c in cols do ours[c.name] = true
	arr: json.Array
	if existing, has := root["collections"].(json.Array); has {
		for item in existing {
			if o, is_o := item.(json.Object); is_o {
				if n, is_s := o["name"].(json.String); is_s && string(n) in ours do continue
			}
			append(&arr, item)
		}
	}
	for c in cols {
		o := make(json.Object)
		o["name"] = json.String(c.name)
		o["path"] = json.String(c.path)
		append(&arr, o)
	}
	root["collections"] = arr
	// OLS runs this compiler (and uses its core library) for the project.
	if p.toolchain.exe != "" {
		root["odin_command"] = json.String(p.toolchain.exe)
	} else if cmd, has := root["odin_command"].(json.String); has && strings.contains(string(cmd), join(p.cache.root, "toolchains")) {
		delete_key(&root, "odin_command")
	}
	b := strings.builder_make()
	json_write_value(&b, root, 0)
	strings.write_byte(&b, '\n')
	if !write_file_atomic(path, strings.to_string(b)) do return 1
	status("Wrote", "%s (%d collections)", path, len(cols))
	return 0
}

json_write_value :: proc(b: ^strings.Builder, v: json.Value, indent: int) {
	pad :: proc(b: ^strings.Builder, n: int) {for _ in 0 ..< n do strings.write_string(b, "  ")}
	switch x in v {
	case json.Null:
		strings.write_string(b, "null")
	case json.Integer:
		fmt.sbprintf(b, "%d", x)
	case json.Float:
		fmt.sbprintf(b, "%v", x)
	case json.Boolean:
		strings.write_string(b, x ? "true" : "false")
	case json.String:
		json_write_string(b, string(x))
	case json.Array:
		if len(x) == 0 {
			strings.write_string(b, "[]")
			return
		}
		strings.write_string(b, "[\n")
		for item, i in x {
			pad(b, indent + 1)
			json_write_value(b, item, indent + 1)
			if i < len(x) - 1 do strings.write_byte(b, ',')
			strings.write_byte(b, '\n')
		}
		pad(b, indent)
		strings.write_byte(b, ']')
	case json.Object:
		keys: [dynamic]string
		for k in x do append(&keys, k)
		slice.sort_by(keys[:], proc(a, b: string) -> bool {
			// "$schema" first, then "name" before "path", then alphabetical.
			rank :: proc(s: string) -> int {
				switch s {
				case "$schema":
					return 0
				case "name":
					return 1
				case "path":
					return 2
				}
				return 3
			}
			ra, rb := rank(a), rank(b)
			if ra != rb do return ra < rb
			return a < b
		})
		if len(keys) == 0 {
			strings.write_string(b, "{}")
			return
		}
		strings.write_string(b, "{\n")
		for k, i in keys {
			pad(b, indent + 1)
			json_write_string(b, k)
			strings.write_string(b, ": ")
			json_write_value(b, x[k], indent + 1)
			if i < len(keys) - 1 do strings.write_byte(b, ',')
			strings.write_byte(b, '\n')
		}
		pad(b, indent)
		strings.write_byte(b, '}')
	}
}

// --- vendor / verify / gc ---------------------------------------------------------

cmd_vendor :: proc(args: []string) -> int {
	f, fok := parse_flags(args, {}, {"offline", "remove"})
	if !fok do return 1
	p, ok := open_project()
	if !ok do return 1
	vdir := join(p.root, VENDOR_DIR)
	if f.bools["remove"] {
		safe_remove_all(vdir)
		status("Removed", "%s", vdir)
		if _, rok := ensure_ready(p, Sync_Options{offline = f.bools["offline"], quiet = true}); !rok do return 1
		return 0
	}
	if _, rok := ensure_ready(p, Sync_Options{offline = f.bools["offline"], quiet = true}); !rok do return 1
	stage := join(p.root, fmt.tprintf(".%s-%s", VENDOR_DIR, random_suffix()))
	defer safe_remove_all(stage)
	b := strings.builder_make()
	strings.write_string(&b, "# Vendored sources managed by `opm vendor`. Do not edit.\n")
	n := 0
	for pkg in p.lock.packages {
		if pkg.source != .Git do continue
		src := object_pkg_dir(p.cache, pkg.hash, pkg.module)
		if !dir_exists(src) {
			// Already vendored: copy from the current vendor dir.
			src = vendor_dir_for(p, pkg.module)
		}
		dst := join(stage, from_slash(pkg.module), os.base(src))
		if !copy_tree(src, dst) {
			errorf("cannot vendor %s", pkg.module)
			return 1
		}
		h, hok := hash_tree(dst)
		if !hok || h != pkg.hash {
			errorf("vendored copy of %s does not match %s (got %s)", pkg.module, pkg.hash, h)
			return 1
		}
		fmt.sbprintf(&b, "%s = %s\n", toml_quote(pkg.module, context.temp_allocator), toml_quote(pkg.hash, context.temp_allocator))
		n += 1
	}
	if os.write_entire_file(join(stage, VENDOR_INDEX), strings.to_string(b)) != nil do return 1
	old := join(p.root, fmt.tprintf(".%s-old-%s", VENDOR_DIR, random_suffix()))
	if dir_exists(vdir) do os.rename(vdir, old)
	if err := os.rename(stage, vdir); err != nil {
		errorf("cannot create %s: %v", vdir, err)
		return 1
	}
	safe_remove_all(old)
	if _, rok := ensure_ready(p, Sync_Options{offline = true, quiet = true}); !rok do return 1
	status("Vendored", "%d package(s) into %s", n, vdir)
	hintf("commit %s/ to build without network or cache access", VENDOR_DIR)
	return 0
}

Verify_Task :: struct {
	module, dir, expected, got: string,
	ok, missing: bool,
}

cmd_verify :: proc(args: []string) -> int {
	f, fok := parse_flags(args, {}, {"git", "offline"})
	if !fok do return 1
	p, ok := open_project()
	if !ok do return 1
	if !p.has_lock {
		errorf("%s does not exist; run `opm sync` first", LOCK_FILE)
		return 1
	}
	failures := 0
	if compute_inputs(p) != p.lock.inputs {
		warnf("%s is out of date with %s (run `opm sync`)", LOCK_FILE, MANIFEST_FILE)
	}
	vendor := load_vendor(p)
	tasks: [dynamic]Verify_Task
	for &pkg in p.lock.packages {
		if pkg.source != .Git do continue
		append(&tasks, Verify_Task{module = pkg.module, dir = package_dir(p, &pkg, &vendor), expected = pkg.hash})
	}
	parallel_for(tasks[:], proc(t: ^Verify_Task) {
		if !dir_exists(t.dir) {
			t.missing = true
			return
		}
		h, ok := hash_tree(t.dir)
		t.got = ok ? strings.clone(h) : "unreadable"
		t.ok = ok && h == t.expected
	})
	for t in tasks {
		switch {
		case t.missing:
			warnf("%s: not installed (run `opm sync`)", t.module)
		case !t.ok:
			errorf("%s: content hash mismatch\n    expected %s\n    found    %s (%s)", t.module, t.expected, t.got, t.dir)
			failures += 1
		case:
			verbose("%s ok", t.module)
		}
	}
	if f.bools["git"] {
		if !cache_ensure_dirs(p.cache) do return 1
		git_env()
		p.cache.offline = f.bools["offline"]
		for pkg in p.lock.packages {
			if pkg.source != .Git do continue
			repo := cache_repo(p.cache, pkg.git)
			if !repo_has_commit(repo, pkg.commit) {
				if p.cache.offline || !repo_fetch(repo) || !repo_has_commit(repo, pkg.commit) {
					errorf("%s: locked commit %s is not available from %s", pkg.module, short_commit(pkg.commit), repo.display)
					failures += 1
					continue
				}
			}
			if pkg.ref_kind == .Version {
				if _, c, found := repo_find_version(repo, semver_parse(pkg.ref) or_else Semver{}, pkg.subdir); found && c != pkg.commit {
					warnf("%s: tag %s now points to %s, but %s is locked to %s (the tag was moved upstream)", pkg.module, pkg.ref, short_commit(c), LOCK_FILE, short_commit(pkg.commit))
				}
			}
			tmp := join(p.cache.tmp, fmt.tprintf("verify-%s", random_suffix()))
			h, eok := repo_export(repo, pkg.commit, pkg.subdir, tmp, p.cache.tmp)
			safe_remove_all(tmp)
			if !eok || h != pkg.hash {
				errorf("%s: commit %s does not reproduce the locked hash (%s != %s)", pkg.module, short_commit(pkg.commit), h, pkg.hash)
				failures += 1
			}
		}
	}
	if failures > 0 {
		errorf("%d package(s) failed verification", failures)
		hintf("delete the affected directories under %s and run `opm sync` to re-download them", p.cache.objects)
		return 1
	}
	status("Verified", "%d package(s)%s", len(tasks), f.bools["git"] ? " against git" : "")
	return 0
}

cmd_gc :: proc(args: []string) -> int {
	f, fok := parse_flags(args, {}, {"dry-run", "git", "now"})
	if !fok do return 1
	dry := f.bools["dry-run"]
	// Objects installed very recently may belong to a sync that is still
	// running and has not written its lockfile yet; keep them unless --now.
	grace := f.bools["now"] ? time.Duration(0) : 10 * time.Minute
	c := cache_open()
	if !dir_exists(c.root) {
		status("Finished", "cache is empty")
		return 0
	}
	glock, gok := file_lock(join(c.root, "gc.lock"))
	if !gok do return 1
	defer file_unlock(&glock)
	keep_objects := make(map[string]bool)
	keep_repos := make(map[string]bool)
	keep_toolchains := make(map[string]bool)
	keep_foreign := make(map[string]bool)
	projects, _ := os.read_all_directory_by_path(c.projects, context.allocator)
	n_projects := 0
	for e in projects {
		entry := join(c.projects, e.name)
		root, rok := read_file(entry)
		root = strings.trim_space(root)
		if !rok || !file_exists(join(root, MANIFEST_FILE)) {
			if !dry do os.remove(entry)
			continue
		}
		n_projects += 1
		if text, ok := read_file(join(root, LOCK_FILE)); ok {
			l, lok := parse_lock(text, root, join(root, LOCK_FILE))
			if !lok {
				errorf("cannot read %s; aborting gc so nothing in use is deleted", join(root, LOCK_FILE))
				return 1
			}
			for pkg in l.packages {
				if pkg.source != .Git do continue
				keep_objects[strings.trim_prefix(pkg.hash, "sha256-")] = true
				keep_repos[repo_id(pkg.git)] = true
				for e in pkg.foreign_libs do if e.sha256 != "" do keep_foreign[e.sha256[7:]] = true
			}
			if l.has_toolchain {
				for _, a in l.toolchain.artifacts do if a.sha256 != "" do keep_toolchains[a.sha256[7:]] = true
			}
		}
		// Objects referenced by the active graph (links may add packages).
		if state, ok := read_file(join(root, OPM_DIR, "state")); ok {
			for line in strings.split_lines(state) {
				if strings.has_prefix(line, "t\t") {
					tdir := join(c.root, "toolchains")
					if exe := line[2:]; strings.has_prefix(exe, tdir) {
						rel := strings.trim_left(exe[len(tdir):], "/\\")
						if i := strings.index_any(rel, "/\\"); i >= 0 do keep_toolchains[rel[:i]] = true
					}
				}
				if strings.has_prefix(line, "e\t") {
					dir := line[2:]
					if fdir := foreign_cache_dir(c); strings.has_prefix(dir, fdir) {
						rel := strings.trim_left(dir[len(fdir):], "/\\")
						if i := strings.index_any(rel, "/\\"); i >= 0 do keep_foreign[rel[:i]] = true
					}
					if strings.has_prefix(dir, c.objects) {
						rel := strings.trim_left(dir[len(c.objects):], "/\\")
						if i := strings.index_any(rel, "/\\"); i >= 0 do rel = rel[:i]
						keep_objects[rel] = true
					}
				}
			}
		}
	}
	removed, kept := 0, 0
	if objs, err := os.read_all_directory_by_path(c.objects, context.allocator); err == nil {
		for e in objs {
			if e.name in keep_objects || time.diff(e.modification_time, time.now()) < grace {
				kept += 1
				continue
			}
			removed += 1
			if dry {
				fmt.printf("would remove %s\n", join(c.objects, e.name))
			} else {
				safe_remove_all(join(c.objects, e.name))
			}
		}
	}
	toolchains_removed := 0
	for t in installed_toolchains(c) {
		if t.key in keep_toolchains || time.diff(t.modified, time.now()) < grace do continue
		toolchains_removed += 1
		if dry {
			fmt.printf("would remove %s (toolchain %s)\n", t.dir, toolchain_display(t.module, t.tag))
		} else {
			safe_remove_all(t.dir)
			os.remove(join(c.root, "toolchains", fmt.tprintf("%s.lock", t.key)))
		}
	}
	foreign_removed := 0
	if libs, err := os.read_all_directory_by_path(foreign_cache_dir(c), context.allocator); err == nil {
		for e in libs {
			if time.diff(e.modification_time, time.now()) < grace do continue
			// Install locks (<sha256>.lock, or a URL's hash before the checksum
			// was known): no sync runs while gc holds gc.lock.
			if e.type != .Directory {
				if !dry && strings.has_suffix(e.name, ".lock") && !(strings.trim_suffix(e.name, ".lock") in keep_foreign) {
					os.remove(join(foreign_cache_dir(c), e.name))
				}
				continue
			}
			if e.name in keep_foreign do continue
			foreign_removed += 1
			if dry {
				fmt.printf("would remove %s (foreign library)\n", join(foreign_cache_dir(c), e.name))
			} else {
				safe_remove_all(join(foreign_cache_dir(c), e.name))
				os.remove(join(foreign_cache_dir(c), fmt.tprintf("%s.lock", e.name)))
			}
		}
	}
	// Index entries pointing at removed objects, and stale staging dirs.
	if !dry {
		if idx, err := os.read_all_directory_by_path(c.index, context.allocator); err == nil {
			for e in idx {
				h, _ := read_file(join(c.index, e.name))
				if !dir_exists(join(c.objects, strings.trim_prefix(strings.trim_space(h), "sha256-"))) do os.remove(join(c.index, e.name))
			}
		}
		if tmps, err := os.read_all_directory_by_path(c.tmp, context.allocator); err == nil {
			for e in tmps {
				if time.diff(e.modification_time, time.now()) > time.Hour do safe_remove_all(join(c.tmp, e.name))
			}
		}
	}
	repos_removed := 0
	if f.bools["git"] {
		if repos, err := os.read_all_directory_by_path(c.git, context.allocator); err == nil {
			for e in repos {
				if e.type != .Directory || e.name in keep_repos do continue
				repos_removed += 1
				if dry {
					fmt.printf("would remove %s\n", join(c.git, e.name))
				} else {
					safe_remove_all(join(c.git, e.name))
					os.remove(join(c.git, fmt.tprintf("%s.lock", e.name)))
				}
			}
		}
	}
	status(dry ? "Would remove" : "Removed", "%d object(s), %d git mirror(s), %d toolchain(s), %d foreign librar%s; kept %d object(s) used by %d project(s)", removed, repos_removed, toolchains_removed, foreign_removed, foreign_removed == 1 ? "y" : "ies", kept, n_projects)
	return 0
}
