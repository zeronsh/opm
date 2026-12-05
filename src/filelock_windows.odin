#+build windows
package opm

import "core:os"
import win "core:sys/windows"

File_Lock :: struct {
	f: ^os.File,
}

file_lock :: proc(path: string) -> (File_Lock, bool) {
	f, err := os.open(path, {.Read, .Write, .Create})
	if err != nil {
		errorf("cannot open lock file %s: %v", path, err)
		return {}, false
	}
	ov: win.OVERLAPPED
	if !win.LockFileEx(win.HANDLE(os.fd(f)), win.LOCKFILE_EXCLUSIVE_LOCK, 0, max(u32), max(u32), &ov) {
		errorf("cannot lock %s", path)
		os.close(f)
		return {}, false
	}
	return {f}, true
}

file_unlock :: proc(l: ^File_Lock) {
	if l.f == nil do return
	ov: win.OVERLAPPED
	win.UnlockFileEx(win.HANDLE(os.fd(l.f)), 0, max(u32), max(u32), &ov)
	os.close(l.f)
	l.f = nil
}

// Windows has no exec(): spawn the compiler with inherited stdio and forward
// its exit code.
exec_replace :: proc(argv: []string) -> int {
	res, ok := run_cmd(argv, capture = false)
	if !ok {
		errorf("cannot execute %s", argv[0])
		return 127
	}
	return res.code
}
