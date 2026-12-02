import sys
from pathlib import Path

raw = Path(sys.argv[1])
if raw.is_symlink():
    raise SystemExit("REFUSED: run root is a symbolic link")
root = raw.resolve(strict=True)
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
print("Cleanup path validation: PASS")
print("Validated run root:", root)
if len(sys.argv) == 2:
    print("Validation only: nothing deleted")
elif len(sys.argv) == 3 and sys.argv[2] == "--delete":
    import shutil
    shutil.rmtree(str(root))
    print("Validated run directory removed:", root)
else:
    raise SystemExit("Usage: validate_run_cleanup.py RUN_DIRECTORY [--delete]")
