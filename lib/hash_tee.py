"""Copy stdin to stdout and write the SHA-256 of all of stdin to a file.

Usage: hash_tee.py <digest-file>

Lets a download be unpacked while it is being checked, without storing the archive. The reader
may stop early (tar does, after the end marker); the rest of the input is still hashed.
"""

import hashlib
import os
import sys

digest, out = hashlib.sha256(), sys.stdout.fileno()
for block in iter(lambda: sys.stdin.buffer.read(1 << 20), b""):
    digest.update(block)
    view = memoryview(block)
    while out is not None and view:
        try:
            view = view[os.write(out, view):]
        except BrokenPipeError:
            os.close(out)
            out = None
with open(sys.argv[1], "w") as f:
    f.write(digest.hexdigest())
