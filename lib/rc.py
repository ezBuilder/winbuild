"""Windows resource compiler for CMake builds: rc.exe options in, .res file out.

Usage: rc.py <llvm-bin> <target-triple> [-MF <depfile>] [rc.exe options] /fo <out.res> <script.rc>

clang and llvm-rc read UTF-8 only: llvm-rc turns CP949 strings into empty ones without an error,
and clang rejects UTF-16. Here every file the script includes is decoded first and shown to clang
as UTF-8 through a virtual file system overlay, so the user's files stay as they are while line
numbers and dependency files keep their names. Text that cannot be decoded, and would end up in
the program, is an error.

A file is read as its byte order mark says, then as `#pragma code_page` (or the /C option) says
from that line on, then as UTF-8, then as CP949 with a warning. A pragma says nothing about the
text above it or about other files, so it is not a reason to read those the same way.
"""

import bisect
import codecs
import json
import os
import re
import subprocess
import sys
import tempfile
from typing import NamedTuple, Optional

UTF8, CP949 = 65001, 949
# Stands for bytes that could not be decoded. A Unicode noncharacter, so real text never has it.
# Not an error at once: it does no harm in a comment, or in a header that only C code uses.
UNDECODED = "\ufdd0"
codecs.register_error("winbuild-undecoded", lambda e: (UNDECODED, e.end))

PRAGMA = re.compile(rb"^[ \t]*#[ \t]*pragma[ \t]+code_page[ \t]*\([ \t]*(\w+)[ \t]*\)", re.M)
LINE_MARKER = re.compile(rb'# (\d+) "((?:[^"\\]|\\.)*)"(?P<opened> 1\b)?')
# #line makes clang report made-up places, while encodings belong to the real ones. Clang gets a
# pragma in its place, which it copies to its output.
LINE_DIRECTIVE = re.compile(r"^[ \t]*#[ \t]*(?:line\b|(?=\d))", re.M)
LINE_PRAGMA = "#pragma winbuild_line "
NAMED_SOURCE = re.compile(re.escape(LINE_PRAGMA.encode()) + rb'.*"([^"]*)"')
UTF16_INCLUDE = re.compile(rb"byte order mark detected in '(.+)', but encoding is not supported")

# <name> <type>, at the start of a line. A name with a quote or comma is part of another statement.
STATEMENT = r"""(?P<name>[ \t]*[^\s"',]+[ \t]+)"""
MEMORY = r"(?:\s+(?:PRELOAD|LOADONCALL|FIXED|MOVEABLE|DISCARDABLE|PURE|IMPURE|SHARED|NONSHARED))*"
FILE_STATEMENT = re.compile(STATEMENT + r"""[^\s"',]+""" + MEMORY + r'[ \t]+"[^"]*"\s*$', re.I)
# rc.exe keywords that llvm-rc takes for user-defined type names, and the numbers they stand for.
TYPE_NUMBERS = {"DLGINIT": "240", "FONT": "8", "MESSAGETABLE": "11"}
NUMBERED_TYPE = re.compile(STATEMENT + rf"(?P<type>{'|'.join(TYPE_NUMBERS)})(?P<rest>\s.*)?$", re.I)
TOOLBAR = re.compile(rf"^{STATEMENT}TOOLBAR(?P<memory>{MEMORY})\s+(?P<width>\w+)\s*,\s*(?P<height>\w+)\s+"
                     r"(?:BEGIN\b|\{)(?P<items>.*?)(?:\bEND\b|\})", re.I | re.M | re.S)
TOOLBAR_ITEM = re.compile(r"\bBUTTON\s+(\w+)|\bSEPARATOR\b", re.I)
# The start and the end of a resource body, and strings, which can contain the same characters.
BLOCK = re.compile(r'"[^"]*"|(?P<open>\{|(?<![^\s"])BEGIN(?![^\s"]))|(?P<close>\}|(?<![^\s"])END(?![^\s"]))', re.I)


class ScriptError(Exception):
    """A problem in a script. Several places can have one: (file, line number or None, message)."""
    def __init__(self, *places):
        super().__init__("\n".join(f"winbuild: resource script {path}{f':{line}' if line else ''}: {message}"
                                   for path, line, message in places))


class Region(NamedTuple):
    """Lines that share one encoding."""
    line: int
    problem: str = "this text uses a macro whose definition could not be decoded; save that file as UTF-8"
    warning: Optional[str] = None


class Script(NamedTuple):
    utf8: Optional[bytes]  # None when clang can read the file as it is
    regions: list

    def region_at(self, line):
        return self.regions[bisect.bisect_right([r.line for r in self.regions], line) - 1]


class Line(NamedTuple):
    """A line of `clang -E` output and where it is from."""
    path: str
    number: int
    text: str
    named: str  # the file it is from according to #line


class Options:
    def __init__(self, argv):
        self.source = os.path.abspath(argv[-1])
        self.out, self.depfile, self.code_page = os.path.splitext(self.source)[0] + ".res", None, None
        self.includes, self.defines, self.rest = [], [], []
        args = iter(argv[:-1])
        for arg in args:
            if arg == "--":
                continue  # only the script follows
            m = re.match(r"(?:-(?P<dep>MF)|[-/](?P<name>fo|[cdiu]))(?P<value>.*)$", arg, re.I | re.S)
            if not m:
                self.rest.append(arg)
                continue
            name, value = (m.group("dep") or m.group("name")).lower(), m.group("value") or next(args)
            if name == "mf":
                self.depfile = value
            elif name == "fo":
                self.out = value
            elif name == "c":
                self.code_page = int(value)
            elif name == "i":
                self.includes.append(value)
            else:
                self.defines += ["-" + name.upper(), value]


def decode_as(data, page, path, line, errors="strict"):
    try:
        return data.decode(f"cp{page}", errors)
    except UnicodeDecodeError:
        return None
    except LookupError:
        raise ScriptError((path, line, f"code page {page} is not supported; save the file as UTF-8")) from None


def decode_region(data, page, path, line):
    if data.isascii():
        return data.decode("ascii"), Region(line)
    as_utf8 = decode_as(data, UTF8, path, line)
    if page:
        text = decode_as(data, page, path, line, "winbuild-undecoded")
        hint = "save the file as UTF-8 without the pragma"
        warning = None
        if page != UTF8 and as_utf8 is not None:
            hint = f"it is valid UTF-8: declare #pragma code_page({UTF8})"
            warning = f"this text was read as code page {page}, as declared, but {hint} if it comes out garbled"
        return text, Region(line, f"this text is not valid in code page {page}, which was declared for it; {hint}", warning)
    if as_utf8 is not None:
        return as_utf8, Region(line)
    text = decode_as(data, CP949, path, line)
    if text is not None:
        return text, Region(line, warning=f"the encoding is not declared, so this text was read as code page {CP949}; "
                                          f"if that is right, add #pragma code_page({CP949}), else save the file as UTF-8")
    return data.decode("utf-8", "winbuild-undecoded"), Region(
        line, f"this text is neither UTF-8 nor code page {CP949}; save the file as UTF-8 or declare its encoding with #pragma code_page(N)")


def read_script(path, default_page, active_pragmas=None):
    """Decode a file. active_pragmas holds the lines of the pragmas that no #if switches off."""
    with open(path, "rb") as f:
        data = f.read()
    if data.startswith((codecs.BOM_UTF16_LE, codecs.BOM_UTF16_BE)):
        text = data.decode("utf-16", "winbuild-undecoded")
        regions = [Region(1, "this text is not valid UTF-16; save the file again as UTF-8")]
    elif data.startswith(codecs.BOM_UTF8):
        text = data[len(codecs.BOM_UTF8):].decode("utf-8", "winbuild-undecoded")
        regions = [Region(1, "this text is not valid UTF-8, which the byte order mark declares")]
    else:
        # `#pragma code_page(default)` goes back to the default.
        found = [(data.count(b"\n", 0, m.start()) + 1, int(m[1]) if m[1].isdigit() else default_page, m.start())
                 for m in PRAGMA.finditer(data)]
        parts = [(1, default_page, 0)] + [p for p in found if active_pragmas is None or p[0] in active_pragmas]
        text, regions = "", []
        for (line, page, start), end in zip(parts, [start for _, _, start in parts[1:]] + [len(data)]):
            decoded, region = decode_region(data[start:end], page, path, line)
            text += decoded
            regions.append(region)
    if "\0" in text:
        raise ScriptError((path, 1, "the file has NUL characters, as in UTF-16 without a byte order mark; save it as UTF-8"))
    utf8 = LINE_DIRECTIVE.sub(LINE_PRAGMA, text).encode("utf-8")
    readable = utf8 == data or codecs.BOM_UTF8 + utf8 == data
    return Script(None if readable else utf8, regions)


def preprocessed_lines(output):
    """Split `clang -E` output into ([Line], the files that clang opened)."""
    lines, opened, names = [], set(), {}
    path, number, named = None, 0, {}
    for line in output.split(b"\n"):
        m = LINE_MARKER.match(line)
        if m:
            if m[2] not in names:
                name = re.sub(rb"\\([0-7]{3}|.)", lambda e: bytes([int(e[1], 8)]) if len(e[1]) == 3 else e[1], m[2])
                names[m[2]] = None if name.startswith(b"<") else os.path.abspath(os.fsdecode(name))
            path, number = names[m[2]], int(m[1])
            if path and m["opened"]:
                opened.add(path)
                named.pop(path, None)
            continue
        if path:
            m = NAMED_SOURCE.match(line)
            if m:
                named[path] = os.fsdecode(m[1])
            lines.append(Line(path, number, line.decode("utf-8", "winbuild-undecoded"), named.get(path, path)))
        number += 1
    return lines, opened


def preprocess(options, clang, tmp):
    """Run clang until every file it reads is one it can read. Returns ([Line], {path: Script})."""
    # -dD keeps the #define lines, for check_text.
    command = [*clang, "-E", "-dD", "-x", "c", "-DRC_INVOKED", *options.defines]
    for directory in options.includes:
        command += ["-I", directory]
    if options.depfile:
        command += ["-MD", "-MQ", options.out, "-MF", options.depfile]
    overlay = os.path.join(tmp, "overlay.json")
    scripts = {options.source: read_script(options.source, options.code_page)}
    while True:
        files = []
        for path, script in scripts.items():
            if script.utf8 is not None:
                files.append({"type": "file", "name": path, "external-contents": os.path.join(tmp, f"{len(files)}.rc")})
                with open(files[-1]["external-contents"], "wb") as f:
                    f.write(script.utf8)
        with open(overlay, "w", encoding="utf-8") as f:
            json.dump({"version": 0, "use-external-names": False, "roots": files}, f, ensure_ascii=False)
        run = subprocess.run([*command, "-ivfsoverlay", overlay, options.source], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        lines, opened = preprocessed_lines(run.stdout)
        # clang stops at the first UTF-16 file and names it only in the error message.
        opened.update(os.path.abspath(os.fsdecode(name)) for name in UTF16_INCLUDE.findall(run.stderr))
        active = {path: set() for path in (options.source, *opened)}
        for line in lines:
            # A place made up by #line is not in `active`. It is gone in the next run.
            if PRAGMA.match(line.text.encode()) and line.path in active:
                active[line.path].add(line.number)
        changed = False
        for path, pragmas in active.items():
            script = read_script(path, options.code_page, pragmas if run.returncode == 0 else None)
            changed |= script.utf8 != (scripts[path].utf8 if path in scripts else None)
            scripts[path] = script
        if not changed:
            break
    sys.stderr.buffer.write(run.stderr)
    if run.returncode:
        sys.exit(run.returncode)
    return lines, scripts


def script_lines(lines):
    """Like rc.exe, take only preprocessor directives from .h and .c files."""
    return [line for line in lines if not line.text.startswith("#") and not line.named.lower().endswith((".h", ".c"))]


def used_definitions(lines, text):
    """The #define lines with a non-ASCII string or word that is in `text`, the preprocessed script."""
    for line in lines:
        if line.text.startswith("#define") and not line.text.isascii():
            if any(not token.isascii() and token in text for token in re.findall(r'"[^"]*"|[^\s"]+', line.text)):
                yield line


def check_text(lines, scripts):
    """Fail on text that was not decoded; warn about text whose encoding is in doubt."""
    problems, warned = [], set()
    used = [line for line in script_lines(lines) if not line.text.isascii()]
    for line in used:
        if UNDECODED in line.text:
            problems.append((line.path, line.number, scripts[line.path].region_at(line.number).problem))
    if problems:
        raise ScriptError(*problems)
    # Text from a macro is in doubt when the file that defines the macro is.
    for line in [*used, *used_definitions(lines, "\n".join(line.text for line in used))]:
        region = scripts[line.path].region_at(line.number)
        if region.warning and (line.path, region) not in warned:
            warned.add((line.path, region))
            print(f"winbuild: warning: {line.path}:{line.number}: {region.warning}", file=sys.stderr)


def number_type(path, number, m):
    kind = m["type"].upper()
    # A font file goes in as it is. A bitmap font also needs a FONTDIR resource made from its header.
    if kind == "FONT" and not re.search(r'\.(ttf|otf|ttc)"?\s*$', m["rest"] or "", re.I):
        raise ScriptError((path, number, "FONT resources are supported for .ttf, .otf, and .ttc files only; "
                                         "a program with bitmap fonts must be built on Windows"))
    return m["name"] + TYPE_NUMBERS[kind] + (m["rest"] or "")


def toolbar_data(m):
    """The bytes rc.exe writes for a TOOLBAR: version, button size, item count, items (0 = separator)."""
    items = [item[1] or "0" for item in TOOLBAR_ITEM.finditer(m["items"])]
    if TOOLBAR_ITEM.sub("", m["items"]).strip():
        return m[0]  # not understood; llvm-rc rejects it
    return f"{m['name']}241{m['memory']}\nBEGIN\n{', '.join(['1', m['width'], m['height'], str(len(items)), *items])}\nEND"


def adapt(lines):
    """Rewrite what rc.exe understands and llvm-rc does not. Returns the text for llvm-rc."""
    adapted, depth = [], 0
    for line in lines:
        text = line.text.rstrip("\r")
        blocks = [m.lastgroup for m in BLOCK.finditer(text) if m.lastgroup]
        # A string in a resource body is text, not a file name, whatever stands before it.
        if not depth:
            if "open" not in blocks and FILE_STATEMENT.match(text):
                text = re.sub(r"\\+", "/", text)
            m = NUMBERED_TYPE.match(text)
            if m:
                text = number_type(line.path, line.number, m)
        for block in blocks:
            depth = depth + 1 if block == "open" else max(depth - 1, 0)
        adapted.append(text)
    return TOOLBAR.sub(toolbar_data, "\n".join(adapted)) + "\n"


def compile_script(llvm_bin, triple, options):
    with tempfile.TemporaryDirectory(prefix="winbuild-rc.") as tmp:
        clang = [os.path.join(llvm_bin, "clang"), "--driver-mode=gcc", f"--target={triple}"]
        lines, scripts = preprocess(options, clang, tmp)
        check_text(lines, scripts)
        script = os.path.join(tmp, "script.rc")
        with open(script, "w", encoding="utf-8") as f:
            f.write(adapt(script_lines(lines)))
        command = [os.path.join(llvm_bin, "llvm-rc"), "/no-preprocess", "/C", str(UTF8), *options.rest]
        # Relative names of icons and other data files start at the folder of the script.
        for directory in [os.path.dirname(options.source), *options.includes]:
            command += ["/I", directory]
        run = subprocess.run([*command, "/fo", options.out, script], stderr=subprocess.PIPE)
    message = run.stderr.decode("utf-8", "replace")
    if run.returncode:
        raise ScriptError((options.source, None, " ".join(message.replace("llvm-rc: ", "").split())))
    sys.stderr.write(message)


if __name__ == "__main__":
    try:
        compile_script(sys.argv[1], sys.argv[2], Options(sys.argv[3:]))
    except (ScriptError, OSError) as e:
        sys.exit(str(e) if isinstance(e, ScriptError) else f"winbuild: cannot compile {sys.argv[-1]}: {e}")
