#!/usr/bin/env bash
# lib/rc.py: resource scripts in the encodings Windows projects use give a program with the right
# text, and text or resources that would be lost stop the build with the file and line.
set -euo pipefail

TMP="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/wb-rc-test.XXXXXX")" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# winbuild and its tools can be in a folder whose name has a quote.
ROOT="$TMP/it's here"
mkdir -p "$ROOT/home"
cp -R "$(dirname "$0")/../lib" "$(dirname "$0")/../toolchain" "$ROOT"
ln -s "${WINBUILD_HOME:-$HOME/.winbuild}"/{llvm,winsysroot} "$ROOT/home"
export WINBUILD_HOME="$ROOT/home" WINBUILD_ROOT="$ROOT"
# shellcheck source=../lib/env.sh
. "$ROOT/lib/env.sh"
# shellcheck source=../lib/cmake.sh
. "$ROOT/lib/cmake.sh"

SRC="$TMP/src 소스 𠮷"
BLD="$TMP/bld"
mkdir -p "$SRC/res"

# 1. One program per encoding, all with the same Korean text.
python3 - "$SRC" <<'PY'
import pathlib, sys
src = pathlib.Path(sys.argv[1])
korean = '''LANGUAGE LANG_KOREAN, SUBLANG_DEFAULT
1 VERSIONINFO
 FILEVERSION 1,0,0,0
BEGIN
  BLOCK "StringFileInfo"
  BEGIN
    BLOCK "041203b5"
    BEGIN
      VALUE "ProductName", "버전 한글"
    END
  END
END
STRINGTABLE
BEGIN
  100 "문자열 한글"
  101 L"넓은 한글"
END
200 DIALOGEX 0, 0, 100, 50
CAPTION "제목 한글"
FONT 9, "맑은 고딕"
BEGIN
  LTEXT "라벨 한글", -1, 0, 0, 50, 10
END
'''
windows = '#include <winres.h>\n'
pragma = '#pragma code_page(949)\n'
def write(name, text, encoding):
    (src / name).write_bytes(text.replace("\n", "\r\n").encode(encoding))
write("cp949.rc", windows + korean, "cp949")
write("cp949_pragma.rc", windows + pragma + korean, "cp949")
write("utf16.rc", windows + pragma + korean, "utf-16")
write("utf8.rc", windows + korean, "utf-8")
write("utf8_bom.rc", windows + korean, "utf-8-sig")
# Included files: CP949, and UTF-16 for the header and the string table that Visual Studio saves.
write("included.rc", windows + '#include "names.h"\n#include "res\\\\korean.rc2"\n#include "res/../res/utf16.rc2"\n', "ascii")
write("names.h", '// 이름\n#define IDS_NAME 300\n#define NAME "이름 한글"\n', "utf-16")
write("res/korean.rc2", korean, "cp949")
write("res/utf16.rc2", "STRINGTABLE\nBEGIN\n  IDS_NAME NAME\nEND\n", "utf-16")
# Each language section has its own code page. A pragma that #if switches off does not count, and
# neither does a comment that cannot be decoded.
(src / "sections.rc").write_bytes((windows + '#include "vendor.h"\n' + pragma + "STRINGTABLE { 100 \"").encode() + "한글".encode("cp949")
    + b'" }\n#pragma code_page(1252)\nSTRINGTABLE { 200 "caf\xe9 \xa9" }\n' + pragma.encode()
    + b'#ifdef NEVER\n#pragma code_page(1252)\n#endif\nSTRINGTABLE { 300 "' + "끝".encode("cp949") + b'" }\n')
(src / "vendor.h").write_bytes(b"/* \xa9 Vendor \xff */\n")
# A pragma is no reason to read undeclared text, above it or in another file, the same way.
(src / "guessed.rc").write_bytes(b'#include "labels.h"\nSTRINGTABLE { 100 "' + "한글".encode("cp949")
    + b'" }\n#pragma code_page(1252)\nSTRINGTABLE { 200 LABEL }\nSTRINGTABLE { 300 "caf\xe9 \xa9" }\n')
write("labels.h", '#define UNUSED "안 쓰임"\n#define LABEL "이름표" // 주석\n', "cp949")
# Generated scripts name files that need not exist, and like in rc.exe a header has no resources.
(src / "generated.rc").write_bytes(b'#line 1 "gone.h"\nnot a resource\n#line 40 "gone.rc"\n#include "generated.rc2"\n'
    b'#pragma code_page(1252)\nSTRINGTABLE { 100 "caf\xe9 \xa9" }\n')
(src / "generated.rc2").write_bytes(b'# 7 "gone.rc2"\n#pragma code_page(1252)\nSTRINGTABLE { 200 "th\xe9 \xa9" }\n')
# Backslashes in strings are not those of paths, even where the line looks like <name> <type> "file".
write("escapes.rc", r'''#define BASE 100
#define ERR (BASE+1)
STRINGTABLE
BEGIN
  ERR "a\nb\tC:\\Temp {"
  BASE+2 "c\nd"
END
STRINGTABLE
{ 200 "e\nf"
  BASE+101 "g\nh" }
1 PNG "res\\data.bin"
''', "ascii")
# Types that llvm-rc does not know, and Windows paths.
write("types.rc", '1 MESSAGETABLE "res\\\\data.bin"\n2 FONT DISCARDABLE "res\\\\font.ttf"\n3 PNG "res\\\\data.bin"\n'
      '4 DLGINIT\nBEGIN\n  1, 0x403, 0\nEND\n5 TOOLBAR DISCARDABLE 16, 15\nBEGIN\n  BUTTON 100\n\n\n\n\n\n\n\n\n\n\n  SEPARATOR\n  BUTTON 101\nEND\n', "ascii")
(src / "res/data.bin").write_bytes(b"DATA")
(src / "res/font.ttf").write_bytes(b"FACE")
names = "cp949 cp949_pragma utf16 utf8 utf8_bom included sections guessed generated escapes types"
(src / "CMakeLists.txt").write_text(f"""cmake_minimum_required(VERSION 3.20)
project(rc LANGUAGES C)
foreach(name {names})
  add_executable(${{name}} main.c ${{name}}.rc)
endforeach()
""")
(src / "main.c").write_text("int main(void) { return 0; }\n")
PY

cat > "$TMP/check.py" <<'PY'
"""check.py <exe> <type/name=text>... : text is UTF-16 in the resource; hex:... compares all bytes."""
import struct, sys
image = open(sys.argv[1], "rb").read()
pe, = struct.unpack_from("<I", image, 60)
count, optional = struct.unpack_from("<H12xH", image, pe + 6)
directory = struct.unpack_from("<I", image, pe + 24 + 112 + 16)[0]  # PE32+
sections = [struct.unpack_from("<IIII", image, pe + 24 + optional + 40 * i + 8) for i in range(count)]
def offset(rva):
    return next(rva - start + raw for size, start, raw_size, raw in sections if start <= rva < start + max(size, raw_size))
base = offset(directory)
def walk(at, keys):
    named, ids = struct.unpack_from("<HH", image, base + at + 12)
    for i in range(named + ids):
        key, value = struct.unpack_from("<II", image, base + at + 16 + 8 * i)
        if key >> 31:
            length, = struct.unpack_from("<H", image, base + (key & 0x7fffffff))
            key = image[base + (key & 0x7fffffff) + 2:][:2 * length].decode("utf-16-le")
        if value >> 31:
            yield from walk(value & 0x7fffffff, keys + [str(key)])
        else:
            rva, size = struct.unpack_from("<II", image, base + value)
            yield "/".join(keys), image[offset(rva):offset(rva) + size]
resources = dict(walk(0, []))
for expected in sys.argv[2:]:
    key, text = expected.split("=")
    data = resources.get(key)
    found = data is not None and (data == bytes.fromhex(text[4:]) if text.startswith("hex:") else text.encode("utf-16-le") in data)
    if not found:
        sys.exit(f"FAIL: {sys.argv[1]}: resource {key} does not have {text}: {data}")
PY
check() { local exe="$BLD/$1.exe"; shift; python3 "$TMP/check.py" "$exe" "$@"; }

(cd "$SRC" && find . -type f -exec shasum {} +) > "$TMP/before"
wb_cmake_configure "$SRC" "$BLD" --arch x64 > "$TMP/log" 2>&1 || { cat "$TMP/log"; exit 1; }
wb_cmake_build "$BLD" > "$TMP/log" 2>&1 || { cat "$TMP/log"; exit 1; }
(cd "$SRC" && shasum -c --quiet "$TMP/before") || fail "the sources were modified"

for name in cp949 cp949_pragma utf16 utf8 utf8_bom included; do
  check "$name" "16/1=버전 한글" "6/7=문자열 한글" "6/7=넓은 한글" "5/200=제목 한글" "5/200=맑은 고딕" "5/200=라벨 한글"
done
check included "6/19=이름 한글"
check sections "6/7=한글" "6/13=café ©" "6/19=끝"
check guessed "6/7=한글" "6/13=이름표" "6/19=café ©"
check generated "6/7=café ©" "6/13=thé ©"
check escapes $'6/7=a\nb\tC:\\Temp {' $'6/7=c\nd' $'6/13=e\nf' $'6/13=g\nh' PNG/1=hex:44415441
check types 11/1=hex:44415441 8/2=hex:46414345 PNG/3=hex:44415441 240/4=hex:010003040000 \
  241/5=hex:010010000f000300640000006500

# Only the guessed encoding is worth a warning, once for each file, and where a macro has its text from.
grep '^winbuild: warning: ' "$TMP/log" | sed 's/: the encoding.*//' | sort > "$TMP/warnings"
printf 'winbuild: warning: %s\n' "$SRC/cp949.rc:10" "$SRC/res/korean.rc2:9" "$SRC/guessed.rc:2" "$SRC/labels.h:2" | sort | diff - "$TMP/warnings" \
  || fail "unexpected warnings"

# 2. Nothing to do the second time; a changed include, whatever its encoding, rebuilds the program.
wb_cmake_build "$BLD" | grep -q 'no work to do' || fail "an unchanged build did something"
printf 'STRINGTABLE\nBEGIN\n  IDS_NAME "바뀐 한글"\nEND\n' | iconv -f UTF-8 -t UTF-16 > "$SRC/res/utf16.rc2"
wb_cmake_build "$BLD" > /dev/null
check included "6/19=바뀐 한글"

# Text that is as good in UTF-8 as in the declared code page may be garbled, so it is pointed out.
printf '#pragma code_page(949)\nSTRINGTABLE { 1 "\xc5\xa9" }\n' > "$SRC/both.rc"
"$BLD/_wb_compat/winbuild-rc" /fo "$TMP/both.res" "$SRC/both.rc" 2> "$TMP/both.log"
grep -qF "winbuild: warning: $SRC/both.rc:2: " "$TMP/both.log" || fail "no warning about doubtful text"

# 3. What cannot be built right stops with the file and line.
rejects() { # <name> <line or ""> <text in the message>; the script is on stdin
  local place="$SRC/$1.rc${2:+:$2}"
  cat > "$SRC/$1.rc"
  if "$BLD/_wb_compat/winbuild-rc" /fo "$TMP/$1.res" "$SRC/$1.rc" 2> "$TMP/$1.log"; then fail "$1.rc was accepted"; fi
  grep -F "winbuild: resource script $place: " "$TMP/$1.log" | grep -qF "$3" || { cat "$TMP/$1.log"; fail "$1.rc: wrong message"; }
}
printf '#pragma code_page(949)\n// \xff\nSTRINGTABLE\n{ 1 "\xc7\xd1\xff" }\n' | rejects undecodable 4 "not valid in code page 949"
printf '#pragma code_page(949)\nSTRINGTABLE { 1 "한글" }\n' | rejects utf8_as_949 2 "it is valid UTF-8"
printf '#line 70 "gone.rc"\n\n1 RCDATA { L"caf\xe9" }\n' | rejects generated_unknown 3 "neither UTF-8 nor code page 949"
printf '\n1 RCDATA { L"caf\xe9" }\n' | rejects unknown 2 "neither UTF-8 nor code page 949"
printf '#pragma code_page(4242)\n\n1 RCDATA { L"caf\xe9" }\n' | rejects unsupported 1 "code page 4242"
printf '1 RCDATA { 1 }\n' | iconv -f UTF-8 -t UTF-16LE | rejects no_bom 1 "byte order mark"
printf '\n1 FONT "res\\\\old.fnt"\n' | rejects bitmap_font 2 "FONT resources"
printf '1 ICON "res\\\\missing.ico"\n' | rejects missing "" "res/missing.ico"

# The command line reports the place as a diagnostic.
mkdir "$TMP/run"
cp "$TMP/undecodable.log" "$TMP/run/output.log"
python3 "$ROOT/lib/cli_report.py" json finish --command=build --run-dir="$TMP/run" --rc=1 --ms=1 > "$TMP/result" && fail "exit 0"
python3 - "$TMP/result" "$SRC/undecodable.rc" <<'PY'
import json, sys
found = json.load(open(sys.argv[1]))["diagnostics"]
assert [(d["file"], d["line"]) for d in found] == [(sys.argv[2], 4)], found
PY

echo "PASS: rc.test.sh"
