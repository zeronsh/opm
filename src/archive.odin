package opm

// Safe extraction of .tar.gz and .zip archives (compiler distributions).
//
// The archive is untrusted input even after its checksum is verified (the
// checksum only proves it is the artifact the lockfile pinned), so:
//   - every entry name must be a clean relative path: no absolute paths,
//     drive letters, `..` segments, NUL bytes or (on Windows) reserved names;
//   - only regular files, directories and symlinks are created; device files,
//     FIFOs and similar entries are rejected;
//   - symlinks are created after every regular file has been written, so no
//     write can ever go through a link, and a link target must be relative
//     and free of `..` (it cannot point outside the extracted tree, not even
//     through a chain of links); on Windows links are materialised as copies;
//   - hard links may only refer to a file extracted earlier from the archive.
//
// Decompression uses core:compress (no external tar/unzip is run). The
// gzip/zlib entry points are used because they exist in every recent Odin
// release; the newer core:compress/deflate API changed between releases.

import "core:bytes"
import "core:compress/gzip"
import "core:compress/zlib"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:strconv"
import "core:strings"

// Upper bounds for decompressed data (compiler distributions are a few
// hundred MiB), so a forged size field cannot exhaust memory.
MAX_ENTRY_SIZE :: 1 << 31

@(private = "file")
Pending_Link :: struct {
	path:   string, // relative path of the link
	target: string, // link target as stored in the archive
}

@(private = "file")
Extractor :: struct {
	dest:  string,
	files: map[string]bool, // regular files written so far (relative paths)
	links: [dynamic]Pending_Link,
	count: int,
}

// extract_archive extracts a .tar.gz / .tgz / .tar / .zip (detected by
// content) into `dest`, which must not exist yet.
extract_archive :: proc(data: []u8, dest: string, label: string) -> bool {
	if err := os.make_directory_all(dest); err != nil {
		errorf("cannot create %s: %v", dest, err)
		return false
	}
	x := Extractor{dest = dest}
	ok: bool
	switch {
	case len(data) >= 4 && data[0] == 'P' && data[1] == 'K' && (data[2] == 3 || data[2] == 5):
		ok = extract_zip(&x, data, label)
	case len(data) >= 2 && data[0] == 0x1f && data[1] == 0x8b:
		out: bytes.Buffer
		if err := gzip.load_from_bytes(data, &out); err != nil {
			errorf("%s: cannot decompress: %v", label, err)
			return false
		}
		ok = extract_tar(&x, out.buf[:], label)
		bytes.buffer_destroy(&out)
	case len(data) >= 263 && string(data[257:262]) == "ustar":
		ok = extract_tar(&x, data, label)
	case:
		errorf("%s: unsupported archive format (expected .tar.gz or .zip)", label)
		return false
	}
	if !ok do return false
	if x.count == 0 {
		errorf("%s: archive is empty", label)
		return false
	}
	return create_links(&x, label)
}

// archive_entry_path validates an entry name and returns it as a clean
// relative path with forward slashes ("" for the archive root itself).
archive_entry_path :: proc(name: string) -> (string, bool) {
	n := name
	for strings.has_prefix(n, "./") do n = n[2:]
	n = strings.trim_right(n, "/")
	if n == "" || n == "." do return "", true
	if !is_safe_relpath(n) do return "", false
	out: [dynamic]string
	for seg in strings.split(n, "/", context.temp_allocator) {
		if seg == "." do continue
		when ODIN_OS == .Windows {
			if is_windows_reserved(seg) || strings.contains_any(seg, "<>:\"|?*") || strings.has_suffix(seg, ".") || strings.has_suffix(seg, " ") do return "", false
		}
		append(&out, seg)
	}
	if len(out) == 0 do return "", true
	return strings.join(out[:], "/"), true
}

// macOS metadata that archivers add next to real files (AppleDouble "._x"
// entries from bsdtar, __MACOSX/ from Finder's zip): not part of the content.
@(private = "file")
is_macos_metadata :: proc(rel: string, body: []u8) -> bool {
	if rel == "__MACOSX" || strings.has_prefix(rel, "__MACOSX/") do return true
	base := rel[strings.last_index_byte(rel, '/') + 1:]
	return strings.has_prefix(base, "._") && len(body) >= 4 && body[0] == 0 && body[1] == 5 && body[2] == 0x16 && body[3] == 7
}

@(private = "file")
bad_entry :: proc(label, name: string) -> bool {
	errorf("%s: refusing unsafe archive entry %q", label, name)
	return false
}

@(private = "file")
write_entry :: proc(x: ^Extractor, rel: string, body: []u8, executable: bool, label: string) -> bool {
	path := join(x.dest, from_slash(rel))
	if dir_exists(path) {
		errorf("%s: entry %q conflicts with a directory", label, rel)
		return false
	}
	os.make_directory_all(parent_dir(path))
	if err := os.write_entire_file(path, body); err != nil {
		errorf("%s: cannot write %s: %v", label, path, err)
		return false
	}
	when ODIN_OS != .Windows {
		if executable {
			os.change_mode(path, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
		} else {
			os.change_mode(path, os.Permissions_Read_All + {.Write_User})
		}
	}
	x.files[strings.clone(rel)] = true
	x.count += 1
	return true
}

@(private = "file")
make_dir_entry :: proc(x: ^Extractor, rel: string, label: string) -> bool {
	path := join(x.dest, from_slash(rel))
	if file_exists(path) && !dir_exists(path) {
		errorf("%s: directory entry %q conflicts with a file", label, rel)
		return false
	}
	if err := os.make_directory_all(path); err != nil && !dir_exists(path) {
		errorf("%s: cannot create %s: %v", label, path, err)
		return false
	}
	x.count += 1
	return true
}

@(private = "file")
add_link :: proc(x: ^Extractor, rel, target, label: string) -> bool {
	t := target
	if t == "" || strings.has_prefix(t, "/") || strings.contains_any(t, "\\\x00") || (len(t) >= 2 && t[1] == ':') {
		errorf("%s: refusing symlink %q -> %q (target must be a relative path inside the archive)", label, rel, target)
		return false
	}
	for seg in strings.split(t, "/", context.temp_allocator) {
		if seg == ".." {
			errorf("%s: refusing symlink %q -> %q (target must not contain ..)", label, rel, target)
			return false
		}
	}
	append(&x.links, Pending_Link{strings.clone(rel), strings.clone(t)})
	x.count += 1
	return true
}

@(private = "file")
create_links :: proc(x: ^Extractor, label: string) -> bool {
	for l in x.links {
		path := join(x.dest, from_slash(l.path))
		if file_exists(path) || is_link(path) {
			errorf("%s: symlink %q conflicts with another entry", label, l.path)
			return false
		}
		os.make_directory_all(parent_dir(path))
		when ODIN_OS == .Windows {
			// Symlinks need privileges on Windows: copy the target instead.
			dir := parent_dir(l.path)
			target_rel := clean(dir == "" || dir == "." ? l.target : fmt.tprintf("%s/%s", dir, l.target))
			target_rel = to_slash(target_rel)
			if !x.files[target_rel] {
				errorf("%s: symlink %q -> %q does not point to a file in the archive", label, l.path, l.target)
				return false
			}
			data, err := os.read_entire_file(join(x.dest, from_slash(target_rel)), context.allocator)
			if err != nil || os.write_entire_file(path, data) != nil {
				errorf("%s: cannot materialise symlink %q", label, l.path)
				return false
			}
			delete(data)
		} else {
			if err := os.symlink(l.target, path); err != nil {
				errorf("%s: cannot create symlink %s: %v", label, path, err)
				return false
			}
		}
	}
	return true
}

// --- tar ------------------------------------------------------------------------

@(private = "file")
tar_cstr :: proc(b: []u8) -> string {
	n := 0
	for n < len(b) && b[n] != 0 do n += 1
	return string(b[:n])
}

@(private = "file")
tar_number :: proc(b: []u8) -> (i64, bool) {
	if len(b) > 0 && b[0] & 0x80 != 0 {
		// GNU base-256 encoding.
		v: i64 = i64(b[0] & 0x7f)
		for c in b[1:] {
			if v > (max(i64) >> 8) do return 0, false
			v = v << 8 | i64(c)
		}
		return v, true
	}
	s := strings.trim(tar_cstr(b), " \x00")
	if s == "" do return 0, true
	v, ok := strconv.parse_i64_of_base(s, 8)
	return v, ok && v >= 0
}

@(private = "file")
extract_tar :: proc(x: ^Extractor, data: []u8, label: string) -> bool {
	off := 0
	long_name, long_link: string
	pax_path, pax_link: string
	for off + 512 <= len(data) {
		h := data[off:off + 512]
		zero := true
		for c in h do if c != 0 {zero = false; break}
		if zero do break

		// Header checksum: sum of all bytes with the checksum field as spaces.
		want, cok := tar_number(h[148:156])
		sum: i64
		for c, i in h do sum += (i >= 148 && i < 156) ? 32 : i64(c)
		if !cok || sum != want {
			errorf("%s: corrupt tar header at offset %d", label, off)
			return false
		}
		size, sok := tar_number(h[124:136])
		mode, _ := tar_number(h[100:108])
		if !sok || size > i64(len(data) - off - 512) {
			errorf("%s: truncated tar entry at offset %d", label, off)
			return false
		}
		typ := h[156]
		name := tar_cstr(h[0:100])
		if string(h[257:262]) == "ustar" {
			if prefix := tar_cstr(h[345:500]); prefix != "" do name = fmt.tprintf("%s/%s", prefix, name)
		}
		link := tar_cstr(h[157:257])
		body := data[off + 512:off + 512 + int(size)]
		off += 512 + (int(size) + 511) / 512 * 512

		switch typ {
		case 'x':
			// PAX extended header: "<len> <key>=<value>\n" records.
			rest := string(body)
			for len(rest) > 0 {
				sp := strings.index_byte(rest, ' ')
				if sp <= 0 do break
				n, nok := strconv.parse_int(rest[:sp], 10)
				if !nok || n <= sp || n > len(rest) do break
				rec := strings.trim_suffix(rest[sp + 1:n], "\n")
				rest = rest[n:]
				eq := strings.index_byte(rec, '=')
				if eq < 0 do continue
				switch rec[:eq] {
				case "path":
					pax_path = rec[eq + 1:]
				case "linkpath":
					pax_link = rec[eq + 1:]
				}
			}
			continue
		case 'g':
			continue
		case 'L':
			long_name = tar_cstr(body)
			continue
		case 'K':
			long_link = tar_cstr(body)
			continue
		}
		if long_name != "" do name = long_name
		if long_link != "" do link = long_link
		if pax_path != "" do name = pax_path
		if pax_link != "" do link = pax_link
		long_name, long_link, pax_path, pax_link = "", "", "", ""

		rel, rok := archive_entry_path(name)
		if !rok do return bad_entry(label, name)
		if is_macos_metadata(rel, body) do continue
		switch typ {
		case '5':
			if rel != "" && !make_dir_entry(x, rel, label) do return false
		case '0', 0, '7':
			if rel == "" do return bad_entry(label, name)
			if !write_entry(x, rel, body, mode & 0o111 != 0, label) do return false
		case '2':
			if rel == "" do return bad_entry(label, name)
			if !add_link(x, rel, link, label) do return false
		case '1':
			target, tok := archive_entry_path(link)
			if rel == "" || !tok || !x.files[target] {
				errorf("%s: hard link %q -> %q does not refer to an earlier file", label, name, link)
				return false
			}
			src := join(x.dest, from_slash(target))
			content, err := os.read_entire_file(src, context.allocator)
			if err != nil do return false
			fi, _ := os.stat(src, context.temp_allocator)
			if !write_entry(x, rel, content, .Execute_User in fi.mode, label) do return false
			delete(content)
		case:
			errorf("%s: unsupported tar entry type %q for %q", label, rune(typ), name)
			return false
		}
	}
	return true
}

// --- zip ------------------------------------------------------------------------

@(private = "file")
le16 :: proc(b: []u8, at: int) -> (int, bool) {
	if at < 0 || at + 2 > len(b) do return 0, false
	return int(b[at]) | int(b[at + 1]) << 8, true
}

@(private = "file")
le32 :: proc(b: []u8, at: int) -> (int, bool) {
	if at < 0 || at + 4 > len(b) do return 0, false
	return int(b[at]) | int(b[at + 1]) << 8 | int(b[at + 2]) << 16 | int(b[at + 3]) << 24, true
}

@(private = "file")
le64 :: proc(b: []u8, at: int) -> (int, bool) {
	if at < 0 || at + 8 > len(b) do return 0, false
	v: u64
	for i in 0 ..< 8 do v |= u64(b[at + i]) << (8 * u64(i))
	if v > u64(max(int)) do return 0, false
	return int(v), true
}

@(private = "file")
extract_zip :: proc(x: ^Extractor, data: []u8, label: string) -> bool {
	corrupt :: proc(label: string, what: string) -> bool {
		errorf("%s: corrupt zip archive (%s)", label, what)
		return false
	}
	// End of central directory: within the last 64 KiB + 22 bytes.
	eocd := -1
	for i := len(data) - 22; i >= max(0, len(data) - 22 - 65535); i -= 1 {
		if data[i] == 'P' && data[i + 1] == 'K' && data[i + 2] == 5 && data[i + 3] == 6 {
			eocd = i
			break
		}
	}
	if eocd < 0 do return corrupt(label, "no end of central directory")
	count, _ := le16(data, eocd + 10)
	cd_off, _ := le32(data, eocd + 16)
	if count == 0xffff || cd_off == 0xffffffff {
		// Zip64: locator directly before the EOCD record.
		loc := eocd - 20
		sig, sok := le32(data, loc)
		if !sok || sig != 0x07064b50 do return corrupt(label, "missing zip64 locator")
		rec, _ := le64(data, loc + 8)
		rsig, rok := le32(data, rec)
		if !rok || rsig != 0x06064b50 do return corrupt(label, "bad zip64 record")
		count, _ = le64(data, rec + 32)
		cd_off, _ = le64(data, rec + 48)
	}
	p := cd_off
	for _ in 0 ..< count {
		sig, ok := le32(data, p)
		if !ok || sig != 0x02014b50 do return corrupt(label, "bad central directory entry")
		made_by, _ := le16(data, p + 4)
		flags, _ := le16(data, p + 8)
		method, _ := le16(data, p + 10)
		crc, _ := le32(data, p + 16)
		csize, _ := le32(data, p + 20)
		usize, _ := le32(data, p + 24)
		nlen, _ := le16(data, p + 28)
		xlen, _ := le16(data, p + 30)
		clen, _ := le16(data, p + 32)
		attr, _ := le32(data, p + 38)
		lho, lok := le32(data, p + 42)
		if !lok || p + 46 + nlen + xlen + clen > len(data) do return corrupt(label, "truncated central directory")
		raw_name := string(data[p + 46:p + 46 + nlen])
		extra := data[p + 46 + nlen:p + 46 + nlen + xlen]
		p += 46 + nlen + xlen + clen

		// Zip64 extended sizes/offset.
		if usize == 0xffffffff || csize == 0xffffffff || lho == 0xffffffff {
			q := 0
			for q + 4 <= len(extra) {
				id, _ := le16(extra, q)
				sz, _ := le16(extra, q + 2)
				if id == 1 {
					f := q + 4
					if usize == 0xffffffff {usize, _ = le64(extra, f); f += 8}
					if csize == 0xffffffff {csize, _ = le64(extra, f); f += 8}
					if lho == 0xffffffff {lho, _ = le64(extra, f); f += 8}
					break
				}
				q += 4 + sz
			}
		}
		if flags & 1 != 0 {
			errorf("%s: encrypted zip entries are not supported", label)
			return false
		}
		// Zip names use forward slashes; some Windows tools write backslashes.
		name, _ := strings.replace_all(raw_name, "\\", "/", context.temp_allocator)
		rel, rok := archive_entry_path(name)
		if !rok do return bad_entry(label, raw_name)
		if rel == "__MACOSX" || strings.has_prefix(rel, "__MACOSX/") do continue

		host := made_by >> 8
		unix_mode := (host == 3 || host == 19) ? attr >> 16 : 0
		is_dir := strings.has_suffix(name, "/") || unix_mode & 0o170000 == 0o040000
		is_symlink := unix_mode & 0o170000 == 0o120000
		if unix_mode & 0o170000 != 0 && !is_dir && !is_symlink && unix_mode & 0o170000 != 0o100000 {
			errorf("%s: unsupported zip entry type for %q", label, raw_name)
			return false
		}
		if is_dir {
			if rel != "" && !make_dir_entry(x, rel, label) do return false
			continue
		}
		if rel == "" do return bad_entry(label, raw_name)

		lsig, lsok := le32(data, lho)
		lnl, _ := le16(data, lho + 26)
		lxl, _ := le16(data, lho + 28)
		start := lho + 30 + lnl + lxl
		if !lsok || lsig != 0x04034b50 || csize < 0 || csize > len(data) || start > len(data) - csize do return corrupt(label, "bad local header")
		if usize < 0 || usize > MAX_ENTRY_SIZE do return corrupt(label, fmt.tprintf("%s is too large", raw_name))
		comp := data[start:start + csize]
		content: []u8
		buf: bytes.Buffer
		switch method {
		case 0:
			content = comp
		case 8:
			// The size parameter is named differently across releases: pass it positionally.
			if err := zlib.inflate_from_byte_array_raw(comp, &buf, usize); err != nil {
				errorf("%s: cannot decompress %q: %v", label, raw_name, err)
				return false
			}
			content = buf.buf[:]
		case:
			errorf("%s: unsupported compression method %d for %q", label, method, raw_name)
			return false
		}
		if len(content) != usize || hash.crc32(content) != u32(crc) {
			return corrupt(label, fmt.tprintf("checksum mismatch for %s", raw_name))
		}
		if is_symlink {
			if !add_link(x, rel, string(content), label) do return false
		} else if !write_entry(x, rel, content, unix_mode & 0o111 != 0, label) {
			return false
		}
		bytes.buffer_destroy(&buf)
	}
	return true
}
