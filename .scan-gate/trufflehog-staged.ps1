[CmdletBinding()]
param(
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$Files
)

$ErrorActionPreference = "Stop"

if (-not $Files -or $Files.Count -eq 0) {
    exit 0
}

if (-not (Get-Command trufflehog -ErrorAction SilentlyContinue)) {
    [Console]::Error.WriteLine("trufflehog is required but was not found in PATH.")
    [Console]::Error.WriteLine("Install it from https://docs.trufflesecurity.com/pre-commit-hooks and retry.")
    exit 127
}

. (Join-Path $PSScriptRoot "trufflehog-excludes.ps1")

$kept = @(Select-TrufflehogPaths -Files $Files)
if ($kept.Count -eq 0) {
    exit 0
}

$arguments = @(
    "filesystem",
    "--config", ".trufflehog.yaml"
) + @(Get-TrufflehogExcludeCliArgs) + @(
    "--results=verified,unknown,unverified",
    "--no-update",
    "--force-skip-binaries"
)

# cmd.exe takes at most 8191 characters, shared by the file names, the options, the
# trufflehog path and two temp file paths. A big commit is scanned in several runs.
$fixed = (Get-Command trufflehog).Source.Length + 2 * [System.IO.Path]::GetTempPath().Length + ($arguments -join " ").Length
$room = 7600 - $fixed
$code = 0
for ($i = 0; $i -lt $kept.Count; ) {
    $batch = @()
    $length = 0
    do {
        $batch += $kept[$i]
        $length += $kept[$i].Length + 3
        $i++
    } while ($i -lt $kept.Count -and $length + $kept[$i].Length + 3 -le $room)
    $result = Invoke-TrufflehogFiltered -ArgumentList ($arguments + $batch)
    # 183 means a finding; a later run's other error must not hide it.
    if ($result -ne 0 -and $code -ne 183) { $code = $result }
}
exit $code
