package opm

// The warm path for `opm build|run|test|check`.
//
// It reads .opm/state (written by the slow path), validates the recorded
// fingerprints (size + mtime of odin.toml, odin.lock, links, member and path
// manifests) and the existence of every linked source directory and of the
// pinned compiler, then exec()s the compiler.
//
// The state decides which executable runs, so it is only trusted if it
// carries this user's secret state key (<cache>/state-key): a .opm/state
// committed to a repository can never be used. No TOML parsing, no hashing, no git, no network.

import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

State_Pkg :: struct {
	dir:   string,
	src:   string,
	name:  string,
	flags: [dynamic]string,
}

State :: struct {
	root: string,
	odin: string, // pinned compiler ("" = odin from PATH)
	odin_root: string,
	cols: [dynamic]string, // "-collection:name=path"
	pkgs: [dynamic]State_Pkg,
}

// fast_prepare returns the compiler argv when the cached state is valid.
fast_prepare :: proc(cmd: string, args: []string) -> (argv: []string, ok: bool) {
	cwd, err := os.get_working_directory(context.allocator)
	if err != nil do return nil, false
	pkg_dir := ""
	d := cwd
	for {
		if pkg_dir == "" && os.exists(join(d, MANIFEST_FILE)) do pkg_dir = d
		if pkg_dir != "" {
			data, rerr := os.read_entire_file(join(d, OPM_DIR, "state"), context.allocator)
			if rerr == nil {
				st, sok := parse_state(string(data), d)
				if !sok do return nil, false
				for &p in st.pkgs {
					if p.dir == pkg_dir do return build_argv(&st, &p, cmd, args), true
				}
				return nil, false
			}
		}
		up := parent_dir(d)
		if up == d || up == "" do return nil, false
		d = up
	}
}

@(private = "file")
parse_state :: proc(text: string, dir: string) -> (st: State, ok: bool) {
	rest := text
	first := true
	root := cache_root()
	keyed := false
	for line in strings.split_lines_iterator(&rest) {
		if first {
			if line != STATE_MAGIC do return st, false
			first = false
			continue
		}
		if line == "" do continue
		tab := strings.index_byte(line, '\t')
		if tab < 0 do return st, false
		tag, val := line[:tab], line[tab + 1:]
		switch tag {
		case "root":
			if val != dir do return st, false
			st.root = val
		case "f":
			parts := strings.split_n(val, "\t", 3, context.temp_allocator)
			if len(parts) != 3 do return st, false
			size, _ := strconv.parse_i64(parts[0])
			mtime, _ := strconv.parse_i64(parts[1])
			fi, ferr := os.stat(parts[2], context.temp_allocator)
			if ferr != nil {
				if size != -1 do return st, false
				continue
			}
			cur_size := fi.type == .Directory ? i64(0) : fi.size
			if size != cur_size || mtime != time.time_to_unix_nano(fi.modification_time) do return st, false
		case "e":
			if !os.exists(val) do return st, false
		case "c":
			sep := strings.index_byte(val, '\t')
			if sep < 0 do return st, false
			append(&st.cols, strings.concatenate({"-collection:", val[:sep], "=", val[sep + 1:]}))
		case "p":
			parts := strings.split(val, "\t")
			if len(parts) < 3 do return st, false
			p := State_Pkg{dir = parts[0], src = parts[1], name = parts[2]}
			for f in parts[3:] do append(&p.flags, f)
			append(&st.pkgs, p)
		case "t":
			sep := strings.index_byte(val, '\t')
			if sep < 0 do return st, false
			st.odin, st.odin_root = val[:sep], val[sep + 1:]
			// A pinned compiler always lives in this cache's toolchain store.
			if !strings.has_prefix(st.odin, join(root, "toolchains")) || strings.contains(st.odin, "..") do return st, false
		case "cache":
			if val != root do return st, false
		case "key":
			key, kok := read_state_key(root)
			if !kok || len(val) != len(key) || !constant_time_equal(val, key) do return st, false
			keyed = true
		}
	}
	return st, !first && keyed && st.root != ""
}

// compiler_path: $ODIN overrides everything (including a pinned toolchain).
compiler_path :: proc(pinned := "") -> string {
	if v, ok := os.lookup_env("ODIN", context.allocator); ok && v != "" do return v
	return pinned != "" ? pinned : "odin"
}

@(private = "file")
build_argv :: proc(st: ^State, p: ^State_Pkg, cmd: string, args: []string) -> []string {
	argv: [dynamic]string
	odin := compiler_path(st.odin)
	// A pinned compiler always uses its own base/core/vendor.
	if odin == st.odin && st.odin_root != "" do os.set_env("ODIN_ROOT", st.odin_root)
	append(&argv, odin, cmd)
	rest := args
	target := ""
	if len(rest) > 0 && !strings.has_prefix(rest[0], "-") {
		target = rest[0]
		rest = rest[1:]
	}
	defaulted := target == ""
	if defaulted do target = p.src != "" ? p.src : "."
	append(&argv, target)
	append(&argv, ..st.cols[:])
	append(&argv, ..p.flags[:])
	if defaulted && p.src != "" && (cmd == "build" || cmd == "run") {
		has_out := false
		for a in rest {
			if a == "--" do break
			if strings.has_prefix(a, "-out:") do has_out = true
		}
		if !has_out {
			when ODIN_OS == .Windows {
				append(&argv, strings.concatenate({"-out:", p.name, ".exe"}))
			} else {
				append(&argv, strings.concatenate({"-out:", p.name}))
			}
		}
	}
	append(&argv, ..rest)
	return argv[:]
}
