[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"

# The push scan stops clean pushes of several commits with an older one.
$LabOsMinTrufflehog = [version]'3.99.9'

function Test-LabOsScanGateSkip {
    return ($env:CI -eq 'true') `
        -or [bool]$env:JENKINS_URL `
        -or ($env:GITHUB_ACTIONS -eq 'true') `
        -or ($env:LABOS_SCAN_GATE_SKIP -eq '1')
}

function Add-LabOsPathDir {
    param([string]$Dir)
    if (-not $Dir) { return }
    if (-not (Test-Path $Dir)) {
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
    }
    $parts = $env:PATH -split ';' | Where-Object { $_ -ne '' }
    if ($parts -notcontains $Dir) {
        $env:PATH = "$Dir;$env:PATH"
    }
}

# Full path of the first py/python on PATH that really runs. Microsoft Store "App execution
# alias" stubs are on PATH but fail when run, so every match is probed, not just the first.
# Windows PowerShell 5.1 throws on native stderr under $ErrorActionPreference = "Stop",
# so a throw counts as "does not run".
function Get-LabOsWorkingPython {
    $ErrorActionPreference = 'Continue'
    foreach ($name in 'py', 'python') {
        foreach ($command in @(Get-Command $name -All -CommandType Application -ErrorAction SilentlyContinue)) {
            try {
                & $command.Source -c "import sys" *> $null
                if ($LASTEXITCODE -eq 0) { return $command.Source }
            } catch {
                continue
            }
        }
    }
    return $null
}

function Get-LabOsPythonScriptsDir {
    $python = Get-LabOsWorkingPython
    if (-not $python) { return $null }
    try {
        return (& $python -c "import sysconfig; print(sysconfig.get_path('scripts', 'nt_user'))")
    } catch {
        return $null
    }
}

function Save-LabOsPathProfile {
    $marker = '# LabOS scan-gate PATH'
    $pyScripts = Get-LabOsPythonScriptsDir
    $pathAssign = '$env:PATH = "$env:USERPROFILE\bin;$env:USERPROFILE\.local\bin;'
    if ($pyScripts) {
        $pathAssign += $pyScripts.Trim() + ';'
    }
    $pathAssign += '$env:PATH"'

    $profilePath = $null
    if ($env:LABOS_SCAN_GATE_PROFILE_DIR) {
        $profileDir = $env:LABOS_SCAN_GATE_PROFILE_DIR
        if (-not (Test-Path $profileDir)) {
            New-Item -ItemType Directory -Path $profileDir -Force | Out-Null
        }
        $profilePath = Join-Path $profileDir "Microsoft.PowerShell_profile.ps1"
    } elseif ($PROFILE) {
        $profilePath = $PROFILE
        $profileDir = Split-Path $profilePath
        if ($profileDir -and -not (Test-Path $profileDir)) {
            New-Item -ItemType Directory -Path $profileDir -Force | Out-Null
        }
    } else {
        return
    }

    if (-not (Test-Path $profilePath)) {
        New-Item -ItemType File -Path $profilePath -Force | Out-Null
    }
    $existing = Get-Content $profilePath -Raw -ErrorAction SilentlyContinue
    if ($existing -and $existing.Contains($marker)) {
        return
    }
    Add-Content -Path $profilePath -Value "`n$marker`n$pathAssign`n"
    Write-Host "LABOS scan-gate: added PATH snippet to $profilePath (restart Cursor/VS Code)."
}

function Install-LabOsTrufflehogWindows {
    param([string]$DestDir)
    Add-LabOsPathDir $DestDir

    if (Get-Command bash -ErrorAction SilentlyContinue) {
        & bash -c 'curl -sSfL https://raw.githubusercontent.com/trufflesecurity/trufflehog/main/scripts/install.sh | sh -s -- -b "$HOME/bin"'
        if (Get-Command trufflehog -ErrorAction SilentlyContinue) {
            return
        }
        Write-Host "Official bash installer did not put trufflehog on PATH; trying GitHub release..."
    }

    Install-LabOsTrufflehogRelease -DestDir $DestDir
}

# Invoke-WebRequest has no limit for a slow or stalled transfer, so the update uses this.
function Save-LabOsDownload {
    param([string]$Url, [string]$Path, [int]$TimeoutSec)
    $client = New-Object System.Net.WebClient
    $client.Headers['User-Agent'] = 'LabOS-scan-gate'
    try {
        $download = $client.DownloadFileTaskAsync($Url, $Path)
        if (-not $download.Wait($TimeoutSec * 1000)) {
            $client.CancelAsync()
            throw "The download took more than $TimeoutSec seconds."
        }
    } finally {
        $client.Dispose()
    }
}

# Downloads the latest release and puts trufflehog.exe into $DestDir. TimeoutSec limits the
# whole archive download; 0 waits without limit.
function Install-LabOsTrufflehogRelease {
    param([string]$DestDir, [int]$TimeoutSec = 0)
    # The progress bar makes downloads far slower in Windows PowerShell 5.1.
    $ProgressPreference = 'SilentlyContinue'
    $headers = @{ 'User-Agent' = 'LabOS-scan-gate' }
    $rel = Invoke-RestMethod -Uri 'https://api.github.com/repos/trufflesecurity/trufflehog/releases/latest' -Headers $headers -TimeoutSec $TimeoutSec
    $asset = $rel.assets | Where-Object { $_.name -match 'windows_amd64\.(tar\.gz|zip)$' } | Select-Object -First 1
    if (-not $asset) {
        throw "No windows_amd64 asset in the latest trufflehog release."
    }
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("trufflehog-dl-" + [guid]::NewGuid().ToString())
    New-Item -ItemType Directory -Path $tmp | Out-Null
    try {
        $archive = Join-Path $tmp $asset.name
        if ($TimeoutSec) {
            Save-LabOsDownload $asset.browser_download_url $archive $TimeoutSec
        } else {
            Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $archive -Headers $headers -UseBasicParsing
        }
        if ($asset.name -like '*.zip') {
            Expand-Archive -Path $archive -DestinationPath $tmp -Force
        } else {
            # Started from Git Bash, "tar" is GNU tar, which reads "C:" as a host name.
            $tar = Join-Path $env:SystemRoot 'System32\tar.exe'
            if (-not (Test-Path $tar)) { $tar = 'tar' }
            & $tar -xf $archive -C $tmp
            if ($LASTEXITCODE -ne 0) { throw "Could not unpack $($asset.name)." }
        }
        $exe = Get-ChildItem -Path $tmp -Filter trufflehog.exe -Recurse | Select-Object -First 1
        if (-not $exe) {
            throw "trufflehog.exe not found in release archive $($asset.name)."
        }
        Copy-Item $exe.FullName (Join-Path $DestDir "trufflehog.exe") -Force
    } finally {
        Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
    }
}

# $null when it cannot be read, for example "dev". Older releases print it on stderr, which
# throws under "Stop".
function Get-LabOsTrufflehogVersion {
    param([string]$Path)
    $ErrorActionPreference = 'Continue'
    try {
        $output = (& $Path --version 2>&1 | ForEach-Object { "$_" }) -join "`n"
    } catch {
        return $null
    }
    if ($output -match '(?m)^trufflehog v?(\d+\.\d+\.\d+)') { return [version]$Matches[1] }
    return $null
}

# For the closing report. Same stderr rule as above.
function Get-LabOsTrufflehogLine {
    $ErrorActionPreference = 'Continue'
    return "$(& trufflehog --version 2>&1 | Select-Object -First 1)"
}

# The copies a scan can run: those in the two user folders (the .sh and .ps1 push scans look
# there first, in opposite order, so both count), and only without one, the one on PATH.
function Get-LabOsTrufflehogCopies {
    $copies = @($userBin, $localBin |
        ForEach-Object { Join-Path $_ 'trufflehog.exe' } |
        Where-Object { Test-Path $_ })
    if ($copies.Count -gt 0) { return $copies }
    Get-Command trufflehog -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1 -ExpandProperty Source
}

# Also keeps the version of the copy on PATH: --version can take seconds on Windows, so the
# closing report must not have to run it again.
function Get-LabOsOldTrufflehogs {
    param([switch]$Quiet)
    $found = (Get-Command trufflehog -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1).Source
    $script:shownTrufflehog = $null
    foreach ($path in @(Get-LabOsTrufflehogCopies)) {
        $version = Get-LabOsTrufflehogVersion $path
        if ($null -eq $version) {
            if (-not $Quiet) {
                Write-Host "LABOS scan-gate: cannot read the version of $path; leaving it as it is."
            }
        } else {
            if ($path -eq $found) { $script:shownTrufflehog = "trufflehog $version" }
            if ($version -lt $LabOsMinTrufflehog) { $path }
        }
    }
}

# Copy next to the target, then swap in one step, so the old program never disappears.
function Copy-LabOsFileSafely {
    param([string]$Source, [string]$Destination)
    $new = "$Destination.new.$PID"
    $backup = "$Destination.old.$PID"
    try {
        Copy-Item $Source $new -Force
        if (Test-Path $Destination) {
            (Get-Item $Destination -Force).IsReadOnly = $false
            # Without a backup name, a failed Replace can delete the target.
            [System.IO.File]::Replace($new, $Destination, $backup)
        } else {
            Move-Item $new $Destination
        }
    } finally {
        if (-not (Test-Path $Destination) -and (Test-Path $backup)) { Move-Item $backup $Destination }
        Remove-Item $new, $backup -Force -ErrorAction SilentlyContinue
    }
}

# Downloads once into $Stage, then replaces each old copy. A copy outside the user folders
# is not ours: it stays, and a newer one goes into the user bin folder.
function Set-LabOsNewTrufflehog {
    param([string]$Stage, [string[]]$OldPaths, [int]$TimeoutSec)
    Install-LabOsTrufflehogRelease -DestDir $Stage -TimeoutSec $TimeoutSec
    $new = Join-Path $Stage 'trufflehog.exe'
    $version = Get-LabOsTrufflehogVersion $new
    if ($null -eq $version -or $version -lt $LabOsMinTrufflehog) {
        throw "The downloaded trufflehog is not $LabOsMinTrufflehog or newer."
    }
    $failure = $null
    foreach ($path in $OldPaths) {
        $dir = Split-Path $path
        if ($dir -ne $localBin) { $dir = $userBin }
        try {
            Copy-LabOsFileSafely $new (Join-Path $dir 'trufflehog.exe')
        } catch {
            $failure = $_
        }
    }
    if ($failure) { throw $failure }
}

# Never fails: commits still work with an old trufflehog. A failed update is not tried again
# for a day, the same rule and stamp file as ensure-tools.sh.
function Update-LabOsTrufflehog {
    $stamp = Join-Path $env:USERPROFILE '.cache\labos-scan-gate\trufflehog-update-tried'
    $again = '$env:LABOS_SCAN_GATE_UPDATE_NOW=1; .scan-gate/ensure-tools.ps1'
    # 90 seconds is about 80 MB at 1 MB/s: enough for an office line.
    $limit = 90
    # A replaced program that was still running leaves a backup behind.
    Remove-Item "$userBin\trufflehog.exe.old.*", "$localBin\trufflehog.exe.old.*" -Force -ErrorAction SilentlyContinue
    # So does a new file that was held open. CreationTime, because a copy keeps the release's write time.
    Get-Item "$userBin\trufflehog.exe.new.*", "$localBin\trufflehog.exe.new.*" -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.CreationTime -lt (Get-Date).AddDays(-1) } | Remove-Item -Force -ErrorAction SilentlyContinue
    $old = @(Get-LabOsOldTrufflehogs)
    if ($old.Count -eq 0) {
        Remove-Item $stamp -Force -ErrorAction SilentlyContinue
        return
    }
    if ($env:LABOS_SCAN_GATE_UPDATE_NOW -eq '1') {
        $limit = 0
    } elseif ((Test-Path $stamp) -and (Get-Item $stamp).LastWriteTime -gt (Get-Date).AddDays(-1)) {
        Write-Host "LABOS scan-gate: trufflehog update failed less than a day ago, not retrying. Now: $again"
        return
    }
    Write-Host "LABOS scan-gate: trufflehog is older than $LabOsMinTrufflehog, updating (up to 80 MB)..."
    $stage = Join-Path ([System.IO.Path]::GetTempPath()) ("trufflehog-new-" + [guid]::NewGuid().ToString())
    $reason = 'the old program is still found'
    try {
        New-Item -ItemType Directory -Path (Split-Path $stamp), $stage -Force | Out-Null
        Set-Content $stamp (Get-Date -Format o)
        Set-LabOsNewTrufflehog -Stage $stage -OldPaths $old -TimeoutSec $limit
    } catch {
        $reason = "$($_.Exception.GetBaseException().Message)"
    } finally {
        Remove-Item -Recurse -Force $stage -ErrorAction SilentlyContinue
    }
    $old = @(Get-LabOsOldTrufflehogs -Quiet)
    if (-not (Get-Command trufflehog -ErrorAction SilentlyContinue)) {
        Write-Warning "LABOS scan-gate: the update left no trufflehog ($reason). Installing it again."
    } elseif ($old.Count -eq 0) {
        Remove-Item $stamp -Force -ErrorAction SilentlyContinue
    } else {
        Write-Warning ("LABOS scan-gate could not update trufflehog ($($old -join ', ')): $reason`n" +
            "Commits still work, but a push of several commits may be stopped. Check the network and close running scans. To try again now, with no time limit: $again (or get it from https://github.com/trufflesecurity/trufflehog/releases)")
    }
}

if (Test-LabOsScanGateSkip) {
    Write-Output "LABOS scan-gate: skipping tool auto-install (CI/automation)."
    exit 0
}

$userBin = Join-Path $env:USERPROFILE "bin"
$localBin = Join-Path $env:USERPROFILE ".local\bin"
Add-LabOsPathDir $userBin
Add-LabOsPathDir $localBin
$pyScripts = Get-LabOsPythonScriptsDir
if ($pyScripts) { Add-LabOsPathDir $pyScripts }

$havePreCommit = $null -ne (Get-Command pre-commit -ErrorAction SilentlyContinue)
$haveTrufflehog = $null -ne (Get-Command trufflehog -ErrorAction SilentlyContinue)
$shownTrufflehog = $null
if ($haveTrufflehog) {
    Update-LabOsTrufflehog
    # Ask again: the install below must run if nothing is left.
    $haveTrufflehog = $null -ne (Get-Command trufflehog -ErrorAction SilentlyContinue)
}

if ($havePreCommit -and $haveTrufflehog) {
    Save-LabOsPathProfile
    Write-Host "pre-commit: $(& pre-commit --version)"
    if (-not $shownTrufflehog) { $shownTrufflehog = Get-LabOsTrufflehogLine }
    Write-Host "trufflehog: $shownTrufflehog"
    exit 0
}

if (-not $havePreCommit) {
    $python = Get-LabOsWorkingPython
    if ($python) {
        & $python -m pip install --user pre-commit
        if ($LASTEXITCODE -ne 0) {
            & $python -m pip install --user --break-system-packages pre-commit
        }
    } else {
        Write-Error "No working Python found (Windows Store python aliases do not count). Turn them off (Settings > Apps > Advanced app settings > App execution aliases) or install Python, then run: py -m pip install --user pre-commit"
        exit 1
    }
}

$pyScripts = Get-LabOsPythonScriptsDir
if ($pyScripts) { Add-LabOsPathDir $pyScripts }

if (-not (Get-Command trufflehog -ErrorAction SilentlyContinue)) {
    try {
        Install-LabOsTrufflehogWindows -DestDir $userBin
        Add-LabOsPathDir $userBin
    } catch {
        Write-Error "trufflehog install failed: $_"
        Write-Error "Download trufflehog.exe from https://github.com/trufflesecurity/trufflehog/releases into $userBin"
        exit 1
    }
}

$missing = $false
if (-not (Get-Command pre-commit -ErrorAction SilentlyContinue)) {
    Write-Host "ERROR: pre-commit is still not on PATH after install." -ForegroundColor Red
    Write-Host "Add `$env:USERPROFILE\bin and Python user Scripts to your PowerShell profile PATH."
    $missing = $true
}
if (-not (Get-Command trufflehog -ErrorAction SilentlyContinue)) {
    Write-Host "ERROR: trufflehog is still not on PATH after install." -ForegroundColor Red
    $missing = $true
}

if ($missing) {
    exit 1
}

Save-LabOsPathProfile
Write-Host "pre-commit: $(& pre-commit --version)"
Write-Host "trufflehog: $(Get-LabOsTrufflehogLine)"
