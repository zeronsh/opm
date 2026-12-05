package opm

// A small, strict TOML parser covering everything opm manifests and lockfiles
// need: tables, arrays of tables, dotted keys, inline tables, arrays, basic /
// literal / multi-line strings, integers, floats and booleans. Date-times are
// rejected with a clear error (opm never uses them).

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

Toml_Value :: union {
	string,
	i64,
	f64,
	bool,
	^Toml_Array,
	^Toml_Table,
}

Toml_Array :: struct {
	items:     [dynamic]Toml_Value,
	of_tables: bool, // created via [[header]]
}

Toml_Table :: struct {
	keys:     [dynamic]string, // insertion order
	values:   map[string]Toml_Value,
	lines:    map[string]int,
	implicit: bool, // created implicitly by a dotted header/key
	inline:   bool,
	dotted:   bool, // created by a dotted key (cannot be re-opened by header)
}

Toml_Error :: struct {
	line: int,
	msg:  string,
}

@(private = "file")
Parser :: struct {
	src:  string,
	pos:  int,
	line: int,
	err:   Toml_Error,
	bad:   bool,
	depth: int,
}

// Untrusted manifests must not be able to exhaust the stack.
@(private = "file")
MAX_DEPTH :: 64

toml_new_table :: proc() -> ^Toml_Table {
	t := new(Toml_Table)
	t.values = make(map[string]Toml_Value)
	t.lines = make(map[string]int)
	return t
}

toml_parse :: proc(src: string) -> (root: ^Toml_Table, err: Toml_Error, ok: bool) {
	p := Parser{src = src, line = 1}
	root = toml_new_table()
	current := root

	// Skip a UTF-8 BOM.
	if strings.has_prefix(p.src, "\xef\xbb\xbf") do p.pos = 3

	for !p.bad {
		skip_ws_nl_comments(&p)
		if eof(&p) do break
		c := peek(&p)
		if c == '[' {
			is_array := peek_at(&p, 1) == '['
			p.pos += is_array ? 2 : 1
			skip_ws(&p)
			keys := parse_key_path(&p)
			if p.bad do break
			skip_ws(&p)
			if is_array {
				if !expect_str(&p, "]]") do break
			} else {
				if !expect_str(&p, "]") do break
			}
			current = open_header(&p, root, keys, is_array)
			if p.bad do break
			expect_eol(&p)
		} else {
			keys := parse_key_path(&p)
			if p.bad do break
			skip_ws(&p)
			if !expect_str(&p, "=") do break
			skip_ws(&p)
			line := p.line
			v := parse_value(&p)
			if p.bad do break
			assign_dotted(&p, current, keys, v, line)
			if p.bad do break
			expect_eol(&p)
		}
	}
	if p.bad do return nil, p.err, false
	return root, {}, true
}

// --- lookup helpers --------------------------------------------------------

toml_get :: proc(t: ^Toml_Table, key: string) -> (Toml_Value, bool) {
	if t == nil do return nil, false
	v, ok := t.values[key]
	return v, ok
}

toml_get_string :: proc(t: ^Toml_Table, key: string) -> (string, bool) {
	v, ok := toml_get(t, key)
	if !ok do return "", false
	s, is_s := v.(string)
	return s, is_s
}

toml_get_table :: proc(t: ^Toml_Table, key: string) -> (^Toml_Table, bool) {
	v, ok := toml_get(t, key)
	if !ok do return nil, false
	tt, is_t := v.(^Toml_Table)
	return tt, is_t
}

toml_get_array :: proc(t: ^Toml_Table, key: string) -> (^Toml_Array, bool) {
	v, ok := toml_get(t, key)
	if !ok do return nil, false
	a, is_a := v.(^Toml_Array)
	return a, is_a
}

toml_get_int :: proc(t: ^Toml_Table, key: string) -> (i64, bool) {
	v, ok := toml_get(t, key)
	if !ok do return 0, false
	i, is_i := v.(i64)
	return i, is_i
}

toml_get_bool :: proc(t: ^Toml_Table, key: string) -> (bool, bool) {
	v, ok := toml_get(t, key)
	if !ok do return false, false
	b, is_b := v.(bool)
	return b, is_b
}

toml_line_of :: proc(t: ^Toml_Table, key: string) -> int {
	if t == nil do return 0
	return t.lines[key] or_else 0
}

toml_type_name :: proc(v: Toml_Value) -> string {
	switch _ in v {
	case string:
		return "string"
	case i64:
		return "integer"
	case f64:
		return "float"
	case bool:
		return "boolean"
	case ^Toml_Array:
		return "array"
	case ^Toml_Table:
		return "table"
	}
	return "nothing"
}

// toml_quote renders a string as a TOML basic string.
toml_quote :: proc(s: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_byte(&b, '"')
	for r in s {
		switch r {
		case '"':
			strings.write_string(&b, "\\\"")
		case '\\':
			strings.write_string(&b, "\\\\")
		case '\n':
			strings.write_string(&b, "\\n")
		case '\r':
			strings.write_string(&b, "\\r")
		case '\t':
			strings.write_string(&b, "\\t")
		case:
			if r < 0x20 || r == 0x7f {
				fmt.sbprintf(&b, "\\u%04x", int(r))
			} else {
				strings.write_rune(&b, r)
			}
		}
	}
	strings.write_byte(&b, '"')
	return strings.to_string(b)
}

// toml_key renders a key, quoting it when it is not a bare key.
toml_key :: proc(s: string, allocator := context.allocator) -> string {
	if s != "" && is_bare_key(s) do return strings.clone(s, allocator)
	return toml_quote(s, allocator)
}

is_bare_key :: proc(s: string) -> bool {
	for c in transmute([]byte)s {
		if !is_bare_key_char(c) do return false
	}
	return true
}

// --- internals -------------------------------------------------------------

@(private = "file")
is_bare_key_char :: proc(c: byte) -> bool {
	switch c {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '-':
		return true
	}
	return false
}

@(private = "file")
fail :: proc(p: ^Parser, format: string, args: ..any) {
	if p.bad do return
	p.bad = true
	p.err = {p.line, fmt.aprintf(format, ..args)}
}

@(private = "file")
eof :: proc(p: ^Parser) -> bool {return p.pos >= len(p.src)}

@(private = "file")
peek :: proc(p: ^Parser) -> byte {
	if p.pos >= len(p.src) do return 0
	return p.src[p.pos]
}

@(private = "file")
peek_at :: proc(p: ^Parser, off: int) -> byte {
	if p.pos + off >= len(p.src) do return 0
	return p.src[p.pos + off]
}

@(private = "file")
skip_ws :: proc(p: ^Parser) {
	for !eof(p) && (peek(p) == ' ' || peek(p) == '\t') do p.pos += 1
}

@(private = "file")
skip_comment :: proc(p: ^Parser) {
	if peek(p) != '#' do return
	for !eof(p) && peek(p) != '\n' {
		c := peek(p)
		if (c < 0x20 && c != '\t' && c != '\r') || c == 0x7f {
			fail(p, "control character in comment")
			return
		}
		p.pos += 1
	}
}

@(private = "file")
skip_ws_nl_comments :: proc(p: ^Parser) {
	for !eof(p) && !p.bad {
		c := peek(p)
		switch c {
		case ' ', '\t', '\r':
			p.pos += 1
		case '\n':
			p.pos += 1
			p.line += 1
		case '#':
			skip_comment(p)
		case:
			return
		}
	}
}

@(private = "file")
expect_str :: proc(p: ^Parser, s: string) -> bool {
	if strings.has_prefix(p.src[p.pos:], s) {
		p.pos += len(s)
		return true
	}
	got := eof(p) ? "end of file" : fmt.tprintf("'%c'", rune(peek(p)))
	fail(p, "expected '%s', found %s", s, got)
	return false
}

@(private = "file")
expect_eol :: proc(p: ^Parser) {
	skip_ws(p)
	skip_comment(p)
	if eof(p) do return
	if peek(p) == '\r' && peek_at(p, 1) == '\n' {
		p.pos += 2
		p.line += 1
		return
	}
	if peek(p) == '\n' {
		p.pos += 1
		p.line += 1
		return
	}
	fail(p, "expected end of line, found '%c'", rune(peek(p)))
}

@(private = "file")
parse_key :: proc(p: ^Parser) -> string {
	c := peek(p)
	if c == '"' {
		p.pos += 1
		return parse_basic_string(p)
	}
	if c == '\'' {
		p.pos += 1
		return parse_literal_string(p)
	}
	start := p.pos
	for !eof(p) && is_bare_key_char(peek(p)) do p.pos += 1
	if p.pos == start {
		got := eof(p) ? "end of file" : fmt.tprintf("'%c'", rune(c))
		fail(p, "expected a key, found %s", got)
		return ""
	}
	return strings.clone(p.src[start:p.pos])
}

@(private = "file")
parse_key_path :: proc(p: ^Parser) -> []string {
	keys: [dynamic]string
	for {
		k := parse_key(p)
		if p.bad do return nil
		append(&keys, k)
		skip_ws(p)
		if peek(p) == '.' {
			p.pos += 1
			skip_ws(p)
			continue
		}
		break
	}
	return keys[:]
}

@(private = "file")
open_header :: proc(p: ^Parser, root: ^Toml_Table, keys: []string, is_array: bool) -> ^Toml_Table {
	t := root
	for k, i in keys {
		last := i == len(keys) - 1
		existing, found := t.values[k]
		if last && is_array {
			arr: ^Toml_Array
			if found {
				a, is_arr := existing.(^Toml_Array)
				if !is_arr || !a.of_tables {
					fail(p, "key '%s' is already defined and is not an array of tables", k)
					return nil
				}
				arr = a
			} else {
				arr = new(Toml_Array)
				arr.of_tables = true
				set_key(t, k, arr, p.line)
			}
			nt := toml_new_table()
			append(&arr.items, nt)
			return nt
		}
		if !found {
			nt := toml_new_table()
			nt.implicit = !last
			set_key(t, k, nt, p.line)
			t = nt
			continue
		}
		switch v in existing {
		case ^Toml_Table:
			if v.inline {
				fail(p, "cannot extend inline table '%s'", k)
				return nil
			}
			if last {
				if !v.implicit || v.dotted {
					fail(p, "table '%s' is defined more than once", strings.join(keys, ".", context.temp_allocator))
					return nil
				}
				v.implicit = false
			}
			t = v
		case ^Toml_Array:
			if !v.of_tables || len(v.items) == 0 {
				fail(p, "key '%s' is not a table", k)
				return nil
			}
			t = v.items[len(v.items) - 1].(^Toml_Table)
		case string, i64, f64, bool:
			fail(p, "key '%s' is already defined as a %s", k, toml_type_name(existing))
			return nil
		}
	}
	return t
}

@(private = "file")
set_key :: proc(t: ^Toml_Table, k: string, v: Toml_Value, line: int) {
	append(&t.keys, k)
	t.values[k] = v
	t.lines[k] = line
}

@(private = "file")
assign_dotted :: proc(p: ^Parser, table: ^Toml_Table, keys: []string, v: Toml_Value, line: int) {
	t := table
	for k, i in keys {
		if i == len(keys) - 1 {
			if k in t.values {
				fail(p, "duplicate key '%s'", k)
				return
			}
			set_key(t, k, v, line)
			return
		}
		existing, found := t.values[k]
		if !found {
			nt := toml_new_table()
			nt.implicit = true
			nt.dotted = true
			set_key(t, k, nt, line)
			t = nt
			continue
		}
		sub, is_t := existing.(^Toml_Table)
		if !is_t || sub.inline || (!sub.dotted && !sub.implicit) {
			fail(p, "cannot add dotted key into '%s'", k)
			return
		}
		t = sub
	}
}

@(private = "file")
parse_value :: proc(p: ^Parser) -> Toml_Value {
	if eof(p) {
		fail(p, "expected a value, found end of file")
		return nil
	}
	c := peek(p)
	switch c {
	case '"':
		if strings.has_prefix(p.src[p.pos:], "\"\"\"") {
			p.pos += 3
			return parse_ml_basic_string(p)
		}
		p.pos += 1
		return parse_basic_string(p)
	case '\'':
		if strings.has_prefix(p.src[p.pos:], "'''") {
			p.pos += 3
			return parse_ml_literal_string(p)
		}
		p.pos += 1
		return parse_literal_string(p)
	case '[', '{':
		p.depth += 1
		defer p.depth -= 1
		if p.depth > MAX_DEPTH {
			fail(p, "values are nested too deeply")
			return nil
		}
		p.pos += 1
		return c == '[' ? parse_array(p) : parse_inline_table(p)
	case 't':
		if strings.has_prefix(p.src[p.pos:], "true") {
			p.pos += 4
			return true
		}
	case 'f':
		if strings.has_prefix(p.src[p.pos:], "false") {
			p.pos += 5
			return false
		}
	case '0' ..= '9', '+', '-', 'i', 'n':
		return parse_number(p)
	}
	fail(p, "invalid value starting with '%c'", rune(c))
	return nil
}

@(private = "file")
parse_number :: proc(p: ^Parser) -> Toml_Value {
	start := p.pos
	for !eof(p) {
		c := peek(p)
		switch c {
		case '0' ..= '9', 'a' ..= 'z', 'A' ..= 'Z', '_', '+', '-', '.', ':':
			p.pos += 1
			continue
		}
		break
	}
	tok := p.src[start:p.pos]
	if strings.contains_rune(tok, ':') || (len(tok) >= 10 && tok[4] == '-' && tok[7] == '-') {
		fail(p, "date-time values are not supported")
		return nil
	}
	switch tok {
	case "inf", "+inf":
		return math.inf_f64(1)
	case "-inf":
		return math.inf_f64(-1)
	case "nan", "+nan", "-nan":
		return math.nan_f64()
	}
	if strings.contains(tok, "__") || strings.has_prefix(tok, "_") || strings.has_suffix(tok, "_") {
		fail(p, "invalid number '%s'", tok)
		return nil
	}
	clean_tok, _ := strings.remove_all(tok, "_", context.temp_allocator)
	is_hexlike := strings.has_prefix(clean_tok, "0x") || strings.has_prefix(clean_tok, "0o") || strings.has_prefix(clean_tok, "0b")
	if !is_hexlike && (strings.contains_any(clean_tok, ".eE")) {
		f, ok := strconv.parse_f64(clean_tok)
		if !ok {
			fail(p, "invalid float '%s'", tok)
			return nil
		}
		return f
	}
	if is_hexlike {
		base := 16
		switch clean_tok[1] {
		case 'o':
			base = 8
		case 'b':
			base = 2
		}
		v, ok := strconv.parse_i64_of_base(clean_tok[2:], base)
		if !ok {
			fail(p, "invalid integer '%s'", tok)
			return nil
		}
		return v
	}
	digits := strings.trim_left(clean_tok, "+-")
	if len(digits) > 1 && digits[0] == '0' {
		fail(p, "leading zeros are not allowed in '%s'", tok)
		return nil
	}
	v, ok := strconv.parse_i64_of_base(clean_tok, 10)
	if !ok {
		fail(p, "invalid integer '%s'", tok)
		return nil
	}
	return v
}

@(private = "file")
parse_escape :: proc(p: ^Parser, b: ^strings.Builder) {
	if eof(p) {
		fail(p, "unterminated escape")
		return
	}
	c := peek(p)
	p.pos += 1
	switch c {
	case 'b':
		strings.write_byte(b, '\b')
	case 't':
		strings.write_byte(b, '\t')
	case 'n':
		strings.write_byte(b, '\n')
	case 'f':
		strings.write_byte(b, '\f')
	case 'r':
		strings.write_byte(b, '\r')
	case 'e':
		strings.write_byte(b, 0x1b)
	case '"':
		strings.write_byte(b, '"')
	case '\\':
		strings.write_byte(b, '\\')
	case 'u', 'U':
		n := c == 'u' ? 4 : 8
		if p.pos + n > len(p.src) {
			fail(p, "truncated unicode escape")
			return
		}
		v, ok := strconv.parse_u64_of_base(p.src[p.pos:p.pos + n], 16)
		if !ok || v > 0x10FFFF || (v >= 0xD800 && v <= 0xDFFF) {
			fail(p, "invalid unicode escape")
			return
		}
		p.pos += n
		strings.write_rune(b, rune(v))
	case:
		fail(p, "invalid escape '\\%c'", rune(c))
	}
}

@(private = "file")
check_char :: proc(p: ^Parser, c: byte) -> bool {
	if (c < 0x20 && c != '\t') || c == 0x7f {
		fail(p, "control character in string")
		return false
	}
	return true
}

@(private = "file")
parse_basic_string :: proc(p: ^Parser) -> string {
	b := strings.builder_make()
	for {
		if eof(p) || peek(p) == '\n' {
			fail(p, "unterminated string")
			return ""
		}
		c := peek(p)
		if c == '"' {
			p.pos += 1
			break
		}
		if c == '\\' {
			p.pos += 1
			parse_escape(p, &b)
			if p.bad do return ""
			continue
		}
		if !check_char(p, c) do return ""
		strings.write_byte(&b, c)
		p.pos += 1
	}
	s := strings.to_string(b)
	if !utf8.valid_string(s) {
		fail(p, "invalid UTF-8 in string")
		return ""
	}
	return s
}

@(private = "file")
parse_literal_string :: proc(p: ^Parser) -> string {
	start := p.pos
	for {
		if eof(p) || peek(p) == '\n' {
			fail(p, "unterminated string")
			return ""
		}
		c := peek(p)
		if c == '\'' do break
		if !check_char(p, c) do return ""
		p.pos += 1
	}
	s := strings.clone(p.src[start:p.pos])
	p.pos += 1
	return s
}

@(private = "file")
skip_first_newline :: proc(p: ^Parser) {
	if peek(p) == '\n' {
		p.pos += 1
		p.line += 1
	} else if peek(p) == '\r' && peek_at(p, 1) == '\n' {
		p.pos += 2
		p.line += 1
	}
}

@(private = "file")
parse_ml_basic_string :: proc(p: ^Parser) -> string {
	b := strings.builder_make()
	skip_first_newline(p)
	for {
		if eof(p) {
			fail(p, "unterminated multi-line string")
			return ""
		}
		if strings.has_prefix(p.src[p.pos:], "\"\"\"") {
			// Up to two additional quotes may directly precede the closing delimiter.
			extra := 0
			for extra < 2 && peek_at(p, 3 + extra) == '"' do extra += 1
			for _ in 0 ..< extra do strings.write_byte(&b, '"')
			p.pos += 3 + extra
			break
		}
		c := peek(p)
		if c == '\\' {
			// Line-ending backslash: trim all whitespace and newlines.
			q := p.pos + 1
			for q < len(p.src) && (p.src[q] == ' ' || p.src[q] == '\t') do q += 1
			if q < len(p.src) && (p.src[q] == '\n' || (p.src[q] == '\r' && q + 1 < len(p.src) && p.src[q + 1] == '\n')) {
				p.pos = q
				for !eof(p) {
					ch := peek(p)
					if ch == '\n' {
						p.line += 1
						p.pos += 1
					} else if ch == ' ' || ch == '\t' || ch == '\r' {
						p.pos += 1
					} else {
						break
					}
				}
				continue
			}
			p.pos += 1
			parse_escape(p, &b)
			if p.bad do return ""
			continue
		}
		if c == '\n' {
			p.line += 1
		} else if c != '\r' && !check_char(p, c) {
			return ""
		}
		strings.write_byte(&b, c)
		p.pos += 1
	}
	return strings.to_string(b)
}

@(private = "file")
parse_ml_literal_string :: proc(p: ^Parser) -> string {
	skip_first_newline(p)
	start := p.pos
	for {
		if eof(p) {
			fail(p, "unterminated multi-line string")
			return ""
		}
		if strings.has_prefix(p.src[p.pos:], "'''") {
			extra := 0
			for extra < 2 && peek_at(p, 3 + extra) == '\'' do extra += 1
			s := strings.clone(p.src[start:p.pos + extra])
			p.pos += 3 + extra
			return s
		}
		c := peek(p)
		if c == '\n' {
			p.line += 1
		} else if c != '\r' && !check_char(p, c) {
			return ""
		}
		p.pos += 1
	}
}

@(private = "file")
parse_array :: proc(p: ^Parser) -> Toml_Value {
	arr := new(Toml_Array)
	for {
		skip_ws_nl_comments(p)
		if p.bad do return nil
		if peek(p) == ']' {
			p.pos += 1
			return arr
		}
		v := parse_value(p)
		if p.bad do return nil
		append(&arr.items, v)
		skip_ws_nl_comments(p)
		if peek(p) == ',' {
			p.pos += 1
			continue
		}
		if peek(p) == ']' {
			p.pos += 1
			return arr
		}
		fail(p, "expected ',' or ']' in array")
		return nil
	}
}

@(private = "file")
parse_inline_table :: proc(p: ^Parser) -> Toml_Value {
	t := toml_new_table()
	t.inline = true
	skip_ws_nl_comments(p)
	if peek(p) == '}' {
		p.pos += 1
		return t
	}
	for {
		skip_ws_nl_comments(p)
		keys := parse_key_path(p)
		if p.bad do return nil
		skip_ws(p)
		if !expect_str(p, "=") do return nil
		skip_ws(p)
		line := p.line
		v := parse_value(p)
		if p.bad do return nil
		// Dotted keys inside inline tables create sub-tables that are
		// part of the same inline definition.
		t.inline = false
		assign_dotted(p, t, keys, v, line)
		t.inline = true
		if p.bad do return nil
		skip_ws_nl_comments(p)
		if peek(p) == ',' {
			p.pos += 1
			skip_ws_nl_comments(p)
			if peek(p) == '}' {
				p.pos += 1
				return t
			}
			continue
		}
		if peek(p) == '}' {
			p.pos += 1
			return t
		}
		fail(p, "expected ',' or '}' in inline table")
		return nil
	}
}
