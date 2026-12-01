# Installs the anvil CLI on Windows from the latest GitHub release.
#
#   irm https://github.com/heurica-labs/anvil/releases/latest/download/install.ps1 | iex
#
# $env:ANVIL_VERSION = "v0.2.0"   install that release instead of the latest
# $env:ANVIL_INSTALL_DIR = "..."  where to put it (default: %LOCALAPPDATA%\Programs\anvil)
$ErrorActionPreference = "Stop"
$repo = "heurica-labs/anvil"
$asset = "anvil-windows-x86_64.zip"

if ($env:PROCESSOR_ARCHITECTURE -ne "AMD64") {
    throw "anvil: only x86_64 Windows builds exist so far. Build from source: https://github.com/$repo#install"
}

$base = if ($env:ANVIL_VERSION) { "https://github.com/$repo/releases/download/$($env:ANVIL_VERSION)" }
        else { "https://github.com/$repo/releases/latest/download" }
$dir = if ($env:ANVIL_INSTALL_DIR) { $env:ANVIL_INSTALL_DIR } else { Join-Path $env:LOCALAPPDATA "Programs\anvil" }

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("anvil-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $tmp | Out-Null
try {
    Write-Host "Downloading $asset..."
    Invoke-WebRequest -UseBasicParsing -Uri "$base/$asset" -OutFile (Join-Path $tmp $asset)
    Invoke-WebRequest -UseBasicParsing -Uri "$base/SHA256SUMS" -OutFile (Join-Path $tmp "SHA256SUMS")

    $line = Get-Content (Join-Path $tmp "SHA256SUMS") | Where-Object { $_ -match "\s$([regex]::Escape($asset))$" } | Select-Object -First 1
    $expected = if ($line) { ($line -split "\s+")[0].ToLower() } else { "" }
    $actual = (Get-FileHash -Algorithm SHA256 (Join-Path $tmp $asset)).Hash.ToLower()
    if (-not $expected -or $expected -ne $actual) { throw "anvil: checksum mismatch for $asset; not installing." }

    if (Test-Path $dir) { Remove-Item -Recurse -Force $dir }
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Expand-Archive -Path (Join-Path $tmp $asset) -DestinationPath $dir

    $userPath = [Environment]::GetEnvironmentVariable("Path", "User")
    if (-not (($userPath -split ";") -contains $dir)) {
        [Environment]::SetEnvironmentVariable("Path", (($userPath.TrimEnd(";") + ";" + $dir).TrimStart(";")), "User")
        Write-Host "Added $dir to your PATH (open a new terminal to use it)."
    }
    $env:Path = "$dir;$env:Path"
    Write-Host "Installed $(& (Join-Path $dir 'anvil.exe') --version) to $dir"
    Write-Host "Next: anvil auth rica   (or: anvil config set api-key)"
}
finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
