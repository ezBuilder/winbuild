# Third-party notices

winbuild itself is under the [MIT License](LICENSE), except for the file below.

## Dart SDK

[toolchain/gen_snapshot/dart.patch](toolchain/gen_snapshot/dart.patch) contains and changes parts of the [Dart SDK](https://github.com/dart-lang/sdk), under this license:

```text
Copyright 2012, the Dart project authors.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are
met:
    * Redistributions of source code must retain the above copyright
      notice, this list of conditions and the following disclaimer.
    * Redistributions in binary form must reproduce the above
      copyright notice, this list of conditions and the following
      disclaimer in the documentation and/or other materials provided
      with the distribution.
    * Neither the name of Google LLC nor the names of its
      contributors may be used to endorse or promote products derived
      from this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
"AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

## Downloaded, not included

`winbuild bootstrap` and the build commands download these from their publishers. Each has its own terms.

| Software | Used for | Terms |
|---|---|---|
| Microsoft Visual C++ runtime, Windows SDK, and UCRT | Headers and libraries | Microsoft's license terms, shown by `winbuild bootstrap` |
| [LLVM](https://llvm.org) | Compiler and linker | Apache-2.0 with LLVM exceptions |
| [xwin](https://github.com/Jake-Shadle/xwin) | Downloading the Microsoft files | MIT or Apache-2.0 |
| [Wine](https://www.winehq.org) | Inno Setup | LGPL-2.1 or later |
| [Inno Setup](https://jrsoftware.org/isinfo.php) | Installers | Inno Setup License |
| [osslsigncode](https://github.com/mtrojnar/osslsigncode) | Signing | GPL-3.0 with OpenSSL exception |
| [Flutter](https://flutter.dev) engine and Dart sources | Flutter apps | BSD-3-Clause |
| [GN](https://gn.googlesource.com/gn) | `winbuild gen-snapshot` | BSD-3-Clause |
| [zlib](https://zlib.net), [BoringSSL](https://boringssl.googlesource.com/boringssl), [ICU](https://icu.unicode.org), [Perfetto](https://perfetto.dev) | `winbuild gen-snapshot` | See the license file of each project |
