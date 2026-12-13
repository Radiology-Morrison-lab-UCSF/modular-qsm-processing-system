import sys
from pathlib import Path

fresh_check = sys.argv[2:] == ["--check-fresh-cleanup"] or (len(sys.argv) == 4 and sys.argv[2] in ("--check-fresh-cleanup-in", "--delete-fresh-in"))
raw = Path(sys.argv[1])
if raw.is_symlink():
    raise SystemExit("REFUSED: run root is a symbolic link")
root = raw.resolve(strict=True)
import os
if len(sys.argv) == 4 and sys.argv[2] in ("--check-fresh-cleanup-in", "--delete-fresh-in"):
    allowed = Path(sys.argv[3]).resolve(strict=True)
    if not allowed.is_dir() or root.parent != allowed:
        raise SystemExit("REFUSED: run is not a direct child of the selected storage root")
if root.stat().st_uid != os.getuid():
    raise SystemExit("REFUSED: run directory belongs to another user")
if not root.is_dir() or not root.name.startswith("qsm-run."):
    raise SystemExit("REFUSED: unexpected run directory")
marker = root / ".qsm-pipeline-run"
if marker.is_symlink() or not marker.is_file():
    raise SystemExit("REFUSED: missing or invalid safety marker")
if marker.read_text().strip() != str(root):
    raise SystemExit("REFUSED: safety marker does not match canonical run path")
organized = root / "organized"
if organized.is_symlink() or not organized.is_dir():
    raise SystemExit("REFUSED: missing or invalid organized directory")
if fresh_check:
    import socket
    for name, expected in ((".qsm-pipeline-host", socket.gethostname()), (".qsm-pipeline-uid", str(os.getuid()))):
        identity = root / name
        if identity.is_symlink() or not identity.is_file():
            raise SystemExit("REFUSED: missing or invalid identity metadata: " + name)
        if identity.stat().st_uid != os.getuid() or identity.read_text().strip() != expected:
            raise SystemExit("REFUSED: identity metadata mismatch: " + name)
if fresh_check:
    import fcntl
    import stat
    lock_path = root / ".qsm-pipeline-active.lock"
    try:
        lock_fd = os.open(str(lock_path), os.O_RDONLY | os.O_NOFOLLOW)
    except OSError as exc:
        raise SystemExit("REFUSED: missing or inaccessible run lock: " + str(exc))
    lock_info = os.fstat(lock_fd)
    if not stat.S_ISREG(lock_info.st_mode) or lock_info.st_uid != os.getuid():
        raise SystemExit("REFUSED: invalid run lock ownership or type")
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        raise SystemExit("REFUSED: run is active; lock is held")
print("Cleanup path validation: PASS")
print("Validated run root:", root)
if len(sys.argv) == 4 and sys.argv[2] == "--delete-fresh-in":
    import shutil
    shutil.rmtree(str(root))
    print("Validated inactive run directory removed:", root)
elif len(sys.argv) == 2 or fresh_check:
    print("Validation only: nothing deleted")
elif len(sys.argv) == 3 and sys.argv[2] == "--delete":
    import shutil
    shutil.rmtree(str(root))
    print("Validated run directory removed:", root)
else:
    raise SystemExit("Usage: validate_run_cleanup.py RUN_DIRECTORY [--delete]")
