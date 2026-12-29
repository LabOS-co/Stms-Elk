[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"

function Test-LabOsScanGateSkip {
    return ($env:CI -eq 'true') `
        -or [bool]$env:JENKINS_URL `
        -or ($env:GITHUB_ACTIONS -eq 'true') `
        -or ($env:LABOS_SCAN_GATE_SKIP -eq '1')
}

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
try {
    $repoRoot = (& git rev-parse --show-toplevel 2>$null).Trim()
    if (-not $repoRoot) { throw "not a git repo" }
} catch {
    $repoRoot = (Get-Location).Path
}
Set-Location $repoRoot

$ensureTools = Join-Path $repoRoot ".scan-gate/ensure-tools.ps1"
if (-not (Test-Path $ensureTools) -and (Test-Path (Join-Path $scriptDir "ensure-tools.ps1"))) {
    $ensureTools = Join-Path $scriptDir "ensure-tools.ps1"
}

if ((Test-Path $ensureTools) -and -not (Test-LabOsScanGateSkip)) {
    & $ensureTools
} elseif (-not (Test-Path $ensureTools) -and -not (Test-LabOsScanGateSkip)) {
    Write-Host "ensure-tools.ps1 not found; checking PATH only." -ForegroundColor Yellow
}

$missing = $false
if (-not (Get-Command pre-commit -ErrorAction SilentlyContinue)) {
    Write-Host "pre-commit is not installed. Run .scan-gate/repository-bootstrap.ps1 or: py -m pip install --user pre-commit" -ForegroundColor Red
    $missing = $true
}
if (-not (Get-Command trufflehog -ErrorAction SilentlyContinue)) {
    Write-Host "trufflehog is not installed. Run .scan-gate/repository-bootstrap.ps1 or install from GitHub releases." -ForegroundColor Red
    $missing = $true
}
if ($missing) {
    exit 127
}

$usesHusky = $false
if (Test-Path ".husky") {
    $usesHusky = $true
} elseif (Test-Path ".git/hooks/pre-commit") {
    $hookText = Get-Content ".git/hooks/pre-commit" -Raw -ErrorAction SilentlyContinue
    if ($hookText -match 'husky') {
        $usesHusky = $true
    }
}

if ($usesHusky) {
    Write-Host "This repository uses Husky for Git hooks."
    Write-Host "Do not run 'pre-commit install' here - wire scan-gate from .husky/* (for LaaS: pnpm install)."
    exit 0
}

if (-not (Test-Path ".pre-commit-config.yaml") -and (Test-Path ".pre-commit-config.windows.yaml")) {
    Copy-Item ".pre-commit-config.windows.yaml" ".pre-commit-config.yaml"
    Write-Host "Copied .pre-commit-config.windows.yaml to .pre-commit-config.yaml"
}

pre-commit install --hook-type pre-commit --hook-type pre-push
if ($LASTEXITCODE -ne 0) {
    exit $LASTEXITCODE
}

# After "pre-commit install", which moves a foreign pre-push hook over pre-push.legacy.
# A foreign one (for example Git LFS) is moved aside, and the gate's file runs it first.
$hooks = (& git rev-parse --git-path hooks).Trim()
$legacy = Join-Path $hooks "pre-push.legacy"
$chained = Join-Path $hooks "pre-push.labos-chained"
$foreign = (Test-Path -LiteralPath $legacy) -and -not (Select-String -LiteralPath $legacy -SimpleMatch 'labos-scan-gate:pre-push-legacy' -Quiet)
if ($foreign -and (Test-Path -LiteralPath $chained) -and ((Get-Content -Raw -LiteralPath $legacy) -cne (Get-Content -Raw -LiteralPath $chained))) {
    Write-Host "WARNING: $legacy and $chained hold two different hooks, so both are left as they are." -ForegroundColor Yellow
    Write-Host "Until one is removed, $chained does not run and, on Windows, every push can be refused." -ForegroundColor Yellow
    Write-Host "If the newer hook ($legacy) is the one you need, run from the repository root:" -ForegroundColor Yellow
    Write-Host "  Remove-Item `"$chained`"; .\.scan-gate\install-hooks.ps1" -ForegroundColor Yellow
} else {
    # Ours is written beside first: if that fails, the old hook is still where it runs.
    Copy-Item -LiteralPath (Join-Path $scriptDir "pre-push-legacy.sh") -Destination "$legacy.new" -Force
    if ($IsLinux -or $IsMacOS) {
        chmod +x "$legacy.new"
    }
    if ($foreign) {
        Move-Item -LiteralPath $legacy -Destination $chained -Force
        Write-Host "The pre-push hook this clone already had is now $chained; it still runs on every push."
    }
    Move-Item -LiteralPath "$legacy.new" -Destination $legacy -Force
}

pre-commit install-hooks
if ($LASTEXITCODE -ne 0) {
    exit $LASTEXITCODE
}

Write-Host "Scan gate installed for pre-commit and pre-push."
