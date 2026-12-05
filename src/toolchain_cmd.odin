package opm

// `opm toolchain ...` commands.

import "core:fmt"
import "core:os"
import "core:strings"

TOOLCHAIN_USAGE :: `Usage: opm toolchain <command>

  use <version|repo@tag>     Pin the project's compiler in odin.toml and install it
                             e.g. dev-2026-12, latest, github.com/zeronsh/odin@zsp-v0.1.0
  install [version|repo@tag] Install the project's pinned compiler (or the given one)
  which                      Print the compiler the project builds with
  list                       List installed toolchains
  remove <version|key>...    Delete installed toolchains from the cache
  trust <repo>               Allow a non-official toolchain source on this machine
  untrust <repo>             Revoke trust
`

cmd_toolchain :: proc(args: []string) -> int {
	if len(args) == 0 {
		fmt.print(TOOLCHAIN_USAGE)
		return 0
	}
	sub, rest := args[0], args[1:]
	switch sub {
	case "use", "pin":
		return toolchain_use(rest)
	case "install", "i":
		return toolchain_install_cmd(rest)
	case "which":
		return toolchain_which(rest)
	case "list", "ls":
		return toolchain_list(rest)
	case "remove", "rm", "uninstall":
		return toolchain_remove(rest)
	case "trust":
		return toolchain_trust_cmd(rest, true)
	case "untrust":
		return toolchain_trust_cmd(rest, false)
	case "help", "-h", "--help":
		fmt.print(TOOLCHAIN_USAGE)
		return 0
	}
	errorf("unknown toolchain command %q", sub)
	fmt.eprint(TOOLCHAIN_USAGE)
	return 2
}

@(private = "file")
toolchain_use :: proc(args: []string) -> int {
	f, fok := parse_flags(args, {}, {"offline"})
	if !fok do return 1
	if len(f.positional) != 1 {
		errorf("usage: opm toolchain use <version|github.com/owner/repo@tag>")
		return 2
	}
	spec, sok := parse_toolchain_spec(f.positional[0])
	if !sok do return 1
	p, ok := open_project()
	if !ok do return 1
	if spec.tag == "" {
		// Pin the concrete latest release rather than a moving target.
		rel, rok := github_release(spec.module, "")
		if !rok do return 1
		spec.tag = rel.tag
	}
	// Choosing a source explicitly is the trust decision.
	if !toolchain_trust(spec.module) do return 1

	text := p.manifest.text
	for key in ([]string{"git", "version", "tag"}) {
		text, _ = manifest_remove_entry(text, "toolchain", key)
	}
	if strings.equal_fold(spec.module, OFFICIAL_TOOLCHAIN) {
		text = manifest_set_entry(text, "toolchain", "version", toml_quote(spec.tag))
	} else {
		text = manifest_set_entry(text, "toolchain", "git", toml_quote(spec.module))
		text = manifest_set_entry(text, "toolchain", "tag", toml_quote(spec.tag))
	}
	m, mok := parse_manifest(text, p.manifest.file, p.manifest.dir)
	if !mok do return 1
	if !write_file_atomic(p.manifest.file, text) do return 1
	p.manifest = m
	if _, rok := ensure_ready(p, Sync_Options{offline = f.bools["offline"]}); !rok do return 1
	status("Using", "%s (%s)", toolchain_display(spec.module, p.lock.toolchain.tag), p.toolchain.exe)
	return 0
}

@(private = "file")
toolchain_install_cmd :: proc(args: []string) -> int {
	f, fok := parse_flags(args, {}, {"offline"})
	if !fok do return 1
	if len(f.positional) == 0 {
		p, ok := open_project()
		if !ok do return 1
		if !p.manifest.toolchain.set {
			errorf("%s has no [toolchain]; give a version, e.g. `opm toolchain install dev-2026-12`", p.manifest.file)
			return 1
		}
		if _, rok := ensure_ready(p, Sync_Options{offline = f.bools["offline"]}); !rok do return 1
		status("Ready", "%s (%s)", toolchain_display(p.lock.toolchain.module, p.lock.toolchain.tag), p.toolchain.exe)
		return 0
	}
	for s in f.positional {
		spec, sok := parse_toolchain_spec(s)
		if !sok do return 1
		if !require_trusted(spec.module) do return 1
		tc, rok := toolchain_resolve(spec)
		if !rok do return 1
		c := cache_open()
		if !cache_ensure_dirs(c) do return 1
		clock, cok := file_lock(join(c.root, "gc.lock"), shared = true)
		if !cok do return 1
		inst, _, iok := toolchain_install(c, &tc, toolchain_platform(), f.bools["offline"])
		file_unlock(&clock)
		if !iok do return 1
		status("Ready", "%s (%s)", toolchain_display(tc.module, tc.tag), inst.exe)
	}
	return 0
}

@(private = "file")
toolchain_which :: proc(args: []string) -> int {
	f, fok := parse_flags(args, {}, {"offline"})
	if !fok do return 1
	p, ok := open_project()
	if !ok do return 1
	if _, rok := ensure_ready(p, Sync_Options{offline = f.bools["offline"], quiet = true}); !rok do return 1
	if v, has := os.lookup_env("ODIN", context.temp_allocator); has && v != "" {
		fmt.println(v)
		if p.toolchain.exe != "" do warnf("$ODIN overrides the pinned toolchain %s", p.toolchain.exe)
		return 0
	}
	if p.toolchain.exe == "" {
		fmt.println("odin")
		hintf("no [toolchain] in %s: builds use odin from PATH", MANIFEST_FILE)
		return 0
	}
	fmt.println(p.toolchain.exe)
	return 0
}

@(private = "file")
toolchain_list :: proc(args: []string) -> int {
	if _, fok := parse_flags(args, {}, {}); !fok do return 1
	c := cache_open()
	current := ""
	if dir, found := find_manifest_dir(current_dir()); found {
		if text, ok := read_file(join(dir, OPM_DIR, "state")); ok {
			for line in strings.split_lines(text, context.temp_allocator) {
				if strings.has_prefix(line, "t\t") do current = line[2:strings.last_index_byte(line, '\t')]
			}
		}
	}
	list := installed_toolchains(c)
	if len(list) == 0 {
		status("Finished", "no toolchains installed")
		return 0
	}
	for t in list {
		mark := toolchain_compiler(t.dir) == current ? "*" : " "
		name := t.module != "" ? toolchain_display(t.module, t.tag) : "(unknown)"
		fmt.printf("%s %-40s %-14s %s\n", mark, name, t.platform, t.key[:12])
	}
	return 0
}

@(private = "file")
toolchain_remove :: proc(args: []string) -> int {
	f, fok := parse_flags(args, {}, {"dry-run"})
	if !fok do return 1
	if len(f.positional) == 0 {
		errorf("usage: opm toolchain remove <version|repo@tag|key>...")
		return 2
	}
	c := cache_open()
	glock, gok := file_lock(join(c.root, "gc.lock"))
	if !gok do return 1
	defer file_unlock(&glock)
	list := installed_toolchains(c)
	removed := 0
	for s in f.positional {
		matched := false
		for t in list {
			hit := strings.has_prefix(t.key, s) && len(s) >= 8
			if !hit {
				if spec, sok := parse_toolchain_spec(s); sok && spec.tag != "" {
					hit = spec.tag == t.tag && strings.equal_fold(spec.module, t.module)
				}
			}
			if !hit do continue
			matched = true
			removed += 1
			if f.bools["dry-run"] {
				fmt.printf("would remove %s\n", t.dir)
			} else {
				safe_remove_all(t.dir)
				status("Removed", "toolchain %s (%s)", toolchain_display(t.module, t.tag), t.platform)
			}
		}
		if !matched {
			errorf("no installed toolchain matches %q", s)
			hintf("see `opm toolchain list`")
			return 1
		}
	}
	return 0
}

@(private = "file")
toolchain_trust_cmd :: proc(args: []string, trust: bool) -> int {
	if len(args) != 1 {
		errorf("usage: opm toolchain %s github.com/<owner>/<repo>", trust ? "trust" : "untrust")
		return 2
	}
	m, ok := toolchain_module(args[0])
	if !ok {
		errorf("%q is not a GitHub repository (github.com/<owner>/<repo>)", args[0])
		return 1
	}
	if trust do return toolchain_trust(m) ? 0 : 1
	if strings.equal_fold(m, OFFICIAL_TOOLCHAIN) {
		errorf("official Odin releases are always trusted")
		return 1
	}
	text, _ := read_file(trusted_file())
	b := strings.builder_make()
	found := false
	for line in strings.split_lines(text, context.temp_allocator) {
		if strings.equal_fold(strings.trim_space(line), m) {found = true; continue}
		if line != "" do fmt.sbprintf(&b, "%s\n", line)
	}
	if !found {
		status("Finished", "%s was not trusted", m)
		return 0
	}
	if !write_file_atomic(trusted_file(), strings.to_string(b)) do return 1
	status("Untrusted", "toolchain source %s", m)
	return 0
}
