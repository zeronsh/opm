#+build !windows
package opm

import "core:os"
import "core:strings"
import "core:sys/posix"

// Advisory cross-process lock (fcntl), released automatically if the process
// dies, so there are no stale lock files to clean up.
File_Lock :: struct {
	f: ^os.File,
}

file_lock :: proc(path: string, shared := false) -> (File_Lock, bool) {
	f, err := os.open(path, {.Read, .Write, .Create}, os.Permissions_Read_All + {.Write_User})
	if err != nil {
		errorf("cannot open lock file %s: %v", path, err)
		return {}, false
	}
	fl := posix.flock {
		l_type   = shared ? .RDLCK : .WRLCK,
		l_whence = c_short(posix.SEEK_SET),
	}
	for {
		if posix.fcntl(posix.FD(os.fd(f)), .SETLKW, &fl) == 0 do break
		if posix.errno() == .EINTR do continue
		errorf("cannot lock %s", path)
		os.close(f)
		return {}, false
	}
	return {f}, true
}

file_unlock :: proc(l: ^File_Lock) {
	if l.f == nil do return
	fl := posix.flock {
		l_type   = .UNLCK,
		l_whence = c_short(posix.SEEK_SET),
	}
	posix.fcntl(posix.FD(os.fd(l.f)), .SETLK, &fl)
	os.close(l.f)
	l.f = nil
}

@(private = "file")
c_short :: proc(v: $T) -> i16 {return i16(v)}

// exec_replace replaces the current process (no fork, no wait): this is what
// keeps warm `opm build` overhead to a couple of syscalls.
exec_replace :: proc(argv: []string) -> int {
	cargs := make([]cstring, len(argv) + 1)
	for a, i in argv do cargs[i] = strings.clone_to_cstring(a)
	cargs[len(argv)] = nil
	posix.execvp(cargs[0], raw_data(cargs))
	errorf("cannot execute %s: %s", argv[0], posix.strerror(posix.errno()))
	return 127
}
