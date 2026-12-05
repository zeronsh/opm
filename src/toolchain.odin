package opm

// Compiler toolchains.
//
// A project may pin the Odin compiler in odin.toml:
//
//   [toolchain]
//   version = "dev-2026-12"                 # official odin-lang/Odin release
//
//   [toolchain]
//   git = "github.com/zeronsh/odin"         # a fork that publishes releases
//   tag = "zsp-v0.1.0"
//
// Resolution asks the GitHub API for the release's assets once, picks the
// compiler distribution for every known platform and pins each artifact's
// URL and sha256 (GitHub's published digest) in odin.lock, together with the
// tag's commit. Installation downloads the archive for the current platform,
// verifies the checksum, extracts it safely (archive.odin) and renames it into
// <cache>/toolchains/<sha256>/dist. The whole distribution (odin, base/, core/,
// vendor/, bundled LLVM) is kept together; builds run that `odin` with
// ODIN_ROOT pointing at it.
//
// Security:
//   - only the root project's [toolchain] is honoured; dependencies can never
//     select an executable;
//   - official odin-lang/Odin releases are trusted; any other source must be
//     trusted once per machine (`opm toolchain trust`, done automatically by
//     `opm toolchain use`) so cloning a repository and running `opm build`
//     cannot silently download and execute an arbitrary binary;
//   - artifact URLs must be release downloads of the declared repository,
//     and every download is checked against the locked sha256.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

OFFICIAL_TOOLCHAIN :: "github.com/odin-lang/Odin"

Toolchain_Spec :: struct {
	set:    bool,
	module: string, // github.com/<owner>/<repo>
	tag:    string, // release tag; "" means the latest release
	line:   int,
}

Toolchain_Artifact :: struct {
	url:    string,
	sha256: string, // "sha256-<hex>", or "" when the release publishes no digest
}

Lock_Toolchain :: struct {
	module:    string,
	tag:       string,
	commit:    string,
	artifacts: map[string]Toolchain_Artifact, // platform -> artifact
}

TOOLCHAIN_PLATFORMS :: [?]string {
	"linux-amd64",
	"linux-arm64",
	"macos-amd64",
	"macos-arm64",
	"windows-amd64",
	"windows-arm64",
	"freebsd-amd64",
	"freebsd-arm64",
}

toolchain_platform :: proc() -> string {
	os_name, arch: string
	#partial switch ODIN_OS {
	case .Darwin:
		os_name = "macos"
	case .Linux:
		os_name = "linux"
	case .Windows:
		os_name = "windows"
	case .FreeBSD:
		os_name = "freebsd"
	case:
		os_name = "unknown"
	}
	#partial switch ODIN_ARCH {
	case .amd64:
		arch = "amd64"
	case .arm64:
		arch = "arm64"
	case:
		arch = "unknown"
	}
	return fmt.tprintf("%s-%s", os_name, arch)
}

COMPILER_EXE :: "odin.exe" when ODIN_OS == .Windows else "odin"

toolchain_display :: proc(module, tag: string) -> string {
	name := strings.equal_fold(module, OFFICIAL_TOOLCHAIN) ? "odin" : module
	return fmt.tprintf("%s %s", name, tag != "" ? tag : "(latest)")
}

// --- specs ------------------------------------------------------------------------

is_valid_tag :: proc(tag: string) -> bool {
	if tag == "" || len(tag) > 128 || tag[0] == '-' || strings.contains(tag, "..") do return false
	for c in tag {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '.', '_', '-', '+', '/':
		case:
			return false
		}
	}
	return true
}

// toolchain_module validates a toolchain source (URL or module path) and
// returns its canonical github.com/<owner>/<repo> form.
toolchain_module :: proc(source: string) -> (string, bool) {
	url := normalize_git_url(source)
	m, ok := module_from_url(url, "")
	if !ok do return "", false
	parts := strings.split(m, "/", context.temp_allocator)
	if len(parts) != 3 || parts[0] != "github.com" do return "", false
	for p in parts[1:] {
		if p == "" || !is_valid_tag(p) || strings.contains(p, "/") do return "", false
	}
	return m, true
}

// parse_toolchain_spec parses a command-line spec: "dev-2026-12", "latest",
// "github.com/zeronsh/odin@zsp-v0.1.0" or "github.com/zeronsh/odin".
parse_toolchain_spec :: proc(s: string) -> (spec: Toolchain_Spec, ok: bool) {
	spec.set = true
	spec.module = OFFICIAL_TOOLCHAIN
	src, tag := "", s
	if strings.contains(s, "/") {
		src, tag = s, ""
		if at := strings.last_index_byte(s, '@'); at > strings.index(s, "://") + 2 && at > strings.last_index_byte(s, '/') {
			src, tag = s[:at], s[at + 1:]
		}
		m, mok := toolchain_module(src)
		if !mok {
			errorf("toolchain source %q must be a GitHub repository (github.com/<owner>/<repo>)", src)
			return spec, false
		}
		spec.module = m
	}
	if tag == "latest" do tag = ""
	if tag != "" && !is_valid_tag(tag) {
		errorf("invalid toolchain version %q", tag)
		return spec, false
	}
	spec.tag = tag
	return spec, true
}

// parse_toolchain_table parses the [toolchain] table of odin.toml.
parse_toolchain_table :: proc(t: ^Toml_Table, label: string, line: int) -> (spec: Toolchain_Spec, ok: bool) {
	spec.set = true
	spec.line = line
	spec.module = OFFICIAL_TOOLCHAIN
	for k in t.keys {
		switch k {
		case "git", "version", "tag":
		case:
			errorf("%s:%d: unknown key %q in [toolchain] (expected version, or git + tag)", label, toml_line_of(t, k), k)
			return spec, false
		}
		if _, is_s := t.values[k].(string); !is_s {
			errorf("%s:%d: [toolchain] %s must be a string", label, toml_line_of(t, k), k)
			return spec, false
		}
	}
	if g, has := toml_get_string(t, "git"); has {
		m, mok := toolchain_module(g)
		if !mok {
			errorf("%s:%d: [toolchain] git = %q must be a GitHub repository (github.com/<owner>/<repo>); its releases provide the compiler", label, toml_line_of(t, "git"), g)
			return spec, false
		}
		spec.module = m
	}
	v, has_v := toml_get_string(t, "version")
	tg, has_t := toml_get_string(t, "tag")
	if has_v && has_t {
		errorf("%s:%d: [toolchain] takes either version or tag, not both", label, line)
		return spec, false
	}
	tag := has_v ? v : tg
	if tag == "latest" do tag = ""
	if tag != "" && !is_valid_tag(tag) {
		errorf("%s:%d: invalid toolchain version %q", label, line, tag)
		return spec, false
	}
	spec.tag = tag
	return spec, true
}

// --- trust ------------------------------------------------------------------------

config_dir :: proc() -> string {
	if v, ok := os.lookup_env("OPM_CONFIG_DIR", context.allocator); ok && v != "" do return absolute(v)
	when ODIN_OS == .Windows {
		if v, ok := os.lookup_env("APPDATA", context.allocator); ok && v != "" do return join(v, "opm")
	}
	if v, ok := os.lookup_env("XDG_CONFIG_HOME", context.allocator); ok && v != "" do return join(v, "opm")
	return join(home_dir(), ".config", "opm")
}

trusted_file :: proc() -> string {
	return join(config_dir(), "trusted-toolchains")
}

toolchain_trusted :: proc(module: string) -> bool {
	if strings.equal_fold(module, OFFICIAL_TOOLCHAIN) do return true
	if v, ok := os.lookup_env("OPM_TRUSTED_TOOLCHAINS", context.temp_allocator); ok {
		for s in strings.split(v, ",", context.temp_allocator) {
			if strings.equal_fold(strings.trim_space(s), module) do return true
		}
	}
	text, _ := read_file(trusted_file())
	for line in strings.split_lines(text, context.temp_allocator) {
		if strings.equal_fold(strings.trim_space(line), module) do return true
	}
	return false
}

toolchain_trust :: proc(module: string) -> bool {
	if toolchain_trusted(module) do return true
	text, _ := read_file(trusted_file())
	os.make_directory_all(config_dir())
	if text != "" && !strings.has_suffix(text, "\n") do text = strings.concatenate({text, "\n"})
	if text == "" do text = "# Toolchain sources opm may download and run (one per line).\n"
	if !write_file_atomic(trusted_file(), strings.concatenate({text, module, "\n"})) do return false
	status("Trusted", "toolchain source %s", module)
	return true
}

require_trusted :: proc(module: string) -> bool {
	if toolchain_trusted(module) do return true
	errorf("toolchain source %s is not trusted on this machine", module)
	hintf("the project wants to download and run a compiler built from %s.\n      If you trust it, run `opm toolchain trust %s` (or set OPM_TRUSTED_TOOLCHAINS=%s)", module, module, module)
	return false
}

// --- GitHub releases ----------------------------------------------------------------

github_api :: proc() -> string {
	if v, ok := os.lookup_env("OPM_GITHUB_API", context.allocator); ok && v != "" do return strings.trim_suffix(v, "/")
	return "https://api.github.com"
}

github_web :: proc() -> string {
	if v, ok := os.lookup_env("OPM_GITHUB_URL", context.allocator); ok && v != "" do return strings.trim_suffix(v, "/")
	return "https://github.com"
}

// release_download_prefix is the only URL prefix artifacts of `module` may
// be downloaded from.
release_download_prefix :: proc(module: string) -> string {
	return fmt.tprintf("%s/%s/releases/download/", github_web(), strings.trim_prefix(module, "github.com/"))
}

artifact_url_ok :: proc(module, url: string) -> bool {
	prefix := release_download_prefix(module)
	if len(url) <= len(prefix) || !strings.equal_fold(url[:len(prefix)], prefix) do return false
	rest := url[len(prefix):]
	return !strings.contains(rest, "..") && !strings.contains_any(rest, "?#\\ \t\r\n\x00")
}

Release_Asset :: struct {
	name:   string,
	url:    string,
	sha256: string,
}

Release :: struct {
	tag:    string,
	assets: [dynamic]Release_Asset,
}

github_release :: proc(module, tag: string) -> (rel: Release, ok: bool) {
	repo := strings.trim_prefix(module, "github.com/")
	url := tag == "" ? fmt.tprintf("%s/repos/%s/releases/latest", github_api(), repo) : fmt.tprintf("%s/repos/%s/releases/tags/%s", github_api(), repo, tag)
	args: [dynamic]string
	append(&args, "--header", "Accept: application/vnd.github+json", "--header", "X-GitHub-Api-Version: 2022-11-28", "--user-agent", "opm")
	// A token raises the API rate limit (60 requests/hour without one). It is
	// passed through a private header file, never on the command line.
	header_file := ""
	if github_api() == "https://api.github.com" {
		token := ""
		for name in ([]string{"GITHUB_TOKEN", "GH_TOKEN"}) {
			if v, has := os.lookup_env(name, context.temp_allocator); has && v != "" {token = strings.clone(v); break}
		}
		if token != "" && !strings.contains_any(token, "\r\n") {
			c := cache_open()
			os.make_directory_all(c.tmp)
			header_file = join(c.tmp, fmt.tprintf("auth-%s", random_suffix()))
			f, ferr := os.open(header_file, {.Write, .Create, .Trunc}, {.Read_User, .Write_User})
			if ferr == nil {
				os.write_string(f, fmt.tprintf("Authorization: Bearer %s\n", token))
				os.close(f)
				append(&args, "--header", strings.concatenate({"@", header_file}))
			}
		}
	}
	defer if header_file != "" do os.remove(header_file)
	verbose("GET %s", url)
	// No --fail: the status code is reported below.
	cmd := curl_base(url, fail = false)
	append(&cmd, ..args[:])
	append(&cmd, "--write-out", "\n%{http_code}", url)
	res, started := run_cmd(cmd[:], capture = true)
	if !started || res.code != 0 {
		errorf("cannot reach %s: %s", github_api(), started ? strings.trim_space(res.stderr) : "curl is required but could not be run")
		return rel, false
	}
	body := strings.trim_right(res.stdout, "\r\n")
	nl := strings.last_index_byte(body, '\n')
	code := body[nl + 1:]
	body = body[:max(nl, 0)]
	switch code {
	case "200":
	case "404":
		if tag == "" {
			errorf("%s has no published releases", module)
		} else {
			errorf("release %s not found in %s", tag, module)
		}
		hintf("toolchains are installed from GitHub releases: https://%s/releases", module)
		return rel, false
	case "401", "403", "429":
		errorf("GitHub API request failed with HTTP %s (rate limit or authentication)", code)
		hintf("set GITHUB_TOKEN to raise the rate limit")
		return rel, false
	case:
		errorf("GitHub API request for %s failed with HTTP %s", module, code)
		return rel, false
	}
	v, jerr := json.parse_string(body)
	if jerr != nil {
		errorf("cannot parse the GitHub API response for %s: %v", module, jerr)
		return rel, false
	}
	obj, is_obj := v.(json.Object)
	if !is_obj do return rel, false
	if t, is_s := obj["tag_name"].(json.String); is_s do rel.tag = strings.clone(string(t))
	if !is_valid_tag(rel.tag) {
		errorf("release of %s has an invalid tag %q", module, rel.tag)
		return rel, false
	}
	if assets, is_a := obj["assets"].(json.Array); is_a {
		for item in assets {
			a, is_ao := item.(json.Object)
			if !is_ao do continue
			ra: Release_Asset
			if s, is_s := a["name"].(json.String); is_s do ra.name = strings.clone(string(s))
			if s, is_s := a["browser_download_url"].(json.String); is_s do ra.url = strings.clone(string(s))
			if s, is_s := a["digest"].(json.String); is_s && strings.has_prefix(string(s), "sha256:") {
				hex := strings.to_lower(string(s)[7:])
				if len(hex) == 64 && is_hex(hex) do ra.sha256 = fmt.aprintf("sha256-%s", hex)
			}
			if ra.name != "" && ra.url != "" do append(&rel.assets, ra)
		}
	}
	return rel, true
}

// platform_token reports whether an asset-name token denotes `name` (an OS
// or architecture in opm's naming).
@(private = "file")
platform_token :: proc(name, token: string) -> bool {
	switch name {
	case "linux":
		return token == "linux" || token == "ubuntu"
	case "macos":
		return token == "macos" || token == "darwin" || token == "osx"
	case "windows":
		return token == "windows" || token == "win64" || token == "win"
	case "amd64":
		return token == "amd64" || token == "x86_64" || token == "x64"
	case "arm64":
		return token == "arm64" || token == "aarch64"
	}
	return token == name
}

// match_asset picks the compiler distribution for `platform` among a
// release's assets: names like odin-<os>-<arch>-<version>.(tar.gz|zip).
match_asset :: proc(assets: []Release_Asset, platform: string) -> (found: Release_Asset, ok: bool, ambiguous: bool) {
	dash := strings.index_byte(platform, '-')
	want_os, want_arch := platform[:dash], platform[dash + 1:]
	preferred := want_os == "windows" ? ".zip" : ".tar.gz"
	candidates: [dynamic]Release_Asset
	defer delete(candidates)
	for a in assets {
		lower := strings.to_lower(a.name, context.temp_allocator)
		ext := ""
		for e in ([]string{".tar.gz", ".tgz", ".zip"}) do if strings.has_suffix(lower, e) do ext = e
		if ext == "" do continue
		stem, _ := strings.replace_all(lower[:len(lower) - len(ext)], "x86_64", "amd64", context.temp_allocator)
		tokens := strings.split_multi(stem, {"-", "_", "."}, context.temp_allocator)
		has_odin, has_os, has_arch := false, false, false
		for t in tokens {
			if t == "odin" do has_odin = true
			if platform_token(want_os, t) do has_os = true
			if platform_token(want_arch, t) do has_arch = true
		}
		if has_odin && has_os && has_arch do append(&candidates, a)
	}
	if len(candidates) == 0 do return {}, false, false
	if len(candidates) > 1 {
		pref: [dynamic]Release_Asset
		defer delete(pref)
		for c in candidates do if strings.has_suffix(strings.to_lower(c.name, context.temp_allocator), preferred) do append(&pref, c)
		if len(pref) == 1 do return pref[0], true, false
		return {}, false, true
	}
	return candidates[0], true, false
}

// toolchain_resolve looks up the release for `spec` and pins its artifacts.
toolchain_resolve :: proc(spec: Toolchain_Spec) -> (tc: Lock_Toolchain, ok: bool) {
	rel := github_release(spec.module, spec.tag) or_return
	tc.module = spec.module
	tc.tag = rel.tag
	commit, cok := git_tag_commit(normalize_git_url(spec.module), rel.tag)
	if !cok do return tc, false
	tc.commit = commit
	tc.artifacts = make(map[string]Toolchain_Artifact)
	for plat in TOOLCHAIN_PLATFORMS {
		a, found, ambiguous := match_asset(rel.assets[:], plat)
		if ambiguous && plat == toolchain_platform() {
			errorf("release %s of %s has several compiler archives for %s", rel.tag, spec.module, plat)
			return tc, false
		}
		if !found do continue
		if !artifact_url_ok(spec.module, a.url) {
			errorf("release asset %s has an unexpected download URL %s", a.name, a.url)
			return tc, false
		}
		tc.artifacts[plat] = Toolchain_Artifact{url = a.url, sha256 = a.sha256}
	}
	if toolchain_platform() not_in tc.artifacts {
		names: [dynamic]string
		for a in rel.assets do append(&names, a.name)
		errorf("release %s of %s has no compiler for %s", rel.tag, spec.module, toolchain_platform())
		if len(names) > 0 do hintf("available assets: %s", strings.join(names[:], ", ", context.temp_allocator))
		hintf("expected an asset named like odin-%s-<version>.%s", toolchain_platform(), ODIN_OS == .Windows ? "zip" : "tar.gz")
		return tc, false
	}
	return tc, true
}

// --- lockfile ---------------------------------------------------------------------

parse_lock_toolchain :: proc(t: ^Toml_Table, label: string) -> (tc: Lock_Toolchain, ok: bool) {
	invalid :: proc(label, what: string) -> bool {
		errorf("%s: invalid [toolchain] entry (%s)", label, what)
		return false
	}
	git, _ := toml_get_string(t, "git")
	m, mok := toolchain_module(git)
	if !mok do return tc, invalid(label, "git")
	tc.module = m
	tc.tag, _ = toml_get_string(t, "tag")
	tc.commit, _ = toml_get_string(t, "commit")
	if !is_valid_tag(tc.tag) do return tc, invalid(label, "tag")
	if !is_hex(tc.commit) || len(tc.commit) < 40 do return tc, invalid(label, "commit")
	tc.artifacts = make(map[string]Toolchain_Artifact)
	if arts, has := toml_get_table(t, "artifacts"); has {
		for plat in arts.keys {
			at, is_t := arts.values[plat].(^Toml_Table)
			if !is_t do return tc, invalid(label, plat)
			a: Toolchain_Artifact
			a.url, _ = toml_get_string(at, "url")
			a.sha256, _ = toml_get_string(at, "sha256")
			if !artifact_url_ok(tc.module, a.url) do return tc, invalid(label, fmt.tprintf("%s url", plat))
			if a.sha256 != "" && (!strings.has_prefix(a.sha256, "sha256-") || len(a.sha256) != 71 || !is_hex(a.sha256[7:])) {
				return tc, invalid(label, fmt.tprintf("%s sha256", plat))
			}
			tc.artifacts[plat] = a
		}
	}
	return tc, true
}

write_lock_toolchain :: proc(b: ^strings.Builder, tc: ^Lock_Toolchain) {
	q :: proc(s: string) -> string {return toml_quote(s, context.temp_allocator)}
	strings.write_string(b, "\n[toolchain]\n")
	fmt.sbprintf(b, "git = %s\n", q(fmt.tprintf("https://%s", tc.module)))
	fmt.sbprintf(b, "tag = %s\n", q(tc.tag))
	fmt.sbprintf(b, "commit = %s\n", q(tc.commit))
	plats: [dynamic]string
	defer delete(plats)
	for k in tc.artifacts do append(&plats, k)
	slice.sort(plats[:])
	if len(plats) == 0 do return
	strings.write_string(b, "\n[toolchain.artifacts]\n")
	for k in plats {
		a := tc.artifacts[k]
		fmt.sbprintf(b, "%s = {{ url = %s", k, q(a.url))
		if a.sha256 != "" do fmt.sbprintf(b, ", sha256 = %s", q(a.sha256))
		strings.write_string(b, " }\n")
	}
}

// --- installation -------------------------------------------------------------------

toolchains_dir :: proc(c: ^Cache) -> string {
	return join(c.root, "toolchains")
}

toolchain_compiler :: proc(dir: string) -> string {
	return join(dir, "dist", COMPILER_EXE)
}

Installed_Toolchain :: struct {
	exe:  string, // compiler executable
	root: string, // ODIN_ROOT
}

// toolchain_install makes sure the artifact is installed and returns its
// location. `sha` receives the artifact's checksum (needed when the lock
// had none).
toolchain_install :: proc(c: ^Cache, tc: ^Lock_Toolchain, platform: string, offline: bool) -> (inst: Installed_Toolchain, sha: string, ok: bool) {
	art := tc.artifacts[platform]
	key := art.sha256 != "" ? art.sha256[7:] : ""
	if key != "" {
		dir := join(toolchains_dir(c), key)
		if file_exists(toolchain_compiler(dir)) {
			return Installed_Toolchain{toolchain_compiler(dir), join(dir, "dist")}, art.sha256, true
		}
	}
	display := toolchain_display(tc.module, tc.tag)
	if offline {
		errorf("toolchain %s is not installed and --offline was given", display)
		return {}, "", false
	}
	os.make_directory_all(toolchains_dir(c))
	os.make_directory_all(c.tmp)
	// Serialise installs of the same artifact across processes.
	lk, lok := file_lock(join(toolchains_dir(c), fmt.tprintf("%s.lock", key != "" ? key : sha256_hex_string(art.url, context.temp_allocator))))
	if !lok do return {}, "", false
	defer file_unlock(&lk)
	if key != "" {
		dir := join(toolchains_dir(c), key)
		if file_exists(toolchain_compiler(dir)) {
			return Installed_Toolchain{toolchain_compiler(dir), join(dir, "dist")}, art.sha256, true
		}
	}

	start := time.tick_now()
	status("Downloading", "toolchain %s (%s)", display, platform)
	stage := join(c.tmp, fmt.tprintf("tc-%s", random_suffix()))
	defer safe_remove_all(stage)
	os.make_directory_all(stage)
	archive := join(stage, "archive")
	if !curl_download(art.url, archive) do return {}, "", false
	data, rerr := os.read_entire_file(archive, context.allocator)
	if rerr != nil {
		errorf("cannot read %s: %v", archive, rerr)
		return {}, "", false
	}
	got := fmt.aprintf("sha256-%s", sha256_hex(data, context.temp_allocator))
	if art.sha256 != "" && got != art.sha256 {
		errorf("checksum mismatch for toolchain %s (%s)\n  expected (odin.lock): %s\n  got:                 %s", display, platform, art.sha256, got)
		hintf("the release artifact was replaced or the download was tampered with. If you trust the new artifact, run `opm update --toolchain`")
		return {}, "", false
	}
	key = got[7:]
	final := join(toolchains_dir(c), key)
	if file_exists(toolchain_compiler(final)) {
		return Installed_Toolchain{toolchain_compiler(final), join(final, "dist")}, got, true
	}

	status("Installing", "toolchain %s", display)
	raw := join(stage, "raw")
	name := art.url[strings.last_index_byte(art.url, '/') + 1:]
	if !extract_archive(data, raw, name) do return {}, "", false
	delete(data)
	os.remove(archive)
	// Distributions usually wrap everything in one top-level directory.
	root := raw
	if entries, err := os.read_all_directory_by_path(raw, context.temp_allocator); err == nil && len(entries) == 1 && entries[0].type == .Directory {
		root = join(raw, entries[0].name)
	}
	dist := join(stage, "dist")
	if !rename_dir(root, dist) {
		errorf("cannot stage toolchain %s", display)
		return {}, "", false
	}
	exe := join(dist, COMPILER_EXE)
	if !file_exists(exe) || !dir_exists(join(dist, "core")) {
		errorf("%s does not look like an Odin distribution (no %s and core/ at its root)", name, COMPILER_EXE)
		return {}, "", false
	}
	// Smoke test before the toolchain becomes visible to builds.
	res, started := run_cmd({exe, "version"}, capture = true, env = toolchain_env(dist))
	if !started || res.code != 0 {
		errorf("toolchain %s does not run on this system: %s", display, strings.trim_space(strings.concatenate({res.stdout, res.stderr})))
		return {}, "", false
	}
	info := strings.builder_make()
	fmt.sbprintf(&info, "git = %s\ntag = %s\ncommit = %s\nplatform = %s\nurl = %s\nsha256 = %s\nversion = %s\n",
		toml_quote(fmt.tprintf("https://%s", tc.module)), toml_quote(tc.tag), toml_quote(tc.commit), toml_quote(platform),
		toml_quote(art.url), toml_quote(got), toml_quote(strings.trim_space(res.stdout)))
	if !write_file_atomic(join(stage, "info.toml"), strings.to_string(info)) do return {}, "", false
	when ODIN_OS != .Windows {
		// Like package objects, installed toolchains are read-only, so "go to
		// definition" into core: cannot silently edit a shared compiler.
		make_read_only(dist)
	}
	if !rename_dir(stage, final) && !file_exists(toolchain_compiler(final)) {
		errorf("cannot install toolchain %s into %s", display, final)
		return {}, "", false
	}
	status("Installed", "toolchain %s in %.1fs", display, time.duration_seconds(time.tick_since(start)))
	return Installed_Toolchain{toolchain_compiler(final), join(final, "dist")}, got, true
}

// toolchain_env is the environment a pinned compiler runs with.
toolchain_env :: proc(odin_root: string) -> []string {
	env, _ := os.environ(context.allocator)
	out: [dynamic]string
	for e in env do if !strings.has_prefix(e, "ODIN_ROOT=") do append(&out, e)
	append(&out, strings.concatenate({"ODIN_ROOT=", odin_root}))
	return out[:]
}

make_read_only :: proc(dir: string) {
	entries, err := os.read_all_directory_by_path(dir, context.allocator)
	if err != nil do return
	for e in entries {
		p := join(dir, e.name)
		#partial switch e.type {
		case .Directory:
			make_read_only(p)
		case .Regular:
			if .Execute_User in e.mode {
				os.change_mode(p, os.Permissions_Read_All + os.Permissions_Execute_All)
			} else {
				os.change_mode(p, os.Permissions_Read_All)
			}
		}
	}
	os.file_info_slice_delete(entries, context.allocator)
}

// --- project integration -----------------------------------------------------------------

// sync_toolchain brings odin.lock's [toolchain] in line with the manifest
// and installs the compiler for this platform. `changed` reports whether the
// lock was modified.
sync_toolchain :: proc(p: ^Project, opts: Sync_Options) -> (inst: Installed_Toolchain, changed: bool, ok: bool) {
	spec := p.manifest.toolchain
	if !spec.set {
		if p.has_lock && p.lock.has_toolchain {
			if opts.locked {
				errorf("%s pins a toolchain but %s has no [toolchain] and --locked was given", LOCK_FILE, MANIFEST_FILE)
				hintf("run `opm sync` and commit the updated %s", LOCK_FILE)
				return {}, false, false
			}
			p.lock.has_toolchain = false
			return {}, true, true
		}
		return {}, false, true
	}
	if !require_trusted(spec.module) do return {}, false, false
	plat := toolchain_platform()
	lt := &p.lock.toolchain
	stale := !p.lock.has_toolchain || !strings.equal_fold(lt.module, spec.module) || (spec.tag != "" && spec.tag != lt.tag)
	_, has_plat := lt.artifacts[plat]
	if stale || opts.update_toolchain || !has_plat {
		if opts.locked {
			if stale {
				errorf("the toolchain in %s does not match %s and --locked was given", LOCK_FILE, MANIFEST_FILE)
			} else {
				errorf("%s pins no toolchain artifact for %s and --locked was given", LOCK_FILE, plat)
			}
			hintf("run `opm sync` and commit the updated %s", LOCK_FILE)
			return {}, false, false
		}
		if opts.offline {
			errorf("cannot resolve toolchain %s with --offline", toolchain_display(spec.module, spec.tag))
			return {}, false, false
		}
		tc, rok := toolchain_resolve(spec)
		if !rok do return {}, false, false
		prev := p.lock.has_toolchain ? lt^ : Lock_Toolchain{}
		if !p.lock.has_toolchain || prev.tag != tc.tag || prev.commit != tc.commit || !strings.equal_fold(prev.module, tc.module) {
			if p.lock.has_toolchain {
				status("Updating", "toolchain %s -> %s", toolchain_display(prev.module, prev.tag), tc.tag)
			} else {
				status("Locking", "toolchain %s", toolchain_display(tc.module, tc.tag))
			}
		}
		p.lock.toolchain = tc
		p.lock.has_toolchain = true
		changed = true
	}
	if lt.artifacts[plat].sha256 == "" && opts.locked {
		errorf("%s has no checksum for the %s toolchain artifact and --locked was given", LOCK_FILE, plat)
		return {}, false, false
	}
	sha: string
	inst, sha, ok = toolchain_install(p.cache, lt, plat, opts.offline)
	if !ok do return {}, false, false
	if a := lt.artifacts[plat]; a.sha256 == "" {
		warnf("the release publishes no checksum for %s; pinned the downloaded artifact (%s) in %s", plat, sha, LOCK_FILE)
		a.sha256 = sha
		lt.artifacts[plat] = a
		changed = true
	}
	return inst, changed, true
}

// --- toolchain metadata of installed entries ------------------------------------------

Toolchain_Entry :: struct {
	key:      string,
	dir:      string,
	module:   string,
	tag:      string,
	platform: string,
	version:  string,
	modified: time.Time,
}

installed_toolchains :: proc(c: ^Cache) -> [dynamic]Toolchain_Entry {
	out: [dynamic]Toolchain_Entry
	entries, err := os.read_all_directory_by_path(toolchains_dir(c), context.allocator)
	if err != nil do return out
	for e in entries {
		if e.type != .Directory do continue
		dir := join(toolchains_dir(c), e.name)
		te := Toolchain_Entry{key = strings.clone(e.name), dir = dir, modified = e.modification_time}
		if text, ok := read_file(join(dir, "info.toml")); ok {
			if t, _, tok := toml_parse(text); tok {
				g, _ := toml_get_string(t, "git")
				te.module, _ = toolchain_module(g)
				te.tag, _ = toml_get_string(t, "tag")
				te.platform, _ = toml_get_string(t, "platform")
				te.version, _ = toml_get_string(t, "version")
			}
		}
		append(&out, te)
	}
	slice.sort_by(out[:], proc(a, b: Toolchain_Entry) -> bool {
		if a.module != b.module do return a.module < b.module
		return a.tag < b.tag
	})
	return out
}
