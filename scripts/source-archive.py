#!/usr/bin/env python3
"""Collects the Corresponding Source of all bundled Homebrew packages (GPL/AGPL obligation).
Run right after build.sh, with the same Homebrew state:
  python3 scripts/source-archive.py ~/Library/Caches/Isomer.noindex/Isomer.app
Creates Isomer-Source.zip next to the app (or in the folder given as second argument): the upstream source archive of every bundled version
plus the Homebrew formula used to build it (build flags and patches). Upload it to the release."""
import os, re, shutil, subprocess, sys, time, urllib.request

def fetch(url, path):
    """Download with a few retries: source servers answer with an error now and then.
    curl first, it trusts the system certificates (some mirrors fail Python's own store)"""
    # GNU's mirror redirector sometimes lands on a mirror with a broken certificate: then the main servers directly
    tries = [url]
    m = re.match(r"https?://(?:ftpmirror|ftp)\.gnu\.org/(?:gnu/)?(.*)", url)
    if m: tries += [f"https://ftp.gnu.org/gnu/{m.group(1)}", f"https://mirrors.kernel.org/gnu/{m.group(1)}"]
    for u in tries:
        if subprocess.run(["curl", "-fsSL", "--retry", "4", "--retry-delay", "10", "-A", "curl/8", "-o", path, u]).returncode == 0:
            return
    for attempt in range(5):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "curl/8"})
            with urllib.request.urlopen(req, timeout=120) as r, open(path, "wb") as f:
                shutil.copyfileobj(r, f)
            return
        except Exception as e:
            if attempt == 4: raise
            print("  retry", os.path.basename(path), e)
            time.sleep(10 * (attempt + 1))

app = os.path.abspath(sys.argv[1])
overview = os.path.join(app, "Contents/Resources/Licenses/Overview.txt")
out = os.path.join(os.path.abspath(sys.argv[2]) if len(sys.argv) > 2 else os.path.dirname(app), "Isomer-Source")
shutil.rmtree(out, ignore_errors=True); os.makedirs(out)

entries = re.findall(r"^(\S+) (\S+)\n  License: .*\n  Website: .*\n  Source: (.*)$", open(overview).read(), re.M)
missing = []
for formula, version, url in entries:
    d = os.path.join(out, f"{formula}-{version}"); os.makedirs(d)
    rb = subprocess.run(["brew", "cat", formula], capture_output=True, text=True).stdout
    open(os.path.join(d, f"{formula}.rb"), "w").write(rb)
    if not url.strip():
        missing.append(formula); continue
    name = url.rstrip("/").split("/")[-1].split("?")[0]
    print("loading", formula, name)
    fetch(url, os.path.join(d, name))
    # patches referenced by URL in the formula
    for i, p in enumerate(re.findall(r'patch[^\n]*do\s*\n\s*url "([^"]+)"', rb)):
        fetch(p, os.path.join(d, f"patch-{i + 1}.diff"))
if missing:
    print("No source URL for:", ", ".join(missing)); sys.exit(1)
shutil.make_archive(out, "zip", os.path.dirname(out), os.path.basename(out))
shutil.rmtree(out)
print(f"Source: {out}.zip ({len(entries)} packages)")
