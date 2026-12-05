package opm

// HTTP downloads go through the system `curl` (shipped with macOS, Windows
// 10+ and virtually every Linux distribution), so opm needs no TLS stack of
// its own. https URLs may only redirect to https.

import "core:os"
import "core:strings"

curl_base :: proc(url: string, silent := true, fail := true) -> [dynamic]string {
	cmd: [dynamic]string
	append(&cmd, "curl", "--show-error", "--location", "--retry", "2")
	if fail do append(&cmd, "--fail")
	append(&cmd, silent ? "--silent" : "--progress-bar")
	if strings.has_prefix(url, "https://") do append(&cmd, "--proto", "=https", "--proto-redir", "=https", "--tlsv1.2")
	return cmd
}

// curl runs curl with extra `args` for `url` and captures its output. ok is false if curl could not be started or failed.
curl :: proc(url: string, args: ..string) -> (Cmd_Result, bool) {
	cmd := curl_base(url)
	append(&cmd, ..args)
	append(&cmd, url)
	res, started := run_cmd(cmd[:], capture = true)
	if !started {
		res.stderr = "curl is required but could not be run"
		return res, false
	}
	return res, res.code == 0
}

// curl_download saves `url` to `dest`, with a progress bar on interactive
// terminals.
curl_download :: proc(url, dest: string) -> bool {
	progress := !g_quiet && os.is_tty(os.stderr)
	cmd := curl_base(url, silent = !progress)
	append(&cmd, "--output", dest, url)
	res, started := run_cmd(cmd[:], capture = !progress)
	if !started {
		errorf("curl is required to download %s but could not be run", url)
		return false
	}
	if res.code != 0 {
		errorf("download failed: %s%s", url, res.stderr != "" ? strings.concatenate({"\n    ", strings.trim_space(res.stderr)}) : "")
		return false
	}
	return true
}
