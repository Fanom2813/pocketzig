"""Compares two data directories: tables, indexes and rows. Dates, random ids and random secrets are masked. fresh.py <go> <zig>"""
import json, re, sqlite3, sys

def mask(key, v):
    if isinstance(v, str):
        if re.fullmatch(r"\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d{3}Z", v): return "<date>"
        if v[:1] in "[{":
            try: v = json.loads(v)
            except ValueError: return v
    if isinstance(v, dict): return {k: ("<secret>" if k == "secret" and x else mask(k, x)) for k, x in v.items()}
    if isinstance(v, list): return [mask(key, x) for x in v]
    if key == "applied": return "<date>"
    return v

def dump(directory):
    out = {}
    for name in ("data.db", "auxiliary.db"):
        db = sqlite3.connect(f"file:{directory}/{name}?mode=rw", uri=True)  # never creates a missing file
        for kind, item, sql in db.execute("select type, name, sql from sqlite_master where name not like 'sqlite_%'"):
            out[f"{name} {kind} {item}"] = re.sub(r"\n\s*", "\n", sql or "")  # the indentation differs
            if kind == "table":
                cur = db.execute(f'select * from "{item}"')
                cols = [c[0] for c in cur.description]
                rows = [{c: mask(c, v) for c, v in zip(cols, r)} for r in cur]
                key = lambda r: str(r.get("name") or r.get("file") or r.get("id"))
                for r in sorted(rows, key=key): out[f"{name} row {item} {key(r)}"] = r
        for p in ("user_version", "page_size", "auto_vacuum", "journal_mode", "encoding"):
            out[f"{name} {p}"] = db.execute(f"pragma {p}").fetchone()[0]
    return out

def differ(path, a, b):
    if type(a) is type(b) is dict:
        if list(a) != list(b): yield f"{path}: keys\n  go  {list(a)}\n  zig {list(b)}"
        for k in a:
            if k in b: yield from differ(f"{path}.{k}", a[k], b[k])
    elif type(a) is type(b) is list and len(a) == len(b):
        for i, (x, y) in enumerate(zip(a, b)): yield from differ(f"{path}[{i}]", x, y)
    elif a != b or type(a) is not type(b): yield f"{path}\n  go  {a!r}\n  zig {b!r}"

go, zig = dump(sys.argv[1]), dump(sys.argv[2])
found = [f"only in {who}: {k}" for who, x, y in (("go", go, zig), ("zig", zig, go)) for k in x if k not in y]
for k in go:
    if k in zig: found += differ(k, go[k], zig[k])
print("\n".join(x[:900] for x in found[:40]))
print(f"{len(found)} differences in {len(go)} items")
sys.exit(bool(found))
