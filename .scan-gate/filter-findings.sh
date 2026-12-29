#!/usr/bin/env bash
# Drop TruffleHog JSON findings whose secret contains a listed substring.
# Reads NDJSON on stdin. .trufflehog-exclude-words is one substring per line
# (blank lines and # comments ignored), matched against Raw and RawV2 only.
#
# Stdout stays empty unless TRUFFLEHOG_FILTER_JSON=1 (kept findings, for Jenkins).
# A short report goes to stderr. Exit 183 when any finding remains, else 0.

set -euo pipefail

# The json_* helpers answer in REPLY: $(...) would start a process for every field.
json_unescape() {
  local s="$1" out="" hex decoded
  while [ -n "$s" ]; do
    case "$s" in
      \\n*) out+=$'\n'; s="${s:2}" ;;
      \\r*) out+=$'\r'; s="${s:2}" ;;
      \\t*) out+=$'\t'; s="${s:2}" ;;
      \\u[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]*)
        hex="${s:2:4}"
        printf -v decoded '%b' "\\u${hex}"
        out+="$decoded"
        s="${s:6}"
        ;;
      \\*) out+="${s:1:1}"; s="${s:2}" ;;
      *) out+="${s:0:1}"; s="${s:1}" ;;
    esac
  done
  REPLY="$out"
}

json_string_field() {
  local json="$1" key="$2" re
  re="[,{]\"${key}\":\"((\\\\.|[^\"\\\\])*)\""
  REPLY=""
  if [[ "$json" =~ $re ]]; then
    json_unescape "${BASH_REMATCH[1]}"
    return 0
  fi
  return 1
}

json_number_field() {
  local json="$1" key="$2" re
  re="[,{]\"${key}\":([0-9]+)"
  REPLY=""
  if [[ "$json" =~ $re ]]; then
    REPLY="${BASH_REMATCH[1]}"
    return 0
  fi
  return 1
}

WORDS=()
if [ -f .trufflehog-exclude-words ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    case "$line" in
      ''|\#*) continue ;;
    esac
    WORDS+=("$line")
  done < .trufflehog-exclude-words
fi

kept=0
ignored=0
outside=0
# "only-commit <sha>" lines, sent ahead of the findings by a push scan.
only_commits=""
emit_json=0
if [ "${TRUFFLEHOG_FILTER_JSON:-}" = "1" ]; then
  emit_json=1
fi

while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in
    "only-commit "*) only_commits+=" ${line#only-commit } "; continue ;;
    \{*) ;;
    *) continue ;;
  esac

  detector=""
  raw=""
  raw_v2=""
  redacted=""
  path=""
  lineno=""
  json_string_field "$line" DetectorName || true
  detector="$REPLY"
  json_string_field "$line" Raw || true
  raw="$REPLY"
  json_string_field "$line" RawV2 || true
  raw_v2="$REPLY"
  if [ -z "$detector" ] && [ -z "$raw" ] && [ -z "$raw_v2" ]; then
    kept=$((kept + 1))
    echo "TruffleHog: unparsed finding, blocking" >&2
    continue
  fi

  # A finding without a commit is never dropped here.
  if [ -n "$only_commits" ] && json_string_field "$line" commit; then
    case "$only_commits" in
      *" $REPLY "*) ;;
      *) outside=$((outside + 1)); continue ;;
    esac
  fi

  blob="${raw}"$'\n'"${raw_v2}"
  drop=0
  if [ "${#WORDS[@]}" -gt 0 ]; then
    for word in "${WORDS[@]}"; do
      case "$blob" in
        *"$word"*) drop=1; break ;;
      esac
    done
  fi
  if [ "$drop" -eq 1 ]; then
    ignored=$((ignored + 1))
    continue
  fi

  kept=$((kept + 1))
  if [ "$emit_json" -eq 1 ]; then
    printf '%s\n' "$line"
  fi
  json_string_field "$line" Redacted || true
  redacted="$REPLY"
  json_string_field "$line" file || true
  path="$REPLY"
  json_number_field "$line" line || true
  lineno="$REPLY"
  echo "Detector: ${detector:-?}" >&2
  echo "File: ${path:-?}" >&2
  echo "Line: ${lineno:-?}" >&2
  if [ -n "$redacted" ]; then
    echo "Redacted: $redacted" >&2
  fi
  echo >&2
done

if [ "$ignored" -gt 0 ]; then
  echo "TruffleHog: ignored ${ignored} finding(s) matching .trufflehog-exclude-words" >&2
fi

if [ "$outside" -gt 0 ]; then
  echo "TruffleHog: ${outside} finding(s) outside the new commits of this push (already on origin, or only staged); not blocking" >&2
fi

if [ "$kept" -gt 0 ]; then
  exit 183
fi
exit 0
