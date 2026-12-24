#!/usr/bin/env bash
# Links and repository paths in current documents and the site must resolve.
# docs/archive, history, handoffs, plans and dated evidence describe the tree as
# it was and are not checked.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
python3 - <<'PY'
import html, json, os, re, subprocess, sys

RECORDS = ("docs/archive/", "docs/handoffs/", "docs/history/", "docs/plans/", "docs/windows-arm/evidence/", "HANDOFF.md")
CODE = re.compile(r"`[^`]*`")
LINK = re.compile(r"\[[^\]]*\]\(<?([^)>\s]+)>?[^)]*\)")
PATH = re.compile(r"`((?:scripts|crates|apps|docs|capabilities|schemas|tests|runners|\.github)/[A-Za-z0-9_./-]+)`")
HREF = re.compile(r'(?:href|src)="([^"#?]+)')
GENERATED = ("target/", ".build/", "apps/macos/.build")
broken = []

def check(path, number, target, base):
    if not os.path.exists(os.path.normpath(os.path.join(base, target))):
        broken.append(f"{path}:{number}: {target}")

for path in subprocess.check_output(["git", "ls-files", "*.md", "site/*.html"], text=True).split():
    if path.startswith(RECORDS) or not os.path.exists(path):
        continue
    here = os.path.dirname(path)
    for number, line in enumerate(open(path, encoding="utf-8", errors="replace"), 1):
        if path.endswith(".html"):
            targets = HREF.findall(line)
        else:
            targets = [t.split("#")[0] for t in LINK.findall(CODE.sub("", line))]
            for target in PATH.findall(line):
                if not target.startswith(GENERATED) and "(new)" not in line and "planned" not in line.lower():
                    check(path, number, target.rstrip("."), "")
        for target in targets:
            if target and not re.match(r"[a-z]+:", target):
                check(path, number, target, here)

# The site repeats the capability wording, so it may not claim more than the registry.
wording = json.load(open("capabilities/windows-hvf.json"))["wording"]
page = html.unescape(open("site/index.html", encoding="utf-8").read())
broken += [f"site/index.html: registry {key} is not on the page"
           for key in ("product_state_label", "engine_summary") if wording[key] not in page]

print(*broken, sep="\n", end="\n" if broken else "", file=sys.stderr)
print("documentation:", f"FAIL ({len(broken)})" if broken else "PASS")
sys.exit(bool(broken))
PY
