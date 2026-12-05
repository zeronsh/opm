# opm installer for Windows.
#
#   irm https://raw.githubusercontent.com/zeronsh/opm/main/install.ps1 | iex
#
# Environment:
#   OPM_VERSION       release to install, e.g. v0.1.0 (default: latest)
#   OPM_INSTALL_DIR   install directory (default: %LOCALAPPDATA%\opm\bin)
#   OPM_RELEASES_URL  releases base URL (default: https://github.com/zeronsh/opm/releases)
#
# Re-running the installer updates an existing installation; so does `opm upgrade`.
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

$releases = if ($env:OPM_RELEASES_URL) { $env:OPM_RELEASES_URL.TrimEnd("/") } else { "https://github.com/zeronsh/opm/releases" }
$installDir = if ($env:OPM_INSTALL_DIR) { $env:OPM_INSTALL_DIR } else { Join-Path $env:LOCALAPPDATA "opm\bin" }

$arch = $env:PROCESSOR_ARCHITECTURE
if ($arch -ne "AMD64" -and $arch -ne "ARM64") { throw "opm install: unsupported architecture $arch" }
# Windows on ARM runs the amd64 build through emulation.
$asset = "opm-windows-amd64.exe"

$version = $env:OPM_VERSION
if (-not $version) {
    $resp = Invoke-WebRequest -Uri "$releases/latest" -Method Head -UseBasicParsing
    $final = $resp.BaseResponse.RequestMessage.RequestUri.AbsoluteUri
    if (-not $final) { $final = $resp.BaseResponse.ResponseUri.AbsoluteUri }
    $idx = $final.LastIndexOf("/tag/")
    if ($idx -lt 0) { throw "opm install: no releases found at $releases" }
    $version = $final.Substring($idx + 5)
}
if (-not $version.StartsWith("v")) { $version = "v$version" }

$tmp = Join-Path ([IO.Path]::GetTempPath()) ("opm-install-" + [Guid]::NewGuid())
New-Item -ItemType Directory -Force $tmp | Out-Null
try {
    Write-Host "Downloading opm $version ($asset)..."
    $exe = Join-Path $tmp "opm.exe"
    $sums = Join-Path $tmp "checksums.txt"
    Invoke-WebRequest -Uri "$releases/download/$version/$asset" -OutFile $exe -UseBasicParsing
    Invoke-WebRequest -Uri "$releases/download/$version/checksums.txt" -OutFile $sums -UseBasicParsing

    $expected = $null
    foreach ($line in Get-Content $sums) {
        $f = $line -split "\s+"
        if ($f.Count -ge 2 -and $f[1].TrimStart("*") -eq $asset) { $expected = $f[0].ToLower() }
    }
    if (-not $expected) { throw "opm install: $asset is not listed in checksums.txt" }
    $actual = (Get-FileHash -Algorithm SHA256 $exe).Hash.ToLower()
    if ($actual -ne $expected) { throw "opm install: checksum mismatch (expected $expected, got $actual)" }
    & $exe --version | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "opm install: the downloaded binary does not run on this system" }

    New-Item -ItemType Directory -Force $installDir | Out-Null
    $target = Join-Path $installDir "opm.exe"
    if (Test-Path $target) {
        # A running opm.exe cannot be overwritten, but it can be renamed away.
        $old = "$target.old"
        if (Test-Path $old) { Remove-Item -Force $old -ErrorAction SilentlyContinue }
        Move-Item -Force $target $old
    }
    Move-Item -Force $exe $target
    Write-Host "Installed $(& $target --version) to $target"

    $userPath = [Environment]::GetEnvironmentVariable("Path", "User")
    if (-not (($userPath -split ";") -contains $installDir)) {
        [Environment]::SetEnvironmentVariable("Path", (($userPath.TrimEnd(";") + ";" + $installDir).TrimStart(";")), "User")
        $env:Path = "$env:Path;$installDir"
        Write-Host "Added $installDir to your user PATH (restart open terminals to pick it up)."
    }
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Write-Host "note: opm needs git on PATH to fetch dependencies." }
    if (-not (Get-Command odin -ErrorAction SilentlyContinue)) { Write-Host "note: opm needs the Odin compiler (https://odin-lang.org/docs/install/)." }
    Write-Host "Update later with: opm upgrade"
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
