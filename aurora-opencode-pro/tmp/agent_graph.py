import os, re, collections, json

root = r"c:\users\windows10\documents\github_repositories\aurora-gui\aurora-opencode-pro"
src = os.path.join(root, "source")
shared = os.path.join(root, "shared")

files = []
for base in (src, shared):
    for dirpath, dirnames, filenames in os.walk(base):
        dirnames[:] = [d for d in dirnames if d not in ("build", ".git", "tmp")]
        for fn in filenames:
            if fn.endswith(".d"):
                files.append(os.path.join(dirpath, fn))

mod_of = {}
info = {}
for f in files:
    text = open(f, encoding="utf-8", errors="replace").read()
    m = re.search(r"^\s*module\s+([\w.]+)\s*;", text, re.M)
    mod = m.group(1) if m else os.path.splitext(os.path.basename(f))[0]
    mod_of[f] = mod
    info[f] = {"mod": mod, "lines": text.count("\n") + 1, "bytes": len(text.encode("utf-8")), "text": text}

# import edges: module-level imports of auroraopencode.* inside source
imports = collections.defaultdict(set)   # importer -> imported
imported_by = collections.defaultdict(set)
imp_re = re.compile(r"^\s*(?:public\s+)?import\s+auroraopencode\.([\w.]+)", re.M)
for f, d in info.items():
    base = os.path.basename(f)
    for m in imp_re.finditer(d["text"]):
        target = m.group(1)
        imports[d["mod"]].add(target)
        imported_by[target].add(d["mod"])

agentish = [m for m in imported_by if any(k in m for k in (
    "task","turn","agent","goal","plan","context","request","execution","tool",
    "verify","verification","completion","answer","work","follow","sentence",
    "checkpoint","orchestr","outputrecovery","recovery","compose","actor",
    "conversation","control","scope","intent","history","evidence"))]

print("== agent-ish modules by lines ==")
rows = []
for m in sorted(set(agentish) | set(imports)):
    f = next((f for f, d in info.items() if d["mod"] == m), None)
    if not f: continue
    rows.append((info[f]["lines"], info[f]["bytes"], m, len(imported_by[m]), len(imports[m]), os.path.relpath(f, root)))
for lines, b, m, indeg, outdeg, path in sorted(rows, reverse=True):
    print(f"{lines:7d} L {b//1024:6d}K  in={indeg:3d} out={outdeg:3d}  {m:32s} {path}")

print("\n== modules with zero project importers (excluding entry points) ==")
for m in sorted(imported_by):
    f = next((f for f, d in info.items() if d["mod"] == m), None)
    if f and not imported_by[m]:
        print(f"{info[f]['lines']:7d} L  {m:32s} {os.path.relpath(f, root)}")

print("\n== biggest files ==")
for f, d in sorted(info.items(), key=lambda kv: -kv[1]["bytes"])[:20]:
    print(f"{d['lines']:7d} L {d['bytes']//1024:6d}K  {os.path.relpath(f, root)}")

print("\n== marker counts ==")
markers = ["experimental: orchestrator", "experimentalOrchestrator", "orchestrator",
           "legacy", "deprecated", "compat", "workaround", "hack", "TODO", "FIXME",
           "shouldContinue", "recoverAgent", "completionHandoff", "answerContract",
           "requestIntent", "executionState", "taskCompletion", "goal"]
for mk in markers:
    hits = sum(d["text"].lower().count(mk.lower()) for d in info.values())
    fs = sorted(((d["text"].lower().count(mk.lower()), d["mod"]) for d in info.values() if mk.lower() in d["text"].lower()), reverse=True)[:8]
    print(f"{mk:28s} {hits:5d}  " + ", ".join(f"{m}({c})" for c, m in fs))

# who imports each candidate
cands = ["taskstate","taskflow","taskpolicy","taskcontinuation","taskcontext","turnpolicy",
         "executioncontrol","goalmode","planmode","requestintent","requestpolicy","contextpolicy",
         "completionhandoff","answercontract","worktracking","sentenceloop","agentloop",
         "outputrecovery","toolsettlement","toolscheduler","orchestrator","followups",
         "workingcontext","verificationstate","verificationrecipe","checkpoint"]
print("\n== importers of candidate modules ==")
for c in cands:
    fs = sorted(imported_by.get(c, []))
    print(f"{c:22s} <- {len(fs):2d}: {', '.join(fs)}")
