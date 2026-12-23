#!/usr/bin/env bash
# lib/sign.sh against the real osslsigncode: throwaway self-signed certificates, a timestamp
# server on 127.0.0.1, and minimal PE files. No network.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/wb-sign-test.XXXXXX")" && pwd -P)"
TSA_PID=""
trap '[ -z "$TSA_PID" ] || { kill "$TSA_PID"; wait "$TSA_PID"; } 2>/dev/null; rm -rf "$TMP"' EXIT

# shellcheck source=../lib/env.sh
. "$ROOT/lib/env.sh"
# shellcheck source=../lib/sign.sh
. "$ROOT/lib/sign.sh"
REAL="$(wb_find_bin osslsigncode)" || { echo "FAIL osslsigncode is not installed"; exit 1; }
OPENSSL="$(wb_find_bin openssl)"
unset WINBUILD_SIGN_CERT WINBUILD_SIGN_PASS WINBUILD_SIGN_COMMAND WINBUILD_SIGN_TSA WINBUILD_SIGN_REQUIRED WB_RUN_DIR
export no_proxy=127.0.0.1

fail=0
check() { if [ "$1" = "0" ]; then echo "ok   $2"; else echo "FAIL $2"; fail=1; fi; }

# A shim in front of osslsigncode records every command line it gets.
export WINBUILD_HOMEBREW="$TMP/brew" ARGV_LOG="$TMP/argv.log" REAL
mkdir -p "$WINBUILD_HOMEBREW/bin"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "$ARGV_LOG"\nexec "$REAL" "$@"\n' > "$WINBUILD_HOMEBREW/bin/osslsigncode"
chmod +x "$WINBUILD_HOMEBREW/bin/osslsigncode"

cat > "$TMP/pe.py" <<'PY'
import struct, sys
d = bytearray(0x400)
d[:2] = b"MZ"
struct.pack_into("<I", d, 0x3C, 0x80)
d[0x80:0x84] = b"PE\0\0"
struct.pack_into("<HHIIIHH", d, 0x84, 0x8664, 1, 0, 0, 0, 240, 0x22)
struct.pack_into("<H", d, 0x98, 0x20B)
struct.pack_into("<IIQII", d, 0xA8, 0x1000, 0x1000, 0x140000000, 0x1000, 0x200)
struct.pack_into("<II", d, 0xD0, 0x2000, 0x200)
struct.pack_into("<H", d, 0xDC, 3)
struct.pack_into("<I", d, 0x104, 16)
d[0x188:0x190] = b".text\0\0\0"
struct.pack_into("<IIII", d, 0x190, 0x200, 0x1000, 0x200, 0x200)
tag = sys.argv[1].encode("utf-8", "replace")[:0x200]
d[0x200:0x200 + len(tag)] = tag
sys.stdout.buffer.write(d)
PY
pe() { python3 "$TMP/pe.py" "$1" > "$1"; }

cert() { # <name> <key usage args...>
  local name="$1"
  shift
  "$OPENSSL" req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=wb-test-$name" "$@" \
    -keyout "$TMP/$name.key" -out "$TMP/$name.pem" 2>/dev/null
}
PASS="s3cret-$$-pass"
for name in own vendor; do
  cert "$name" -addext extendedKeyUsage=codeSigning
  "$OPENSSL" pkcs12 -export -inkey "$TMP/$name.key" -in "$TMP/$name.pem" -out "$TMP/$name.pfx" -passout "pass:$PASS"
done
cert tsa -addext extendedKeyUsage=critical,timeStamping -addext keyUsage=critical,digitalSignature

cat > "$TMP/tsa.cnf" <<EOF_CNF
[tsa]
default_tsa = t
[t]
serial = $TMP/serial
signer_cert = $TMP/tsa.pem
signer_key = $TMP/tsa.key
signer_digest = sha256
default_policy = 1.2.3.4.1
digests = sha256
EOF_CNF
echo 01 > "$TMP/serial"
cat > "$TMP/tsa.py" <<'PY'
import http.server, os, subprocess, sys
openssl, tmp = sys.argv[1:3]

class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        query = self.rfile.read(int(self.headers["Content-Length"]))
        if self.path != "/replay":  # /replay answers every query with the previous token
            with open(tmp + "/query", "wb") as f:
                f.write(query)
            subprocess.run([openssl, "ts", "-reply", "-config", tmp + "/tsa.cnf", "-queryfile", tmp + "/query",
                            "-out", tmp + "/reply"], check=True, capture_output=True)
        with open(tmp + "/reply", "rb") as f:
            body = f.read()
        self.send_response(200)
        self.send_header("Content-Type", "application/timestamp-reply")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass

server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
with open(tmp + "/port.tmp", "w") as f:
    f.write(str(server.server_port))
os.replace(tmp + "/port.tmp", tmp + "/port")
server.serve_forever()
PY
python3 "$TMP/tsa.py" "$OPENSSL" "$TMP" &
TSA_PID=$!
for _ in $(seq 1 100); do [ -s "$TMP/port" ] && break; sleep 0.1; done
TSA="http://127.0.0.1:$(cat "$TMP/port")"

# verified <file> <signer>: the signature, and the timestamp if any, check out against our roots
verified() { "$REAL" verify -CAfile "$TMP/$2.pem" -TSA-CAfile "$TMP/tsa.pem" -in "$1" > "$TMP/verify.out" 2>&1; }
stamped() { grep -q 'Timestamp time:' "$TMP/verify.out"; }
no_leftovers() { [ -z "$(find "$TMP" -name '.wb-sign.*')" ]; }
# fails <text expected on stderr> <args...>
fails() {
  local text="$1"
  shift
  ! wb_sign "$@" > "$TMP/out" 2>&1 && grep -qF -- "$text" "$TMP/out"
}

cd "$TMP" || exit 1

# 1. nothing to sign with, and contradicting settings
pe plain.exe
cp plain.exe plain.orig
wb_sign plain.exe >/dev/null 2>&1 && cmp -s plain.exe plain.orig; check $? "skips when nothing is configured"
( WINBUILD_SIGN_REQUIRED=1; fails 'WINBUILD_SIGN_CERT is not set' plain.exe ); check $? "fails instead when signing is required"
( WINBUILD_SIGN_CERT="$TMP/own.pfx" WINBUILD_SIGN_COMMAND=true; fails 'both set' plain.exe ) && cmp -s plain.exe plain.orig
check $? "certificate and command together are an error"

# 2. a folder: every unsigned PE by content, other signatures kept
export WINBUILD_SIGN_CERT="$TMP/own.pfx" WINBUILD_SIGN_PASS="$PASS" WINBUILD_SIGN_TSA="$TSA"
mkdir -p app/data/sub
pe app/main.exe
pe app/data/sub/plugin.dll
pe 'app/data/no extension'
pe app/vendor.dll
echo "not a program" > app/fake.exe
printf 'MZ but only text\n' > app/notes.dll
( WINBUILD_SIGN_CERT="$TMP/vendor.pfx"; wb_sign app/vendor.dll ) >/dev/null 2>&1; check $? "vendor file prepared"
cp app/vendor.dll vendor.orig; cp app/fake.exe fake.orig; cp app/notes.dll notes.orig
wb_sign app > folder.log 2>&1; check $? "folder signing succeeds"
for f in app/main.exe app/data/sub/plugin.dll 'app/data/no extension'; do
  verified "$f" own && stamped; check $? "signed and timestamped: $f"
done
cmp -s app/vendor.dll vendor.orig && grep -q 'kept the signature of CN=wb-test-vendor: .*vendor.dll' folder.log
check $? "someone else's signature is left alone and listed"
cmp -s app/fake.exe fake.orig && cmp -s app/notes.dll notes.orig; check $? "files that are not PE are ignored"
[ "${#WB_SIGNED[@]}" -eq 3 ]; check $? "three files reported as signed"
cp -R app app.before
wb_sign app >/dev/null 2>&1 && diff -r app app.before >/dev/null; check $? "signing the folder again changes nothing"
! grep -qF "$PASS" "$ARGV_LOG" folder.log && grep -q '^sign ' "$ARGV_LOG"; check $? "password is in no command line or output"

# 3. files given by name
cp app/main.exe main.before
wb_sign app/main.exe >/dev/null 2>&1 && verified app/main.exe own && ! cmp -s app/main.exe main.before
check $? "our own signature is replaced"
fails 'different certificate' app/vendor.dll && cmp -s app/vendor.dll vendor.orig; check $? "someone else's signature is not replaced"
fails 'does not know this kind of file' app/fake.exe && cmp -s app/fake.exe fake.orig
check $? "a named file of an unknown format fails"
printf '$x = 1\r\n' > own.ps1; cp own.ps1 vendor.ps1
wb_sign own.ps1 >/dev/null 2>&1 && verified own.ps1 own; check $? "a named script is signed"
wb_sign own.ps1 >/dev/null 2>&1 && verified own.ps1 own; check $? "and signed again with the same certificate"
( WINBUILD_SIGN_CERT="$TMP/vendor.pfx"; wb_sign vendor.ps1 ) >/dev/null 2>&1; cp vendor.ps1 vendor.ps1.orig
fails 'different certificate' vendor.ps1 && cmp -s vendor.ps1 vendor.ps1.orig; check $? "another signer's script is not touched"
mkdir empty; echo x > empty/readme.txt
fails 'no Windows binaries' empty; check $? "a folder without binaries fails"
mkdir broken; cp app/main.exe broken/main.exe
printf 'X' | dd of=broken/main.exe bs=1 seek=$((0x200)) conv=notrunc 2>/dev/null
cp broken/main.exe broken.orig
fails 'does not match' broken && cmp -s broken/main.exe broken.orig; check $? "a damaged signature in a folder fails"

# 4. timestamps
pe dead.exe; cp dead.exe dead.orig
( WINBUILD_SIGN_TSA=http://127.0.0.1:1; fails 'failed to sign' dead.exe ) && cmp -s dead.exe dead.orig && no_leftovers
check $? "unreachable timestamp server leaves the file untouched"
pe one.exe; pe two.exe
( unset WINBUILD_SIGN_TSA; wb_sign one.exe two.exe ) > warn.log 2>&1 \
  && [ "$(grep -c '^winbuild: warning: signed without a timestamp' warn.log)" = 1 ] && verified two.exe own && ! stamped
check $? "no timestamp server: signs and warns once"

# 5. a signing command
cat > signer.sh <<'EOF_SIGNER'
# stand-in for jsign and friends: signs the file named by the last argument, in place
printf '%s\n' "$#" "$@" > "$SIGNER_ARGS"
for f; do :; done
ts=()
[ -z "${WINBUILD_SIGN_TSA:-}" ] || [ "${SIGNER_NO_TS:-0}" = 1 ] || ts=(-ts "$WINBUILD_SIGN_TSA")
"$REAL" sign -certs "$CERTS/own.pem" -key "$CERTS/own.key" ${ts[@]+"${ts[@]}"} -in "$f" -out "$f.new" >/dev/null && mv -f "$f.new" "$f"
EOF_SIGNER
export CERTS="$TMP" SIGNER_ARGS="$TMP/signer.args"
unset WINBUILD_SIGN_CERT WINBUILD_SIGN_PASS
export WINBUILD_SIGN_COMMAND="bash '$TMP/signer.sh' --flag"$'\n'
# shellcheck disable=SC2016 # the name is meant literally
odd='a b '\''q" $(touch INJECTED);x.exe'
pe "$odd"
wb_sign "$odd" >/dev/null 2>&1 && verified "$odd" own && stamped; check $? "a signing command signs and timestamps"
[ "$(sed -n 1p signer.args)" = 2 ] && [ "$(sed -n 2p signer.args)" = --flag ] \
  && [ "$(basename "$(sed -n 3p signer.args)")" = "$odd" ] && [ ! -e INJECTED ] && [ -z "$(find "$TMP" -name INJECTED)" ]
check $? "the file name is one last argument and is never run by a shell"
wb_sign "$odd" >/dev/null 2>&1; check $? "a command may replace a signature of its own certificate"
fails 'different certificate' app/vendor.dll && cmp -s app/vendor.dll vendor.orig; check $? "a command does not replace another signer"
pe cmd.exe; cp cmd.exe cmd.orig
( WINBUILD_SIGN_COMMAND=true; fails 'left no signature' cmd.exe ) && cmp -s cmd.exe cmd.orig && no_leftovers
check $? "a command that signs nothing fails"
( WINBUILD_SIGN_COMMAND='printf junk >>'; fails 'left no signature' cmd.exe ) && cmp -s cmd.exe cmd.orig
check $? "a command that only damages its copy leaves the original untouched"
( WINBUILD_SIGN_COMMAND='false'; fails 'exited with an error' cmd.exe ) && cmp -s cmd.exe cmd.orig && no_leftovers
check $? "a failing command leaves the file untouched"
( export SIGNER_NO_TS=1; fails 'no timestamp' cmd.exe ) && cmp -s cmd.exe cmd.orig && no_leftovers
check $? "a requested timestamp that is missing fails"

# 6. signatures and timestamps that match the file but that Windows would reject
# flips a byte of the RSA value, which ends the signature block when there is no timestamp
cat > break.py <<'PY'
import struct, sys
d = bytearray(open(sys.argv[1], "rb").read())
pe = struct.unpack_from("<I", d, 0x3C)[0]
table = struct.unpack_from("<I", d, pe + 24 + 112 + 32)[0]
block = d[table + 8:table + 12]
d[table + 8 + 4 + int.from_bytes(block[2:4], "big") - 10] ^= 1
open(sys.argv[1], "wb").write(d)
PY
mkdir kept; pe kept/v.dll
( unset WINBUILD_SIGN_COMMAND WINBUILD_SIGN_TSA; export WINBUILD_SIGN_CERT="$TMP/vendor.pfx" WINBUILD_SIGN_PASS="$PASS"
  wb_sign kept/v.dll ) >/dev/null 2>&1 && python3 break.py kept/v.dll && cp kept/v.dll v.orig
check $? "file with a broken signature value prepared"
fails 'does not match' kept && cmp -s kept/v.dll v.orig; check $? "a broken signature value is not kept"
pe e.exe; cp e.exe e.orig
printf 'bash "$CERTS/signer.sh" "$@" && python3 "$CERTS/break.py" "$1"\n' > breaking.sh
( unset WINBUILD_SIGN_TSA; WINBUILD_SIGN_COMMAND="bash '$TMP/breaking.sh'"
  fails 'left no signature' e.exe ) && cmp -s e.exe e.orig && no_leftovers
check $? "a signer that leaves a broken signature value fails"
( WINBUILD_SIGN_TSA="$TSA/replay"; fails 'left no signature' e.exe ) && cmp -s e.exe e.orig && no_leftovers
check $? "a timestamp made for another signature fails"
( wb_find_bin() { [ "$1" = openssl ] && echo /usr/bin/openssl || command -v "$REAL"; }; fails 'OpenSSL 3 not found' e.exe ) \
  && cmp -s e.exe e.orig
check $? "LibreSSL is not used to judge signatures"

# 7. a command whose text the shell cannot run must not put its words in the output
for bad in 'jsign --storepass TopSecret(1) --alias x' 'jsign-missing --storepass a;TopSecret' \
  'true --storepass "TopSecret'; do
  ( WINBUILD_SIGN_COMMAND="$bad"; fails 'WINBUILD_SIGN_COMMAND' e.exe ) && ! grep -q TopSecret out && cmp -s e.exe e.orig
  check $? "no words of an unrunnable command in the output: ${bad%% *}"
done
( WINBUILD_SIGN_COMMAND='jsign --storepass TopSecret(1)'; fails 'is not a valid shell command' e.exe )
check $? "a syntax error is refused before anything runs"
( WINBUILD_SIGN_COMMAND='sh -c "echo from-the-tool >&2; exit 1"'; fails 'from-the-tool' e.exe )
check $? "what the signing tool prints is shown"

# 8. read-only files, links, kept files without a timestamp
printf 'for f; do :; done\ncp "$f" "$f.in"\n"$REAL" sign -certs "$CERTS/own.pem" -key "$CERTS/own.key" -ts "$WINBUILD_SIGN_TSA" -in "$f.in" -out "$f.out" >/dev/null\ncat "$f.out" > "$f"\n' > inplace.sh
pe ro.exe; chmod 555 ro.exe
( WINBUILD_SIGN_COMMAND="bash '$TMP/inplace.sh'"; wb_sign ro.exe ) >/dev/null 2>&1 \
  && verified ro.exe own && [ "$(/usr/bin/stat -f %Lp ro.exe)" = 555 ]
check $? "a read-only file is signed in place and keeps its mode"
mkdir -p links/in outside; pe outside/x.dll; pe links/in/y.dll; printf 'text\n' > outside/readme.txt
ln -s "$TMP/outside/x.dll" links/x.dll; ln -s in/y.dll links/y-link.dll; ln -s "$TMP/outside" links/dir
ln -s "$TMP/outside/readme.txt" links/readme.txt
wb_sign links > links.log 2>&1 && [ "${#WB_SIGNED[@]}" -eq 1 ] \
  && grep -q '^winbuild: warning: not signed: a link to a binary outside the folder: .*links/x.dll' links.log \
  && grep -q '^winbuild: warning: not signed: nothing below .*links/dir' links.log \
  && [ "$(grep -c 'warning: not signed' links.log)" = 2 ]
check $? "links that lead outside are reported"
mkdir late; pe late/a.exe
( unset WINBUILD_SIGN_TSA; wb_sign late ) >/dev/null 2>&1 && cp late/a.exe a.orig && wb_sign late > late.log 2>&1 \
  && cmp -s late/a.exe a.orig && grep -q '^winbuild: warning: kept a signature without a timestamp.*late/a.exe' late.log
check $? "a kept signature without a timestamp is warned about when one is wanted"
mkdir late/.wb-sign.old; cp a.orig late/.wb-sign.old/a.exe
wb_sign late > late.log 2>&1 && grep -q '^winbuild: warning: unfinished copy.*late/.wb-sign.old' late.log
check $? "an old unfinished copy is reported"
rm -rf late/.wb-sign.old

# 9. interrupting a signing leaves nothing behind
mkdir stop; pe stop/a.exe; cp stop/a.exe stop.orig
WINBUILD_HOME="$TMP/home" WINBUILD_SIGN_COMMAND="touch '$TMP/started'; sleep 20; true" "$ROOT/bin/winbuild" sign stop --json > stop.json 2>&1 &
stop_pid=$!
for _ in $(seq 1 100); do [ -e started ] && break; sleep 0.1; done
[ -e started ] && kill -TERM "$stop_pid"
wait "$stop_pid"
[ $? -eq 130 ] && cmp -s stop/a.exe stop.orig && no_leftovers
check $? "TERM removes the unfinished copy"

# 10. a failed replace fails the whole call
pe c.exe; pe d.exe; cp c.exe c.orig
(
  mv() {
    case "${*: -1}" in
      "$TMP/c.exe") return 1 ;;
      *) command mv "$@" ;;
    esac
  }
  fails 'could not replace it' c.exe d.exe
) && cmp -s c.exe c.orig && no_leftovers
check $? "failed replace stops, keeps the original, leaves no copy"

# 11. the command line, end to end
unset WINBUILD_SIGN_COMMAND
export WINBUILD_SIGN_CERT="$TMP/own.pfx" WINBUILD_SIGN_PASS="$PASS"
mkdir cli; pe cli/new.exe; cp app/vendor.dll cli/vendor.dll
WINBUILD_HOME="$TMP/home" "$ROOT/bin/winbuild" sign cli --json > cli.json 2>cli.err
check $? "winbuild sign <folder> --json succeeds"
python3 - cli.json <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] and [a["path"].rsplit("/", 1)[1] for a in d["artifacts"]] == ["new.exe"], d
assert [(k["path"].rsplit("/", 1)[1], k["signer"]) for k in d["data"]["kept"]] == [("vendor.dll", "CN=wb-test-vendor")], d
PY
check $? "result lists what was signed and what was kept"
WINBUILD_HOME="$TMP/home" "$ROOT/bin/winbuild" sign cli/vendor.dll --json > cli-fail.json 2>>cli.err
[ $? -eq 6 ] && grep -q '"code": "WB_SIGN_FAILED"' cli-fail.json && grep -q 'different certificate' cli-fail.json
check $? "refusing another signer is WB_SIGN_FAILED"
WINBUILD_HOME="$TMP/home" "$ROOT/bin/winbuild" sign ./cli/../cli/new.exe --json > cli-named.json 2>>cli.err \
  && grep -qF "\"path\": \"$TMP/cli/new.exe\"" cli-named.json
check $? "a relative path is reported as a plain absolute one"
WINBUILD_HOME="$TMP/home" "$ROOT/bin/winbuild" sign cli > cli.text 2>>cli.err \
  && grep -qF "kept: $TMP/cli/vendor.dll (signed by CN=wb-test-vendor)" cli.text
check $? "text output lists what was kept"
! grep -rqF "$PASS" cli.json cli-fail.json cli-named.json cli.text cli.err home/logs "$ARGV_LOG"; check $? "password is in no result or log"

exit $fail
