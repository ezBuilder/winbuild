"""What lib/sign.sh needs to know about files: which are Windows binaries, and what their
signature says.

  sign_inspect.py list <dir>   PE images below <dir>, NUL separated
  sign_inspect.py state <osslsigncode> <openssl> <file>
                               four lines: unsupported|unsigned|valid|invalid,
                               yes|no (timestamped), signer id, signer name

"valid" means the file still matches its signature, the signature value verifies with the
signer's key and an RFC 3161 timestamp, if any, is for that signature. Whether this Mac trusts
the certificates is a different question: it lacks the Microsoft roots, so osslsigncode's exit
status is not used.
"""

import hashlib
import os
import pathlib
import re
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True  # no __pycache__ in the checkout
from pe_gate import BadImage, Image  # noqa: E402


def parse(path):
    """The parsed image, None for a file that is not PE, or False for a damaged PE."""
    with open(path, "rb") as f:
        head = f.read(64)
        if len(head) < 64 or head[:2] != b"MZ":
            return None
        f.seek(int.from_bytes(head[60:], "little"))
        if f.read(4) != b"PE\0\0":  # a DOS program, or text that happens to start with MZ
            return None
    try:
        return Image(path)
    except BadImage:
        return False


def is_signed(image):
    pe = image._u("I", 0x3C)[0]
    dirs = pe + 24 + (112 if image.is64 else 96)
    return image._u("I", dirs - 4)[0] > 4 and image._u("I", dirs + 4 * 8 + 4)[0] != 0


def images(root):
    def fail(error):
        raise error

    top = os.path.realpath(root)

    def leaves(path):
        return os.path.islink(path) and not os.path.realpath(path).startswith(top + os.sep)

    for folder, subfolders, names in os.walk(root, onerror=fail):
        # A leftover of a killed run holds a half-signed copy.
        subfolders[:] = sorted(d for d in subfolders if not d.startswith(".wb-sign."))
        for name in subfolders:
            path = os.path.join(folder, name)
            if leaves(path):
                warn(f"not signed: nothing below a link to a folder outside is signed: {os.path.abspath(path)}")
        for name in sorted(names):
            path = os.path.join(folder, name)
            if not os.path.isfile(path) or (os.path.islink(path) and not leaves(path)):
                continue  # a link inside the folder is signed through its target
            if parse(pathlib.Path(path)) is None:
                continue
            if os.path.islink(path):
                warn(f"not signed: a link to a binary outside the folder: {os.path.abspath(path)}")
            else:
                yield os.path.abspath(path)


def warn(message):
    print(f"winbuild: warning: {message}", file=sys.stderr)


def der(data, start, end):
    """The (tag, start, content start, end) of each element between start and end."""
    while start < end:
        tag, length, content = data[start], data[start + 1], start + 2
        if length & 0x80:
            size = length & 0x7F
            if not size:
                raise ValueError("indefinite length")
            length, content = int.from_bytes(data[content:content + size], "big"), content + size
        if content + length > end:
            raise ValueError("truncated")
        yield tag, start, content, content + length
        start = content + length


def find(data, match, start=0, end=None):
    """The first result of match(elements) over every constructed element, outermost first."""
    elements = list(der(data, start, len(data) if end is None else end))
    found = match(elements)
    if found:
        return found
    for tag, _, content, stop in elements:
        if tag & 0x20:
            found = find(data, match, content, stop)
            if found:
                return found
    return None


RFC3161 = bytes.fromhex("2b060104018237030301")
TST_INFO = bytes.fromhex("2a864886f70d0109100104")
HASHES = {bytes.fromhex(oid): name for oid, name in (
    ("2b0e03021a", "sha1"), ("608648016503040201", "sha256"),
    ("608648016503040202", "sha384"), ("608648016503040203", "sha512"))}


def timestamp_matches(data, openssl, folder):
    """False if the signature carries an RFC 3161 token that was not made for it.

    A server that answers with an old or unrelated token gives a file that looks timestamped and
    that Windows rejects. osslsigncode only compares the two when it trusts the server's root.
    """
    def token_of(elements):
        # SignerInfo: ..., signature (OCTET STRING), [1] unsigned attributes
        for before, after in zip(elements, elements[1:]):
            if before[0] != 0x04 or after[0] != 0xA1:
                continue
            for _, _, content, stop in der(data, after[2], after[3]):
                oid, values = list(der(data, content, stop))[:2]
                if data[oid[2]:oid[3]] == RFC3161:
                    value = next(der(data, values[2], values[3]))
                    return data[before[2]:before[3]], data[value[1]:value[3]]
        return None

    found = find(data, token_of)
    if not found:
        return True
    signature, token = found
    path = os.path.join(folder, "token.der")
    with open(path, "wb") as f:
        f.write(token)
    if not run(openssl, "cms", "-verify", "-noverify", "-binary", "-inform", "DER", "-in", path, "-out", os.devnull):
        return False

    def info_of(elements):
        if len(elements) == 2 and elements[0][0] == 0x06 and token[elements[0][2]:elements[0][3]] == TST_INFO:
            octets = next(der(token, elements[1][2], elements[1][3]))
            return token[octets[2]:octets[3]]
        return None

    info = find(token, info_of)
    sequence = next(der(info, 0, len(info)))
    imprint = list(der(info, sequence[2], sequence[3]))[2]
    algorithm, digest = list(der(info, imprint[2], imprint[3]))[:2]
    oid = next(der(info, algorithm[2], algorithm[3]))
    return hashlib.new(HASHES[info[oid[2]:oid[3]]], signature).digest() == info[digest[2]:digest[3]]


def run(*command):
    return subprocess.run(command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL).returncode == 0


def value_verifies(tool, openssl, path):
    """Whether the signature itself is good; the file digests osslsigncode prints do not say."""
    with tempfile.TemporaryDirectory() as folder:
        extracted = os.path.join(folder, "signature.der")
        if not run(tool, "extract-signature", "-in", path, "-out", extracted):
            return False
        if not run(openssl, "smime", "-verify", "-noverify", "-inform", "DER", "-in", extracted, "-out", os.devnull):
            return False
        with open(extracted, "rb") as f:
            data = f.read()
        try:
            return timestamp_matches(data, openssl, folder)
        except (ValueError, IndexError, KeyError, TypeError, StopIteration):
            return False  # a timestamp that cannot be read cannot be vouched for


def signature(tool, openssl, path):
    """(state, timestamped, signer id, signer name) from `osslsigncode verify`."""
    text = subprocess.run([tool, "verify", "-ignore-cdp", "-ignore-crl", "-in", path], stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT).stdout.decode("utf-8", "replace")
    if "unsupported input file type" in text:
        return "unsupported", False, "", ""
    if "No signature found" in text:
        return "unsigned", False, "", ""
    digests = {kind: re.findall(rf"^{kind} message digest\s*:\s*([0-9A-F]+)", text, re.M) for kind in ("Current", "Calculated")}
    intact = bool(digests["Current"]) and digests["Current"] == digests["Calculated"]
    # The timestamp section lists certificates too, so only the block under this heading counts.
    signers = re.findall(r"^Signer's certificate:\n.*\n.*Signer #0:\n\s*Subject: (.*)\n\s*Issuer : (.*)\n\s*Serial : (.*)$", text, re.M)
    timestamped = bool(re.search(r"^\s*Timestamp time:", text, re.M)) and "Timestamp is not available" not in text
    valid = intact and bool(signers) and value_verifies(tool, openssl, path)
    return ("valid" if valid else "invalid", timestamped,
            " ; ".join(sorted({f"{issuer} #{serial}" for _, issuer, serial in signers})),
            signers[0][0].strip() if signers else "")


def main():
    action, args = sys.argv[1], sys.argv[2:]
    if action == "list":
        sys.stdout.buffer.write(b"".join(os.fsencode(p) + b"\0" for p in images(args[0])))
        return
    tool, openssl, path = args
    image = parse(pathlib.Path(path))
    if image is False:
        result = "invalid", False, "", ""
    elif image is not None and not is_signed(image):
        result = "unsigned", False, "", ""
    else:  # a signed PE, or another format that only osslsigncode can read
        result = signature(tool, openssl, path)
    state, timestamped, signer, name = result
    print(state, "yes" if timestamped else "no", signer, name, sep="\n")


if __name__ == "__main__":
    main()
