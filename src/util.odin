package opm

import "core:crypto/sha2"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// ---------------------------------------------------------------------------
// Output
// ---------------------------------------------------------------------------

g_quiet:   bool
g_verbose: bool
g_color:   bool
g_out_mu:  sync.Mutex

init_output :: proc() {
	_, no_color := os.lookup_env("NO_COLOR", context.temp_allocator)
	g_color = !no_color && os.is_tty(os.stderr)
}

// status prints a cargo-style progress line: right-aligned verb + message.
status :: proc(verb: string, format: string, args: ..any) {
	if g_quiet do return
	msg := fmt.tprintf(format, ..args)
	sync.guard(&g_out_mu)
	if g_color {
		fmt.eprintf("\x1b[1;32m%12s\x1b[0m %s\n", verb, msg)
	} else {
		fmt.eprintf("%12s %s\n", verb, msg)
	}
}

verbose :: proc(format: string, args: ..any) {
	if !g_verbose do return
	msg := fmt.tprintf(format, ..args)
	sync.guard(&g_out_mu)
	fmt.eprintf("%12s %s\n", "debug", msg)
}

errorf :: proc(format: string, args: ..any) {
	msg := fmt.tprintf(format, ..args)
	sync.guard(&g_out_mu)
	if g_color {
		fmt.eprintf("\x1b[1;31merror\x1b[0m: %s\n", msg)
	} else {
		fmt.eprintf("error: %s\n", msg)
	}
}

warnf :: proc(format: string, args: ..any) {
	msg := fmt.tprintf(format, ..args)
	sync.guard(&g_out_mu)
	if g_color {
		fmt.eprintf("\x1b[1;33mwarning\x1b[0m: %s\n", msg)
	} else {
		fmt.eprintf("warning: %s\n", msg)
	}
}

hintf :: proc(format: string, args: ..any) {
	msg := fmt.tprintf(format, ..args)
	sync.guard(&g_out_mu)
	if g_color {
		fmt.eprintf("\x1b[1;36mhint\x1b[0m: %s\n", msg)
	} else {
		fmt.eprintf("hint: %s\n", msg)
	}
}

short_commit :: proc(c: string) -> string {
	return c[:min(len(c), 10)]
}

// ---------------------------------------------------------------------------
// Hashing
// ---------------------------------------------------------------------------

sha256_hex :: proc(data: []byte, allocator := context.allocator) -> string {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sum: [32]byte
	sha2.final(&ctx, sum[:])
	return string(hex.encode(sum[:], allocator))
}

sha256_hex_string :: proc(s: string, allocator := context.allocator) -> string {
	return sha256_hex(transmute([]byte)s, allocator)
}

// ---------------------------------------------------------------------------
// Paths
// ---------------------------------------------------------------------------

SEP :: "\\" when ODIN_OS == .Windows else "/"
DEV_NULL :: "NUL" when ODIN_OS == .Windows else "/dev/null"
LIST_SEP :: ";" when ODIN_OS == .Windows else ":"

join :: proc(parts: ..string) -> string {
	p, _ := os.join_path(parts, context.allocator)
	return p
}

clean :: proc(p: string) -> string {
	c, _ := os.clean_path(p, context.allocator)
	return c
}

absolute :: proc(p: string) -> string {
	a, err := os.get_absolute_path(p, context.allocator)
	if err != nil do return clean(p)
	return clean(a)
}

to_slash :: proc(p: string) -> string {
	when ODIN_OS == .Windows {
		s, _ := strings.replace_all(p, "\\", "/")
		return s
	} else {
		return p
	}
}

from_slash :: proc(p: string) -> string {
	when ODIN_OS == .Windows {
		s, _ := strings.replace_all(p, "/", "\\")
		return s
	} else {
		return p
	}
}

parent_dir :: proc(p: string) -> string {
	return os.dir(p)
}

// relative_to returns target relative to base using forward slashes (for files
// that are committed, like odin.lock).
relative_to :: proc(base, target: string) -> string {
	r, err := os.get_relative_path(base, target, context.allocator)
	if err != nil do return to_slash(target)
	return to_slash(r)
}

// is_safe_relpath validates a relative path coming from an untrusted manifest:
// no absolute paths, no drive letters, no '..' segments, no empty segments.
is_safe_relpath :: proc(p: string, allow_empty := false) -> bool {
	if p == "" do return allow_empty
	if strings.has_prefix(p, "/") || strings.has_prefix(p, "\\") do return false
	if len(p) >= 2 && p[1] == ':' do return false
	if strings.contains_rune(p, 0) do return false
	parts := strings.split(to_slash(p), "/", context.temp_allocator)
	for seg in parts {
		if seg == "" || seg == ".." do return false
		if strings.contains(seg, "\\") do return false
	}
	return true
}

// is_valid_module_path checks a canonical module path like github.com/a/b.
// Module paths become directories under .opm/pkg, so they must be strictly
// well-formed.
is_valid_module_path :: proc(m: string) -> bool {
	if m == "" || len(m) > 512 do return false
	parts := strings.split(m, "/", context.temp_allocator)
	for seg in parts {
		if seg == "" || seg == "." || seg == ".." do return false
		if seg[0] == '.' do return false
		for c in transmute([]byte)seg {
			switch c {
			case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '.', '-', '_', '~', '+':
			case:
				return false
			}
		}
		if is_windows_reserved(seg) do return false
	}
	return true
}

// is_windows_reserved reports device names that cannot be used as file names
// on Windows. Checked on every platform so that a lockfile created on macOS or
// Linux never fails to install on Windows.
is_windows_reserved :: proc(name: string) -> bool {
	base := name
	if i := strings.index_byte(base, '.'); i >= 0 do base = base[:i]
	base = strings.to_upper(strings.trim_right(base, " "), context.temp_allocator)
	switch base {
	case "CON", "PRN", "AUX", "NUL":
		return true
	}
	if len(base) == 4 && (strings.has_prefix(base, "COM") || strings.has_prefix(base, "LPT")) && base[3] >= '1' && base[3] <= '9' {
		return true
	}
	return false
}

is_identifier :: proc(s: string) -> bool {
	if s == "" do return false
	for c, i in transmute([]byte)s {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '_':
		case '0' ..= '9':
			if i == 0 do return false
		case:
			return false
		}
	}
	return true
}

// sanitize_identifier turns "zeron-state-protocol" into "zeron_state_protocol".
sanitize_identifier :: proc(s: string) -> string {
	b := strings.builder_make()
	for c, i in transmute([]byte)s {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '_':
			strings.write_byte(&b, c)
		case '0' ..= '9':
			if i == 0 do strings.write_byte(&b, '_')
			strings.write_byte(&b, c)
		case:
			strings.write_byte(&b, '_')
		}
	}
	r := strings.to_string(b)
	if r == "" do return "dep"
	return r
}

// ---------------------------------------------------------------------------
// Filesystem
// ---------------------------------------------------------------------------

file_exists :: proc(p: string) -> bool {
	return os.exists(p)
}

dir_exists :: proc(p: string) -> bool {
	return os.is_directory(p)
}

// Fingerprints (size + mtime) of every input file are captured *before* the
// file is read, so the warm-build state can never pair a newer mtime with an
// older resolution (an edit during a sync is picked up by the next build).
g_fp_mu: sync.Mutex
g_fingerprints: map[string]string

fingerprint_now :: proc(path: string, allocator := context.allocator) -> string {
	fi, err := os.stat(path, context.temp_allocator)
	if err != nil do return fmt.aprintf("-1\t0", allocator = allocator)
	size := fi.type == .Directory ? i64(0) : fi.size
	return fmt.aprintf("%d\t%d", size, time.time_to_unix_nano(fi.modification_time), allocator = allocator)
}

record_fingerprint :: proc(path: string) {
	sync.guard(&g_fp_mu)
	if path in g_fingerprints do return
	g_fingerprints[strings.clone(path)] = fingerprint_now(path)
}

forget_fingerprint :: proc(path: string) {
	sync.guard(&g_fp_mu)
	delete_key(&g_fingerprints, path)
}

recorded_fingerprint :: proc(path: string) -> string {
	sync.guard(&g_fp_mu)
	if fp, ok := g_fingerprints[path]; ok do return fp
	return fingerprint_now(path)
}

read_file :: proc(p: string) -> (string, bool) {
	record_fingerprint(p)
	data, err := os.read_entire_file(p, context.allocator)
	if err != nil do return "", false
	return string(data), true
}

random_suffix :: proc() -> string {
	@(static) counter: int
	n := sync.atomic_add(&counter, 1)
	t := time.now()
	return fmt.aprintf("%d-%x-%d", os.get_pid(), time.time_to_unix_nano(t), n)
}

// rename_dir renames a directory. On Windows a rename fails while any handle
// inside is open (antivirus scanners, indexers, a child process that briefly
// inherited a handle), so retry for a short while before giving up. It does
// not retry when the destination already exists.
rename_dir :: proc(from, to: string) -> bool {
	for attempt in 0 ..< 20 {
		if os.rename(from, to) == nil do return true
		when ODIN_OS != .Windows do return false
		if file_exists(to) do return false
		time.sleep(time.Duration(25 * (attempt + 1)) * time.Millisecond)
	}
	return false
}

// write_file_atomic writes via a temp file + rename, so readers never see a
// partially written file.
write_file_atomic :: proc(p: string, data: string) -> bool {
	forget_fingerprint(p)
	tmp := fmt.tprintf("%s.tmp-%s", p, random_suffix())
	if err := os.write_entire_file(tmp, data); err != nil {
		errorf("cannot write %s: %v", tmp, err)
		return false
	}
	if err := os.rename(tmp, p); err != nil {
		// Windows cannot rename over an existing file with every API; retry.
		os.remove(p)
		if err2 := os.rename(tmp, p); err2 != nil {
			os.remove(tmp)
			errorf("cannot write %s: %v", p, err2)
			return false
		}
	}
	return true
}

// write_file_if_changed avoids touching mtimes (and therefore invalidating
// fingerprints) when content is unchanged.
write_file_if_changed :: proc(p: string, data: string) -> bool {
	if old, ok := read_file(p); ok && old == data do return true
	return write_file_atomic(p, data)
}

is_link :: proc(p: string) -> bool {
	fi, err := os.stat_do_not_follow_links(p, context.temp_allocator)
	if err != nil do return false
	when ODIN_OS == .Windows {
		// Junctions are reported as symlinks or as reparse-point directories.
		return fi.type == .Symlink
	} else {
		return fi.type == .Symlink
	}
}

// safe_remove_all removes a directory tree without ever following symlinks
// or junctions (which point into the shared cache).
safe_remove_all :: proc(p: string) -> bool {
	fi, err := os.stat_do_not_follow_links(p, context.temp_allocator)
	if err != nil do return true
	if fi.type == .Symlink {
		return remove_link(p)
	}
	if fi.type != .Directory {
		if os.remove(p) != nil {
			os.change_mode(p, os.Permissions_Default_File)
			return os.remove(p) == nil
		}
		return true
	}
	entries, rerr := os.read_all_directory_by_path(p, context.allocator)
	if rerr != nil do return false
	ok := true
	for e in entries {
		child := join(p, e.name)
		if !safe_remove_all(child) do ok = false
	}
	os.file_info_slice_delete(entries, context.allocator)
	os.change_mode(p, os.Permissions_Default_Directory)
	if os.remove(p) != nil do ok = false
	return ok
}

remove_link :: proc(p: string) -> bool {
	return os.remove(p) == nil
}

// make_dir_link creates a directory link at `link` pointing to `target`.
// POSIX: symlink. Windows: symlink when permitted (developer mode),
// otherwise a directory junction (no privileges required).
make_dir_link :: proc(target, link: string) -> bool {
	when ODIN_OS == .Windows {
		return create_junction(target, link)
	} else {
		return os.symlink(target, link) == nil
	}
}

copy_tree :: proc(src, dst: string) -> bool {
	if err := os.make_directory_all(dst); err != nil && !dir_exists(dst) do return false
	entries, err := os.read_all_directory_by_path(src, context.allocator)
	if err != nil do return false
	for e in entries {
		s := join(src, e.name)
		d := join(dst, e.name)
		#partial switch e.type {
		case .Directory:
			if !copy_tree(s, d) do return false
		case .Regular:
			data, rerr := os.read_entire_file(s, context.allocator)
			if rerr != nil do return false
			if os.write_entire_file(d, data) != nil do return false
			delete(data)
			when ODIN_OS != .Windows {
				if .Execute_User in e.mode {
					os.change_mode(d, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
				}
			}
		}
	}
	return true
}

// ---------------------------------------------------------------------------
// Content hashing of directory trees
// ---------------------------------------------------------------------------

// hash_tree computes the content hash of a package snapshot. It is defined
// purely over (relative path, file bytes) of regular files, sorted by path,
// so it is identical on every platform and independent of git.
hash_tree :: proc(root: string) -> (string, bool) {
	files: [dynamic]string
	if !collect_files(root, "", &files) do return "", false
	slice.sort(files[:])

	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	header := "opm-tree-v1\n"
	sha2.update(&ctx, transmute([]byte)header)
	for rel in files {
		data, err := os.read_entire_file(join(root, from_slash(rel)), context.allocator)
		if err != nil do return "", false
		line := fmt.tprintf("%s\x00%d\x00", rel, len(data))
		sha2.update(&ctx, transmute([]byte)line)
		sha2.update(&ctx, data)
		delete(data)
	}
	sum: [32]byte
	sha2.final(&ctx, sum[:])
	return fmt.aprintf("sha256-%s", string(hex.encode(sum[:], context.temp_allocator))), true
}

@(private = "file")
collect_files :: proc(root, rel: string, out: ^[dynamic]string) -> bool {
	dir := rel == "" ? root : join(root, from_slash(rel))
	entries, err := os.read_all_directory_by_path(dir, context.allocator)
	if err != nil do return false
	for e in entries {
		child := rel == "" ? strings.clone(e.name) : fmt.aprintf("%s/%s", rel, e.name)
		#partial switch e.type {
		case .Directory:
			if !collect_files(root, child, out) do return false
		case .Regular:
			append(out, child)
		case:
		// Snapshots never contain symlinks or special files.
		}
	}
	os.file_info_slice_delete(entries, context.allocator)
	return true
}

// ---------------------------------------------------------------------------
// Processes
// ---------------------------------------------------------------------------

Cmd_Result :: struct {
	code:   int,
	stdout: string,
	stderr: string,
}

g_git_env: []string

// run_cmd runs a command. With capture=true, stdout/stderr are captured;
// otherwise they are inherited.
run_cmd :: proc(cmd: []string, capture := true, dir := "", env: []string = nil, stdin: ^os.File = nil) -> (res: Cmd_Result, ok: bool) {
	if capture {
		state, out, errb, err := os.process_exec(
			{command = cmd, working_dir = dir, env = env, stdin = stdin},
			context.allocator,
		)
		if err != nil {
			res.stderr = fmt.aprintf("failed to start %s: %v", cmd[0], err)
			res.code = -1
			return res, false
		}
		res.code = state.exit_code
		res.stdout = string(out)
		res.stderr = string(errb)
		return res, true
	}
	p, err := os.process_start({command = cmd, working_dir = dir, env = env, stdin = os.stdin, stdout = os.stdout, stderr = os.stderr})
	if err != nil {
		res.code = -1
		res.stderr = fmt.aprintf("failed to start %s: %v", cmd[0], err)
		return res, false
	}
	state, werr := os.process_wait(p)
	if werr != nil {
		res.code = -1
		return res, false
	}
	res.code = state.exit_code
	return res, true
}

// ---------------------------------------------------------------------------
// Parallel map over a slice with a bounded number of worker threads.
// ---------------------------------------------------------------------------

Parallel_Job :: struct($T: typeid) {
	items:  []T,
	next:   int,
	fn:     proc(item: ^T),
}

parallel_for :: proc(items: []$T, fn: proc(item: ^T), max_workers := 8) {
	if len(items) == 0 do return
	if len(items) == 1 {
		fn(&items[0])
		return
	}
	job := Parallel_Job(T){items = items, fn = fn}
	worker :: proc(job: ^Parallel_Job(T)) {
		for {
			i := sync.atomic_add(&job.next, 1)
			if i >= len(job.items) do break
			job.fn(&job.items[i])
			free_all(context.temp_allocator)
		}
	}
	n := min(len(items), max(1, max_workers))
	threads := make([]^thread.Thread, n, context.temp_allocator)
	for i in 0 ..< n {
		// Each worker gets a fresh default context: the heap allocator is
		// thread-safe, and every thread gets its own temp allocator. Anything
		// stored into `items` must therefore use context.allocator.
		threads[i] = thread.create_and_start_with_poly_data(&job, worker)
	}
	for t in threads {
		thread.join(t)
		thread.destroy(t)
	}
}
