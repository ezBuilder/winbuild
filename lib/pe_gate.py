"""Static checks that a folder of Windows binaries can start on a clean PC.

L0: every PE is complete, for the requested architecture, and has ASLR/DEP enabled.
L1: every DLL an image imports is either in its folder or part of Windows, and a Flutter
    bundle contains the files its exe loads at startup.

Usage: pe_gate.py [--arch x64|x86|arm64] --sysroot <winsysroot> --cache <dir> [--flutter] [--json] <dir>
Without --arch, binaries only have to match the ones they load, so mixed folders are fine.
Exit status: 0 passed, 1 failed, 2 usage.
"""

import argparse
import json
import pathlib
import re
import struct
import sys

PE_SUFFIXES = (".exe", ".dll", ".pyd", ".node", ".scr", ".ocx", ".cpl", ".ime", ".tsp", ".ax")
MACHINES = {0x8664: "x64", 0x14C: "x86", 0xAA64: "arm64"}
ELF_MACHINES = {62: "x64", 183: "arm64"}
VC_RUNTIME = re.compile(r"^(msvcp\d+.*|vcruntime\d+.*|concrt\d+|vccorlib\d+|vcomp\d+|vcamp\d+|mfc\d+.*)\.dll$")
DEBUG_CRT = re.compile(r"^(ucrtbased|(msvcp|vcruntime|concrt|vccorlib|vcomp|mfc)\d+(_\w+)?d)\.dll$")
API_SET = re.compile(r"^(api|ext)-ms-win-")
# Part of Windows 10+, but only reachable through API sets or undocumented in the SDK libs.
EXTRA_OS_DLLS = {
    "bcryptprimitives.dll", "combase.dll", "dbgcore.dll", "kernelbase.dll", "mscoree.dll", "msvcp_win.dll",
    "msvcrt.dll", "ntdll.dll", "sechost.dll", "shcore.dll", "ucrtbase.dll", "win32u.dll",
}
# The SDK has import libraries for these, but Windows does not ship the DLLs.
SDK_ONLY_DLLS = re.compile(r"^(dxcompiler|dxil|d3dx10_47|d3dcsxd?_47|d3dcsxd?)\.dll$")


class BadImage(Exception):
    pass


class Image:
    def __init__(self, path):
        self.path = path
        self.data = path.read_bytes()
        self._parse()

    def _u(self, fmt, offset):
        try:
            return struct.unpack_from("<" + fmt, self.data, offset)
        except struct.error:
            raise BadImage("file is truncated")

    def _parse(self):
        if self.data[:2] != b"MZ":
            raise BadImage("not a PE file")
        pe = self._u("I", 0x3C)[0]
        if self.data[pe:pe + 4] != b"PE\0\0":
            raise BadImage("not a PE file")
        machine, count, _, _, _, opt_size, self.characteristics = self._u("HHIIIHH", pe + 4)
        self.arch = MACHINES.get(machine, hex(machine))
        opt = pe + 24
        magic = self._u("H", opt)[0]
        if magic not in (0x10B, 0x20B):
            raise BadImage("unknown optional header")
        self.is64 = magic == 0x20B
        self.dll_flags = self._u("H", opt + 70)[0]
        dirs = opt + (112 if self.is64 else 96)
        n_dirs = self._u("I", dirs - 4)[0]
        self.sections = []
        for i in range(count):
            vsize, va, rsize, raw = self._u("IIII", opt + opt_size + i * 40 + 8)
            if rsize and raw + rsize > len(self.data):
                raise BadImage(f"file is truncated ({len(self.data)} bytes, section needs {raw + rsize})")
            self.sections.append((va, max(vsize, rsize), raw, rsize))
        cert_off, cert_size = self._u("II", dirs + 4 * 8) if n_dirs > 4 else (0, 0)
        if cert_size and cert_off + cert_size > len(self.data):
            raise BadImage("file is truncated (signature is cut off)")
        clr = self._u("I", dirs + 14 * 8)[0] if n_dirs > 14 else 0
        clr_offset = self._offset(clr) if clr else None
        # ILONLY without 32BITREQUIRED: an AnyCPU .NET assembly, stored as an x86 image.
        self.any_cpu = clr_offset is not None and self._u("I", clr_offset + 16)[0] & 3 == 1
        self.imports = self._import_names(dirs, 1, 20, 12) if n_dirs > 1 else []
        self.delay_imports = self._import_names(dirs, 13, 32, 4) if n_dirs > 13 else []

    def _offset(self, rva):
        for va, size, raw, rsize in self.sections:
            if va <= rva < va + size and rva - va < rsize:
                return raw + rva - va
        return None

    def _import_names(self, dirs, index, entry_size, name_field):
        rva, size = self._u("II", dirs + index * 8)
        offset = self._offset(rva) if rva and size else None
        names = []
        while offset is not None:
            name = self._offset(self._u("I", offset + name_field)[0])
            if name is None:
                break
            end = self.data.find(b"\0", name)
            if end < 0:
                raise BadImage("file is truncated")
            names.append(self.data[name:end].decode("ascii", "replace"))
            offset += entry_size
        return names


def sdk_dlls(sysroot, arch, cache_dir):
    """DLL names covered by the Windows SDK import libraries (cached per SDK version)."""
    libs = sorted((sysroot / "Windows Kits/10/Lib").glob(f"*/um/{arch}"))
    if not libs:
        sys.exit(f"winbuild: no Windows SDK import libraries for {arch} under {sysroot}")
    cache = cache_dir / f"os-dlls-{libs[-1].parents[1].name}-{arch}.json"
    if cache.is_file():
        return set(json.loads(cache.read_text()))
    names = set()
    for lib in libs[-1].iterdir():
        if lib.suffix.lower() == ".lib":
            names |= import_lib_dlls(lib.read_bytes())
    cache_dir.mkdir(parents=True, exist_ok=True)
    tmp = cache.with_suffix(f".{id(names)}.tmp")
    tmp.write_text(json.dumps(sorted(names)))
    tmp.replace(cache)
    return names


def import_lib_dlls(data):
    names = set()
    if data[:8] != b"!<arch>\n":
        return names
    pos = 8
    while pos + 60 <= len(data):
        size = int(data[pos + 48:pos + 58])
        body = pos + 60
        # IMPORT_OBJECT_HEADER: sig1=0, sig2=0xFFFF, version=0; then "symbol\0dll\0".
        if data[body:body + 6] == b"\0\0\xff\xff\0\0":
            parts = data[body + 20:body + size].split(b"\0", 2)
            if len(parts) >= 2:
                names.add(parts[1].decode("ascii", "replace").lower())
        pos = body + size + (size & 1)
    return names


def check(root, arch, os_dlls_for, flutter):
    errors, warnings, images = [], [], {}

    def error(code, path, detail):
        errors.append({"code": code, "file": str(path.relative_to(root)), "detail": detail})

    def warn(code, path, detail):
        warnings.append({"code": code, "file": str(path.relative_to(root)), "detail": detail})

    for path in sorted(root.rglob("*")):
        if path.suffix.lower() in PE_SUFFIXES and path.is_file():
            try:
                images[path] = Image(path)
            except BadImage as e:
                error("WB_PE_INVALID", path, str(e))
    if not images and not errors:
        errors.append({"code": "WB_NO_BINARIES", "file": ".", "detail": "no Windows binaries found"})

    exe_dirs = {p.parent for p in images if p.suffix.lower() == ".exe"}
    data_dir = root / "data/flutter_assets"
    for path, image in images.items():
        if data_dir in path.parents:
            continue  # payload the app ships as data; Windows never loads it as part of the app
        # A DLL also resolves its imports from the folder of the exe that loads it.
        search = {path.parent} | (exe_dirs & set(path.parents) if path.suffix.lower() != ".exe" else set())
        bundled = {}
        for p, other in images.items():
            if p.parent in search:
                bundled.setdefault(p.name.lower(), []).append(other)
        os_dlls = os_dlls_for(image.arch)
        if arch and image.arch != arch and not image.any_cpu:
            error("WB_PE_ARCH_MISMATCH", path, f"built for {image.arch}, expected {arch}")
        if not image.dll_flags & 0x40 or not image.dll_flags & 0x100:
            warn("WB_NO_ASLR_OR_DEP", path, "ASLR or DEP is disabled")
        for names, delayed in ((image.imports, False), (image.delay_imports, True)):
            for name in names:
                low = name.lower()
                if low in bundled:
                    if not any(o.any_cpu or o.arch == image.arch for o in bundled[low]):
                        error("WB_PE_ARCH_MISMATCH", path, f"is {image.arch} but loads {name}, which is {bundled[low][0].arch}")
                    continue
                if API_SET.match(low) or low in EXTRA_OS_DLLS:
                    continue
                if low in os_dlls and not SDK_ONLY_DLLS.match(low):
                    continue
                if DEBUG_CRT.match(low):
                    error("WB_DEBUG_CRT", path, f"{name} is the debug runtime and cannot be shipped")
                elif VC_RUNTIME.match(low):
                    error("WB_VCRT_MISSING", path, f"{name} is not part of Windows; rebuild with winbuild or ship the DLL next to the .exe")
                elif delayed:
                    warn("WB_DLL_MISSING", path, f"{name} (delay-loaded) is neither bundled nor part of Windows")
                else:
                    error("WB_DLL_MISSING", path, f"{name} is neither bundled nor part of Windows")

    if flutter:
        exes = [i.arch for p, i in images.items() if p.parent == root and p.suffix.lower() == ".exe"]
        check_flutter(root, arch or (exes[0] if exes else "x64"), error)
    return {
        "ok": not errors,
        "arch": arch or ",".join(sorted({i.arch for i in images.values() if not i.any_cpu})),
        "errors": errors,
        "warnings": warnings,
        "images": [str(p.relative_to(root)) for p in images],
    }


def check_flutter(root, arch, error):
    assets = root / "data/flutter_assets"
    for path in (root / "flutter_windows.dll", root / "data/icudtl.dat", assets / "AssetManifest.bin"):
        if not path.is_file() or not path.stat().st_size:
            error("WB_FLUTTER_FILE_MISSING", path, "required by the Flutter engine")
    if not any(p.suffix.lower() == ".exe" for p in root.iterdir()):
        error("WB_FLUTTER_FILE_MISSING", root, "runner .exe is missing")

    app_so = root / "data/app.so"
    head = app_so.open("rb").read(20) if app_so.is_file() else b""
    if head[:4] != b"\x7fELF" or ELF_MACHINES.get(struct.unpack_from("<H", head, 18)[0]) != arch:
        error("WB_AOT_INVALID", app_so, f"missing or not an AOT snapshot for {arch}")

    # Dart resolves @Native functions through this file; without it every lookup fails.
    manifest = assets / "NativeAssetsManifest.json"
    if not manifest.is_file():
        error("WB_NATIVE_ASSETS", manifest, "missing; packages with build hooks cannot load their DLLs")
        return
    for target, entries in json.loads(manifest.read_text(encoding="utf-8")).get("native-assets", {}).items():
        if target != f"windows_{arch}":
            error("WB_NATIVE_ASSETS", manifest, f"built for {target}, expected windows_{arch}")
            continue
        for asset, location in entries.items():
            if location[0] in ("absolute", "relative") and not (root / location[1]).is_file():
                error("WB_NATIVE_ASSETS", root / location[1], f"missing; required by {asset}")


def main():
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--arch", choices=("x64", "x86", "arm64"))
    parser.add_argument("--sysroot", required=True, type=pathlib.Path)
    parser.add_argument("--cache", required=True, type=pathlib.Path)
    parser.add_argument("--flutter", action="store_true")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("dir", type=pathlib.Path)
    args = parser.parse_args()
    if not args.dir.is_dir():
        print(f"winbuild: not a directory: {args.dir}", file=sys.stderr)
        return 2
    known = {}

    def os_dlls_for(arch):
        if arch not in known:
            known[arch] = sdk_dlls(args.sysroot, arch if arch in MACHINES.values() else "x64", args.cache)
        return known[arch]

    result = check(args.dir.resolve(), args.arch, os_dlls_for, args.flutter)
    if args.json:
        print(json.dumps(result, ensure_ascii=False))
    else:
        for level in ("errors", "warnings"):
            for item in result[level]:
                print(f"gate: {level[:-1]} {item['code']} {item['file']}: {item['detail']}")
        print(f"gate: {'passed' if result['ok'] else 'FAILED'} ({result['arch']}, {len(result['images'])} binaries)")
    return 0 if result["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
