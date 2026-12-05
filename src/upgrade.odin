package opm

// `opm upgrade`: replace the running executable with a released build.
//
// Releases are plain binaries attached to GitHub releases together with a
// checksums.txt (sha256). Downloads use the system `curl` (shipped with
// macOS, Windows 10+ and virtually every Linux distribution), so opm needs
// no TLS implementation of its own. The new binary is verified, executed once
// (`--version`) and then atomically renamed over the old one.

import "core:fmt"
import "core:os"
import "core:strings"

RELEASES_URL :: "https://github.com/zeronsh/opm/releases"

release_asset_name :: proc() -> (string, bool) {
	os_name, arch, ext: string
	#partial switch ODIN_OS {
	case .Darwin:
		os_name = "macos"
	case .Linux:
		os_name = "linux"
	case .Windows:
		os_name = "windows"
		ext = ".exe"
	case:
		return "", false
	}
	#partial switch ODIN_ARCH {
	case .amd64:
		arch = "amd64"
	case .arm64:
		arch = "arm64"
	case:
		return "", false
	}
	return fmt.aprintf("opm-%s-%s%s", os_name, arch, ext), true
}

releases_url :: proc() -> string {
	if v, ok := os.lookup_env("OPM_RELEASES_URL", context.allocator); ok && v != "" do return strings.trim_suffix(v, "/")
	return RELEASES_URL
}

@(private = "file")
curl :: proc(args: ..string) -> (Cmd_Result, bool) {
	cmd: [dynamic]string
	append(&cmd, "curl", "--fail", "--silent", "--show-error", "--location", "--retry", "2")
	if strings.has_prefix(releases_url(), "https://") do append(&cmd, "--proto", "=https", "--tlsv1.2")
	append(&cmd, ..args)
	res, ok := run_cmd(cmd[:], capture = true)
	if !ok {
		errorf("curl is required for `opm upgrade` but could not be run")
		return res, false
	}
	return res, res.code == 0
}

// latest_release_tag follows the /releases/latest redirect (no API token or
// rate limit involved).
latest_release_tag :: proc() -> (string, bool) {
	res, ok := curl("--head", "--output", DEV_NULL, "--write-out", "%{url_effective}", fmt.tprintf("%s/latest", releases_url()))
	if !ok {
		errorf("cannot determine the latest release: %s", strings.trim_space(res.stderr))
		return "", false
	}
	url := strings.trim_space(res.stdout)
	i := strings.last_index(url, "/tag/")
	if i < 0 {
		errorf("no releases found at %s", releases_url())
		return "", false
	}
	return strings.clone(url[i + 5:]), true
}

cmd_upgrade :: proc(args: []string) -> int {
	f, fok := parse_flags(args, {}, {"force", "check"})
	if !fok do return 1
	asset, aok := release_asset_name()
	if !aok {
		errorf("no prebuilt opm for this platform; build from source (see README)")
		return 1
	}
	exe, eerr := os.get_executable_path(context.allocator)
	if eerr != nil {
		errorf("cannot locate the opm executable: %v", eerr)
		return 1
	}
	for _ in 0 ..< 8 {
		if !is_link(exe) do break
		target, lerr := os.read_link(exe, context.allocator)
		if lerr != nil do break
		exe = os.is_absolute_path(target) ? target : clean(join(parent_dir(exe), target))
	}
	os.remove(strings.concatenate({exe, ".old"})) // left behind by a Windows upgrade

	tag := ""
	if len(f.positional) > 0 {
		tag = f.positional[0]
		if !strings.has_prefix(tag, "v") do tag = strings.concatenate({"v", tag})
	} else {
		t, tok := latest_release_tag()
		if !tok do return 1
		tag = t
	}
	current := VERSION
	cur_v, cur_ok := semver_parse(current)
	new_v, new_ok := semver_parse(tag)
	if !new_ok {
		errorf("%q is not a release version", tag)
		return 1
	}
	if f.bools["check"] {
		if cur_ok && semver_compare(new_v, cur_v) <= 0 {
			fmt.printf("opm %s is up to date (latest: %s)\n", current, tag)
		} else {
			fmt.printf("update available: opm %s -> %s (run `opm upgrade`)\n", current, tag)
		}
		return 0
	}
	if cur_ok && semver_compare(new_v, cur_v) == 0 && !f.bools["force"] {
		status("Finished", "opm %s is already installed", current)
		return 0
	}
	if cur_ok && semver_compare(new_v, cur_v) < 0 && len(f.positional) == 0 && !f.bools["force"] {
		status("Finished", "opm %s is newer than the latest release %s", current, tag)
		return 0
	}

	suffix := random_suffix()
	tmp := fmt.tprintf("%s.new-%s", exe, suffix)
	sums := fmt.tprintf("%s.sums-%s", exe, suffix)
	defer os.remove(tmp)
	defer os.remove(sums)
	base := fmt.tprintf("%s/download/%s", releases_url(), tag)
	status("Downloading", "opm %s (%s)", tag, asset)
	if res, ok := curl("--output", tmp, fmt.tprintf("%s/%s", base, asset)); !ok {
		errorf("download failed: %s", strings.trim_space(res.stderr))
		if strings.contains(res.stderr, "ermission") || strings.contains(res.stderr, "Failed to open") || strings.contains(res.stderr, "Failed writing") {
			hintf("%s is not writable; re-run the installer or use sudo", parent_dir(exe))
		}
		return 1
	}
	if res, ok := curl("--output", sums, fmt.tprintf("%s/checksums.txt", base)); !ok {
		errorf("cannot download checksums.txt: %s", strings.trim_space(res.stderr))
		return 1
	}

	// Verify the checksum before the binary is ever executed.
	sums_text, _ := read_file(sums)
	expected := ""
	for line in strings.split_lines(sums_text) {
		fields := strings.fields(line, context.temp_allocator)
		if len(fields) == 2 && strings.trim_prefix(fields[1], "*") == asset do expected = strings.to_lower(fields[0])
	}
	data, rerr := os.read_entire_file(tmp, context.allocator)
	if rerr != nil || expected == "" {
		errorf("%s is missing from checksums.txt of %s", asset, tag)
		return 1
	}
	if got := sha256_hex(data); got != expected {
		errorf("checksum mismatch for %s\n    expected %s\n    got      %s", asset, expected, got)
		return 1
	}
	when ODIN_OS != .Windows {
		os.change_mode(tmp, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
	}
	if res, ok := run_cmd({tmp, "--version"}, capture = true); !ok || res.code != 0 || !strings.contains(res.stdout, "opm") {
		errorf("the downloaded binary does not run on this system")
		return 1
	}

	// Swap. POSIX allows renaming over a running executable; Windows allows
	// renaming the running executable away, but not replacing it in place.
	when ODIN_OS == .Windows {
		old := strings.concatenate({exe, ".old"})
		if os.rename(exe, old) != nil || os.rename(tmp, exe) != nil {
			os.rename(old, exe)
			errorf("cannot replace %s", exe)
			return 1
		}
	} else {
		if err := os.rename(tmp, exe); err != nil {
			errorf("cannot replace %s: %v", exe, err)
			hintf("%s is not writable; re-run the installer or use sudo", parent_dir(exe))
			return 1
		}
	}
	status("Upgraded", "opm %s -> %s (%s)", current, tag, exe)
	return 0
}
