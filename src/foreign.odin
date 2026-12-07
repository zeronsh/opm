package opm

// Foreign libraries: prebuilt native code a binding package links.
//
// A package may declare libraries its Odin code reaches through `foreign
// import`, published as archives on its own GitHub releases:
//
//   [foreign.zgx]
//   tag = "v{version}"          # the release; {version} is the package's
//   dev = "foreign"             # for local packages: a folder holding zgx/
//   assets = { macos-arm64 = "zgx-foreign-macos-arm64.tar.gz", linux-amd64 = "zgx-foreign-linux-amd64.tar.gz" }
//
// Resolution asks the GitHub API for the release once and pins every declared
// platform's URL and sha256 in odin.lock, beside the package. Installation
// downloads the archive for the current platform only, verifies it, extracts
// it safely (archive.odin) and renames it into <cache>/foreign/<sha256>/,
// whose <name>/ folder becomes .opm/foreign/<name>. Builds get
// `-collection:foreign=.opm/foreign`, so the binding writes
// `foreign import lib "foreign:zgx/<platform>/static/libzgx_c.a"` and builds
// the same with a folder filled by hand (`-collection:foreign=<dir>`).
//
// Security:
//   - nothing in an archive is executed at install; the library runs when the
//     program linking it runs, as any dependency's code does;
//   - a manifest names asset files, never URLs: they are release downloads of
//     the package's own repository, and every download is checked against
//     the locked sha256;
//   - an archive is untrusted input even after its checksum matches, so it is
//     extracted by the same rules as compiler distributions.

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

FOREIGN_COLLECTION :: "foreign"

Foreign_Spec :: struct {
	name:   string,
	tag:    string, // release tag template ("" = "v{version}")
	dev:    string, // folder holding <name>/ in local packages ("" = none)
	assets: map[string]string, // platform -> release asset file name
	line:   int,
}

Foreign_Entry :: struct {
	name:     string,
	tag:      string,
	platform: string,
	url:      string,
	sha256:   string, // "sha256-<hex>"; "" until the first download when the release publishes no digest
}

// Foreign_Link is one entry of .opm/foreign: <name> -> target.
Foreign_Link :: struct {
	name:   string,
	target: string,
	from:   string, // module that declares it
}

@(private = "file")
is_asset_name :: proc(s: string) -> bool {
	if s == "" || len(s) > 255 || s[0] == '.' || s[0] == '-' do return false
	for c in transmute([]byte)s {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '.', '_', '-', '+':
		case:
			return false
		}
	}
	return true
}

// parse_foreign parses the [foreign] tables of a manifest.
parse_foreign :: proc(root: ^Toml_Table, label: string) -> (specs: [dynamic]Foreign_Spec, ok: bool) {
	v, has := toml_get(root, FOREIGN_COLLECTION)
	if !has do return specs, true
	ft, is_t := v.(^Toml_Table)
	if !is_t {
		errorf("%s:%d: foreign must be a table: [foreign.<name>] assets = {{ ... }}", label, toml_line_of(root, FOREIGN_COLLECTION))
		return specs, false
	}
	for name in ft.keys {
		line := toml_line_of(ft, name)
		t, is_nt := ft.values[name].(^Toml_Table)
		if !is_nt {
			errorf("%s:%d: [foreign.%s] must be a table", label, line, name)
			return specs, false
		}
		if !is_identifier(name) || is_windows_reserved(name) {
			errorf("%s:%d: foreign library name %q is not a valid identifier (it becomes foreign:%s)", label, line, name, name)
			return specs, false
		}
		s := Foreign_Spec{name = name, line = line}
		for k in t.keys {
			switch k {
			case "tag", "dev":
				if _, is_s := t.values[k].(string); !is_s {
					errorf("%s:%d: [foreign.%s] %s must be a string", label, toml_line_of(t, k), name, k)
					return specs, false
				}
			case "assets":
			case:
				errorf("%s:%d: unknown key %q in [foreign.%s] (expected assets, tag, dev)", label, toml_line_of(t, k), k, name)
				return specs, false
			}
		}
		if tag, has_tag := toml_get_string(t, "tag"); has_tag {
			probe, _ := strings.replace_all(tag, "{version}", "0.0.0", context.temp_allocator)
			if !is_valid_tag(probe) {
				errorf("%s:%d: [foreign.%s] tag %q is not a valid release tag", label, toml_line_of(t, "tag"), name, tag)
				return specs, false
			}
			s.tag = tag
		}
		if dev, has_dev := toml_get_string(t, "dev"); has_dev {
			rel := strings.trim_suffix(strings.trim_prefix(to_slash(dev), "./"), "/")
			if rel != "." && !is_safe_relpath(rel) {
				errorf("%s:%d: [foreign.%s] dev %q must be a relative path inside the package", label, toml_line_of(t, "dev"), name, dev)
				return specs, false
			}
			s.dev = rel
		}
		s.assets = make(map[string]string)
		if av, has_a := t.values["assets"]; has_a {
			at, is_at := av.(^Toml_Table)
			if !is_at {
				errorf("%s:%d: [foreign.%s] assets must be a table of platform = \"asset file name\"", label, toml_line_of(t, "assets"), name)
				return specs, false
			}
			for plat in at.keys {
				known := false
				for tp in TOOLCHAIN_PLATFORMS do if plat == tp do known = true
				if !known {
					plats := TOOLCHAIN_PLATFORMS
					errorf("%s:%d: [foreign.%s] unknown platform %q (expected one of %s)", label, toml_line_of(at, plat), name, plat, strings.join(plats[:], ", ", context.temp_allocator))
					return specs, false
				}
				asset, is_s := at.values[plat].(string)
				if !is_s || !is_asset_name(asset) {
					errorf("%s:%d: [foreign.%s] asset for %s must be a release asset file name", label, toml_line_of(at, plat), name, plat)
					return specs, false
				}
				s.assets[plat] = asset
			}
		}
		if len(s.assets) == 0 && s.dev == "" {
			errorf("%s:%d: [foreign.%s] needs assets (release archives) or a dev folder", label, line, name)
			return specs, false
		}
		append(&specs, s)
	}
	return specs, true
}

// foreign_tag is the release tag a git package's library comes from.
foreign_tag :: proc(s: ^Foreign_Spec, pkg: ^Lock_Package) -> (string, bool) {
	tmpl := s.tag != "" ? s.tag : "v{version}"
	templated := strings.contains(tmpl, "{version}")
	tag := tmpl
	#partial switch pkg.ref_kind {
	case .Version:
		tag, _ = strings.replace_all(tmpl, "{version}", strings.trim_prefix(pkg.ref, "v"))
	case .Tag:
		if templated do tag = pkg.ref
	case:
		if templated {
			errorf("%s declares foreign library %q from its versioned releases, but is not depended on by version (%s)", pkg.module, s.name, ref_display(pkg^))
			hintf("depend on a version of %s, or `opm link` a local checkout (which uses its dev folder)", pkg.module)
			return "", false
		}
	}
	// The tag becomes part of a URL and of odin.lock, which only takes
	// tags `is_valid_tag` accepts.
	if !is_valid_tag(tag) {
		errorf("foreign library %q of %s would come from release %q, which is not a valid release tag", s.name, pkg.module, tag)
		hintf("release tags may use letters, digits, `.`, `_`, `-`, `+` and `/`, up to 128 characters; depend on a version of %s, or set a literal tag in its [foreign.%s]", pkg.module, s.name)
		return "", false
	}
	return tag, true
}

// foreign_repo is the GitHub repository whose releases a git package's
// libraries come from.
foreign_repo :: proc(pkg: ^Lock_Package, name: string) -> (string, bool) {
	m, ok := toolchain_module(pkg.git)
	if !ok {
		errorf("%s declares foreign library %q, but release archives come from GitHub repositories and its source is %s", pkg.module, name, redact_url(pkg.git))
		return "", false
	}
	return m, true
}

@(private = "file")
find_entry :: proc(entries: []Foreign_Entry, name, platform: string) -> int {
	for e, i in entries do if e.name == name && e.platform == platform do return i
	return -1
}

@(private = "file")
read_package_manifest :: proc(dir: string, local: bool, module: string) -> (m: Manifest, ok: bool) {
	file := join(dir, MANIFEST_FILE)
	text, has := read_file(file)
	if !has do return m, true // a package without odin.toml declares nothing
	return parse_manifest(text, local ? file : fmt.tprintf("%s/%s", module, MANIFEST_FILE), local ? dir : "")
}

// foreign_pin brings the foreign entries of g's git packages in line with
// their manifests, asking GitHub for releases that are not pinned yet, and
// installs this platform's archives. `changed` reports a modified lock.
foreign_pin :: proc(p: ^Project, g: ^Lock, opts: Sync_Options) -> (changed: bool, ok: bool) {
	vendor := load_vendor(p)
	plat := toolchain_platform()
	for &pkg in g.packages {
		if pkg.source != .Git do continue
		// A re-resolved graph starts empty: carry the previous pins over.
		if len(pkg.foreign_libs) == 0 && g != &p.lock {
			if prev := lock_find(&p.lock, pkg.module); prev != nil do pkg.foreign_libs = slice.clone_to_dynamic(prev.foreign_libs[:])
		}
		m := read_package_manifest(package_dir(p, &pkg, &vendor), false, pkg.module) or_return
		want: [dynamic]Foreign_Entry
		for &s in m.foreign_libs {
			if len(s.assets) == 0 {
				errorf("%s declares foreign library %q with no release assets, only a dev folder", pkg.module, s.name)
				hintf("`opm link` a local checkout of %s, or ask its authors to publish release archives", pkg.module)
				return changed, false
			}
			tag := foreign_tag(&s, &pkg) or_return
			repo := foreign_repo(&pkg, s.name) or_return
			plats: [dynamic]string
			for k in s.assets do append(&plats, k)
			slice.sort(plats[:])
			fresh := true
			for k in plats {
				url := fmt.aprintf("%s%s/%s", release_download_prefix(repo), tag, s.assets[k])
				i := find_entry(pkg.foreign_libs[:], s.name, k)
				// This platform's entry needs its checksum: one deleted from
				// the lock is asked for again, not taken from a download.
				if i < 0 || pkg.foreign_libs[i].url != url || pkg.foreign_libs[i].tag != tag || (k == plat && pkg.foreign_libs[i].sha256 == "") {
					fresh = false
					append(&want, Foreign_Entry{name = s.name, tag = tag, platform = k, url = url})
				} else {
					append(&want, pkg.foreign_libs[i])
				}
			}
			if fresh do continue
			if opts.locked {
				errorf("%s does not pin foreign library %q of %s (%s) and --locked was given", LOCK_FILE, s.name, pkg.module, tag)
				hintf("run `opm sync` and commit the updated %s", LOCK_FILE)
				return changed, false
			}
			if opts.offline {
				errorf("cannot resolve foreign library %q of %s with --offline", s.name, pkg.module)
				return changed, false
			}
			rel := github_release(repo, tag) or_return
			for &e in want[len(want) - len(plats):] {
				asset := e.url[strings.last_index_byte(e.url, '/') + 1:]
				found := false
				for a in rel.assets {
					if a.name != asset do continue
					if !artifact_url_ok(repo, a.url) || a.url != e.url {
						errorf("release asset %s has an unexpected download URL %s", a.name, a.url)
						return changed, false
					}
					e.sha256 = a.sha256
					found = true
				}
				if !found {
					errorf("release %s of %s has no asset %s (foreign library %q for %s)", tag, repo, asset, s.name, e.platform)
					return changed, false
				}
			}
			status("Locking", "foreign library %s %s (%d platform(s))", s.name, tag, len(plats))
		}
		slice.sort_by(want[:], proc(a, b: Foreign_Entry) -> bool {
			if a.name != b.name do return a.name < b.name
			return a.platform < b.platform
		})
		if !foreign_equal(pkg.foreign_libs[:], want[:]) {
			if opts.locked {
				errorf("%s pins foreign libraries of %s that its manifest no longer declares, and --locked was given", LOCK_FILE, pkg.module)
				hintf("run `opm sync` and commit the updated %s", LOCK_FILE)
				return changed, false
			}
			pkg.foreign_libs = want
			changed = true
		}
		// This platform's archives, so a missing checksum is pinned now.
		for &e in pkg.foreign_libs {
			if e.platform != plat do continue
			if e.sha256 == "" && opts.locked {
				errorf("%s has no checksum for foreign library %q of %s (%s) and --locked was given", LOCK_FILE, e.name, pkg.module, plat)
				hintf("run `opm sync` and commit the updated %s", LOCK_FILE)
				return changed, false
			}
			_, sha := foreign_install(p.cache, pkg.module, &e, opts.offline) or_return
			if e.sha256 == "" {
				warnf("the release publishes no checksum for %s; pinned the downloaded archive (%s) in %s", e.url, sha, LOCK_FILE)
				e.sha256 = sha
				changed = true
			}
		}
	}
	return changed, true
}

@(private = "file")
foreign_equal :: proc(a, b: []Foreign_Entry) -> bool {
	if len(a) != len(b) do return false
	for x, i in a do if x != b[i] do return false
	return true
}

// foreign_links lists .opm/foreign for the active graph: installed archives
// of git packages, dev folders of local ones. `missing` are dev folders not
// built yet: the warm-build state watches them, so building one brings the
// next build back here.
foreign_links :: proc(p: ^Project, g: ^Lock, opts: Sync_Options) -> (links: [dynamic]Foreign_Link, missing: [dynamic]string, ok: bool) {
	plat := toolchain_platform()
	// Every declared name, built or not, so a duplicate is always reported.
	seen: [dynamic]Foreign_Link
	add :: proc(seen, links: ^[dynamic]Foreign_Link, l: Foreign_Link, exists := true) -> bool {
		for e in seen do if e.name == l.name {
			errorf("foreign library %q is declared twice:\n    %s -> %s\n    %s -> %s", l.name, e.from, e.target, l.from, l.target)
			hintf("foreign library names are global to the build (foreign:%s); one package has to rename its library", l.name)
			return false
		}
		append(seen, l)
		if exists do append(links, l)
		return true
	}
	for &pkg in g.packages {
		if pkg.source != .Git {
			m := read_package_manifest(pkg.path, true, pkg.module) or_return
			for s in m.foreign_libs {
				if s.dev == "" {
					warnf("%s declares foreign library %q with no dev folder; foreign:%s is empty in this build", pkg.module, s.name, s.name)
					continue
				}
				target := clean(join(pkg.path, from_slash(s.dev), s.name))
				exists := dir_exists(target)
				if !exists {
					warnf("foreign library %q of %s is not built: %s does not exist", s.name, pkg.module, target)
					append(&missing, target)
				}
				add(&seen, &links, Foreign_Link{s.name, target, pkg.module}, exists) or_return
			}
			continue
		}
		entries := pkg.foreign_libs[:]
		if lp := lock_find(&p.lock, pkg.module); lp != nil && len(entries) == 0 do entries = lp.foreign_libs[:]
		names: [dynamic]string
		for e in entries do if !slice.contains(names[:], e.name) do append(&names, e.name)
		for name in names {
			i := find_entry(entries, name, plat)
			if i < 0 {
				have: [dynamic]string
				for e in entries do if e.name == name do append(&have, e.platform)
				errorf("foreign library %q of %s has no release archive for %s (it has: %s)", name, pkg.module, plat, strings.join(have[:], ", ", context.temp_allocator))
				return links, missing, false
			}
			e := entries[i]
			dir, _ := foreign_install(p.cache, pkg.module, &e, opts.offline) or_return
			add(&seen, &links, Foreign_Link{name, join(dir, name), pkg.module}) or_return
		}
	}
	return links, missing, true
}

// --- installation -------------------------------------------------------------------

foreign_cache_dir :: proc(c: ^Cache) -> string {
	return join(c.root, "foreign")
}

// foreign_install makes sure a library archive is installed and returns its
// directory and checksum.
foreign_install :: proc(c: ^Cache, module: string, e: ^Foreign_Entry, offline: bool) -> (dir: string, sha: string, ok: bool) {
	key := e.sha256 != "" ? e.sha256[7:] : ""
	installed :: proc(dir, name: string) -> bool {return dir_exists(join(dir, name))}
	if key != "" && installed(join(foreign_cache_dir(c), key), e.name) {
		return join(foreign_cache_dir(c), key), e.sha256, true
	}
	display := fmt.tprintf("foreign library %s %s (%s)", e.name, e.tag, module)
	if offline {
		errorf("%s is not installed and --offline was given", display)
		return "", "", false
	}
	os.make_directory_all(foreign_cache_dir(c))
	os.make_directory_all(c.tmp)
	// Serialise installs of the same archive across processes.
	lk, lok := file_lock(join(foreign_cache_dir(c), fmt.tprintf("%s.lock", key != "" ? key : sha256_hex_string(e.url, context.temp_allocator))))
	if !lok do return "", "", false
	defer file_unlock(&lk)
	if key != "" && installed(join(foreign_cache_dir(c), key), e.name) {
		return join(foreign_cache_dir(c), key), e.sha256, true
	}

	start := time.tick_now()
	status("Downloading", "%s for %s", display, e.platform)
	stage := join(c.tmp, fmt.tprintf("foreign-%s", random_suffix()))
	defer safe_remove_all(stage)
	os.make_directory_all(stage)
	archive := join(stage, "archive")
	if !curl_download(e.url, archive) do return "", "", false
	data, rerr := os.read_entire_file(archive, context.allocator)
	if rerr != nil {
		errorf("cannot read %s: %v", archive, rerr)
		return "", "", false
	}
	got := fmt.aprintf("sha256-%s", sha256_hex(data, context.temp_allocator))
	if e.sha256 != "" && got != e.sha256 {
		errorf("checksum mismatch for %s\n  expected (odin.lock): %s\n  got:                 %s", display, e.sha256, got)
		hintf("the release archive was replaced or the download was tampered with. If you trust the new archive, remove the package's foreign entries from %s and run `opm sync`", LOCK_FILE)
		return "", "", false
	}
	final := join(foreign_cache_dir(c), got[7:])
	if installed(final, e.name) do return final, got, true

	files := join(stage, "files")
	name := e.url[strings.last_index_byte(e.url, '/') + 1:]
	if !extract_archive(data, files, name) do return "", "", false
	delete(data)
	if !dir_exists(join(files, e.name)) {
		errorf("%s has no %s/ folder at its root, which foreign:%s names", name, e.name, e.name)
		return "", "", false
	}
	when ODIN_OS != .Windows {
		make_read_only(files)
	}
	if !rename_dir(files, final) && !installed(final, e.name) {
		errorf("cannot install %s into %s", display, final)
		return "", "", false
	}
	status("Installed", "%s in %.1fs", display, time.duration_seconds(time.tick_since(start)))
	return final, got, true
}

// --- lockfile ---------------------------------------------------------------------

parse_lock_foreign :: proc(items: ^Toml_Array, pkg: ^Lock_Package, label: string) -> bool {
	repo, rok := toolchain_module(pkg.git)
	for x in items.items {
		ft, is_t := x.(^Toml_Table)
		if !is_t do continue
		e: Foreign_Entry
		e.name, _ = toml_get_string(ft, "name")
		e.tag, _ = toml_get_string(ft, "tag")
		e.platform, _ = toml_get_string(ft, "platform")
		e.url, _ = toml_get_string(ft, "url")
		e.sha256, _ = toml_get_string(ft, "sha256")
		known := false
		for tp in TOOLCHAIN_PLATFORMS do if e.platform == tp do known = true
		valid := rok && is_identifier(e.name) && is_valid_tag(e.tag) && known && artifact_url_ok(repo, e.url)
		valid &&= e.sha256 == "" || (strings.has_prefix(e.sha256, "sha256-") && len(e.sha256) == 71 && is_hex(e.sha256[7:]))
		if !valid {
			errorf("%s: package %s has an invalid foreign entry (%s %s)", label, pkg.module, e.name, e.platform)
			return false
		}
		append(&pkg.foreign_libs, e)
	}
	return true
}

write_lock_foreign :: proc(b: ^strings.Builder, entries: []Foreign_Entry) {
	if len(entries) == 0 do return
	q :: proc(s: string) -> string {return toml_quote(s, context.temp_allocator)}
	strings.write_string(b, "foreign = [\n")
	for e in entries {
		fmt.sbprintf(b, "  {{ name = %s, tag = %s, platform = %s, url = %s", q(e.name), q(e.tag), q(e.platform), q(e.url))
		if e.sha256 != "" do fmt.sbprintf(b, ", sha256 = %s", q(e.sha256))
		strings.write_string(b, " },\n")
	}
	strings.write_string(b, "]\n")
}
