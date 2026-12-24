<#
.SYNOPSIS
    Système automatisé Windows -> GitHub Actions (macOS-15) pour tester RallyCopilot sur un vrai Simulateur iPhone,
    simuler un trajet de voiture en 3D et télécharger automatiquement les screenshots PNG + l'IPA.

.EXAMPLE
    .\scripts\run-ios-sim-test.ps1
    .\scripts\run-ios-sim-test.ps1 -TriggerDispatch
    .\scripts\run-ios-sim-test.ps1 -OpenScreenshots
#>
param(
    [string]$Repo = "acquet/rally",
    [switch]$TriggerDispatch,
    [switch]$OpenScreenshots
)

$ErrorActionPreference = "Stop"

# Resolve gh CLI (supports standard PATH install or Antigravity GitHub plugin wrapper)
$ghCmd = Get-Command gh -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source
if (-not $ghCmd) {
    $pluginGh = Join-Path $env:USERPROFILE ".gemini\config\plugins\github\skills\github\scripts\gh.cmd"
    if (Test-Path $pluginGh) {
        $ghCmd = $pluginGh
    } else {
        throw "GitHub CLI (gh) introuvable. Installe 'winget install GitHub.cli' ou connecte le plugin GitHub."
    }
}

$repoRoot = Split-Path -Parent $PSScriptRoot
$screenshotsDir = Join-Path $repoRoot "test-results\screenshots"
$distDir = Join-Path $repoRoot "dist"

if ($TriggerDispatch) {
    Write-Host "[1/4] Déclenchement manuel du workflow GitHub Actions sur $Repo..." -ForegroundColor Cyan
    & $ghCmd workflow run "RallyKit Tests & iOS IPA Build" -R $Repo --ref main
    Start-Sleep -Seconds 5
}

Write-Host "[2/4] Recherche du dernier run GitHub Actions sur $Repo..." -ForegroundColor Cyan
$run = $null
if (-not $TriggerDispatch) {
    $localSha = (git -C $repoRoot rev-parse HEAD 2>$null).Trim()
    if ($localSha) {
        $deadline = (Get-Date).AddSeconds(45)
        while ((Get-Date) -lt $deadline) {
            $runsJson = & $ghCmd run list -R $Repo --limit 5 --json databaseId,status,conclusion,headSha,displayTitle
            $runs = $runsJson | ConvertFrom-Json
            $matched = $runs | Where-Object { $_.headSha -eq $localSha } | Select-Object -First 1
            if ($matched) {
                $run = $matched
                break
            }
            Write-Host "    Attente du déclenchement du workflow pour le commit $($localSha.Substring(0, 7))..." -ForegroundColor DarkGray
            Start-Sleep -Seconds 3
        }
    }
}
if (-not $run) {
    $runJson = & $ghCmd run list -R $Repo --limit 1 --json databaseId,status,conclusion,headSha,displayTitle
    $run = ($runJson | ConvertFrom-Json)[0]
}
if (-not $run) {
    throw "Aucun workflow trouvé sur $Repo."
}

$runId = $run.databaseId
Write-Host " -> Run #$runId ($($run.displayTitle)) | Statut: $($run.status)" -ForegroundColor Yellow

if ($run.status -ne "completed") {
    Write-Host "[3/4] Suivi en direct du Simulateur iOS + tests unitaires + build IPA..." -ForegroundColor Cyan
    & $ghCmd run watch $runId -R $Repo --exit-status
    if ($LASTEXITCODE -ne 0) {
        Write-Host "`n[ERREUR] Le run #$runId a échoué. Logs d'erreur :" -ForegroundColor Red
        & $ghCmd run view $runId -R $Repo --log-failed
        exit 1
    }
} elseif ($run.conclusion -ne "success") {
    Write-Host "[ERREUR] Le dernier run #$runId s'est terminé en '$($run.conclusion)'." -ForegroundColor Red
    & $ghCmd run view $runId -R $Repo --log-failed
    exit 1
}

Write-Host "[4/4] Téléchargement des screenshots du Simulateur iOS et de l'IPA..." -ForegroundColor Cyan
if (Test-Path $screenshotsDir) { Remove-Item $screenshotsDir -Recurse -Force }
New-Item -ItemType Directory -Path $screenshotsDir -Force | Out-Null
New-Item -ItemType Directory -Path $distDir -Force | Out-Null

& $ghCmd run download $runId -R $Repo -n RallyCopilotApp-UI-Screenshots -D $screenshotsDir
if (Test-Path (Join-Path $distDir "RallyCopilotApp.ipa")) {
    Remove-Item (Join-Path $distDir "RallyCopilotApp.ipa") -Force
}
& $ghCmd run download $runId -R $Repo -n RallyCopilotApp-iOS-IPA -D $distDir

Write-Host "`nScreenshots capturés dans $screenshotsDir :" -ForegroundColor Green
Get-ChildItem $screenshotsDir -Filter "*.png" | Sort-Object Name | ForEach-Object {
    Write-Host ("  - {0} ({1:N0} Ko)" -f $_.Name, ($_.Length / 1KB))
}

if ($OpenScreenshots) {
    Invoke-Item $screenshotsDir
}
