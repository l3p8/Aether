#!/usr/bin/env bash
# Re-apply the Tor/Psiphon purge to a tree that has just taken in upstream's
# changes (a merge of upstream/main, or a fresh tag checked out and the purge
# re-run on it).
#
#   ai/repurge.sh           apply what can be applied mechanically
#   ai/repurge.sh --check   report only, change nothing
#
# It handles the parts that have no judgement in them: the files the purge
# deletes, the module declarations, the cargo feature and its dependencies,
# the cli flags and the environment variable rows, and the error variants that
# convert from the deleted modules.
#
# It cannot decide what upstream added that only tor or psiphon used. Those are
# listed at the end, per file, and have to be removed by hand or by an agent.
# The script exits non-zero while any of them remain, so it can gate a merge.
#
# Idempotent: a second run changes nothing.
#
# The purge itself, and what each merge has to resolve, is written down in
# AGENTS.md at the repo root.

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"

CHECK=0
case "${1:-}" in
    --check) CHECK=1 ;;
    "") ;;
    *)
        echo "usage: ai/repurge.sh [--check]" >&2
        exit 2
        ;;
esac

python3 - "$CHECK" <<'PY'
import os
import re
import subprocess
import sys

check = sys.argv[1] == "1"
actions: list[str] = []


def note(text: str) -> None:
    actions.append(text)


def rewrite(path: str, keep: object, describe: str) -> int:
    """Drop the lines `keep` rejects from `path`; return how many went."""
    if not os.path.exists(path):
        return 0
    with open(path, encoding="utf-8") as handle:
        lines = handle.readlines()
    kept = [line for line in lines if keep(line)]
    dropped = len(lines) - len(kept)
    if dropped:
        note(f"{path}: {describe} ({dropped} line{'s' if dropped != 1 else ''})")
        if not check:
            with open(path, "w", encoding="utf-8") as handle:
                handle.writelines(kept)
    return dropped


# 1. The files the purge removes outright.
for path in [
    "aether/src/tor.rs",
    "aether/src/psiphon.rs",
    "aether/src/bridges.rs",
    "aether/src/carrier.rs",
    "psiphon-build.sh",
    "pt-build.sh",
]:
    if os.path.exists(path):
        note(f"delete {path}")
        if not check:
            os.remove(path)

# 2. Their module declarations.
rewrite(
    "aether/src/lib.rs",
    lambda line: not re.match(r"^\s*(pub )?mod (tor|psiphon|bridges|carrier);\s*$", line),
    "drop the module declarations",
)

# 3. The cargo feature and the dependencies that were optional only for it.
# A dependency upstream has since made non-optional is left alone: it is no
# longer part of the purge, and taking it out would break the build.
OPTIONAL_FOR_TOR = {
    "arti-client",
    "tor-chanmgr",
    "tor-rtcompat",
    "liblzma",
    "tokio-util",
    "tracing-subscriber",
}


def cargo_line(line: str) -> bool:
    name = re.match(r"^([A-Za-z0-9_-]+)\s*=", line)
    if name and name.group(1) in OPTIONAL_FOR_TOR and "optional = true" in line:
        return False
    if re.match(r"^tor\s*=\s*\[", line):
        return False
    if re.search(r"dep:(arti-client|tor-chanmgr|tor-rtcompat|liblzma|tokio-util|tracing-subscriber)\b", line):
        return False
    return True


rewrite("aether/Cargo.toml", cargo_line, "drop the tor feature and its dependencies")

# 4. The cli: the flag arms and the environment variable rows of the usage text.
def cli_line(line: str) -> bool:
    if re.match(r'^\s*"--(tor|psiphon)[^"]*"\s*=>', line):
        return False
    if re.match(r'^\s*"--native-lib-dir"\s*=>', line):
        return False
    if re.match(r"^  (AETHER_TOR|AETHER_PSIPHON)(?:_|\b)", line):
        return False
    return True


rewrite("aether/src/cli.rs", cli_line, "drop the tor and psiphon flags and env rows")

# 5. The error variants that convert from the deleted modules, with the
# attribute line above each.
def strip_error_variants(path: str) -> int:
    if not os.path.exists(path):
        return 0
    with open(path, encoding="utf-8") as handle:
        lines = handle.readlines()
    kept: list[str] = []
    dropped = 0
    for line in lines:
        if re.match(
            r"^\s*\w+\(#\[from\] crate::(tor|psiphon|bridges|carrier)::", line
        ):
            # the attribute above it, and the blank line above that, so the
            # variants that stay keep one blank between them
            while kept and (
                kept[-1].lstrip().startswith("#[") or not kept[-1].strip()
            ):
                kept.pop()
            dropped += 1
            continue
        kept.append(line)
    if dropped:
        note(f"{path}: drop the error variants of the deleted modules ({dropped})")
        if not check:
            with open(path, "w", encoding="utf-8") as handle:
                handle.writelines(kept)
    return dropped


strip_error_variants("aether/src/error.rs")

# 6. What is left. Anything here needs a person or an agent, not a pattern.
LEFTOVER = re.compile(
    r"AETHER_TOR|AETHER_PSIPHON|AETHER_NATIVE_LIB_DIR"
    r"|crate::tor\b|crate::psiphon\b|crate::bridges\b|crate::carrier\b"
    r"|--tor|--psiphon|--native-lib-dir"
    r"|features tor|arti-client|tor-chanmgr|tor-rtcompat"
    r"|obfs4|lyrebird|bridgedb|onionoo|webtunnel|snowflake|pluggable"
)
SKIP_DIRS = {"quiche", "license-texts", ".git", "target", "ai"}
SKIP_FILES = {"LICENSE"}

tracked = subprocess.run(
    ["git", "ls-files", "-z"], capture_output=True, text=True, check=True
).stdout.split("\0")

leftovers: dict[str, list[str]] = {}
for path in filter(None, tracked):
    parts = path.split("/")
    if any(part in SKIP_DIRS for part in parts) or path in SKIP_FILES:
        continue
    if os.path.islink(path) or not os.path.exists(path):
        continue
    try:
        with open(path, encoding="utf-8") as handle:
            text = handle.read()
    except (UnicodeDecodeError, OSError):
        continue
    hits = [
        line.strip()
        for line in text.splitlines()
        if LEFTOVER.search(line)
    ]
    if hits:
        leftovers[path] = hits

print("repurge:", "check only" if check else "applied")
if actions:
    for action in actions:
        print(f"  - {action}")
else:
    print("  nothing to do")

if leftovers:
    print(f"\n{sum(len(v) for v in leftovers.values())} leftover(s) in "
          f"{len(leftovers)} file(s), need a person or an agent"
          + (" (as they stand; run without --check to apply the parts above)"
             if check else "")
          + ":")
    for path, hits in sorted(leftovers.items()):
        print(f"\n  {path}")
        for hit in hits[:12]:
            print(f"    {hit[:150]}")
        if len(hits) > 12:
            print(f"    … and {len(hits) - 12} more")
    sys.exit(1)

print("\nclean. next:")
print("  cd aether && cargo fmt --check")
print("  cargo clippy --all-targets -- -D warnings -D clippy::await_holding_lock")
print("  cargo test --all-targets")
PY