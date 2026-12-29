#!/usr/bin/env sh
# labos-scan-gate:pre-push-legacy (install-hooks copies this file to pre-push.legacy and refreshes it)
# The pre-commit framework gives its hooks only one ref of a push. It runs this file first,
# with every ref line, so a push of several refs is scanned here.
# POSIX sh, found through env: Visual Studio's Git has no bash, and pre-commit on Windows cannot start "/bin/sh".
set -eu

stop() {
  echo "labOS scan gate: PUSH REFUSED, $1" >&2
  # pre-commit runs its own hooks after this one, and they can still say "Passed".
  echo "This holds even if a check below says Passed." >&2
  exit "${2:-1}"
}

refs="$(cat)" || stop "the pushed refs could not be read."
send_refs() {
  if [ -n "$refs" ]; then printf '%s\n' "$refs"; fi
}

# The pre-push hook the clone had before (for example Git LFS, which uploads its files there).
# install-hooks moved it next to this file. It runs for every push, deletions too.
chained="${0%[/\\]*}/pre-push.labos-chained"
# Never this file itself, which would then run itself without end.
if [ -x "$chained" ] && ! grep -q 'labos-scan-gate:pre-push-legacy' "$chained"; then
  send_refs | "$chained" "$@" || stop "the hook $chained failed, see above." "$?"
fi

# Lines that are not a deletion. One such ref is left to pre-commit, so it is not scanned twice.
# Refs with nothing new count too: pre-commit may pick one of them over the ref that has.
sending=0
while IFS= read -r line; do
  rest="${line% * *}"
  case "${rest##* }" in *[!0]*) sending=$((sending + 1)) ;; esac
done <<REFS || stop "the pushed refs could not be counted."
$refs
REFS
[ "$sending" -gt 1 ] || exit 0

root="$(git rev-parse --show-toplevel)" && [ -n "$root" ] || stop "Git could not name the work tree."
scan="$root/.scan-gate/trufflehog-pre-push.sh"
# A branch without the scan gate: nothing to run. pre-commit still refuses a push when its config names the missing file.
if [ ! -f "$scan" ]; then
  echo "labOS scan gate: this checkout has no .scan-gate/trufflehog-pre-push.sh, so the ${sending} pushed refs are not all scanned." >&2
  exit 0
fi

# The bash found must see this work tree: none at all, or the one of WSL, cannot run the scan.
bash -c 'test -f "$1"' bash "$scan" >/dev/null 2>&1 ||
  stop "scanning ${sending} refs at once needs the bash of Git for Windows. Install it, or push one branch at a time."

# Inherited values would make the script scan one ref and ignore stdin.
unset PRE_COMMIT_FROM_REF PRE_COMMIT_TO_REF PRE_COMMIT_LOCAL_BRANCH
send_refs | bash "$scan" "$@" || stop "see above." "$?"
