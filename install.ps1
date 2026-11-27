$ErrorActionPreference = "Stop"

$Repo = "adhwaithAS/hippo"
$InstallDir = Join-Path $env:LOCALAPPDATA "Hippo\bin"
$BinPath = Join-Path $InstallDir "hippo.exe"

New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null

if ((Test-Path "Cargo.toml") -and (Test-Path "crates\hippo-daemon")) {
    Write-Host "Building hippo.exe from local source..."
    cargo build --release -p hippo-daemon
    Copy-Item "target\release\hippo.exe" $BinPath -Force
} else {
    $Asset = "hippo-windows-x86_64.zip"
    $Url = "https://github.com/$Repo/releases/latest/download/$Asset"
    $TmpZip = Join-Path $env:TEMP $Asset
    Write-Host "Downloading $Url..."
    Invoke-WebRequest -Uri $Url -OutFile $TmpZip
    Expand-Archive -Path $TmpZip -DestinationPath $InstallDir -Force
    Remove-Item $TmpZip -Force
}

$UserPath = [Environment]::GetEnvironmentVariable("Path", "User")
if (-not ($UserPath -split ";" | Where-Object { $_ -eq $InstallDir })) {
    [Environment]::SetEnvironmentVariable("Path", "$UserPath;$InstallDir", "User")
    $env:Path = "$env:Path;$InstallDir"
}

& $BinPath init
& $BinPath service install

Write-Host ""
Write-Host "Installed hippo.exe to $BinPath"
Write-Host "Next: hippo workspace add C:\path\to\repo && hippo pair"
