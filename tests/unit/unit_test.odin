package opm_unit_tests

import "core:strings"
import "core:testing"
import opm "../../src"

@(test)
toml_basics :: proc(t: ^testing.T) {
	src := `# comment
title = "opm" # trailing
[package]
name = 'zeron'
version = "0.1.0"
n = 1_000
hex = 0xff
f = 1.5e3
yes = true
list = [1, 2,
  3, # inline comment
]

[dependencies]
zgx = { git = "https://github.com/zeronsh/zgx", version = "v0.3.0" }
"quoted.key" = { path = "../x" }
dotted.inner = "v"

[[package.extra]]
a = 1
[[package.extra]]
a = 2

[ml]
s = """
line1
line2 \
  joined"""
lit = '''raw\n'''
esc = "tab\tquote\" \u00e9"
`
	root, err, ok := opm.toml_parse(src)
	testing.expectf(t, ok, "parse failed: %v", err)
	if !ok do return
	pkg, _ := opm.toml_get_table(root, "package")
	name, _ := opm.toml_get_string(pkg, "name")
	testing.expect_value(t, name, "zeron")
	n, _ := opm.toml_get_int(pkg, "n")
	testing.expect_value(t, n, 1000)
	h, _ := opm.toml_get_int(pkg, "hex")
	testing.expect_value(t, h, 255)
	y, _ := opm.toml_get_bool(pkg, "yes")
	testing.expect(t, y)
	list, _ := opm.toml_get_array(pkg, "list")
	testing.expect_value(t, len(list.items), 3)
	extra, _ := opm.toml_get_array(pkg, "extra")
	testing.expect_value(t, len(extra.items), 2)

	deps, _ := opm.toml_get_table(root, "dependencies")
	testing.expect_value(t, len(deps.keys), 3)
	testing.expect_value(t, deps.keys[0], "zgx")
	testing.expect_value(t, deps.keys[1], "quoted.key")
	zgx, _ := opm.toml_get_table(deps, "zgx")
	v, _ := opm.toml_get_string(zgx, "version")
	testing.expect_value(t, v, "v0.3.0")
	testing.expect_value(t, opm.toml_line_of(deps, "zgx"), 15)
	dotted, _ := opm.toml_get_table(deps, "dotted")
	inner, _ := opm.toml_get_string(dotted, "inner")
	testing.expect_value(t, inner, "v")

	ml, _ := opm.toml_get_table(root, "ml")
	s, _ := opm.toml_get_string(ml, "s")
	testing.expect_value(t, s, "line1\nline2 joined")
	lit, _ := opm.toml_get_string(ml, "lit")
	testing.expect_value(t, lit, `raw\n`)
	esc, _ := opm.toml_get_string(ml, "esc")
	testing.expect_value(t, esc, "tab\tquote\" é")
}

@(test)
toml_errors :: proc(t: ^testing.T) {
	bad := []string {
		"a = 1\na = 2",
		"[a]\n[a]",
		"a = ",
		"a = \"unterminated",
		"a = 1 b = 2",
		"a = 2024-01-01",
		"a = 01",
		"[x]\ny = { z = 1 }\n[x.y]",
		"a = [1, 2",
	}
	for src in bad {
		_, _, ok := opm.toml_parse(src)
		testing.expectf(t, !ok, "expected error for %q", src)
	}
	_, err, _ := opm.toml_parse("ok = 1\n\nbroken")
	testing.expect_value(t, err.line, 3)
}

@(test)
semver_rules :: proc(t: ^testing.T) {
	v, ok := opm.semver_parse("v1.2.3-rc.1+build.5")
	testing.expect(t, ok)
	testing.expect_value(t, v.major, 1)
	testing.expect_value(t, v.pre, "rc.1")
	for s in ([]string{"1.2", "v1.2.3.4", "v01.2.3", "vx.y.z", "", "v1.2.3-"}) {
		_, bok := opm.semver_parse(s)
		testing.expectf(t, !bok, "%q should be invalid", s)
	}
	order := []string{"v0.9.0", "v1.0.0-alpha", "v1.0.0-alpha.1", "v1.0.0-alpha.beta", "v1.0.0-beta.2", "v1.0.0-beta.11", "v1.0.0-rc.1", "v1.0.0", "v1.0.1", "v1.10.0"}
	for i in 0 ..< len(order) - 1 {
		a, _ := opm.semver_parse(order[i])
		b, _ := opm.semver_parse(order[i + 1])
		testing.expectf(t, opm.semver_compare(a, b) < 0, "%s < %s", order[i], order[i + 1])
		testing.expectf(t, opm.semver_compare(b, a) > 0, "%s > %s", order[i + 1], order[i])
	}
	a, _ := opm.semver_parse("v0.3.0")
	b, _ := opm.semver_parse("v0.9.1")
	c, _ := opm.semver_parse("v1.0.0")
	d, _ := opm.semver_parse("v2.4.0")
	testing.expect(t, opm.semver_compat_key(a) == opm.semver_compat_key(b))
	testing.expect(t, opm.semver_compat_key(b) != opm.semver_compat_key(c))
	testing.expect(t, opm.semver_compat_key(c) != opm.semver_compat_key(d))
}

@(test)
module_paths :: proc(t: ^testing.T) {
	Case :: struct {
		url, subdir, want: string,
	}
	cases := []Case {
		{"https://github.com/zeronsh/zgx", "", "github.com/zeronsh/zgx"},
		{"https://github.com/zeronsh/zgx.git", "", "github.com/zeronsh/zgx"},
		{"https://GitHub.com/zeronsh/zgx/", "", "github.com/zeronsh/zgx"},
		{"git@github.com:zeronsh/zgx.git", "", "github.com/zeronsh/zgx"},
		{"ssh://git@gitlab.example.com:2222/team/lib.git", "", "gitlab.example.com/team/lib"},
		{"https://user:token@github.com/zeronsh/private", "", "github.com/zeronsh/private"},
		{"https://github.com/zeronsh/mono", "libs/geom", "github.com/zeronsh/mono/libs/geom"},
		{"file:///srv/git/lib", "", "file/srv/git/lib"},
	}
	for c in cases {
		got, ok := opm.module_from_url(c.url, c.subdir)
		testing.expectf(t, ok && got == c.want, "%s -> %q (want %q)", c.url, got, c.want)
	}
	for m in ([]string{"github.com/a/../b", "github.com//a", "/abs", "a/.hidden", "a/b c", "a/con"}) {
		testing.expectf(t, !opm.is_valid_module_path(m), "%q should be invalid", m)
	}
}

@(test)
dep_specs :: proc(t: ^testing.T) {
	s, ok := opm.parse_dep_spec("github.com/zeronsh/zgx@v0.3.0")
	testing.expect(t, ok)
	testing.expect_value(t, s.git, "https://github.com/zeronsh/zgx")
	testing.expect_value(t, s.ref_kind, opm.Ref_Kind.Version)
	testing.expect_value(t, s.ref, "v0.3.0")

	s, ok = opm.parse_dep_spec("github.com/zeronsh/mono/libs/geom@main")
	testing.expect(t, ok)
	testing.expect_value(t, s.subdir, "libs/geom")
	testing.expect_value(t, s.ref_kind, opm.Ref_Kind.Branch)

	s, ok = opm.parse_dep_spec("git@github.com:zeronsh/zgx.git@a1b2c3d")
	testing.expect(t, ok)
	testing.expect_value(t, s.git, "git@github.com:zeronsh/zgx.git")
	testing.expect_value(t, s.ref_kind, opm.Ref_Kind.Rev)

	s, ok = opm.parse_dep_spec("git@github.com:zeronsh/zgx.git")
	testing.expect(t, ok)
	testing.expect_value(t, s.ref_kind, opm.Ref_Kind.Default)

	_, ok = opm.parse_dep_spec("github.com/x/y@--upload-pack=evil")
	testing.expect(t, !ok)
}

@(test)
path_safety :: proc(t: ^testing.T) {
	for p in ([]string{"src", "a/b/c", "libs/geom", "."}) {
		testing.expectf(t, opm.is_safe_relpath(p), "%q should be safe", p)
	}
	for p in ([]string{"", "..", "../x", "a/../../b", "/etc", "C:/x", "a//b", "a\\..\\b"}) {
		testing.expectf(t, !opm.is_safe_relpath(p), "%q should be unsafe", p)
	}
	testing.expect(t, opm.is_safe_refname("main"))
	testing.expect(t, opm.is_safe_refname("release/v1.2"))
	testing.expect(t, !opm.is_safe_refname("-x"))
	testing.expect(t, !opm.is_safe_refname("a..b"))
	testing.expect(t, !opm.is_safe_refname("a b"))
}

@(test)
manifest_parsing :: proc(t: ^testing.T) {
	src := `[package]
name = "zeron"
module = "github.com/zeronsh/zeron"

[dependencies]
zgx = { git = "https://github.com/zeronsh/zgx", version = "v0.3.0" }
zsp = { git = "https://github.com/zeronsh/zeron-state-protocol", branch = "main" }
rivet = { git = "https://github.com/zeronsh/rivet", rev = "a1b2c3d" }
geom = "github.com/zeronsh/mono/libs/geom@v1.0.0"
local = { path = "../local" }

[overrides]
"github.com/zeronsh/rivet" = { version = "v0.4.0" }

[collections]
app = "src"
`
	m, ok := opm.parse_manifest(src, "odin.toml", "/proj")
	testing.expect(t, ok)
	if !ok do return
	testing.expect_value(t, len(m.deps), 5)
	testing.expect_value(t, m.deps[1].module, "github.com/zeronsh/zeron-state-protocol")
	testing.expect_value(t, m.deps[1].ref_kind, opm.Ref_Kind.Branch)
	testing.expect_value(t, m.deps[2].ref, "a1b2c3d")
	testing.expect_value(t, m.deps[3].module, "github.com/zeronsh/mono/libs/geom")
	testing.expect_value(t, m.deps[3].subdir, "libs/geom")
	testing.expect_value(t, m.deps[4].kind, opm.Dep_Kind.Path)
	testing.expect_value(t, len(m.overrides), 1)
	testing.expect_value(t, m.collections[0].path, "src")

	// Remote manifests may not use path-only dependencies.
	_, rok := opm.parse_manifest("[dependencies]\nx = { path = \"../x\" }\n", "remote", "")
	testing.expect(t, !rok)
	// ...unless they also carry a git source.
	rm, rok2 := opm.parse_manifest("[dependencies]\nx = { path = \"../x\", git = \"https://h.com/a/x\", version = \"v1.0.0\" }\n", "remote", "")
	testing.expect(t, rok2)
	testing.expect_value(t, rm.deps[0].kind, opm.Dep_Kind.Git)

	bads := []string {
		"[dependencies]\nzgx = { git = \"https://h.com/a/b\", version = \"v1.0.0\", branch = \"main\" }",
		"[dependencies]\nzgx = { git = \"https://h.com/a/b\", version = \"latest\" }",
		"[dependencies]\nzgx = { git = \"https://h.com/a/b\", subdir = \"../x\" }",
		"[dependencies]\n\"bad-alias\" = { git = \"https://h.com/a/b\" }",
		"[dependencies]\nzgx = { git = \"https://h.com/a/b\", typo = \"x\" }",
		"[collections]\ncore = \"src\"",
		"[collections]\nx = \"../../etc\"",
	}
	for b in bads {
		_, bok := opm.parse_manifest(b, "bad", "/proj")
		testing.expectf(t, !bok, "should reject %q", b)
	}
}

@(test)
manifest_editing :: proc(t: ^testing.T) {
	src := "[package]\nname = \"x\" # keep me\n\n[dependencies]\n# a comment\nzgx = { git = \"a\" }\n\n[build]\nsrc = \"src\"\n"
	out := opm.manifest_set_entry(src, "dependencies", "rivet", "{ git = \"b\" }")
	testing.expect(t, strings.contains(out, "zgx = { git = \"a\" }\nrivet = { git = \"b\" }\n\n[build]"))
	testing.expect(t, strings.contains(out, "# keep me"))
	out = opm.manifest_set_entry(out, "dependencies", "zgx", "{ git = \"c\" }")
	testing.expect(t, strings.contains(out, "zgx = { git = \"c\" }"))
	testing.expect(t, !strings.contains(out, "git = \"a\""))
	out2, removed := opm.manifest_remove_entry(out, "dependencies", "zgx")
	testing.expect(t, removed)
	testing.expect(t, !strings.contains(out2, "zgx"))
	testing.expect(t, strings.contains(out2, "# a comment"))
	_, removed = opm.manifest_remove_entry(out2, "dependencies", "nope")
	testing.expect(t, !removed)
	fresh := opm.manifest_set_entry("[package]\nname = \"y\"\n", "dependencies", "a", "{ git = \"z\" }")
	testing.expect_value(t, fresh, "[package]\nname = \"y\"\n\n[dependencies]\na = { git = \"z\" }\n")
	// The result must still parse.
	_, _, ok := opm.toml_parse(out2)
	testing.expect(t, ok)
}

ROOT :: "C:\\proj" when ODIN_OS == .Windows else "/proj"

@(test)
lock_roundtrip :: proc(t: ^testing.T) {
	l: opm.Lock
	l.version = opm.LOCK_VERSION
	l.inputs = "sha256-abc"
	root := opm.Lock_Package{module = "local/app", name = "app", source = .Root, path = ROOT}
	append(&root.deps, "github.com/z/zgx")
	dep := opm.Lock_Package {
		module   = "github.com/z/zgx",
		source   = .Git,
		git      = "https://user:secret@github.com/z/zgx",
		ref_kind = .Version,
		ref      = "v0.3.0",
		commit   = "0123456789abcdef0123456789abcdef01234567",
		hash     = "sha256-0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
	}
	append(&dep.aliases, "zgx")
	append(&dep.collections, opm.Collection{"zgx_assets", "assets"})
	append(&l.packages, dep, root)
	text := opm.write_lock_string(&l, ROOT)
	testing.expect(t, !strings.contains(text, "secret"))
	testing.expect(t, strings.index(text, "local/app") < strings.index(text, "github.com/z/zgx\"\nsource"))
	l2, ok := opm.parse_lock(text, ROOT, "odin.lock")
	testing.expect(t, ok)
	testing.expect_value(t, len(l2.packages), 2)
	p := opm.lock_find(&l2, "github.com/z/zgx")
	testing.expect(t, p != nil)
	if p != nil {
		testing.expect_value(t, p.commit, dep.commit)
		testing.expect_value(t, p.ref, "v0.3.0")
		testing.expect_value(t, p.git, "https://github.com/z/zgx")
		testing.expect_value(t, p.collections[0].path, "assets")
	}
	testing.expect_value(t, opm.write_lock_string(&l2, ROOT), text)
}

@(test)
package_clause :: proc(t: ^testing.T) {
	name, ok := opm.package_clause_name("// Copyright\n/* block /* nested */ */\n#+build linux\npackage   zsp\n")
	testing.expect(t, ok)
	testing.expect_value(t, name, "zsp")
	_, ok = opm.package_clause_name("import \"x\"")
	testing.expect(t, !ok)
}

@(test)
identifiers :: proc(t: ^testing.T) {
	testing.expect_value(t, opm.sanitize_identifier("zeron-state-protocol"), "zeron_state_protocol")
	testing.expect_value(t, opm.sanitize_identifier("1lib"), "_1lib")
	testing.expect(t, opm.is_identifier("zgx"))
	testing.expect(t, !opm.is_identifier("odin-http"))
}

@(test)
review_regressions :: proc(t: ^testing.T) {
	// Deeply nested values in an untrusted manifest are an error, not a crash.
	deep := strings.concatenate({"a = ", strings.repeat("[", 10_000), strings.repeat("]", 10_000)})
	_, _, ok := opm.toml_parse(deep)
	testing.expect(t, !ok)

	// Remote manifests cannot claim another module's identity...
	_, ok = opm.parse_manifest("[dependencies]\nx = { git = \"https://evil.example/x\", module = \"github.com/popular/lib\", version = \"v1.0.0\" }\n", "remote", "")
	testing.expect(t, !ok)
	// ...or pull from the local filesystem.
	_, ok = opm.parse_manifest("[dependencies]\nx = { git = \"file:///home/me/private\", version = \"v1.0.0\" }\n", "remote", "")
	testing.expect(t, !ok)
	_, ok = opm.parse_manifest("[dependencies]\nx = { git = \"/home/me/private\" }\n", "remote", "")
	testing.expect(t, !ok)
	// Local packages may do both.
	_, ok = opm.parse_manifest("[dependencies]\nx = { git = \"file:///srv/x\", module = \"example.com/x\" }\n", "local", "/proj")
	testing.expect(t, ok)

	// Passwords containing '@' are fully redacted.
	testing.expect_value(t, opm.redact_url("https://user:p@ss@github.com/a/b"), "https://***@github.com/a/b")
	testing.expect_value(t, opm.strip_credentials("https://user:p@ss@github.com/a/b"), "https://github.com/a/b")
	testing.expect_value(t, opm.redact_url("https://github.com/a/b@v1"), "https://github.com/a/b@v1")

	// Windows device names are rejected as aliases on every platform.
	_, ok = opm.parse_manifest("[dependencies]\naux = { git = \"https://h.com/a/b\" }\n", "local", "/proj")
	testing.expect(t, !ok)
}

@(test)
archive_entry_paths :: proc(t: ^testing.T) {
	good := [][2]string{{"odin", "odin"}, {"./a/b/", "a/b"}, {"a/./b", "a/b"}, {"./", ""}, {"dist/core/fmt.odin", "dist/core/fmt.odin"}}
	for g in good {
		p, ok := opm.archive_entry_path(g[0])
		testing.expectf(t, ok && p == g[1], "%q -> %q %v (want %q)", g[0], p, ok, g[1])
	}
	for b in ([]string{"../x", "a/../../x", "/etc/passwd", "C:/x", "a\\..\\x", "a/\x00b", "a//b"}) {
		_, ok := opm.archive_entry_path(b)
		testing.expectf(t, !ok, "%q should be rejected", b)
	}
}

@(test)
toolchain_assets :: proc(t: ^testing.T) {
	assets := []opm.Release_Asset{
		{name = "odin-linux-amd64-dev-2026-12.tar.gz"},
		{name = "odin-linux-arm64-dev-2026-12.tar.gz"},
		{name = "odin-macos-arm64-dev-2026-12.tar.gz"},
		{name = "odin-windows-amd64-dev-2026-12.zip"},
		{name = "odin-ubuntu-amd64-dev-2024-01.zip"},
		{name = "ols-x86_64-darwin.zip"},
		{name = "checksums.txt"},
	}
	a, ok, amb := opm.match_asset(assets, "linux-amd64")
	testing.expect(t, ok && !amb && a.name == "odin-linux-amd64-dev-2026-12.tar.gz", "linux-amd64 prefers .tar.gz")
	a, ok, _ = opm.match_asset(assets, "windows-amd64")
	testing.expect(t, ok && a.name == "odin-windows-amd64-dev-2026-12.zip", "windows-amd64")
	_, ok, _ = opm.match_asset(assets, "macos-amd64")
	testing.expect(t, !ok, "ols asset must not match macos-amd64")
	fork := []opm.Release_Asset{{name = "odin_zsp_x86_64_linux.tgz"}}
	a, ok, _ = opm.match_asset(fork, "linux-amd64")
	testing.expect(t, ok, "x86_64/underscore naming")
}

@(test)
toolchain_specs :: proc(t: ^testing.T) {
	s, ok := opm.parse_toolchain_spec("dev-2026-12")
	testing.expect(t, ok && s.module == opm.OFFICIAL_TOOLCHAIN && s.tag == "dev-2026-12", "official tag")
	s, ok = opm.parse_toolchain_spec("latest")
	testing.expect(t, ok && s.tag == "", "latest")
	s, ok = opm.parse_toolchain_spec("github.com/zeronsh/odin@zsp-v0.1.0")
	testing.expect(t, ok && s.module == "github.com/zeronsh/odin" && s.tag == "zsp-v0.1.0", "fork with tag")
	s, ok = opm.parse_toolchain_spec("https://github.com/zeronsh/odin.git")
	testing.expect(t, ok && s.module == "github.com/zeronsh/odin" && s.tag == "", "fork URL")
	for bad in ([]string{"gitlab.com/a/b@v1", "github.com/a@v1", "dev 2026", "-x", "a/../b@v1"}) {
		_, bok := opm.parse_toolchain_spec(bad)
		testing.expectf(t, !bok, "%q should be rejected", bad)
	}
	testing.expect(t, opm.artifact_url_ok(opm.OFFICIAL_TOOLCHAIN, "https://github.com/odin-lang/Odin/releases/download/dev-2026-12/odin-linux-amd64-dev-2026-12.tar.gz"), "release URL")
	testing.expect(t, !opm.artifact_url_ok(opm.OFFICIAL_TOOLCHAIN, "https://github.com/evil/Odin/releases/download/x/odin.tar.gz"), "other repo")
	testing.expect(t, !opm.artifact_url_ok(opm.OFFICIAL_TOOLCHAIN, "https://github.com/odin-lang/Odin/releases/download/../../../evil/x.tgz"), "traversal")
	testing.expect(t, !opm.artifact_url_ok(opm.OFFICIAL_TOOLCHAIN, "http://github.com/odin-lang/Odin/releases/download/x/odin.tar.gz"), "plain http")
}

@(test)
foreign_manifest :: proc(t: ^testing.T) {
	src := `[foreign.zgx]
tag = "v{version}"
dev = "./foreign/"
assets = { macos-arm64 = "zgx-foreign-macos-arm64.tar.gz", windows-amd64 = "zgx-foreign-windows-amd64.zip" }
`
	// A remote manifest may declare foreign libraries: they are data.
	m, ok := opm.parse_manifest(src, "remote", "")
	testing.expect(t, ok)
	if !ok do return
	testing.expect_value(t, len(m.foreign_libs), 1)
	f := m.foreign_libs[0]
	testing.expect_value(t, f.name, "zgx")
	testing.expect_value(t, f.dev, "foreign")
	testing.expect_value(t, f.tag, "v{version}")
	testing.expect_value(t, len(f.assets), 2)
	testing.expect_value(t, f.assets["windows-amd64"], "zgx-foreign-windows-amd64.zip")

	bads := []string {
		"[foreign.zgx]\nassets = { plan9-amd64 = \"x.tar.gz\" }",
		"[foreign.zgx]\nassets = { linux-amd64 = \"../x.tar.gz\" }",
		"[foreign.zgx]\nassets = { linux-amd64 = \"https://evil.example/x.tar.gz\" }",
		"[foreign.zgx]\nurl = \"https://evil.example/x.tar.gz\"",
		"[foreign.zgx]\ndev = \"../outside\"",
		"[foreign.zgx]\ntag = \"v{version}/../x\"\ndev = \"f\"",
		"[foreign.\"bad-name\"]\ndev = \"f\"",
		"[foreign.zgx]\ntag = \"v1\"",
		"[foreign]\nzgx = \"x\"",
		"foreign = 1",
		"[collections]\nforeign = \"src\"",
	}
	for b in bads {
		_, bok := opm.parse_manifest(b, "bad", "/proj")
		testing.expectf(t, !bok, "expected failure: %s", b)
	}
}

@(test)
foreign_lock_round_trip :: proc(t: ^testing.T) {
	src := `version = 1
inputs = "x"

[[package]]
module = "github.com/zeronsh/zgx/bindings/odin"
source = "git"
git = "https://github.com/zeronsh/zgx"
subdir = "bindings/odin"
version = "v0.3.0"
commit = "0123456789abcdef0123456789abcdef01234567"
hash = "sha256-0000000000000000000000000000000000000000000000000000000000000000"
foreign = [
  { name = "zgx", tag = "v0.3.0", platform = "macos-arm64", url = "https://github.com/zeronsh/zgx/releases/download/v0.3.0/zgx-foreign-macos-arm64.tar.gz", sha256 = "sha256-1111111111111111111111111111111111111111111111111111111111111111" },
  { name = "zgx", tag = "v0.3.0", platform = "linux-amd64", url = "https://github.com/zeronsh/zgx/releases/download/v0.3.0/zgx-foreign-linux-amd64.tar.gz" },
]
`
	l, ok := opm.parse_lock(src, "/proj", "odin.lock")
	testing.expect(t, ok)
	if !ok do return
	testing.expect_value(t, len(l.packages[0].foreign_libs), 2)
	out := opm.write_lock_string(&l, "/proj")
	// Sorted by name then platform, and parsed back the same.
	testing.expect(t, strings.index(out, "linux-amd64") < strings.index(out, "macos-arm64"))
	l2, ok2 := opm.parse_lock(out, "/proj", "odin.lock")
	testing.expect(t, ok2)
	testing.expect_value(t, opm.write_lock_string(&l2, "/proj"), out)

	// A URL outside the package's own releases is refused.
	bad, _ := strings.replace(src, "https://github.com/zeronsh/zgx/releases/download/v0.3.0/zgx-foreign-linux-amd64", "https://github.com/evil/zgx/releases/download/v0.3.0/zgx-foreign-linux-amd64", 1)
	_, bok := opm.parse_lock(bad, "/proj", "odin.lock")
	testing.expect(t, !bok)
}
