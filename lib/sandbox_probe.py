"""Exit 0 when this process may run Wine, 1 when a sandbox forbids it.

wineserver registers a Mach service at start and aborts if that is refused, which is the
default in agent sandboxes. The same call is made here, so no Wine process is needed to find
out. On systems without Mach the answer is 0: there is nothing to forbid.
"""

import ctypes
import os
import sys


def can_register():
    try:
        lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
        register = lib.bootstrap_register2
    except (OSError, AttributeError):
        return True
    task = ctypes.c_uint.in_dll(lib, "mach_task_self_").value
    bootstrap = ctypes.c_uint.in_dll(lib, "bootstrap_port").value
    port = ctypes.c_uint()
    lib.mach_port_allocate(task, 1, ctypes.byref(port))  # MACH_PORT_RIGHT_RECEIVE
    lib.mach_port_insert_right(task, port, port, 20)  # MACH_MSG_TYPE_MAKE_SEND
    register.argtypes = [ctypes.c_uint, ctypes.c_char_p, ctypes.c_uint, ctypes.c_uint64]
    return register(bootstrap, f"winbuild.probe.{os.getpid()}".encode(), port.value, 0) == 0


sys.exit(0 if can_register() else 1)
