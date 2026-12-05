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
$item = Get-Item ".opm\libs\zsp"
if (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { Fail "libs\zsp is not a junction" }
Write-Host "ok: .opm\libs\zsp is a reparse point"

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
Write-Host "windows smoke test passed"
