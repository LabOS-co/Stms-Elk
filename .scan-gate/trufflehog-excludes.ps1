# Path skips for built-in TruffleHog detectors.
# exclude_words in .trufflehog.yaml applies only to custom detectors.
# Repo-root file: .trufflehog-exclude-paths

function Get-TrufflehogExcludeCliArgs {
    if (Test-Path -LiteralPath ".trufflehog-exclude-paths") {
        return @("--exclude-paths", ".trufflehog-exclude-paths")
    }
    return @()
}

function Select-TrufflehogPaths {
    param([string[]]$Files)

    if (-not $Files) {
        return @()
    }
    if (-not (Test-Path -LiteralPath ".trufflehog-exclude-paths")) {
        return @($Files)
    }

    $patterns = @()
    foreach ($line in Get-Content -LiteralPath ".trufflehog-exclude-paths") {
        $trimmed = "$line".Trim()
        if ($trimmed -eq "" -or $trimmed.StartsWith("#")) {
            continue
        }
        try {
            [void][regex]::new($trimmed)
        } catch {
            Write-Host "TruffleHog: invalid regex in .trufflehog-exclude-paths, ignored: $trimmed"
            continue
        }
        $patterns += $trimmed
    }

    $kept = @()
    foreach ($f in $Files) {
        $normalized = $f -replace '\\', '/'
        $skip = $false
        foreach ($pattern in $patterns) {
            if ($normalized -cmatch $pattern) {
                $skip = $true
                break
            }
        }
        if ($skip) {
            Write-Host "TruffleHog: path excluded by .trufflehog-exclude-paths: $f"
        } else {
            $kept += $f
        }
    }
    return @($kept)
}

function Invoke-TrufflehogNativeRedirect {
    param(
        [string]$Exe,
        [string]$ArgumentLine,
        [string]$StdoutPath,
        [string]$StderrPath,
        [string]$WorkingDirectory
    )
    # Do not use Start-Process for trufflehog.exe: PowerShell copies $env: into a
    # case-sensitive hashtable and throws when both 'home' and 'HOME' exist (Git Bash,
    # SourceTree, mixed shells). cmd.exe via Process.Start inherits the OS environment.
    # cmd /c returns the exit code of the last command, which is trufflehog.
    # Do not add "& exit /b %ERRORLEVEL%": cmd expands it before trufflehog runs, so it is always 0.
    # The hook variables make "trufflehog git" replace our commit range with an empty one.
    $clear = 'set "PRE_COMMIT=" & set "HUSKY=" & set "HUSKY_GIT_PARAMS=" & set "TRUFFLEHOG_PRE_COMMIT=" & '
    $inner = "$clear`"$Exe`" $ArgumentLine 1>`"$StdoutPath`" 2>`"$StderrPath`""
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "$env:ComSpec"
    # /s strips exactly the outer quotes and keeps the inner ones.
    $psi.Arguments = "/d /s /c `"$inner`""
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $wd = if ($WorkingDirectory) { $WorkingDirectory } else { (Get-Location).Path }
    if ($wd) {
        $psi.WorkingDirectory = $wd
    }
    $proc = [System.Diagnostics.Process]::Start($psi)
    $proc.WaitForExit()
    return $proc.ExitCode
}

function Invoke-TrufflehogFiltered {
    param(
        [string[]]$ArgumentList,
        # A push passes its new commits: only findings in those block.
        [string[]]$OnlyCommits,
        # A push runs trufflehog in another folder; the exclude files stay here.
        [string]$WorkingDirectory
    )

    $errFile = New-TemporaryFile
    $outFile = New-TemporaryFile
    try {
        # Do not use `& trufflehog ... 2>file`: in Windows PowerShell 5.1 with
        # $ErrorActionPreference = "Stop", any stderr line (TruffleHog logs JSON there)
        # becomes a terminating NativeCommandError. Run via cmd redirect at OS level.
        $exe = (Get-Command trufflehog -ErrorAction Stop).Source
        $quoted = foreach ($a in (@($ArgumentList) + "--json")) {
            if ($a -eq "" -or $a -match '[\s"&|<>^()]') {
                '"' + ($a -replace '"', '\"') + '"'
            } else {
                $a
            }
        }
        $argLine = $quoted -join " "

        # trufflehog.exe 3.97.x intermittently crashes on Windows (Go runtime fatal error,
        # exit 2, e.g. "unexpected return pc for runtime.gopark" / Exception 0xc00000fd),
        # even on tiny scans. That is not a finding: retry a few times before giving up.
        $maxAttempts = 3
        $code = 0
        $crashed = $false
        for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
            $code = Invoke-TrufflehogNativeRedirect -Exe $exe -ArgumentLine $argLine `
                -StdoutPath $outFile.FullName -StderrPath $errFile.FullName -WorkingDirectory $WorkingDirectory
            if ($code -eq 0) { break }
            $errText = "$(Get-Content -LiteralPath $errFile.FullName -Raw -ErrorAction SilentlyContinue)"
            $crashed = $errText -match 'Exception 0x|unexpected return pc|fatal error: |runtime: g \d+'
            if (-not $crashed) { break }
            if ($attempt -lt $maxAttempts) {
                [Console]::Error.WriteLine("TruffleHog crashed (Go runtime, exit $code); retrying ($($attempt + 1)/$maxAttempts)...")
            } else {
                [Console]::Error.WriteLine("TruffleHog crashed $maxAttempts times (Go runtime, exit $code). This is a tool crash, not a finding.")
            }
        }
        $lines = @(Get-Content -LiteralPath $outFile.FullName -ErrorAction SilentlyContinue)
        if (Test-Path -LiteralPath $errFile.FullName) {
            $errLines = @(Get-Content -LiteralPath $errFile.FullName -ErrorAction SilentlyContinue)
            if ($code -ne 0 -and $crashed -and $errLines.Count -gt 8) {
                # Go crash dumps are ~1000 lines of stack; the first lines are enough.
                $errLines = $errLines[0..7] + "... ($($errLines.Count - 8) more lines of Go stack trace omitted)"
            }
            $errLines | ForEach-Object {
                [Console]::Error.WriteLine($_)
                Write-Host $_
            }
        }

        $words = @()
        if (Test-Path -LiteralPath ".trufflehog-exclude-words") {
            foreach ($line in Get-Content -LiteralPath ".trufflehog-exclude-words") {
                $trimmed = "$line".Trim()
                if ($trimmed -and -not $trimmed.StartsWith("#")) {
                    $words += $trimmed
                }
            }
        }

        $kept = 0
        $ignored = 0
        $outside = 0
        foreach ($line in @($lines)) {
            $text = "$line".Trim()
            if (-not $text.StartsWith("{")) { continue }
            try {
                $obj = $text | ConvertFrom-Json
            } catch {
                $kept++
                [Console]::Error.WriteLine("TruffleHog: unparsed finding, blocking")
                continue
            }
            if (-not $obj.DetectorName -and -not $obj.Raw) { continue }

            # A finding without a commit is never dropped here.
            $commit = $obj.SourceMetadata.Data.Git.commit
            if ($OnlyCommits -and $commit -and $OnlyCommits -notcontains $commit) {
                $outside++
                continue
            }

            $blob = "$($obj.Raw)`n$($obj.RawV2)"
            $drop = $false
            foreach ($word in $words) {
                if ($blob.Contains($word)) {
                    $drop = $true
                    break
                }
            }
            if ($drop) {
                $ignored++
                continue
            }

            $kept++
            $file = $null
            $lineno = $null
            $data = $obj.SourceMetadata.Data
            if ($data.Git) {
                $file = $data.Git.file
                $lineno = $data.Git.line
            } elseif ($data.Filesystem) {
                $file = $data.Filesystem.file
                $lineno = $data.Filesystem.line
            }
            foreach ($row in @(
                "Detector: $($obj.DetectorName)",
                "File: $file",
                "Line: $lineno",
                $(if ($obj.Redacted) { "Redacted: $($obj.Redacted)" }),
                ""
            )) {
                if (-not $row) { continue }
                [Console]::Error.WriteLine($row)
                Write-Host $row
            }
        }
        if ($ignored -gt 0) {
            $msg = "TruffleHog: ignored $ignored finding(s) matching .trufflehog-exclude-words"
            [Console]::Error.WriteLine($msg)
            Write-Host $msg
        }
        if ($outside -gt 0) {
            $msg = "TruffleHog: $outside finding(s) outside the new commits of this push (already on origin, or only staged); not blocking"
            [Console]::Error.WriteLine($msg)
            Write-Host $msg
        }
        if ($kept -gt 0) { return 183 }

        if ($code -ne 0) {
            $msg = "TruffleHog exited with code $code (no unignored findings in JSON output)."
            [Console]::Error.WriteLine($msg)
            Write-Host $msg
            if ($lines.Count -gt 0) {
                Write-Host "TruffleHog stdout (first lines):"
                $lines | Select-Object -First 5 | ForEach-Object { Write-Host $_ }
            }
            return $code
        }
        return 0
    }
    finally {
        Remove-Item -LiteralPath $errFile.FullName, $outFile.FullName -Force -ErrorAction SilentlyContinue
    }
}
