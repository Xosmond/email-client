#!/usr/bin/env python3
"""Repo status for the README and CI. Standard library only.

  features [--write | --check]   Progress per phase from the README checklist.
                                 --write rewrites the block between the progress markers,
                                 --check fails if that block is stale (CI on PRs).
  coverage-rust FILE             Line coverage % from `cargo llvm-cov --json --summary-only`.
  coverage-swift FILE            Line coverage % of Sources/ from `swift test --show-codecov-path`.
  badge LABEL VALUE OUT [--percent]
                                 Writes a shields.io endpoint JSON (colored by % when --percent).

Checklist syntax in the README (inside the features markers):
  ### Fase 1 · Leer correo         → a phase
  - [x] Feature                    → done (counts 1)
  - [ ] 🚧 Feature                 → in progress (counts 0.5)
  - [ ] Feature                    → pending (counts 0)
"""
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
README = ROOT / "README.md"
FEATURES = ("<!-- features:start -->", "<!-- features:end -->")
PROGRESS = ("<!-- progress:start -->", "<!-- progress:end -->")


def between(text, markers):
    start, end = text.index(markers[0]), text.index(markers[1])
    return text[start + len(markers[0]):end]


def parse_features(text):
    phases, current = [], None
    for line in between(text, FEATURES).splitlines():
        if m := re.match(r"^###\s+(.+?)\s*$", line):
            current = {"name": m.group(1), "done": 0, "doing": 0, "todo": 0}
            phases.append(current)
        elif current is not None and (m := re.match(r"^\s*- \[( |x|X)\]\s+(.*)$", line)):
            if m.group(1).lower() == "x":
                current["done"] += 1
            elif m.group(2).startswith("🚧"):
                current["doing"] += 1
            else:
                current["todo"] += 1
    return phases


def score(p):
    total = p["done"] + p["doing"] + p["todo"]
    return 0.0 if total == 0 else 100.0 * (p["done"] + 0.5 * p["doing"]) / total


def overall(phases):
    total = sum(p["done"] + p["doing"] + p["todo"] for p in phases)
    done = sum(p["done"] + 0.5 * p["doing"] for p in phases)
    return 0.0 if total == 0 else 100.0 * done / total


def bar(pct, width=12):
    filled = round(pct / 100 * width)
    return "█" * filled + "░" * (width - filled)


def render_progress(phases):
    pct = overall(phases)
    rows = ["", f"**Funcionalidades: {pct:.0f}%** `{bar(pct, 20)}`", "",
            "| Fase | Progreso | Listo | En curso | Pendiente |", "|---|---|:-:|:-:|:-:|"]
    for p in phases:
        s = score(p)
        rows.append(f"| {p['name']} | `{bar(s)}` {s:.0f}% | {p['done']} | {p['doing']} | {p['todo']} |")
    return "\n".join(rows) + "\n"


def cmd_features(args):
    text = README.read_text(encoding="utf-8")
    phases = parse_features(text)
    block = render_progress(phases)
    current = between(text, PROGRESS)
    if "--write" in args:
        README.write_text(text.replace(PROGRESS[0] + current + PROGRESS[1], PROGRESS[0] + "\n" + block + PROGRESS[1]),
                          encoding="utf-8")
        print(f"README actualizado: {overall(phases):.0f}%")
    elif "--check" in args:
        if current.strip() != block.strip():
            print("El bloque de progreso del README no coincide con la lista de funcionalidades.\n"
                  "Ejecuta: python3 scripts/repo_status.py features --write", file=sys.stderr)
            return 1
        print(f"Progreso al día: {overall(phases):.0f}%")
    else:
        print(f"{overall(phases):.1f}")
    return 0


def cmd_coverage_rust(path):
    totals = json.loads(Path(path).read_text())["data"][0]["totals"]["lines"]
    print(f"{totals['percent']:.1f}")
    return 0


def cmd_coverage_swift(path):
    covered = count = 0
    for f in json.loads(Path(path).read_text())["data"][0]["files"]:
        name = f["filename"]
        # Only the package's own code: not dependencies (.build/checkouts) nor the tests.
        if "/Sources/" in name and "/.build/" not in name and "/Tests/" not in name:
            covered += f["summary"]["lines"]["covered"]
            count += f["summary"]["lines"]["count"]
    print(f"{(100.0 * covered / count if count else 0):.1f}")
    return 0


def color(pct):
    for limit, c in ((80, "brightgreen"), (65, "green"), (50, "yellowgreen"), (35, "yellow"), (20, "orange")):
        if pct >= limit:
            return c
    return "red"


def cmd_badge(label, value, out, percent):
    data = {"schemaVersion": 1, "label": label, "message": value, "color": "blue"}
    if percent:
        pct = float(value)
        data.update(message=f"{pct:.0f}%", color=color(pct))
    Path(out).write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
    return 0


def main(argv):
    if not argv:
        print(__doc__)
        return 2
    cmd, args = argv[0], argv[1:]
    if cmd == "features":
        return cmd_features(args)
    if cmd == "coverage-rust":
        return cmd_coverage_rust(args[0])
    if cmd == "coverage-swift":
        return cmd_coverage_swift(args[0])
    if cmd == "badge":
        return cmd_badge(args[0], args[1], args[2], "--percent" in args)
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
