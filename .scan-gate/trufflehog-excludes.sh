# Exclusions TruffleHog's own config cannot express for built-in detectors.
# exclude_words in .trufflehog.yaml applies only to custom detectors.
#
# .trufflehog-exclude-words — substring of the secret (Raw / RawV2). The file
# is still scanned; only matching findings are dropped.
# .trufflehog-exclude-paths — one regex per line. Skips the whole path.
# Blank lines and # comments are ignored in both files.

# No $(dirname) here: starting a program is slow on Windows.
TRUFFLEHOG_FILTER_SH="${BASH_SOURCE[0]%trufflehog-excludes.sh}filter-findings.sh"

# A push sets this to "only-commit <sha>" lines: only findings in those commits block.
TRUFFLEHOG_ONLY_COMMITS=""
# A push sets this to the repository trufflehog runs in; the exclude files stay here.
TRUFFLEHOG_SCAN_DIR=""

# Run trufflehog, then drop findings listed in .trufflehog-exclude-words.
# Exit 183 when any finding remains. Other non-zero codes are trufflehog's.
trufflehog_run() {
  local out code filter_code
  set +e
  # Hook variables make "trufflehog git" replace our commit range with an empty one.
  out="$(unset PRE_COMMIT HUSKY HUSKY_GIT_PARAMS TRUFFLEHOG_PRE_COMMIT
    [ -z "$TRUFFLEHOG_SCAN_DIR" ] || cd "$TRUFFLEHOG_SCAN_DIR" || exit 1
    exec trufflehog "$@" --json)"
  code=$?
  set -e
  if [ "$code" -ne 0 ]; then
    return "$code"
  fi
  if [ -z "$out" ]; then
    return 0
  fi
  if [ ! -f "$TRUFFLEHOG_FILTER_SH" ]; then
    case "$out" in
      *'"DetectorName"'*)
        echo "TruffleHog found secrets. .scan-gate/filter-findings.sh is missing." >&2
        return 183
        ;;
    esac
    return 0
  fi
  set +e
  bash "$TRUFFLEHOG_FILTER_SH" <<<"${TRUFFLEHOG_ONLY_COMMITS}${out}"
  filter_code=$?
  set -e
  return "$filter_code"
}

trufflehog_exclude_cli_args() {
  if [ -f .trufflehog-exclude-paths ]; then
    printf '%s\n' --exclude-paths .trufflehog-exclude-paths
  fi
}

# Prints, NUL-separated, the files that no regex in .trufflehog-exclude-paths matches.
# One grep for all files: starting a program per file and line is very slow on Windows.
trufflehog_filter_paths() {
  local line f normalized input="" matched="" status=0 number i
  local patterns=() skip=()
  if [ -f .trufflehog-exclude-paths ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      line=${line%$'\r'}
      case "$line" in
        ''|\#*) continue ;;
      esac
      patterns+=(-e "$line")
    done < .trufflehog-exclude-paths
  fi
  if [ "${#patterns[@]}" -gt 0 ]; then
    # One input line per file, so grep's line number is the file's position.
    # A name with a line break is left empty here and is always scanned.
    for f in "$@"; do
      normalized=${f//\\//}
      case "$normalized" in
        *$'\n'*) normalized="" ;;
      esac
      input+="$normalized"$'\n'
    done
    matched="$(grep -anE "${patterns[@]}" <<<"${input%$'\n'}")" || status=$?
    if [ "$status" -gt 1 ]; then
      echo "TruffleHog: cannot apply .trufflehog-exclude-paths (see grep error); scanning every file." >&2
      matched=""
    fi
    while IFS=: read -r number line; do
      if [ -n "$number" ] && [ -n "$line" ]; then
        skip[number]=1
      fi
    done <<<"$matched"
  fi
  i=0
  for f in "$@"; do
    i=$((i + 1))
    if [ -z "${skip[i]:-}" ]; then
      printf '%s\0' "$f"
    else
      echo "TruffleHog: path excluded by .trufflehog-exclude-paths: $f" >&2
    fi
  done
}
