# winbuild output publishing. Source this after lib/env.sh.

# Copy <stage> into <out-dir>, removing files an earlier build of the same <project> put there
# that are no longer part of it. Files from other projects or other programs are kept; the
# latter are reported. Usage: wb_publish <stage> <out-dir> <project>
wb_publish() {
  local stage="$1" out="$2" project="$3" lists list new others f
  mkdir -p "$out" || return 1
  out="$(cd "$out" && pwd)" || return 1
  lists="$WINBUILD_CACHE/published/$(wb_path_hash "$out")"
  list="$lists/$(wb_path_hash "$project").txt"
  mkdir -p "$lists" || return 1
  new="$(mktemp "$lists/.new.XXXXXX")" || return 1
  others="$(mktemp "$lists/.others.XXXXXX")" || return 1
  (cd "$stage" && find . -type f | LC_ALL=C sort) > "$new" || return 1
  for f in "$lists"/*.txt; do
    [ ! -f "$f" ] || [ "$f" = "$list" ] || cat "$f"
  done | LC_ALL=C sort -u > "$others"

  if [ -f "$list" ]; then
    while IFS= read -r f; do
      rm -f "${out:?}/${f:?}"
    done < <(LC_ALL=C comm -23 "$list" "$new" | LC_ALL=C comm -23 - "$others")
  fi
  # A Flutter build owns its assets folder completely, and copies from a Windows VM can leave
  # directories in it without +x. Other builds must not touch it.
  if [ -d "$stage/data/flutter_assets" ] && [ -e "$out/data/flutter_assets" ]; then
    chmod -R u+rwX "$out/data/flutter_assets" 2>/dev/null || true
    rm -rf "${out:?}/data/flutter_assets" || return 1
  fi
  cp -Rcf "$stage/." "$out/" || return 1

  (cd "$out" && find . -type f ! -name .DS_Store | LC_ALL=C sort) \
    | LC_ALL=C comm -23 - "$new" | LC_ALL=C comm -23 - "$others" \
    | sed 's|^\./|winbuild: warning: not produced by this build, kept in output: |' >&2
  mv -f "$new" "$list" && rm -f "$others"
}
