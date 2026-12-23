#Requires -RunAsAdministrator
$ErrorActionPreference = "Continue"
Start-Transcript -Path "c:\Users\eloi\Documents\RallyApp\scripts\install_swift.log" -Force

Write-Host "=========================================================" -ForegroundColor Cyan
Write-Host " RallyApp — Installation Swift 6.4.4 Toolchain (Windows) " -ForegroundColor Cyan
Write-Host "=========================================================" -ForegroundColor Cyan

# 1. Enable Windows Developer Mode (needed by SwiftPM for symlinks)
Write-Host "`n[1/4] Activation du Mode Developpeur Windows..." -ForegroundColor Yellow
$unlockKey = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock"
if (-not (Test-Path $unlockKey)) {
    New-Item -Path $unlockKey -Force | Out-Null
}
Set-ItemProperty -Path $unlockKey -Name "AllowDevelopmentWithoutDevLicense" -Type DWord -Value 1
Write-Host "Mode Developpeur active." -ForegroundColor Green

# 2. Install Visual Studio 2022 Build Tools (VC++ Tools + Windows 11 SDK)
Write-Host "`n[2/4] Installation Visual Studio 2022 Build Tools (VC Tools + Windows 11 SDK)..." -ForegroundColor Yellow
winget install --id Microsoft.VisualStudio.2022.BuildTools --exact --silent --accept-package-agreements --accept-source-agreements --custom "--add Microsoft.VisualStudio.Component.VC.Tools.x86.x64 --add Microsoft.VisualStudio.Component.Windows11SDK.22621"
Write-Host "VS Build Tools code retour: $LASTEXITCODE"

# 3. Install Git
Write-Host "`n[3/4] Installation Git..." -ForegroundColor Yellow
winget install --id Git.Git --exact --silent --accept-package-agreements --accept-source-agreements
Write-Host "Git code retour: $LASTEXITCODE"

# 4. Install Swift 6.4.4 Toolchain
Write-Host "`n[4/4] Installation Swift 6.4.4 Toolchain..." -ForegroundColor Yellow
winget install --id Swift.Toolchain --exact --silent --accept-package-agreements --accept-source-agreements
Write-Host "Swift code retour: $LASTEXITCODE"

# Refresh PATH and verify
$env:Path = [System.Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [System.Environment]::GetEnvironmentVariable("Path", "User")
Write-Host "`n=== Verification ===" -ForegroundColor Cyan
swift --version
git --version
Write-Host "`nTermine !" -ForegroundColor Green
Stop-Transcript
