$ErrorActionPreference = "Stop"

$Repo = "adhwaithAS/hippo"
$InstallDir = Join-Path $env:LOCALAPPDATA "Hippo\bin"
$BinPath = Join-Path $InstallDir "hippo.exe"

New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null

if ((Test-Path "Cargo.toml") -and (Test-Path "crates\hippo-daemon")) {
    Write-Host "Building hippo.exe from local source..."
    cargo build --release --locked -p hippo-daemon
    Copy-Item "target\release\hippo.exe" $BinPath -Force
} else {
    $Asset = "hippo-windows-x86_64.zip"
    $BaseUrl = "https://github.com/$Repo/releases/latest/download"
    $TmpZip = Join-Path $env:TEMP $Asset
    $TmpSums = Join-Path $env:TEMP "hippo-SHA256SUMS.txt"
    Write-Host "Downloading $BaseUrl/$Asset and SHA256SUMS.txt..."
    Invoke-WebRequest -Uri "$BaseUrl/$Asset" -OutFile $TmpZip
    Invoke-WebRequest -Uri "$BaseUrl/SHA256SUMS.txt" -OutFile $TmpSums

    $ExpectedLine = Get-Content $TmpSums | Where-Object { $_ -match "\s+\.?/?$([regex]::Escape($Asset))$" } | Select-Object -First 1
    if (-not $ExpectedLine) {
        Remove-Item $TmpZip, $TmpSums -Force -ErrorAction SilentlyContinue
        throw "Checksum entry for $Asset not found in SHA256SUMS.txt"
    }
    $ExpectedHash = ($ExpectedLine -split "\s+")[0].ToLowerInvariant()
    $ActualHash = (Get-FileHash -Path $TmpZip -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($ActualHash -ne $ExpectedHash) {
        Remove-Item $TmpZip, $TmpSums -Force -ErrorAction SilentlyContinue
        throw "Checksum verification failed for $Asset"
    }

    Expand-Archive -Path $TmpZip -DestinationPath $InstallDir -Force
    Remove-Item $TmpZip, $TmpSums -Force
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
