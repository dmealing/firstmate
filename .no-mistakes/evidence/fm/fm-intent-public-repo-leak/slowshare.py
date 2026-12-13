"""Minimal FUSE filesystem standing in for a network share that stops answering.
Answers until <hangflag> exists, then stops reading, so requests stay queued and
every caller blocks (killably, like an interruptible network mount)."""
import ctypes, errno, os, select, struct, sys, time
mnt, hangflag, ready = sys.argv[1:4]
fd = os.open('/dev/fuse', os.O_RDWR)
libc = ctypes.CDLL(None, use_errno=True)
opts = f'fd={fd},rootmode=40000,user_id={os.getuid()},group_id={os.getgid()}'.encode()
if libc.mount(b'slowshare', mnt.encode(), b'fuse', 0, opts) != 0:
    sys.exit('mount failed: ' + os.strerror(ctypes.get_errno()))
open(ready, 'w').close()

def reply(unique, payload=b'', err=0):
    os.write(fd, struct.pack('<IiQ', 16 + len(payload), -err, unique) + payload)

while True:
    if os.path.exists(hangflag):
        time.sleep(1)
        continue
    if not select.select([fd], [], [], 0.05)[0] or os.path.exists(hangflag):
        continue
    try:
        req = os.read(fd, 1 << 20)
    except OSError:
        sys.exit(0)
    _, opcode, unique = struct.unpack_from('<IIQ', req)
    if opcode == 26:  # INIT
        reply(unique, struct.pack('<IIIIHHIIHHI7I', 7, 31, 65536, 0, 12, 9, 65536, 1, 0, 0, 0, *[0] * 7))
        continue
    if opcode in (2, 42):  # FORGET, BATCH_FORGET
        continue
    if opcode == 3:  # GETATTR
        attr = struct.pack('<6Q10I', 1, 0, 0, 0, 0, 0, 0, 0, 0, 0o40755, 2, os.getuid(), os.getgid(), 0, 4096, 0)
        reply(unique, struct.pack('<QII', 0, 0, 0) + attr)
    elif opcode == 27:  # OPENDIR
        reply(unique, struct.pack('<QII', 1, 0, 0))
    else:
        reply(unique, err=errno.ENOSYS)
