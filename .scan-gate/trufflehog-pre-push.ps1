[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"

$repoRoot = (& git rev-parse --show-toplevel 2>$null)
if ($repoRoot) {
    Set-Location $repoRoot.Trim()
}

. (Join-Path $PSScriptRoot "trufflehog-excludes.ps1")

$userBin = Join-Path $env:USERPROFILE "bin"
$localBin = Join-Path $env:USERPROFILE ".local\bin"
$env:PATH = "$userBin;$localBin;$env:PATH"

if (-not (Get-Command trufflehog -ErrorAction SilentlyContinue)) {
    $ensure = Join-Path (Get-Location) ".scan-gate\ensure-tools.ps1"
    if (Test-Path $ensure) {
        try { & $ensure } catch { }
        $env:PATH = "$userBin;$localBin;$env:PATH"
    }
}

if (-not (Get-Command trufflehog -ErrorAction SilentlyContinue)) {
    [Console]::Error.WriteLine("trufflehog is required but was not found in PATH.")
    [Console]::Error.WriteLine("Run .scan-gate/ensure-tools.ps1 or .scan-gate/repository-bootstrap.ps1.")
    exit 127
}

$zeroRef = "0000000000000000000000000000000000000000"

# A starting point for trufflehog: any parent of a new commit is safe, because it
# cannot contain a new commit. Takes the one with the shortest walk to the head.
function Get-PushScanBase([string]$Head, [string[]]$Parents) {
    if ($Parents.Count -le 1) {
        return $Parents | Select-Object -First 1
    }
    return $Parents | Sort-Object { [int](git rev-list --count "${_}..${Head}") } | Select-Object -First 1
}

function Get-PushBranchName([string]$LocalRef) {
    if ($LocalRef -match '^refs/heads/(.+)$') {
        return $Matches[1]
    }
    return $LocalRef
}

function Read-PrePushStdinLines {
    # Git feeds pre-push ref lines on stdin. With powershell.exe -File, $input is often empty;
    # [Console]::In matches bash reading stdin in the hook.
    $lines = [System.Collections.Generic.List[string]]::new()
    try {
        while ($null -ne ($line = [Console]::In.ReadLine())) {
            $trimmed = "$line".Trim()
            if ($trimmed -ne "") {
                $lines.Add($trimmed)
            }
        }
    } catch {
        # stdin closed or unavailable
    }
    if ($lines.Count -eq 0) {
        foreach ($line in @($input)) {
            $trimmed = "$line".Trim()
            if ($trimmed -ne "") {
                $lines.Add($trimmed)
            }
        }
    }
    return @($lines)
}

# trufflehog opens a repository with a library that rejects some clones (for example
# extensions.worktreeConfig, set by sparse checkout) and cannot read borrowed objects.
# So it gets an empty repository that borrows this one's objects, holding itself only
# the commits the library reads: the start and the end of the walk.
function New-ScanRepo([string]$Dir, [string[]]$Commits) {
    $objects = (git rev-parse --path-format=absolute --git-path objects).Trim()
    $shallow = (git rev-parse --path-format=absolute --git-path shallow).Trim()
    # A hook can export these; they would point git back at the real repository.
    Remove-Item Env:GIT_DIR, Env:GIT_WORK_TREE, Env:GIT_INDEX_FILE, Env:GIT_COMMON_DIR, Env:GIT_OBJECT_DIRECTORY -ErrorAction SilentlyContinue
    git init -q --template= $Dir
    # Copy before borrowing: git does not write an object it can already see.
    foreach ($sha in $Commits) {
        $raw = Join-Path $Dir "commit.raw"
        # cmd writes the bytes unchanged; a PowerShell pipe would re-encode them.
        & $env:ComSpec /c "git cat-file commit $sha > `"$raw`""
        $written = (git --git-dir="$Dir/.git" hash-object -w -t commit $raw).Trim()
        if ($written -ne (git rev-parse $sha).Trim()) {
            throw "TruffleHog: could not copy commit $sha for the scan."
        }
    }
    if (Test-Path -LiteralPath $shallow) {
        Copy-Item -LiteralPath $shallow -Destination "$Dir/.git/shallow"
    }
    # Read every file as it is. Git for Windows converts Word, PDF and RTF files with a
    # program that trufflehog's git cannot start, and the rest is then silently not scanned.
    [void](New-Item -ItemType Directory -Force -Path "$Dir/.git/info")
    # WriteAllText, not ">": PowerShell 5.1 would write UTF-16, which git cannot read.
    [System.IO.File]::WriteAllText("$Dir/.git/info/attributes", "* !diff`n")
    [System.IO.File]::WriteAllText("$Dir/.git/objects/info/alternates", "$objects`n")
    # The tree is not copied, so this proves the borrowed objects can be read.
    git --git-dir="$Dir/.git" cat-file -e "$($Commits[0])^{tree}"
    if ($LASTEXITCODE -ne 0) {
        throw "TruffleHog: cannot read this clone's objects from the scan repo; blocking."
    }
}

function Invoke-ScanPush([string]$LocalRef, [string]$LocalSha, [string]$RemoteSha) {
    $branch = Get-PushBranchName $LocalRef
    $head = (git rev-parse --verify --quiet "${LocalSha}^{commit}")
    # 1 means "not a commit". Anything else is a Git that could not run, which must not pass.
    if ($LASTEXITCODE -notin 0, 1) {
        [Console]::Error.WriteLine("TruffleHog: Git could not read ${branch}; blocking.")
        exit 1
    }
    if (-not $head) {
        Write-Host "${branch} is not a commit; skipping TruffleHog scan."
        return
    }
    $head = $head.Trim()
    $exclude = @("--remotes=origin")
    if ($RemoteSha -and $RemoteSha -ne $zeroRef -and (git rev-parse --verify --quiet "${RemoteSha}^{commit}")) {
        $exclude += $RemoteSha
    }
    # --boundary marks the parents of the new commits with a leading "-".
    $listing = @(git rev-list --boundary $head --not $exclude)
    if ($LASTEXITCODE -ne 0) {
        [Console]::Error.WriteLine("TruffleHog: cannot list the commits being pushed on ${branch}.")
        exit 1
    }
    $commits = @($listing | Where-Object { $_ -and -not $_.StartsWith("-") })
    $parents = @($listing | Where-Object { $_ -and $_.StartsWith("-") } | ForEach-Object { $_.Substring(1) })
    if ($commits.Count -eq 0) {
        Write-Host "No new commits on ${branch}; skipping TruffleHog scan."
        return
    }

    # No parent means the push starts at a root commit: scan the whole history of head.
    $base = Get-PushScanBase $head $parents
    $since = @()
    if ($base) {
        $since = @("--since-commit", $base)
    }
    Write-Host "Running TruffleHog git scan on branch ${branch}: $($commits.Count) new commit(s)..."
    $excludes = @()
    if (Test-Path -LiteralPath ".trufflehog-exclude-paths") {
        $excludes = @("--exclude-paths", (Resolve-Path -LiteralPath ".trufflehog-exclude-paths").ProviderPath)
    }
    # --trust-local-git-config: scan the temporary repo in place instead of cloning it.
    # --fail-on-scan-errors: a commit that could not be read must not count as clean.
    $thArgs = @(
        "git", "file://.",
        "--config", (Resolve-Path -LiteralPath ".trufflehog.yaml").ProviderPath
    ) + $excludes + $since + @(
        "--branch", $head,
        "--results=verified,unknown,unverified",
        "--no-update",
        "--trust-local-git-config",
        "--fail-on-scan-errors"
    )
    # trufflehog does not report a failing "git log", so read the same diffs here first.
    # Quoted, because cmd eats an unquoted "^".
    $range = @($head) + @($base | Where-Object { $_ } | ForEach-Object { "`"^$_`"" })
    # cmd discards the output; PowerShell would collect the whole diff in memory.
    & $env:ComSpec /c "git log -p --no-textconv --full-history $($range -join ' ') >NUL"
    if ($LASTEXITCODE -ne 0) {
        [Console]::Error.WriteLine("TruffleHog: cannot read the commits being pushed on ${branch}; blocking.")
        exit 1
    }
    $scanRepo = Join-Path ([System.IO.Path]::GetTempPath()) ([System.IO.Path]::GetRandomFileName())
    try {
        New-ScanRepo $scanRepo (@($head) + @($base | Where-Object { $_ }))
        $code = Invoke-TrufflehogFiltered -ArgumentList $thArgs -OnlyCommits $commits -WorkingDirectory $scanRepo
    }
    finally {
        Remove-Item -LiteralPath $scanRepo -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($code -ne 0 -and $code -ne 183) {
        # cmd merges the streams; trufflehog prints its version on stderr.
        $version = & $env:ComSpec /c "trufflehog --version 2>&1"
        [Console]::Error.WriteLine("TruffleHog could not finish the scan, so the push is blocked. It needs version 3.99.9 or newer; you have: $version.")
        [Console]::Error.WriteLine("To update: delete the old trufflehog program and run .scan-gate/ensure-tools.ps1")
    }
    if ($code -ne 0) { exit $code }
}

# pre-commit reads git's stdin itself. It sets no TO_REF when the push includes a root commit.
$preCommitLocal = if ($env:PRE_COMMIT_TO_REF) { $env:PRE_COMMIT_TO_REF } else { $env:PRE_COMMIT_LOCAL_BRANCH }
if ($preCommitLocal) {
    $localRef = if ($env:PRE_COMMIT_LOCAL_BRANCH) { $env:PRE_COMMIT_LOCAL_BRANCH } else { $preCommitLocal }
    Invoke-ScanPush $localRef $preCommitLocal $env:PRE_COMMIT_FROM_REF
    exit 0
}

$scanned = $false
foreach ($line in Read-PrePushStdinLines) {
    if (-not $line) { continue }
    $parts = $line.Trim() -split '\s+'
    if ($parts.Count -lt 4) { continue }
    # A local ref such as "HEAD@{1 day ago}" holds spaces, so fields are counted from the right.
    $localRef = $parts[0..($parts.Count - 4)] -join ' '
    $localSha = $parts[-3]
    $remoteSha = $parts[-1]
    if ($localSha -eq $zeroRef) { continue }
    Invoke-ScanPush $localRef $localSha $remoteSha
    $scanned = $true
}

if (-not $scanned) {
    $upstream = (& git rev-parse --abbrev-ref '@{upstream}' 2>$null)
    if ($LASTEXITCODE -eq 0 -and $upstream) {
        $branch = (git branch --show-current).Trim()
        $base = (git rev-parse '@{upstream}').Trim()
        Invoke-ScanPush "refs/heads/$branch" "HEAD" $base
        $scanned = $true
    }
}

if (-not $scanned) {
    Write-Host "No push range and no upstream; skipping TruffleHog pre-push scan."
    exit 0
}
exit 0
