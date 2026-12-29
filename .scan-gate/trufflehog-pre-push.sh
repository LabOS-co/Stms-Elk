#!/usr/bin/env bash
set -euo pipefail

# Pre-push secret scan.
# - pre-commit framework: PRE_COMMIT_FROM_REF / PRE_COMMIT_TO_REF
# - Git/Husky: stdin lines "local_ref local_sha remote_ref remote_sha"
# - pre-push-legacy.sh: stdin too, for the pushes of several refs under the pre-commit framework.
# Only the commits this push adds can block it: reachable from local_sha, and not
# from remote_sha or any origin/* tracking ref.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Parent of .scan-gate. git -C is wrong while a hook has GIT_DIR set: toplevel becomes .scan-gate.
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT"
export PATH="${HOME}/.local/bin:${HOME}/bin:${PATH}"
zero_ref="0000000000000000000000000000000000000000"

# All ref lines first: nothing started below can then take the ones not scanned yet.
push_lines=""
push_count=0
# With pre-commit's variables there is nothing to read, and a caller may leave stdin open.
if [ ! -t 0 ] && [ -z "${PRE_COMMIT_TO_REF:-}${PRE_COMMIT_LOCAL_BRANCH:-}" ]; then
  while IFS= read -r line; do
    # A local ref such as "HEAD@{1 day ago}" holds spaces, so fields are counted from the right.
    rest="${line% * *}"
    local_sha="${rest##* }"
    if [ -n "$local_sha" ] && [ "$local_sha" != "$zero_ref" ]; then
      push_lines+="${line}"$'\n'
      push_count=$((push_count + 1))
    fi
  done
fi

# Often exported for Docker. It would hand git and trufflehog paths they cannot open.
unset MSYS_NO_PATHCONV MSYS2_ARG_CONV_EXCL
# shellcheck source=trufflehog-excludes.sh
. "$SCRIPT_DIR/trufflehog-excludes.sh"

if ! command -v trufflehog >/dev/null 2>&1; then
  if [ -f "${ROOT}/.scan-gate/ensure-tools.sh" ]; then
    bash "${ROOT}/.scan-gate/ensure-tools.sh" || true
    export PATH="${HOME}/.local/bin:${HOME}/bin:${PATH}"
  fi
fi

if ! command -v trufflehog >/dev/null 2>&1; then
  echo "trufflehog is not on PATH." >&2
  echo "Run .scan-gate/ensure-tools.sh or .scan-gate/repository-bootstrap.sh" >&2
  exit 127
fi

push_branch_name() {
  local local_ref="$1"
  case "$local_ref" in
    refs/heads/*) printf '%s' "${local_ref#refs/heads/}" ;;
    *) printf '%s' "$local_ref" ;;
  esac
}

# A starting point for trufflehog: any parent of a new commit is safe, because it
# cannot contain a new commit. Takes the one with the shortest walk to the head.
push_scan_base() {
  local head="$1" base="" best="" candidate count
  shift
  if [ "$#" -le 1 ]; then
    printf '%s' "${1:-}"
    return 0
  fi
  for candidate in "$@"; do
    count="$(git rev-list --count "${candidate}..${head}")"
    if [ -z "$best" ] || [ "$count" -lt "$best" ]; then
      best="$count"
      base="$candidate"
    fi
  done
  printf '%s' "$base"
}

# trufflehog opens a repository with a library that rejects some clones (for example
# extensions.worktreeConfig, set by sparse checkout) and cannot read borrowed objects.
# So it gets an empty repository that borrows this one's objects, holding itself only
# the commits the library reads: the start and the end of the walk.
make_scan_repo() (
  dir="$1"
  shift
  # A hook can export these; they would point git back at the real repository.
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY
  git init -q --template= "$dir"
  # Copy before borrowing: git does not write an object it can already see.
  for sha in "$@"; do
    git cat-file commit "$sha" | git --git-dir="$dir/.git" hash-object -w -t commit --stdin >/dev/null
  done
  shallow="$(git rev-parse --git-path shallow)"
  if [ -f "$shallow" ]; then
    cp "$shallow" "$dir/.git/shallow"
  fi
  # Read every file as it is. Git for Windows converts Word, PDF and RTF files with a
  # program that trufflehog's git cannot start, and the rest is then silently not scanned.
  mkdir -p "$dir/.git/info"
  echo '* !diff' >"$dir/.git/info/attributes"
  git rev-parse --path-format=absolute --git-path objects >"$dir/.git/objects/info/alternates"
  # The tree is not copied, so this proves the borrowed objects can be read.
  if ! git --git-dir="$dir/.git" cat-file -e "$1^{tree}"; then
    echo "TruffleHog: cannot read this clone's objects from the scan repo; blocking." >&2
    exit 1
  fi
)

scan_ref() {
  local local_ref="$1" local_sha="$2" remote_sha="$3"
  local head branch listing line base count=0 only=""
  local exclude=(--remotes=origin) parents=() since=() excludes=()

  branch="$(push_branch_name "$local_ref")"
  # cat-file answers "missing" for what is not a commit, and fails only when Git cannot run.
  head="$(git cat-file --batch-check='%(objectname)' <<<"${local_sha}^{commit}")"
  if [[ "$head" == *" "* ]]; then
    echo "${branch} is not a commit; skipping TruffleHog scan." >&2
    return 0
  fi
  if git cat-file -e "${remote_sha}^{commit}" 2>/dev/null; then
    exclude+=("$remote_sha")
  fi
  # --boundary marks the parents of the new commits with a leading "-".
  listing="$(git rev-list --boundary "$head" --not "${exclude[@]}")"
  while IFS= read -r line; do
    case "$line" in
      '') ;;
      -*) parents+=("${line#-}") ;;
      *) only+="only-commit ${line}"$'\n'; count=$((count + 1)) ;;
    esac
  done <<<"$listing"
  if [ "$count" -eq 0 ]; then
    echo "No new commits on ${branch}; skipping TruffleHog scan." >&2
    return 0
  fi

  # No parent means the push starts at a root commit: scan the whole history of head.
  base="$(push_scan_base "$head" ${parents[@]+"${parents[@]}"})"
  if [ -n "$base" ]; then
    since=(--since-commit "$base")
  fi
  echo "Running TruffleHog git scan on branch ${branch}: ${count} new commit(s)..." >&2
  if [ -f .trufflehog-exclude-paths ]; then
    excludes=(--exclude-paths "$ROOT/.trufflehog-exclude-paths")
  fi
  # trufflehog does not report a failing "git log", so read the same diffs here first.
  if ! git log -p --no-textconv --full-history "$head" ${base:+"^$base"} >/dev/null; then
    echo "TruffleHog: cannot read the commits being pushed on ${branch}; blocking." >&2
    exit 1
  fi
  rm -rf "$scan_tmp/repo"
  make_scan_repo "$scan_tmp/repo" "$head" ${base:+"$base"}
  TRUFFLEHOG_SCAN_DIR="$scan_tmp/repo"
  TRUFFLEHOG_ONLY_COMMITS="$only"
  # --branch is required: without it, --since-commit walks the whole repo graph after base.
  # --trust-local-git-config: scan the temporary repo in place instead of cloning it.
  # --fail-on-scan-errors: a commit that could not be read must not count as clean.
  local code=0
  trufflehog_run git file://. \
    --config "$ROOT/.trufflehog.yaml" \
    ${excludes[@]+"${excludes[@]}"} \
    ${since[@]+"${since[@]}"} \
    --branch "$head" \
    --results=verified,unknown,unverified \
    --no-update \
    --trust-local-git-config \
    --fail-on-scan-errors || code=$?
  if [ "$code" -ne 0 ] && [ "$code" -ne 183 ]; then
    echo "TruffleHog could not finish the scan, so the push is blocked. It needs version 3.99.9 or newer; you have: $(trufflehog --version 2>&1)." >&2
    echo "To update: delete the old trufflehog program and run .scan-gate/ensure-tools.sh" >&2
  fi
  return "$code"
}

# Keeps in push_lines the refs whose commit needs a scan of its own: it has new commits
# and is not inside another pushed one. Hundreds of tags then cost two Git processes.
# Not to be called in $(...): a failing Git there would not stop the script.
keep_heads_to_scan() {
  local line rest tips unsent
  # "<commit> <ref line>" for each line. Annotated tags are followed to their commit.
  tips="$(while IFS= read -r line; do
    [ -n "$line" ] || continue
    rest="${line% * *}"
    printf '%s^{commit} %s\n' "${rest##* }" "$line"
  done <<<"$push_lines" | git cat-file --batch-check='%(objectname) %(rest)')"
  # The pushed commits origin does not have, each with its parents. "^" marks a "missing" answer.
  unsent="$(awk '$1 !~ /\^/ { print $1 }' <<<"$tips" |
    git rev-list --parents --stdin --not --remotes=origin)"
  push_lines="$(printf '%s\n--\n%s\n' "$unsent" "$tips" | awk '
    $1 == "--" { in_tips = 1; next }
    !in_tips { if (NF) new[$1] = 1; for (i = 2; i <= NF; i++) inside[$i] = 1; next }
    ($1 in new) && !($1 in inside) && !seen[$1]++ { sub(/^[^ ]* /, ""); print }')"
}

scan_tmp="$(mktemp -d)"
trap 'rm -rf "$scan_tmp"' EXIT

# pre-commit reads git's stdin itself. It sets no TO_REF when the push includes a root commit.
pre_commit_local="${PRE_COMMIT_TO_REF:-${PRE_COMMIT_LOCAL_BRANCH:-}}"
if [ -n "$pre_commit_local" ]; then
  scan_ref "${PRE_COMMIT_LOCAL_BRANCH:-$pre_commit_local}" "$pre_commit_local" "${PRE_COMMIT_FROM_REF:-$zero_ref}"
  exit 0
fi

if [ ! -t 0 ]; then
  if [ "$push_count" -gt 1 ]; then
    keep_heads_to_scan
    if [ -z "$push_lines" ]; then
      echo "No new commits in the ${push_count} pushed refs; skipping TruffleHog scan." >&2
    fi
  fi
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    rest="${line% * *}"
    scan_ref "${rest% *}" "${rest##* }" "${line##* }" </dev/null
  done <<<"$push_lines"
elif git rev-parse --abbrev-ref '@{upstream}' >/dev/null 2>&1; then
  scan_ref "refs/heads/$(git branch --show-current)" HEAD "$(git rev-parse '@{upstream}')"
else
  echo "No push range and no upstream; skipping TruffleHog pre-push scan."
fi

exit 0
