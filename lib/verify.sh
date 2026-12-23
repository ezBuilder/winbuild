# winbuild PE verification module. Source this after lib/env.sh.
# Usage:
#   wb_gate <dir> [--arch x64|x86|arm64] [--flutter] [--json]
#   wb_verify <file...>
#
# wb_gate fails when the folder could not start on a clean PC (see lib/pe_gate.py).
#
# Summarizes PE format, machine type, subsystem, imported DLLs, and Authenticode
# signature status for each file. Exits non-zero if any file is missing or not a PE.

wb_gate() {
  python3 "$WINBUILD_ROOT/lib/pe_gate.py" --sysroot "$WINBUILD_SYSROOT" --cache "$WINBUILD_CACHE/pe-gate" "$@"
}

_wb_find_llvm_readobj() {
  if [ -x "${WINBUILD_LLVM:-}/bin/llvm-readobj" ]; then
    printf '%s\n' "$WINBUILD_LLVM/bin/llvm-readobj"
    return 0
  fi
  command -v llvm-readobj 2>/dev/null
}

wb_verify() {
  if [ "$#" -lt 1 ]; then
    echo "usage: wb_verify <file...>" >&2
    return 2
  fi

  local readobj
  readobj="$(_wb_find_llvm_readobj)" || {
    echo "winbuild: llvm-readobj not found under ${WINBUILD_LLVM:-<unset>}/bin" >&2
    return 1
  }

  local signcode=""
  signcode="$(wb_find_bin osslsigncode 2>/dev/null || true)"

  local rc=0 f out imp_out format magic pe_kind machine subsystem cert_size dlls sig_status
  for f in "$@"; do
    if [ ! -f "$f" ]; then
      echo "winbuild: verify failed: file not found: $f" >&2
      rc=1
      continue
    fi

    if ! out="$("$readobj" --file-headers "$f" 2>/dev/null)"; then
      echo "winbuild: verify failed: not a PE/COFF binary: $f" >&2
      rc=1
      continue
    fi

    format="$(awk '/^Format:/ {print $2; exit}' <<< "$out")"
    magic="$(awk '/^ImageOptionalHeader \{/,/^\}/ { if ($1 == "Magic:") { print $2; exit } }' <<< "$out")"
    case "$format:$magic" in
      COFF-*:0x20B) pe_kind="PE32+" ;;
      COFF-*:0x10B) pe_kind="PE32" ;;
      *)
        echo "winbuild: verify failed: not a PE image (format=${format:-unknown} magic=${magic:-none}): $f" >&2
        rc=1
        continue
        ;;
    esac

    machine="$(awk '/^  Machine:/ { $1=""; sub(/^ /, ""); print; exit }' <<< "$out")"
    subsystem="$(awk '/^  Subsystem:/ { $1=""; sub(/^ /, ""); print; exit }' <<< "$out")"
    cert_size="$(awk '/CertificateTableSize:/ { print $2; exit }' <<< "$out")"

    # Delphi/Inno Setup binaries can have a zero-RVA delay-import sentinel that makes
    # llvm-readobj return non-zero after printing all standard Import entries.
    imp_out="$("$readobj" --coff-imports "$f" 2>/dev/null || true)"
    dlls="$(printf '%s\n' "$imp_out" | awk '
      /^Import \{/ { in_imp=1; next }
      /^\}/ { in_imp=0; next }
      in_imp && /^  Name:/ {
        name=$2
        if (!(name in seen)) {
          seen[name]=1
          if (res != "") res = res ", "
          res = res name
        }
      }
      END { if (res == "") print "(none)"; else print res }
    ')"

    if [ -z "$cert_size" ] || [ "$cert_size" = "0x0" ]; then
      sig_status="unsigned"
    elif [ -n "$signcode" ]; then
      if "$signcode" verify -in "$f" >/dev/null 2>&1; then
        sig_status="signed (verified)"
      else
        sig_status="signed (embedded, untrusted)"
      fi
    else
      sig_status="signed (embedded)"
    fi

    printf '%s\n' "$f"
    printf '  format:    %s (%s)\n' "$pe_kind" "$format"
    printf '  machine:   %s\n' "${machine:-unknown}"
    printf '  subsystem: %s\n' "${subsystem:-unknown}"
    printf '  imports:   %s\n' "$dlls"
    printf '  signature: %s\n' "$sig_status"
  done

  return "$rc"
}
