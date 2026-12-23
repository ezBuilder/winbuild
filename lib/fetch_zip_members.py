"""Download selected members of remote zip files with HTTP range requests.

Usage: fetch_zip_members.py <manifest> <dest-dir>

Manifest lines: "<sha256> <url> <member> <relative output path>". Every file is checked
against its pinned hash before it is written; any mismatch aborts with status 1.
"""

import hashlib
import io
import pathlib
import subprocess
import sys
import zipfile

MERGE_GAP = 1 << 20


def curl(*args):
    """Run curl and return its output. macOS's curl can exit 0 after its retries failed, so an
    empty answer is a failure too."""
    run = subprocess.run(["curl", "-fsSL", "--retry", "3", *args], capture_output=True)
    if run.returncode or not run.stdout:
        sys.exit(f"winbuild: failed to download {args[-1]}: {run.stderr.decode(errors='replace').strip()}")
    return run.stdout


class RemoteFile(io.RawIOBase):
    """Seekable view of a URL. Reads are served from explicitly fetched ranges."""

    def __init__(self, url):
        self.url, self.pos, self.chunks = url, 0, []
        head = curl("-I", url).decode()
        self.size = int([h.split(":")[1] for h in head.lower().splitlines() if h.startswith("content-length:")][-1])

    def fetch(self, start, end):
        end = min(end, self.size)
        data = curl("-r", f"{start}-{end - 1}", self.url)
        if len(data) != end - start:
            sys.exit(f"winbuild: server ignored the range request for {self.url}")
        self.chunks.append((start, data))

    def seekable(self):
        return True

    def readable(self):
        return True

    def tell(self):
        return self.pos

    def seek(self, offset, whence=0):
        self.pos = offset + (0, self.pos, self.size)[whence]
        return self.pos

    def read(self, n=-1):
        end = self.size if n is None or n < 0 else min(self.pos + n, self.size)
        if end <= self.pos:
            return b""
        for start, data in reversed(self.chunks):
            if start <= self.pos and end <= start + len(data):
                break
        else:
            self.fetch(self.pos, max(end, self.pos + (1 << 16)))
            start, data = self.chunks[-1]
        out = data[self.pos - start:end - start]
        self.pos = end
        return out


def fetch(url, wanted, dest):
    remote = RemoteFile(url)
    archive = zipfile.ZipFile(remote)
    infos = sorted((archive.getinfo(member) for member in wanted), key=lambda i: i.header_offset)
    spans = []
    for info in infos:
        # Local header is 30 bytes + name + extra; the extra field length is only known there.
        start, end = info.header_offset, info.header_offset + info.compress_size + len(info.filename) + 4096
        if spans and start - spans[-1][1] < MERGE_GAP:
            spans[-1][1] = max(spans[-1][1], end)
        else:
            spans.append([start, end])
    for span in spans:
        remote.fetch(*span)
    for info in infos:
        digest, rel = wanted[info.filename]
        data = archive.read(info)
        if hashlib.sha256(data).hexdigest() != digest:
            sys.exit(f"winbuild: checksum mismatch for {info.filename} in {url}")
        out = dest / rel
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_bytes(data)


def main():
    manifest, dest = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
    by_url = {}
    for line in manifest.read_text(encoding="utf-8").splitlines():
        if line.strip() and not line.startswith("#"):
            digest, url, member, rel = line.split()
            by_url.setdefault(url, {})[member] = (digest, rel)
    for url, wanted in by_url.items():
        print(f"winbuild: fetching {len(wanted)} files from {url.rsplit('/', 1)[1]} ...", file=sys.stderr)
        fetch(url, wanted, dest)


if __name__ == "__main__":
    main()
