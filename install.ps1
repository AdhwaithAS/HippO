$ErrorActionPreference = "Stop"

$IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)
if (-not $IsAdmin) {
    Write-Warning "Please run PowerShell in Administrator mode (right-click PowerShell -> Run as administrator) so Windows Firewall and background service setup can complete."
    if ([Environment]::UserInteractive) {
        $Reply = Read-Host "Continue without Administrator privileges? [y/N]"
        if ($Reply -notmatch "^[yY](es)?$") {
            Write-Host "Please re-run this installer in an Administrator PowerShell window."
            exit 1
        }
    }
}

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
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Invoke-WebRequest -UseBasicParsing -Uri "$BaseUrl/$Asset" -OutFile $TmpZip
    Invoke-WebRequest -UseBasicParsing -Uri "$BaseUrl/SHA256SUMS.txt" -OutFile $TmpSums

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

$CloudflaredPath = Join-Path $InstallDir "cloudflared.exe"
if (-not (Get-Command cloudflared -ErrorAction SilentlyContinue) -and -not (Test-Path $CloudflaredPath)) {
    Write-Host "Installing cloudflared for off-LAN quick tunnels..."
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $CfUrl = "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-windows-amd64.exe"
        Invoke-WebRequest -UseBasicParsing -Uri $CfUrl -OutFile $CloudflaredPath
        Write-Host "Installed cloudflared.exe to $CloudflaredPath"
    } catch {
        Write-Warning "Optional: could not install cloudflared automatically ($_). Install it manually for off-LAN quick tunnels."
    }
}

$UserPath = [Environment]::GetEnvironmentVariable("Path", "User")
$PathEntries = @($UserPath -split ";" | Where-Object { $_ -and $_.Trim() -ne "" })
if (-not ($PathEntries -contains $InstallDir)) {
    $NewPath = ($PathEntries + $InstallDir) -join ";"
    [Environment]::SetEnvironmentVariable("Path", $NewPath, "User")
    $env:Path = "$env:Path;$InstallDir"
}

& $BinPath init
& $BinPath service install

try {
    $ExistingRule = Get-NetFirewallRule -DisplayName "HippO Daemon" -ErrorAction SilentlyContinue
    if ($IsAdmin) {
        if ($ExistingRule) {
            Set-NetFirewallRule -DisplayName "HippO Daemon" -Profile Any -Enabled True -Action Allow | Out-Null
            Write-Host "Updated Windows Firewall rule for TCP port 7749 (HippO Daemon, Profile: Any)."
        } else {
            New-NetFirewallRule -DisplayName "HippO Daemon" -Direction Inbound -Protocol TCP -LocalPort 7749 -Action Allow -Profile Any | Out-Null
            Write-Host "Added Windows Firewall rule for TCP port 7749 (HippO Daemon, Profile: Any)."
        }
    } elseif (-not $ExistingRule) {
        Write-Host "Tip: If LAN/Wi-Fi connections are blocked by Windows Firewall, run in an Administrator PowerShell:"
        Write-Host "  New-NetFirewallRule -DisplayName 'HippO Daemon' -Direction Inbound -Protocol TCP -LocalPort 7749 -Action Allow -Profile Any"
    }
} catch {
    Write-Warning "Optional: could not configure Windows Firewall automatically ($_)."
}

Write-Host ""
Write-Host "Installed hippo.exe to $BinPath"
Write-Host "Next: hippo workspace add C:\path\to\repo && hippo pair"
