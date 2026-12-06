# Windows smoke test: real git repositories, junctions, build, offline, verify.
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$opm = Join-Path $root "opm.exe"
$work = Join-Path $root "tests\.work-win"
if (Test-Path $work) { cmd /c "attrib -r `"$work\*`" /s /d >nul 2>&1"; Remove-Item -Recurse -Force $work }
New-Item -ItemType Directory -Force $work | Out-Null
$remote = Join-Path $work "remote"
$env:OPM_CACHE = Join-Path $work "cache"
$env:GIT_CONFIG_GLOBAL = Join-Path $work "gitconfig"
$env:GIT_CONFIG_NOSYSTEM = "1"
$remoteUrl = "file:///" + ($remote -replace '\\', '/') + "/"
git config --global user.name t; git config --global user.email t@t
git config --global init.defaultBranch main
git config --global core.autocrlf true   # must not affect snapshot hashes
git config --global url."$remoteUrl".insteadOf "https://git.test/"

function Fail($msg) { Write-Host "FAIL: $msg"; exit 1 }
function Repo($name) { $d = Join-Path $remote "acme\$name"; New-Item -ItemType Directory -Force $d | Out-Null; Set-Location $d; git init -q }
function Commit($msg, $tag) { git add -A; git commit -qm $msg; if ($tag) { git tag $tag } }

Repo "rivet"
Set-Content rivet.odin "package rivet`nversion :: proc() -> string { return `"rivet 0.2.0`" }"
Commit "c1" "v0.2.0"
Repo "zeron-state-protocol"
Set-Content odin.toml "[package]`nname = `"zsp`"`n[dependencies]`nrivet = { git = `"https://git.test/acme/rivet`", version = `"v0.2.0`" }"
Set-Content zsp.odin "package zsp`nimport `"pkg:git.test/acme/rivet`"`nhello :: proc() -> string { return rivet.version() }"
Commit "c1" "v1.0.0"

$app = Join-Path $work "app"
New-Item -ItemType Directory -Force $app | Out-Null
Set-Location $app
& $opm init; if ($LASTEXITCODE) { Fail "init" }
& $opm -v add git.test/acme/zeron-state-protocol --name zsp; if ($LASTEXITCODE) { Fail "add" }
Set-Content src\main.odin "package main`nimport `"core:fmt`"`nimport `"libs:zsp`"`nimport canon `"pkg:git.test/acme/zeron-state-protocol`"`nmain :: proc() { fmt.println(zsp.hello(), canon.hello()) }"
$out = & $opm run 2>&1 | Out-String
if ($out -notmatch "rivet 0.2.0 rivet 0.2.0") { Fail "run output: $out" }
Write-Host "ok: build and run with junctions"
$item = Get-Item ".opm\lib\zsp"
if (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { Fail "lib\zsp is not a junction" }
Write-Host "ok: .opm\lib\zsp is a reparse point"

& $opm verify; if ($LASTEXITCODE) { Fail "verify" }
Rename-Item $remote "$remote.off"
Remove-Item -Recurse -Force .opm
$out = & $opm run 2>&1 | Out-String
if ($out -notmatch "rivet 0.2.0") { Fail "offline rebuild: $out" }
Write-Host "ok: offline rebuild from cache"
Rename-Item "$remote.off" $remote
& $opm tree; if ($LASTEXITCODE) { Fail "tree" }
& $opm gc --dry-run; if ($LASTEXITCODE) { Fail "gc" }

# Same lock + fresh cache reproduces the same hashes despite core.autocrlf=true.
$lock1 = Get-Content odin.lock -Raw
$env:OPM_CACHE = Join-Path $work "cache2"
Remove-Item -Recurse -Force .opm
& $opm sync --locked; if ($LASTEXITCODE) { Fail "sync --locked on fresh cache" }
if ((Get-Content odin.lock -Raw) -ne $lock1) { Fail "lock changed" }
Write-Host "ok: reproducible on fresh cache"
# --- [exports]: packages of one repository under lib: ---------------------------
# Odin resolves relative imports lexically (from lib\http, "../internal" is
# lib\internal), so opm links the siblings that exported packages reach.
Repo "odinlibs"
New-Item -ItemType Directory -Force nbio, http, websocket, internal\util, deep | Out-Null
Set-Content nbio\nbio.odin "package nbio`nConn :: struct { fd: int }`ndial :: proc() -> Conn { return {7} }"
Set-Content http\http.odin "package http`nimport `"../nbio`"`nget :: proc(c: nbio.Conn) -> int { return c.fd * 2 }"
Set-Content websocket\websocket.odin "package websocket`nimport `"../http`"`nimport `"../nbio`"`nupgrade :: proc(c: nbio.Conn) -> int { return http.get(c) + 1 }"
Set-Content internal\util\util.odin "package util`ntwice :: proc(x: int) -> int { return x * 2 }"
Set-Content deep\deep.odin "package deep`nimport `"../internal/util`"`nf :: proc() -> int { return util.twice(3) }"
Set-Content odin.toml "[package]`nname = `"odinlibs`"`n[exports]`nnbio = `"./nbio`"`nhttp = `"./http`"`nwebsocket = `"./websocket`"`ndeep = `"./deep`""
Commit "c1" "v1.0.0"
$mono = Join-Path $work "mono"
New-Item -ItemType Directory -Force $mono | Out-Null
Set-Location $mono
& $opm init; if ($LASTEXITCODE) { Fail "init mono" }
& $opm add git.test/acme/odinlibs; if ($LASTEXITCODE) { Fail "add odinlibs" }
function Check($name, $src, $expect) {
    Set-Content src\main.odin $src
    $o = & $opm run 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0 -or $o -notmatch $expect) { Fail "$name`n$o" }
    Write-Host "ok: $name"
}
Check "relative imports between exported siblings; lib: = libs:" "package main`nimport `"core:fmt`"`nimport `"lib:websocket`"`nimport `"lib:nbio`"`nimport old `"libs:nbio`"`nmain :: proc() { c: nbio.Conn = old.dial(); fmt.println(websocket.upgrade(c)) }" "15"
Check "relative import of an unexported directory" "package main`nimport `"core:fmt`"`nimport `"lib:deep`"`nmain :: proc() { fmt.println(deep.f()) }" "6"
Check "lib: and pkg: are one package" "package main`nimport `"core:fmt`"`nimport `"lib:nbio`"`nimport canon `"pkg:git.test/acme/odinlibs/nbio`"`nmain :: proc() { c: nbio.Conn = canon.dial(); fmt.println(c.fd) }" "7"
$item = Get-Item ".opm\lib\internal"
if (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { Fail "lib\internal is not a junction" }

Write-Host "windows smoke test passed"
