#!/usr/bin/env python3
"""Copies ffmpeg, ffprobe, gs, pngquant and cwebp with their Homebrew libraries into <App>/Contents/Helpers,
rewrites the library paths and signs everything locally. Afterwards the app no longer needs Homebrew."""
import os, shutil, subprocess, sys, glob

app = sys.argv[1]
H = os.path.join(app, "Contents/Helpers")
BIN, LIB = os.path.join(H, "bin"), os.path.join(H, "lib")
os.makedirs(BIN, exist_ok=True); os.makedirs(LIB, exist_ok=True)
TOOLS = ["ffmpeg", "ffprobe", "gs", "pngquant", "cwebp"]

def refs(path):
    out = subprocess.run(["otool", "-L", path], capture_output=True, text=True, check=True).stdout.splitlines()[1:]
    return [l.strip().split(" (")[0] for l in out]

def rpaths(path):
    out = subprocess.run(["otool", "-l", path], capture_output=True, text=True).stdout.splitlines()
    return [out[i + 2].split()[1] for i, l in enumerate(out) if "LC_RPATH" in l]

def resolve(ref, owner):
    if ref.startswith("/opt/homebrew"): return os.path.realpath(ref)
    if ref.startswith("@rpath/"):
        for rp in rpaths(owner):
            rp = rp.replace("@loader_path", os.path.dirname(owner))
            c = os.path.join(rp, ref[7:])
            if os.path.exists(c): return os.path.realpath(c)
    if ref.startswith("@loader_path/"):
        c = os.path.join(os.path.dirname(owner), ref[13:])
        if os.path.exists(c): return os.path.realpath(c)
    return None

copied = {}  # source -> name in lib
def pack(src_real):
    """copies a library (recursively) and returns its name"""
    name = os.path.basename(src_real)
    if src_real in copied: return copied[src_real]
    copied[src_real] = name
    dst = os.path.join(LIB, name)
    shutil.copy2(src_real, dst); os.chmod(dst, 0o755)
    fix(dst, src_real, "@loader_path/")
    subprocess.run(["install_name_tool", "-id", "@loader_path/" + name, dst], check=True, stderr=subprocess.DEVNULL)
    return name

def fix(dst, original, prefix):
    for r in refs(original):
        real = resolve(r, original)
        if real and real.startswith("/opt/homebrew"):
            n = pack(real)
            subprocess.run(["install_name_tool", "-change", r, prefix + n, dst], check=True, stderr=subprocess.DEVNULL)
    for rp in rpaths(original):
        subprocess.run(["install_name_tool", "-delete_rpath", rp, dst], stderr=subprocess.DEVNULL)

for t in TOOLS:
    src = os.path.realpath(shutil.which(t, path="/opt/homebrew/bin"))
    dst = os.path.join(BIN, t)
    shutil.copy2(src, dst); os.chmod(dst, 0o755)
    fix(dst, src, "@loader_path/../lib/")

gs_share = glob.glob("/opt/homebrew/Cellar/ghostscript/*/share/ghostscript")[-1]
shutil.copytree(gs_share, os.path.join(app, "Contents/Resources/ghostscript"), dirs_exist_ok=True)

# Ship the licenses of all bundled packages (GPL/AGPL require it) and write an overview
LIC = os.path.join(app, "Contents/Resources/Licenses")
os.makedirs(LIC, exist_ok=True)
sources = [os.path.realpath(shutil.which(t, path="/opt/homebrew/bin")) for t in TOOLS] + list(copied)
formulas = {}
for src in sources:
    parts = src.split("/")
    if "Cellar" in parts:
        i = parts.index("Cellar")
        formulas[parts[i + 1]] = "/".join(parts[:i + 3])
rows = []
for f, d in sorted(formulas.items()):
    files = [x for x in os.listdir(d) if any(k in x.lower() for k in ("licen", "copying", "notice", "copyright"))]
    os.makedirs(os.path.join(LIC, f), exist_ok=True)
    for x in files:
        shutil.copy2(os.path.join(d, x), os.path.join(LIC, f, x))
    info = subprocess.run(["brew", "info", "--json=v2", f], capture_output=True, text=True).stdout
    try:
        import json
        j = json.loads(info)["formulae"][0]
        url = j["urls"]["stable"]["url"]
        installed = os.path.basename(d).split("_")[0]
        stable = j["versions"]["stable"]
        if stable != installed: url = url.replace(stable, installed)   # source for the bundled version
        rows.append((f, os.path.basename(d), j.get("license") or "?", j.get("homepage") or "", url))
    except Exception:
        rows.append((f, os.path.basename(d), "?", "", ""))
with open(os.path.join(LIC, "Overview.txt"), "w") as out:
    out.write("Isomer contains these free programs and libraries unmodified (built by Homebrew).\n")
    out.write("License texts are in the folders of the same name. The complete source code of these exact versions,\n")
    out.write("including the Homebrew build recipes, is attached to every release as Isomer-Source.zip:\n")
    out.write("https://github.com/zzuuuiii/isomer/releases\n")
    out.write("Upstream source for each package: under Source.\n\n")
    for f, v, l, h, u in rows:
        out.write(f"{f} {v}\n  License: {l}\n  Website: {h}\n  Source: {u}\n\n")
print(f"Licenses: {len(rows)} packages")

# Check: nothing may point to Homebrew anymore
bad = [(f, r) for f in glob.glob(BIN + "/*") + glob.glob(LIB + "/*") for r in refs(f) if "/opt/homebrew" in r or r.startswith("@rpath")]
if bad:
    print("Remaining Homebrew references:", bad[:5]); sys.exit(1)
for f in glob.glob(LIB + "/*") + glob.glob(BIN + "/*"):
    subprocess.run(["codesign", "-f", "-s", "-", f], check=True, capture_output=True)
print(f"Helpers: {len(TOOLS)} programs, {len(copied)} libraries")
