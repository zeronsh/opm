package opm

import "core:fmt"
import "core:strconv"
import "core:strings"

Semver :: struct {
	major, minor, patch: u64,
	pre:                 string,
	build:               string,
}

// semver_parse accepts "v1.2.3", "1.2.3", "v1.2.3-rc.1+meta". It also accepts
// the shorthand "v1.2" / "v1" (filled with zeros) only when `allow_short`.
semver_parse :: proc(s: string, allow_short := false) -> (v: Semver, ok: bool) {
	str := s
	if strings.has_prefix(str, "v") || strings.has_prefix(str, "V") do str = str[1:]
	if str == "" do return {}, false
	if i := strings.index_byte(str, '+'); i >= 0 {
		v.build = str[i + 1:]
		str = str[:i]
		if v.build == "" do return {}, false
	}
	if i := strings.index_byte(str, '-'); i >= 0 {
		v.pre = str[i + 1:]
		str = str[:i]
		if v.pre == "" do return {}, false
		for id in strings.split(v.pre, ".", context.temp_allocator) {
			if id == "" do return {}, false
			for c in transmute([]byte)id {
				switch c {
				case '0' ..= '9', 'a' ..= 'z', 'A' ..= 'Z', '-':
				case:
					return {}, false
				}
			}
		}
	}
	parts := strings.split(str, ".", context.temp_allocator)
	if len(parts) > 3 || (len(parts) < 3 && !allow_short) do return {}, false
	nums: [3]u64
	for part, i in parts {
		if part == "" do return {}, false
		if len(part) > 1 && part[0] == '0' do return {}, false
		for c in transmute([]byte)part {
			if c < '0' || c > '9' do return {}, false
		}
		n, nok := strconv.parse_u64_of_base(part, 10)
		if !nok do return {}, false
		nums[i] = n
	}
	v.major, v.minor, v.patch = nums[0], nums[1], nums[2]
	return v, true
}

semver_string :: proc(v: Semver, allocator := context.allocator) -> string {
	if v.pre != "" {
		return fmt.aprintf("v%d.%d.%d-%s", v.major, v.minor, v.patch, v.pre, allocator = allocator)
	}
	return fmt.aprintf("v%d.%d.%d", v.major, v.minor, v.patch, allocator = allocator)
}

// semver_compare follows SemVer 2.0 precedence (build metadata ignored).
semver_compare :: proc(a, b: Semver) -> int {
	if a.major != b.major do return a.major < b.major ? -1 : 1
	if a.minor != b.minor do return a.minor < b.minor ? -1 : 1
	if a.patch != b.patch do return a.patch < b.patch ? -1 : 1
	if a.pre == b.pre do return 0
	if a.pre == "" do return 1
	if b.pre == "" do return -1
	ap := strings.split(a.pre, ".", context.temp_allocator)
	bp := strings.split(b.pre, ".", context.temp_allocator)
	for i in 0 ..< min(len(ap), len(bp)) {
		x, y := ap[i], bp[i]
		xn, xnum := strconv.parse_u64_of_base(x, 10)
		yn, ynum := strconv.parse_u64_of_base(y, 10)
		switch {
		case xnum && ynum:
			if xn != yn do return xn < yn ? -1 : 1
		case xnum:
			return -1
		case ynum:
			return 1
		case:
			if c := strings.compare(x, y); c != 0 do return c
		}
	}
	if len(ap) != len(bp) do return len(ap) < len(bp) ? -1 : 1
	return 0
}

// semver_compat_key groups versions that are expected to be compatible,
// following Go's import compatibility rule: all versions with the same major
// version (v0.x.y, v1.x.y, v2.x.y, ...) form one group. Minimal Version
// Selection picks the highest required version within a group; requirements
// from different groups are an explicit error.
semver_compat_key :: proc(v: Semver, allocator := context.allocator) -> string {
	return fmt.aprintf("v%d", v.major, allocator = allocator)
}
