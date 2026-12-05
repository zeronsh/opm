#+build windows
package opm

import "core:os"
import "core:strings"
import win "core:sys/windows"

File_Lock :: struct {
	f: ^os.File,
}

file_lock :: proc(path: string, shared := false) -> (File_Lock, bool) {
	f, err := os.open(path, {.Read, .Write, .Create})
	if err != nil {
		errorf("cannot open lock file %s: %v", path, err)
		return {}, false
	}
	ov: win.OVERLAPPED
	if !win.LockFileEx(win.HANDLE(os.fd(f)), shared ? 0 : win.LOCKFILE_EXCLUSIVE_LOCK, 0, max(u32), max(u32), &ov) {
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

// create_junction creates a directory junction (mount point) at `link`
// pointing to the absolute directory `target`. Junctions need no special
// privileges, and creating them directly (rather than via `cmd /c mklink`)
// means no path is ever interpreted by a shell.
create_junction :: proc(target, link: string) -> bool {
	abs_target := absolute(target)
	substitute := win.utf8_to_utf16(strings.concatenate({"\\??\\", abs_target}, context.temp_allocator))
	print_name := win.utf8_to_utf16(abs_target)
	link_w := win.utf8_to_wstring(link)
	if !win.CreateDirectoryW(link_w, nil) do return false

	sub_bytes := len(substitute) * 2
	print_bytes := len(print_name) * 2
	// MOUNT_POINT_REPARSE_BUFFER: 4 WORD offsets/lengths + both names, each
	// NUL-terminated.
	data_len := 8 + sub_bytes + 2 + print_bytes + 2
	buf := make([]u8, 8 + data_len, context.temp_allocator)
	put_u32 :: proc(b: []u8, off: int, v: u32) {b[off] = u8(v); b[off + 1] = u8(v >> 8); b[off + 2] = u8(v >> 16); b[off + 3] = u8(v >> 24)}
	put_u16 :: proc(b: []u8, off: int, v: u16) {b[off] = u8(v); b[off + 1] = u8(v >> 8)}
	put_u32(buf, 0, u32(win.IO_REPARSE_TAG_MOUNT_POINT))
	put_u16(buf, 4, u16(data_len))
	put_u16(buf, 8, 0) // SubstituteNameOffset
	put_u16(buf, 10, u16(sub_bytes))
	put_u16(buf, 12, u16(sub_bytes + 2)) // PrintNameOffset
	put_u16(buf, 14, u16(print_bytes))
	off := 16
	for c in substitute {put_u16(buf, off, c); off += 2}
	off += 2
	for c in print_name {put_u16(buf, off, c); off += 2}

	h := win.CreateFileW(link_w, win.GENERIC_WRITE, 0, nil, win.OPEN_EXISTING, win.FILE_FLAG_BACKUP_SEMANTICS | win.FILE_FLAG_OPEN_REPARSE_POINT, nil)
	if h == win.INVALID_HANDLE_VALUE {
		win.RemoveDirectoryW(link_w)
		return false
	}
	returned: win.DWORD
	ok := win.DeviceIoControl(h, win.FSCTL_SET_REPARSE_POINT, raw_data(buf), win.DWORD(len(buf)), nil, 0, &returned, nil)
	win.CloseHandle(h)
	if !ok {
		win.RemoveDirectoryW(link_w)
		return false
	}
	return true
}
