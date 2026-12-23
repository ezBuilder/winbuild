# winbuild Authenticode signing module. Source this after lib/env.sh.
# Usage:
#   wb_sign <file|dir...>
#
# A file given by name is always signed, in any format osslsigncode reads; its existing signature
# is replaced only when it was made with the same certificate. A folder has every unsigned PE image below it signed, whatever the
# name, and keeps the signatures that are already there.
#
# Credentials are accepted ONLY via environment variables:
#   WINBUILD_SIGN_CERT     Path to a PKCS#12 (.pfx/.p12) certificate
#   WINBUILD_SIGN_PASS     Password for the PKCS#12 certificate (optional; never logged)
#   WINBUILD_SIGN_COMMAND  Instead of the certificate, for keys in an HSM or a cloud service: a
#                          shell command that signs the file given as its last argument, in place
#   WINBUILD_SIGN_TSA      RFC 3161 timestamp server URL. With WINBUILD_SIGN_COMMAND the command
#                          must use it itself; winbuild only checks that there is a timestamp.
#   WINBUILD_SIGN_HASH     Hash algorithm (default: sha256; .pfx only)
#   WINBUILD_SIGN_NAME     Description (-n, optional; .pfx only)
#   WINBUILD_SIGN_URL      URL (-i, optional; .pfx only)
#   WINBUILD_SIGN_REQUIRED Set to 1 to fail instead of skipping when there is nothing to sign with
#
# The files signed by the last call are left in WB_SIGNED. Signatures that were kept are listed
# in $WB_RUN_DIR/kept.tsv for the CLI result.

wb_sign() {
  if [ "$#" -lt 1 ]; then
    echo "usage: wb_sign <file|dir...>" >&2
    return 2
  fi

  local f command=""
  WB_SIGNED=()
  for f in "$@"; do
    case "$f" in
      -*)
        echo "winbuild: wb_sign takes file paths only; pass credentials via WINBUILD_SIGN_CERT / WINBUILD_SIGN_PASS env vars" >&2
        return 2
        ;;
    esac
    if [ ! -e "$f" ]; then
      echo "winbuild: failed to sign $f: no such file or folder" >&2
      return 1
    fi
  done

  if [ -n "${WINBUILD_SIGN_COMMAND:-}" ]; then
    if [ -n "${WINBUILD_SIGN_CERT:-}" ]; then
      echo "winbuild: failed to sign: WINBUILD_SIGN_CERT and WINBUILD_SIGN_COMMAND are both set; unset one" >&2
      return 1
    fi
    command="${WINBUILD_SIGN_COMMAND%"${WINBUILD_SIGN_COMMAND##*[![:space:]]}"}"
    # Bash quotes the whole line, passwords included, when it reports a syntax error.
    if ! printf '%s "$1"\n' "$command" | /bin/bash -n 2>/dev/null; then
      echo "winbuild: failed to sign: WINBUILD_SIGN_COMMAND is not a valid shell command (check the quoting)" >&2
      return 1
    fi
  elif [ -z "${WINBUILD_SIGN_CERT:-}" ]; then
    if [ "${WINBUILD_SIGN_REQUIRED:-0}" = "1" ]; then
      echo "winbuild: WINBUILD_SIGN_CERT is not set and neither is WINBUILD_SIGN_COMMAND" >&2
      return 1
    fi
    echo "winbuild: sign skipped (WINBUILD_SIGN_CERT not set)"
    return 0
  elif [ ! -f "$WINBUILD_SIGN_CERT" ]; then
    if [ "${WINBUILD_SIGN_REQUIRED:-0}" = "1" ]; then
      echo "winbuild: signing certificate not found: $WINBUILD_SIGN_CERT" >&2
      return 1
    fi
    echo "winbuild: sign skipped (certificate not found: $WINBUILD_SIGN_CERT)"
    return 0
  fi

  # Needed with a signing command too: it is what checks the result.
  local tool openssl
  tool="$(wb_find_bin osslsigncode)" || {
    echo "winbuild: osslsigncode not found (install with: brew install osslsigncode)" >&2
    return 1
  }
  openssl="$(_wb_sign_openssl)" || {
    echo "winbuild: OpenSSL 3 not found (install with: brew install openssl@3)" >&2
    return 1
  }

  local warned=0
  for f in "$@"; do
    if [ -d "$f" ]; then
      _wb_sign_folder "$tool" "$f" || return 1
    else
      _wb_sign_file "$tool" "$(cd "$(dirname "$f")" && pwd)/$(basename "$f")" named || return 1
    fi
  done
}

_wb_sign_fail() {
  echo "winbuild: failed to sign $1: $2" >&2
  return 1
}

# macOS's own openssl is LibreSSL, which rejects good Authenticode signatures.
_wb_sign_openssl() {
  local candidate
  for candidate in "$WINBUILD_HOMEBREW/opt/openssl@3/bin/openssl" "$WINBUILD_HOMEBREW/bin/openssl" "$(wb_find_bin openssl)"; do
    [ -x "$candidate" ] || continue
    case "$("$candidate" version 2>/dev/null)" in
      "OpenSSL "*) printf '%s\n' "$candidate"; return 0 ;;
    esac
  done
  return 1
}

# Set _wb_state, _wb_stamped, _wb_signer and _wb_name from lib/sign_inspect.py.
_wb_sign_inspect() {
  local out
  out="$(python3 "$WINBUILD_ROOT/lib/sign_inspect.py" state "$1" "$openssl" "$2")" || { _wb_sign_fail "$2" "cannot read it"; return 1; }
  # The last lines are empty for a file without a signature, and $(...) drops those.
  { IFS= read -r _wb_state; IFS= read -r _wb_stamped; IFS= read -r _wb_signer; IFS= read -r _wb_name; } <<< "$out" || true
}

_wb_sign_folder() {
  local tool="$1" dir="$2" list file rc=0 found=0
  # Not deleted: another run may own it. It must not end up in an installer.
  while IFS= read -r file; do
    echo "winbuild: warning: unfinished copy of an interrupted or running signing; delete it before packing: $file" >&2
  done < <(find "$dir" -type d -name '.wb-sign.*' -prune)
  list="$(mktemp "${TMPDIR:-/tmp}/winbuild.XXXXXX")" || return 1
  if python3 "$WINBUILD_ROOT/lib/sign_inspect.py" list "$dir" > "$list"; then
    while IFS= read -r -d '' file; do
      found=1
      _wb_sign_file "$tool" "$file" found || { rc=1; break; }
    done < "$list"
    [ "$found" -eq 1 ] || { _wb_sign_fail "$dir" "no Windows binaries below this folder"; rc=1; }
  else
    _wb_sign_fail "$dir" "cannot read the folder"
    rc=1
  fi
  rm -f "$list"
  return "$rc"
}

# Usage: <osslsigncode> <absolute path> <named|found>
_wb_sign_file() {
  local tool="$1" file="$2" mode="$3" state signer work
  _wb_sign_inspect "$tool" "$file" || return 1
  state="$_wb_state"
  signer="$_wb_signer"
  case "$state" in
    unsupported) _wb_sign_fail "$file" "osslsigncode does not know this kind of file, so it cannot be signed or checked"; return 1 ;;
    valid|invalid)
      if [ "$mode" = found ]; then
        [ "$state" = valid ] || { _wb_sign_fail "$file" "its signature does not match the file; rebuild it or copy it again"; return 1; }
        echo "winbuild: kept the signature of $_wb_name: $file" >&2
        if [ -n "${WINBUILD_SIGN_TSA:-}" ] && [ "$_wb_stamped" = no ]; then
          echo "winbuild: warning: kept a signature without a timestamp, which expires with its certificate; if it is yours, sign the file by name: $file" >&2
        fi
        [ -z "${WB_RUN_DIR:-}" ] || printf '%s\t%s\n' "$_wb_name" "$file" >> "$WB_RUN_DIR/kept.tsv"
        return 0
      fi
      ;;
  esac

  # Work on a copy with the same name (signing tools go by the extension) on the same volume,
  # so the original changes only by the final rename.
  work="$(mktemp -d "$(dirname "$file")/.wb-sign.XXXXXX")" || { _wb_sign_fail "$file" "its folder is not writable"; return 1; }
  # A subshell, so that the cleanup trap does not replace one of the caller's.
  (
    trap 'rm -rf "$work"' EXIT
    # Without this a signal ends the shell before the EXIT trap runs.
    trap 'exit 143' INT TERM HUP
    _wb_sign_staged "$tool" "$file" "$work/$(basename "$file")" "$state" "$signer"
  ) || return 1
  WB_SIGNED+=("$file")

  if [ -z "${WINBUILD_SIGN_TSA:-}" ] && [ "$warned" -eq 0 ]; then
    _wb_sign_inspect "$tool" "$file" || return 1
    if [ "$_wb_stamped" = no ]; then
      echo "winbuild: warning: signed without a timestamp, so the signature expires with the certificate; set WINBUILD_SIGN_TSA" >&2
      warned=1
    fi
  fi
}

# Sign a copy, check it, and only then put it in place of the original.
# Usage: <osslsigncode> <file> <copy> <state of the file> <its signer>
_wb_sign_staged() {
  local tool="$1" file="$2" staged="$3" state="$4" signer="$5" mode
  mode="$(/usr/bin/stat -f %Lp "$file")" || { _wb_sign_fail "$file" "cannot read it"; return 1; }
  # Signing tools differ on whether they replace or add to a signature, so hand them none.
  if [ "$state" = unsigned ]; then
    cp -p "$file" "$staged" || { _wb_sign_fail "$file" "cannot copy it"; return 1; }
  else
    "$tool" remove-signature -in "$file" -out "$staged" >/dev/null \
      || { _wb_sign_fail "$file" "cannot remove its damaged or foreign signature"; return 1; }
  fi
  # Tools that sign in place need to write; the original mode comes back before the rename.
  chmod u+w "$staged" || { _wb_sign_fail "$file" "cannot make its copy writable"; return 1; }

  if [ -n "${WINBUILD_SIGN_COMMAND:-}" ]; then
    _wb_sign_with_command "$staged" || { _wb_sign_fail "$file" "WINBUILD_SIGN_COMMAND exited with an error"; return 1; }
  else
    _wb_sign_pkcs12 "$tool" "$staged" || { _wb_sign_fail "$file" "osslsigncode could not sign it"; return 1; }
  fi

  _wb_sign_inspect "$tool" "$staged" || return 1
  [ "$_wb_state" = valid ] || { _wb_sign_fail "$file" "the signer left no signature that matches the file"; return 1; }
  if [ -n "${WINBUILD_SIGN_TSA:-}" ] && [ "$_wb_stamped" = no ]; then
    _wb_sign_fail "$file" "WINBUILD_SIGN_TSA is set but the signature has no timestamp"
    return 1
  fi
  # Only the signing shows which certificate is in use, so this comparison comes last.
  if [ "$state" != unsigned ] && [ "$_wb_signer" != "$signer" ]; then
    _wb_sign_fail "$file" "it is already signed with a different certificate (or its signature is damaged); it was left unchanged"
    return 1
  fi
  chmod "$mode" "$staged" || { _wb_sign_fail "$file" "cannot restore its permissions"; return 1; }
  mv -f "$staged" "$file" || { _wb_sign_fail "$file" "signed output could not replace it"; return 1; }
}

# Sign <file> in place with the caller's $command. The path is an argument, never part of the shell
# string, and eval reads the command from the environment, which keeps it out of the process list.
# The shell's own errors ("winbuild-sign: ...") quote words of the command, which may be a
# password, so they are replaced; what the signing tool prints passes through.
_wb_sign_with_command() {
  (
    set -o pipefail
    {
      WINBUILD_SIGN_COMMAND="$command" /bin/bash -c 'eval "$WINBUILD_SIGN_COMMAND \"\$1\""' winbuild-sign "$1" \
        < /dev/null 2>&1 >&3 3>&- \
        | LC_ALL=C sed 's/^winbuild-sign: .*/winbuild: the shell could not run part of WINBUILD_SIGN_COMMAND (check the quoting and that the tool exists)/' >&2
    } 3>&1
  )
}

# Sign <file> in place with WINBUILD_SIGN_CERT.
_wb_sign_pkcs12() {
  local tool="$1" file="$2" out="$2.signed"
  local -a args=(sign -pkcs12 "$WINBUILD_SIGN_CERT" -h "${WINBUILD_SIGN_HASH:-sha256}")
  [ -z "${WINBUILD_SIGN_NAME:-}" ] || args+=(-n "$WINBUILD_SIGN_NAME")
  [ -z "${WINBUILD_SIGN_URL:-}" ] || args+=(-i "$WINBUILD_SIGN_URL")
  [ -z "${WINBUILD_SIGN_TSA:-}" ] || args+=(-ts "$WINBUILD_SIGN_TSA")
  args+=(-in "$file" -out "$out")

  if [ -n "${WINBUILD_SIGN_PASS:-}" ]; then
    printf '%s\n' "$WINBUILD_SIGN_PASS" | "$tool" "${args[@]}" -readpass - || return 1
  else
    "$tool" "${args[@]}" -pass "" || return 1
  fi
  mv -f "$out" "$file"
}
