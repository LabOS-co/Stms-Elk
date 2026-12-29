#!/usr/bin/env bash
set -euo pipefail

# With either set, curl in Git Bash cannot write to the /tmp paths the installer uses.
unset MSYS_NO_PATHCONV MSYS2_ARG_CONV_EXCL

labos_scan_gate_should_skip() {
  [ "${CI:-}" = "true" ] \
    || [ -n "${JENKINS_URL:-}" ] \
    || [ "${GITHUB_ACTIONS:-}" = "true" ] \
    || [ "${LABOS_SCAN_GATE_SKIP:-}" = "1" ]
}

labos_scan_gate_user_bins() {
  printf '%s\n' "${HOME}/.local/bin" "${HOME}/bin"
}

labos_scan_gate_prepend_path() {
  local dir added=""
  for dir in "$@"; do
    [ -n "$dir" ] || continue
    if [ -d "$dir" ] && [[ ":${PATH}:" != *":${dir}:"* ]]; then
      PATH="${dir}:${PATH}"
      added=1
    fi
  done
  if [ -n "$added" ]; then
    export PATH
  fi
}

# Path of the first python3, python or py on PATH that really runs. On Windows the Microsoft
# Store "App execution alias" stubs exist on PATH but fail when run, and can shadow a real
# interpreter of the same name, so every PATH match is probed, not just the first.
labos_scan_gate_working_python() {
  local candidate path
  for candidate in python3 python py; do
    while IFS= read -r path; do
      if "$path" -c 'import sys' >/dev/null 2>&1; then
        printf '%s\n' "$path"
        return 0
      fi
    done < <(type -ap "$candidate" 2>/dev/null)
  done
  return 1
}

labos_scan_gate_python_user_bin() {
  local py
  if py="$(labos_scan_gate_working_python)"; then
    "$py" -m site --user-base 2>/dev/null | awk '{print $0 "/bin"}'
  fi
}

labos_scan_gate_pip_install() {
  local py="$1"
  shift
  if "$py" -m pip install --user "$@"; then
    return 0
  fi
  echo "pip install --user failed; retrying with --break-system-packages (PEP 668)." >&2
  if "$py" -m pip install --user --break-system-packages "$@"; then
    return 0
  fi
  if command -v pipx >/dev/null 2>&1; then
    echo "Trying pipx..." >&2
    pipx install pre-commit
    return $?
  fi
  return 1
}

# Idempotent PATH snippet: .profile (bash/WSL), .zprofile (macOS zsh).
# Only append to .bash_profile when that file already exists (do not create it).
labos_scan_gate_persist_path() {
  local dest_home="${LABOS_SCAN_GATE_PROFILE_DIR:-$HOME}"
  local pybin marker snippet file
  mkdir -p "$dest_home" 2>/dev/null || true
  pybin="$(labos_scan_gate_python_user_bin)"
  marker="# LabOS scan-gate PATH"
  snippet='export PATH="$HOME/.local/bin:$HOME/bin:$PATH"'
  if [ -n "$pybin" ]; then
    snippet="export PATH=\"\$HOME/.local/bin:\$HOME/bin:${pybin}:\$PATH\""
  fi
  for file in "${dest_home}/.profile" "${dest_home}/.zprofile"; do
    if [ -f "$file" ] && grep -F -q "$marker" "$file" 2>/dev/null; then
      continue
    fi
    printf '\n%s\n%s\n' "$marker" "$snippet" >> "$file"
    echo "LABOS scan-gate: added PATH snippet to $file (restart Cursor/VS Code)."
  done
  file="${dest_home}/.bash_profile"
  if [ -f "$file" ] && ! grep -F -q "$marker" "$file" 2>/dev/null; then
    printf '\n%s\n%s\n' "$marker" "$snippet" >> "$file"
    echo "LABOS scan-gate: added PATH snippet to $file (restart Cursor/VS Code)."
  fi
}

# The push scan stops clean pushes of several commits with an older one.
LABOS_SCAN_GATE_MIN_TRUFFLEHOG="3.99.9"

# Empty when it cannot be read, for example "dev". Older releases print it on stderr.
labos_scan_gate_trufflehog_version() {
  "$1" --version 2>&1 </dev/null \
    | sed -n 's/^trufflehog v\{0,1\}\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' \
    | head -n 1 || true
}

# True when version $1 is lower than $2, part by part as numbers.
labos_scan_gate_version_older() {
  local a1 a2 a3 b1 b2 b3
  IFS=. read -r a1 a2 a3 <<< "$1"
  IFS=. read -r b1 b2 b3 <<< "$2"
  if (( 10#$a1 != 10#$b1 )); then (( 10#$a1 < 10#$b1 )); return; fi
  if (( 10#$a2 != 10#$b2 )); then (( 10#$a2 < 10#$b2 )); return; fi
  (( 10#$a3 < 10#$b3 ))
}

# The copies a scan can run: those in the two user folders (the .sh and .ps1 push scans look
# there first, in opposite order, so both count), and only without one, the one on PATH.
labos_scan_gate_trufflehog_copies() {
  local dir found=""
  while IFS= read -r dir; do
    if [ -f "$dir/trufflehog" ] && [ -x "$dir/trufflehog" ]; then
      printf '%s\n' "$dir/trufflehog"
      found=1
    fi
  done <<< "$(labos_scan_gate_user_bins)"
  [ -n "$found" ] || command -v trufflehog || true
}

# Sets labos_scan_gate_old to the old copies, one per line, and labos_scan_gate_shown to the
# version of the copy on PATH. Sets variables because --version can take seconds on Windows:
# the closing report must not have to run it again.
labos_scan_gate_find_old_trufflehogs() {
  local path version found nl=$'\n'
  found="$(command -v trufflehog || true)"
  labos_scan_gate_old=""
  labos_scan_gate_shown=""
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    version="$(labos_scan_gate_trufflehog_version "$path")"
    if [ -z "$version" ]; then
      echo "LABOS scan-gate: cannot read the version of $path; leaving it as it is." >&2
      continue
    fi
    [ "$path" != "$found" ] || labos_scan_gate_shown="trufflehog $version"
    if labos_scan_gate_version_older "$version" "$LABOS_SCAN_GATE_MIN_TRUFFLEHOG"; then
      labos_scan_gate_old="${labos_scan_gate_old}${labos_scan_gate_old:+$nl}${path}"
    fi
  done <<< "$(labos_scan_gate_trufflehog_copies)"
}

# $2 is optional curl options, used for the script download and every download it makes.
# $3 is optional: the seconds all of them together may take.
labos_scan_gate_install_trufflehog() {
  local dir="$1" limits="${2:-}" total="${3:-}"
  local url="https://raw.githubusercontent.com/trufflesecurity/trufflehog/main/scripts/install.sh"
  {
    if [ -n "$total" ]; then
      printf 'curl() { left=$(( %s - $(date +%%s) )); [ "$left" -gt 0 ] || return 28; command curl %s --max-time "$left" "$@"; }\n' \
        "$(( $(date +%s) + total ))" "$limits"
    elif [ -n "$limits" ]; then
      printf 'curl() { command curl %s "$@"; }\n' "$limits"
    fi
    # shellcheck disable=SC2086
    curl -sSfL $limits ${total:+--max-time $total} "$url"
  } | sh -s -- -b "$dir"
}

# Copy next to the target, then rename, so a failure never leaves half a program.
labos_scan_gate_replace_file() {
  if cp "$1" "$2.new.$$" && mv -f "$2.new.$$" "$2"; then
    return 0
  fi
  rm -f "$2.new.$$"
  return 1
}

# Downloads once into folder $1, then replaces each old copy listed in $2. A copy outside
# the user folders is not ours: it stays, and a newer one goes into ~/.local/bin.
labos_scan_gate_replace_trufflehogs() {
  local stage="$1" old="$2" total="$3" name="trufflehog" version path dir failed=0
  # Give up on a blocked or stalled network: this also runs at every branch checkout.
  # TMPDIR keeps the installer's leftovers inside the folder we remove.
  TMPDIR="$stage" labos_scan_gate_install_trufflehog "$stage" \
    "--connect-timeout 5 --speed-limit 1000 --speed-time 10" "$total" || return 1
  [ ! -f "$stage/trufflehog.exe" ] || name="trufflehog.exe"
  version="$(labos_scan_gate_trufflehog_version "$stage/$name")"
  [ -n "$version" ] || return 1
  ! labos_scan_gate_version_older "$version" "$LABOS_SCAN_GATE_MIN_TRUFFLEHOG" || return 1
  while IFS= read -r path; do
    dir="${path%/*}"
    if [ "$dir" != "${HOME}/bin" ]; then
      dir="${HOME}/.local/bin"
    fi
    labos_scan_gate_replace_file "$stage/$name" "$dir/$name" || failed=1
  done <<< "$old"
  return "$failed"
}

# Also runs on Ctrl+C, so an interrupted download leaves nothing behind.
labos_scan_gate_remove_stage() {
  rm -rf "$labos_scan_gate_stage" "${HOME}/.local/bin/"*".new.$$" "${HOME}/bin/"*".new.$$" || true
}

# Never fails: commits still work with an old trufflehog. A failed update is not tried again
# for a day, because this runs twice at every branch checkout.
labos_scan_gate_update_trufflehog() {
  local nl=$'\n' stamp="${HOME}/.cache/labos-scan-gate/trufflehog-update-tried"
  local again="LABOS_SCAN_GATE_UPDATE_NOW=1 bash .scan-gate/ensure-tools.sh"
  # 90 seconds is about 80 MB at 1 MB/s: enough for an office line, short enough for a checkout.
  local total=90
  labos_scan_gate_find_old_trufflehogs
  if [ -z "$labos_scan_gate_old" ]; then
    rm -f "$stamp" || true
    return 0
  fi
  if [ "${LABOS_SCAN_GATE_UPDATE_NOW:-}" = "1" ]; then
    total=""
  elif [ -n "$(find "$stamp" -mtime -1 2>/dev/null)" ]; then
    echo "LABOS scan-gate: trufflehog update failed less than a day ago, not retrying. Now: $again" >&2
    return 0
  fi
  echo "LABOS scan-gate: trufflehog is older than ${LABOS_SCAN_GATE_MIN_TRUFFLEHOG}, updating (up to 80 MB)..."
  { mkdir -p "${stamp%/*}" && date > "$stamp"; } 2>/dev/null || true
  if labos_scan_gate_stage="$(mktemp -d)"; then
    trap labos_scan_gate_remove_stage EXIT
    labos_scan_gate_replace_trufflehogs "$labos_scan_gate_stage" "$labos_scan_gate_old" "$total" || true
    labos_scan_gate_remove_stage
    trap - EXIT
  fi
  hash -r
  labos_scan_gate_find_old_trufflehogs 2>/dev/null
  if [ -z "$labos_scan_gate_old" ]; then
    rm -f "$stamp" || true
    return 0
  fi
  echo "WARNING: LABOS scan-gate could not update trufflehog: ${labos_scan_gate_old//$nl/, }" >&2
  echo "Commits still work, but a push of several commits may be stopped. Check the network and close running scans. To try again now, with no time limit: $again (or get it from https://github.com/trufflesecurity/trufflehog/releases)" >&2
}

if labos_scan_gate_should_skip; then
  echo "LABOS scan-gate: skipping tool auto-install (CI/automation)."
  exit 0
fi

user_bins="$(labos_scan_gate_user_bins)"
while IFS= read -r bin_dir; do
  [ -n "$bin_dir" ] || continue
  mkdir -p "$bin_dir"
done <<< "$user_bins"

labos_scan_gate_prepend_path \
  "${HOME}/.local/bin" \
  "${HOME}/bin" \
  "$(labos_scan_gate_python_user_bin)"

labos_scan_gate_shown=""
if command -v trufflehog >/dev/null 2>&1; then
  labos_scan_gate_update_trufflehog
fi

if command -v pre-commit >/dev/null 2>&1 && command -v trufflehog >/dev/null 2>&1; then
  labos_scan_gate_persist_path
  echo "pre-commit: $(pre-commit --version)"
  echo "trufflehog: ${labos_scan_gate_shown:-$(trufflehog --version 2>&1 | head -n 1)}"
  exit 0
fi

if ! command -v pre-commit >/dev/null 2>&1; then
  if python_cmd="$(labos_scan_gate_working_python)"; then
    labos_scan_gate_pip_install "$python_cmd" pre-commit
  else
    echo "ERROR: no working python3/python/py found; cannot install pre-commit." >&2
    echo "Windows Store python aliases do not count. Turn them off (Settings > Apps > Advanced app settings > App execution aliases) or install Python from python.org." >&2
    echo "Then install manually: python -m pip install --user pre-commit" >&2
    exit 1
  fi
fi

labos_scan_gate_prepend_path \
  "${HOME}/.local/bin" \
  "${HOME}/bin" \
  "$(labos_scan_gate_python_user_bin)"

if ! command -v trufflehog >/dev/null 2>&1; then
  install_dir="${HOME}/.local/bin"
  mkdir -p "$install_dir"
  if ! labos_scan_gate_install_trufflehog "$install_dir"; then
    echo "ERROR: trufflehog install script failed." >&2
    echo "Install manually: https://github.com/trufflesecurity/trufflehog/releases" >&2
    exit 1
  fi
  labos_scan_gate_prepend_path "$install_dir" "${HOME}/bin"
fi

missing=0
if ! command -v pre-commit >/dev/null 2>&1; then
  echo "ERROR: pre-commit is still not on PATH after install." >&2
  echo 'Add to ~/.profile / ~/.zprofile: export PATH="$HOME/.local/bin:$HOME/bin:$PATH"' >&2
  echo "WSL/Cursor: if the IDE still cannot see the tools, symlink into /usr/local/bin (see README)." >&2
  missing=1
fi
if ! command -v trufflehog >/dev/null 2>&1; then
  echo "ERROR: trufflehog is still not on PATH after install." >&2
  echo 'Add to ~/.profile / ~/.zprofile: export PATH="$HOME/.local/bin:$HOME/bin:$PATH"' >&2
  missing=1
fi

if [ "$missing" -ne 0 ]; then
  exit 1
fi

labos_scan_gate_persist_path
echo "pre-commit: $(pre-commit --version)"
echo "trufflehog: $(trufflehog --version 2>&1 | head -n 1)"
