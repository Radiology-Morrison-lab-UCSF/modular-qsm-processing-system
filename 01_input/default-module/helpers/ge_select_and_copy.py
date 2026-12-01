import sys, fnmatch
from pathlib import Path
from datetime import datetime
import pydicom

root = Path(sys.argv[1]).resolve()
rows = []
manufacturer = None
for folder in sorted(root.iterdir()):
    if not folder.is_dir():
        continue
    sample = next((p for p in folder.rglob("*") if p.is_file() and p.suffix.lower() == ".dcm"), None)
    if sample is None:
        continue
    ds = pydicom.dcmread(str(sample), stop_before_pixels=True)
    if manufacturer is None:
        manufacturer = str(ds.get("Manufacturer", "")).strip()
        if manufacturer.upper() not in ("GE MEDICAL SYSTEMS", "GE HEALTHCARE"):
            raise SystemExit("Not confirmed GE; leave existing pipeline path unchanged: " + manufacturer)
        print("Manufacturer:", manufacturer)
    desc = str(ds.get("SeriesDescription", ""))
    number = int(ds.get("SeriesNumber", -1))
    stamp = str(ds.get("AcquisitionDateTime", ""))
    basis = "AcquisitionDateTime"
    if not stamp:
        date = str(ds.get("AcquisitionDate", ""))
        time = str(ds.get("AcquisitionTime", ""))
        stamp = date + time if date and time else ""
        basis = "AcquisitionDate + AcquisitionTime"
    parsed = None
    if stamp:
        try:
            parsed = datetime.strptime(stamp, "%Y%m%d%H%M%S.%f" if "." in stamp else "%Y%m%d%H%M%S")
        except ValueError:
            pass
    rows.append(dict(path=str(folder), description=desc, number=number, uid=str(ds.get("SeriesInstanceUID", "")), time=parsed, basis=basis))

def matches(pattern):
    return [r for r in rows if fnmatch.fnmatchcase(r["description"].lower(), pattern.lower())]

selected = {}

def select(role, candidates):
    if not candidates:
        print(role + ": NOT FOUND")
        return
    print("\n" + role + ": " + str(len(candidates)) + " candidate(s)")
    for r in candidates:
        print("CANDIDATE:", r["path"], "|", r["description"], "| series", r["number"], "|", r["time"], "| UID", r["uid"])
    use_time = all(r["time"] is not None for r in candidates)
    key = (lambda r: (r["time"], r["number"])) if use_time else (lambda r: (r["number"],))
    ranked = sorted(candidates, key=key)
    if len(ranked) > 1 and key(ranked[-1]) == key(ranked[-2]):
        raise SystemExit("AMBIGUOUS " + role + ": equal ranking; no automatic selection")
    if len(candidates) > 1:
        print("NOTE: multiple matches; selecting latest by " + ("acquisition timestamp, then numeric SeriesNumber" if use_time else "numeric SeriesNumber because acquisition timing is missing or invalid"))
    print("SELECTED " + role + " SOURCE:", ranked[-1]["path"])
    selected[role] = ranked[-1]

select("QSM", matches("*QSM*"))
select("FGATIR", matches("*FGATIR*"))
t1 = matches("*T1*")
select("T1" if t1 else "T1 SPGR fallback", t1 if t1 else matches("*SPGR*"))
if len(sys.argv) == 2:
    print("\nDRY RUN ONLY: no files copied or modified")
elif len(sys.argv) == 4 and sys.argv[2] == "--copy":
    import shutil, json
    if "QSM" not in selected:
        raise SystemExit("No QSM selected; nothing copied")
    destination = Path(sys.argv[3]).resolve()
    if destination == root or root in destination.parents:
        raise SystemExit("Destination must not be inside the original input directory")
    targets = {role: destination / ("qsm" if role == "QSM" else "fgatir" if role == "FGATIR" else "t1") for role in selected}
    manifest = destination / "ge_selection_manifest.json"
    if manifest.exists() or any(target.exists() for target in targets.values()):
        raise SystemExit("Destination contains existing selected folders or manifest; nothing copied")
    destination.mkdir(parents=True, exist_ok=True)
    for role, row in selected.items():
        print("COPY:", row["path"], "->", str(targets[role]), flush=True)
        source = Path(row["path"])
        target = targets[role]
        target.mkdir()
        for entry in source.rglob("*"):
            if entry.is_symlink():
                raise SystemExit("Symbolic link encountered; stopping: " + str(entry))
            output = target / entry.relative_to(source)
            if entry.is_dir():
                output.mkdir(parents=True, exist_ok=True)
            elif entry.is_file():
                output.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(str(entry), str(output))
    manifest.write_text(json.dumps(selected, indent=2, default=str) + "\n")
    print("Selection manifest:", str(manifest))
else:
    raise SystemExit("Usage: ge_select_and_copy.py INPUT [--copy DESTINATION]")
