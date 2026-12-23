"""Share one pool of compile jobs between all winbuild runs on this machine.

Usage: jobserver.py <run-dir> <jobs>

cargo, rustc, and ninja take a token from a FIFO (the GNU make jobserver protocol) before they
start an extra job, so several builds together use as many cores as one. This process keeps
the FIFO open, prints "ready <pid>", and lives as long as the winbuild that started it.

The tokens exist only while some holder has the FIFO open. The first holder fills it; a tool
that was killed may take its tokens along, which lasts until all builds have finished. Every
tool can always run one job without a token, so that can slow builds down but not block them.
"""

import fcntl
import os
import sys
import time

run_dir, jobs = sys.argv[1], int(sys.argv[2])
fifo = os.path.join(run_dir, "jobs.fifo")
parent = os.getppid()

lock = open(os.path.join(run_dir, "jobs.lock"), "a")
try:
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    first = True
except BlockingIOError:
    first = False
    fcntl.flock(lock, fcntl.LOCK_SH)  # waits while the first holder is filling the FIFO

if first and not os.path.exists(fifo):
    os.mkfifo(fifo, 0o600)
pipe = os.open(fifo, os.O_RDWR | os.O_NONBLOCK)
if first:
    try:
        while os.read(pipe, 4096):
            pass
    except BlockingIOError:
        pass
    os.write(pipe, b"+" * (jobs - 1))
    fcntl.flock(lock, fcntl.LOCK_SH)

print(f"ready {os.getpid()}", flush=True)
while os.getppid() == parent:
    time.sleep(0.5)
