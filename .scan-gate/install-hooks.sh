#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
cd "$REPO_ROOT"

labos_scan_gate_should_skip() {
  [ "${CI:-}" = "true" ] \
    || [ -n "${JENKINS_URL:-}" ] \
    || [ "${GITHUB_ACTIONS:-}" = "true" ] \
    || [ "${LABOS_SCAN_GATE_SKIP:-}" = "1" ]
}

ensure_tools="${REPO_ROOT}/.scan-gate/ensure-tools.sh"
if [ ! -f "$ensure_tools" ] && [ -f "${SCRIPT_DIR}/ensure-tools.sh" ]; then
  ensure_tools="${SCRIPT_DIR}/ensure-tools.sh"
fi

if [ -f "$ensure_tools" ] && ! labos_scan_gate_should_skip; then
  bash "$ensure_tools"
elif [ ! -f "$ensure_tools" ] && ! labos_scan_gate_should_skip; then
  echo "ensure-tools.sh not found; checking PATH only." >&2
fi

missing=0
if ! command -v pre-commit >/dev/null 2>&1; then
  echo "pre-commit is not installed." >&2
  echo "Run .scan-gate/repository-bootstrap.sh or: python3 -m pip install --user pre-commit" >&2
  missing=1
fi
if ! command -v trufflehog >/dev/null 2>&1; then
  echo "trufflehog is not installed." >&2
  echo "Run .scan-gate/repository-bootstrap.sh or install from https://github.com/trufflesecurity/trufflehog/releases" >&2
  missing=1
fi
if [ "$missing" -ne 0 ]; then
  exit 127
fi

uses_husky=0
if [ -d ".husky" ]; then
  uses_husky=1
elif [ -f ".git/hooks/pre-commit" ] && grep -qi husky ".git/hooks/pre-commit" 2>/dev/null; then
  uses_husky=1
fi

if [ "$uses_husky" -eq 1 ]; then
  echo "This repository uses Husky for Git hooks."
  echo "Do not run 'pre-commit install' here - wire scan-gate from .husky/* (for LaaS: pnpm install)."
  exit 0
fi

if [ ! -f ".pre-commit-config.yaml" ] && [ -f ".pre-commit-config.windows.yaml" ]; then
  cp ".pre-commit-config.windows.yaml" ".pre-commit-config.yaml"
  echo "Copied .pre-commit-config.windows.yaml to .pre-commit-config.yaml"
fi

pre-commit install --hook-type pre-commit --hook-type pre-push

# After "pre-commit install", which moves a foreign pre-push hook over pre-push.legacy.
# A foreign one (for example Git LFS) is moved aside, and the gate's file runs it first.
hooks="$(git rev-parse --git-path hooks)"
legacy="$hooks/pre-push.legacy"
chained="$hooks/pre-push.labos-chained"
exists() { [ -e "$1" ] || [ -L "$1" ]; }
foreign=0
if exists "$legacy" && ! grep -q 'labos-scan-gate:pre-push-legacy' "$legacy" 2>/dev/null; then
  foreign=1
fi
if [ "$foreign" -eq 1 ] && exists "$chained" && ! cmp -s "$legacy" "$chained"; then
  echo "WARNING: $legacy and $chained hold two different hooks, so both are left as they are." >&2
  echo "Until one is removed, $chained does not run and, on Windows, every push can be refused." >&2
  echo "If the newer hook ($legacy) is the one you need, run from the repository root:" >&2
  echo "  rm \"$chained\" && bash .scan-gate/install-hooks.sh" >&2
else
  # Ours is written beside first: if that fails, the old hook is still where it runs.
  cp "$SCRIPT_DIR/pre-push-legacy.sh" "$legacy.new"
  chmod +x "$legacy.new"
  if [ "$foreign" -eq 1 ]; then
    mv -f "$legacy" "$chained"
    echo "The pre-push hook this clone already had is now $chained; it still runs on every push."
  fi
  mv -f "$legacy.new" "$legacy"
fi

pre-commit install-hooks

echo "Scan gate installed for pre-commit and pre-push."
