package opm

// Relative imports inside exported packages.
//
// Odin resolves a relative import textually from where it found the
// importing package: `import "../nbio"` in a file reached as
// .opm/lib/http/ means .opm/lib/nbio, not the `nbio` directory next to
// `http` in the repository (dev-2026-12 and later do this on every platform;
// older releases did it on Windows only). opm therefore makes every sibling
// that an exported package reaches with a relative import exist in lib/
// too, as a link to the right directory of the same checkout. Those
// implicit entries are added only where the name is free; if it is taken by
// another package the build would silently use the wrong code, so that is
// an error.

import "core:fmt"
import "core:os"
import "core:strings"

// odin_imports returns the import paths of the .odin files directly in
// `dir` (one package). `foreign import` is skipped. Comments, strings and
// attributes are understood well enough not to produce false matches.
odin_imports :: proc(dir: string) -> [dynamic]string {
	out: [dynamic]string
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return out
	for e in entries {
		if e.type != .Regular || !strings.has_suffix(e.name, ".odin") do continue
		data, rerr := os.read_entire_file(join(dir, e.name), context.temp_allocator)
		if rerr != nil do continue
		scan_imports(string(data), &out)
	}
	return out
}

@(private = "file")
is_ident_byte :: proc(c: u8) -> bool {
	return c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c >= 0x80
}

scan_imports :: proc(src: string, out: ^[dynamic]string) {
	s := src
	i := 0
	prev_word := ""
	for i < len(s) {
		c := s[i]
		switch {
		case strings.has_prefix(s[i:], "//"):
			for i < len(s) && s[i] != '\n' do i += 1
		case strings.has_prefix(s[i:], "/*"):
			depth := 0
			for i < len(s) {
				if strings.has_prefix(s[i:], "/*") {depth += 1; i += 2}
				else if strings.has_prefix(s[i:], "*/") {depth -= 1; i += 2; if depth == 0 do break}
				else do i += 1
			}
		case c == '"':
			i += 1
			for i < len(s) && s[i] != '"' && s[i] != '\n' {
				if s[i] == '\\' do i += 1
				i += 1
			}
			i += 1
			prev_word = ""
		case c == '`':
			i += 1
			for i < len(s) && s[i] != '`' do i += 1
			i += 1
			prev_word = ""
		case c == '\'':
			i += 1
			for i < len(s) && s[i] != '\'' && s[i] != '\n' {
				if s[i] == '\\' do i += 1
				i += 1
			}
			i += 1
			prev_word = ""
		case is_ident_byte(c):
			start := i
			for i < len(s) && is_ident_byte(s[i]) do i += 1
			word := s[start:i]
			if word == "import" && prev_word != "foreign" && (start == 0 || !is_ident_byte(s[start - 1])) {
				// import [name] "path"
				j := i
				skip_space :: proc(s: string, j: ^int) {for j^ < len(s) && (s[j^] == ' ' || s[j^] == '\t') do j^ += 1}
				skip_space(s, &j)
				if j < len(s) && is_ident_byte(s[j]) {
					for j < len(s) && is_ident_byte(s[j]) do j += 1
					skip_space(s, &j)
				}
				if j < len(s) && (s[j] == '"' || s[j] == '`') {
					q := s[j]
					k := j + 1
					for k < len(s) && s[k] != q && s[k] != '\n' do k += 1
					if k < len(s) && s[k] == q {
						append(out, strings.clone(s[j + 1:k]))
						i = k + 1
					}
				}
			}
			prev_word = word
		case:
			i += 1
		}
	}
}

// lexical_join joins and cleans forward-slash paths without touching the
// file system; ".." segments that climb above the start are kept.
lexical_join :: proc(base, rel: string) -> string {
	parts: [dynamic]string
	defer delete(parts)
	for seg in strings.split(strings.concatenate({base, "/", rel}, context.temp_allocator), "/", context.temp_allocator) {
		switch seg {
		case "", ".":
		case "..":
			if len(parts) > 0 && parts[len(parts) - 1] != ".." do pop(&parts)
			else do append(&parts, "..")
		case:
			append(&parts, seg)
		}
	}
	return strings.join(parts[:], "/", context.temp_allocator)
}

Lib_Link :: struct {
	dir:      string, // directory the link points to
	module:   string,
	root:     string, // root of the package (checkout) it belongs to
	implicit: bool,
	by:       string, // for implicit links: the import that required it
}

// add_implicit_lib_links extends `links` (name -> target) with the siblings
// that relative imports of exported packages need. `queue` holds the lib:
// entries to scan, as their lexical path inside lib/.
add_implicit_lib_links :: proc(links: ^map[string]Lib_Link, start: []string) -> bool {
	Item :: struct {
		lex:  string, // path inside lib/, forward slashes
		real: string,
		module, root: string,
	}
	queue: [dynamic]Item
	defer delete(queue)
	for name in start {
		l := links[name]
		append(&queue, Item{name, l.dir, l.module, l.root})
	}
	seen := make(map[string]bool, context.temp_allocator)
	ok := true
	for len(queue) > 0 {
		it := pop(&queue)
		if it.real in seen do continue
		seen[it.real] = true
		for imp in odin_imports(it.real) {
			if strings.contains_rune(imp, ':') do continue // collection import
			rel := to_slash(imp)
			if strings.has_prefix(rel, "/") || (len(rel) >= 2 && rel[1] == ':') do continue
			lex := lexical_join(it.lex, rel)
			intended := clean(join(it.real, from_slash(rel)))
			inside := intended == it.root || strings.has_prefix(intended, strings.concatenate({it.root, SEP}, context.temp_allocator))
			if lex == "" || lex == ".." || strings.has_prefix(lex, "../") || !inside {
				warnf("lib:%s imports %q, which leaves %s; it cannot be resolved through lib:", it.lex, imp, inside ? "the lib: collection" : it.module)
				hintf("in %s, import it by its canonical path: \"pkg:%s/...\"", it.module, it.module)
				continue
			}
			if !dir_exists(intended) do continue // reported by the compiler, if it is ever built
			first := lex
			rest := ""
			if k := strings.index_byte(lex, '/'); k >= 0 do first, rest = lex[:k], lex[k + 1:]
			// The real directory that lib/<first> must point to.
			want := intended
			if rest != "" {
				n := strings.count(rest, "/") + 1
				for _ in 0 ..< n do want = parent_dir(want)
			}
			if l, has := links[first]; has {
				if clean(l.dir) != clean(want) {
					errorf("%s imports %q in lib:%s, which Odin resolves to lib:%s, but lib:%s is %s", it.module, imp, it.lex, first, first, l.implicit ? fmt.tprintf("needed by %s for %s", l.module, l.by) : lib_target_label(l.module, relative_to(l.root, l.dir)))
					if l.implicit || l.module != it.module {
						hintf("Odin resolves relative imports from lib/, so lib:%s must be that directory. Rename your lib:%s, or the library should import it as \"pkg:%s/%s\"", first, first, it.module, to_slash(relative_to(it.root, intended)))
					}
					ok = false
				}
			} else {
				links[strings.clone(first)] = Lib_Link{dir = want, module = it.module, root = it.root, implicit = true, by = fmt.aprintf("lib:%s -> %q", it.lex, imp)}
				verbose("lib:%s added for %s's relative import %q", first, it.module, imp)
			}
			append(&queue, Item{lex, intended, it.module, it.root})
		}
	}
	return ok
}
