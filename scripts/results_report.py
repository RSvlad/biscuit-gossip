#!/usr/bin/env python3
"""scripts/results_report.py - tables and graph from results/convergence.csv (issue #20).

Usage: scripts/results_report.py [CSV] [--svg FILE]
  CSV    default results/convergence.csv (written by scripts/measure.sh)
  --svg  default docs/convergence.svg: median rounds versus N, one line per FANOUT

Prints Markdown for docs/RESULTS.md: per cell median/min/max of the rounds,
messages and bytes per node per round, the fit of c in rounds = log_k(N) + c,
and the traffic expected from the protocol.  Standard library only.
"""
import csv
import math
import statistics
import sys
from collections import defaultdict

HEADER_B = 12  # proto header
ENTRY_B = 20   # one member record
MAX_ENTRIES_MSG = 32


def load(path):
    cells = defaultdict(list)
    with open(path, newline="") as f:
        for row in csv.DictReader(f):
            cells[(int(row["n"]), int(row["fanout"]))].append(row)
    return cells


def col(rows, name):
    return [float(r[name]) for r in rows]


def mmm(values, fmt="{:.2f}"):
    return "{} ({}–{})".format(fmt.format(statistics.median(values)), fmt.format(min(values)),
                               fmt.format(max(values)))


def tables(cells):
    ns = sorted({n for n, _ in cells})
    ks = sorted({k for _, k in cells})
    out = []

    out.append("Рунде до конвергенције — медијана (мин–макс):\n")
    out.append("| N \\ FANOUT | " + " | ".join(str(k) for k in ks) + " |")
    out.append("| --- |" + " ---: |" * len(ks))
    for n in ns:
        cells_n = [mmm(col(cells[(n, k)], "rounds")) if (n, k) in cells else "—" for k in ks]
        out.append(f"| {n} | " + " | ".join(cells_n) + " |")

    out.append("\nПоруке по чвору по рунди (медијана; очекивано ≈ 2 × FANOUT) и бајтови по чвору по рунди:\n")
    out.append("| N | FANOUT | поруке/рунди | 2 × FANOUT | бајтови/рунди | очекивано B/рунди | бајтова/поруци "
               "| сумње (збир) | alive_min |")
    out.append("| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
    for n in ns:
        for k in ks:
            rows = cells.get((n, k))
            if not rows:
                continue
            msgs = statistics.median(col(rows, "msgs_per_round"))
            byts = statistics.median(col(rows, "bytes_per_round"))
            per_msg = HEADER_B + ENTRY_B * min(n, MAX_ENTRIES_MSG)
            sus = int(sum(col(rows, "suspects")))
            amin = min(int(r.get("alive_min") or n) for r in rows)
            out.append(f"| {n} | {k} | {msgs:.2f} | {2 * k} | {byts:.0f} | {2 * k * per_msg} | "
                       f"{byts / msgs:.0f} (макс. {per_msg}) | {sus} | {amin}/{n} |")

    out.append("\nКонстанта c у `rounds ≈ log_k(N) + c` (медијана од rounds − log_k N по ћелији; FANOUT = 1 нема логаритам):\n")
    out.append("| FANOUT | " + " | ".join(f"N={n}" for n in ns) + " | c (медијана) |")
    out.append("| ---: |" + " ---: |" * (len(ns) + 1))
    for k in ks:
        if k == 1:
            continue
        cs = []
        line = []
        for n in ns:
            if (n, k) not in cells:
                line.append("—")
                continue
            c = statistics.median(col(cells[(n, k)], "rounds")) - math.log(n, k)
            cs.append(c)
            line.append(f"{c:+.2f}")
        out.append(f"| {k} | " + " | ".join(line) + f" | {statistics.median(cs):+.2f} |")
    return "\n".join(out)


def svg(cells, path):
    ns = sorted({n for n, _ in cells})
    ks = sorted({k for _, k in cells})
    w, h, left, right, top, bottom = 640, 380, 60, 120, 30, 50
    ymax = max(statistics.median(col(r, "rounds")) for r in cells.values())
    ymax = math.ceil(ymax + 0.5)
    lx = lambda n: left + (math.log2(n) - math.log2(ns[0])) / max(1e-9, math.log2(ns[-1]) - math.log2(ns[0])) * (w - left - right)
    ly = lambda v: h - bottom - v / ymax * (h - top - bottom)
    colors = ["#1b6ac9", "#d1495b", "#2a9d8f", "#e9a03b", "#6a4c93"]
    parts = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" font-family="sans-serif" font-size="12">',
             f'<rect width="{w}" height="{h}" fill="#ffffff"/>',
             f'<text x="{w / 2}" y="18" text-anchor="middle" font-size="14">Рунде до конвергенције (медијана) у зависности од N</text>']
    for i in range(ymax + 1):
        y = ly(i)
        parts.append(f'<line x1="{left}" y1="{y:.1f}" x2="{w - right}" y2="{y:.1f}" stroke="#e5e5e5"/>')
        parts.append(f'<text x="{left - 8}" y="{y + 4:.1f}" text-anchor="end">{i}</text>')
    for n in ns:
        x = lx(n)
        parts.append(f'<line x1="{x:.1f}" y1="{h - bottom}" x2="{x:.1f}" y2="{h - bottom + 5}" stroke="#333"/>')
        parts.append(f'<text x="{x:.1f}" y="{h - bottom + 20}" text-anchor="middle">{n}</text>')
    parts.append(f'<line x1="{left}" y1="{h - bottom}" x2="{w - right}" y2="{h - bottom}" stroke="#333"/>')
    parts.append(f'<line x1="{left}" y1="{top}" x2="{left}" y2="{h - bottom}" stroke="#333"/>')
    parts.append(f'<text x="{(left + w - right) / 2}" y="{h - 10}" text-anchor="middle">N (лог. скала)</text>')
    parts.append(f'<text x="16" y="{(top + h - bottom) / 2}" text-anchor="middle" transform="rotate(-90 16 {(top + h - bottom) / 2})">рунде</text>')
    for i, k in enumerate(ks):
        color = colors[i % len(colors)]
        pts = [(lx(n), ly(statistics.median(col(cells[(n, k)], "rounds")))) for n in ns if (n, k) in cells]
        parts.append('<polyline fill="none" stroke-width="2" stroke="{}" points="{}"/>'.format(
            color, " ".join(f"{x:.1f},{y:.1f}" for x, y in pts)))
        for x, y in pts:
            parts.append(f'<circle cx="{x:.1f}" cy="{y:.1f}" r="3.5" fill="{color}"/>')
        ly_leg = top + 20 + i * 20
        parts.append(f'<line x1="{w - right + 15}" y1="{ly_leg}" x2="{w - right + 40}" y2="{ly_leg}" stroke="{color}" stroke-width="2"/>')
        parts.append(f'<text x="{w - right + 46}" y="{ly_leg + 4}">FANOUT {k}</text>')
    parts.append("</svg>")
    with open(path, "w", encoding="utf-8") as f:
        f.write("\n".join(parts) + "\n")


def main(argv):
    path, svg_path = "results/convergence.csv", "docs/convergence.svg"
    args = list(argv)
    if "--svg" in args:
        i = args.index("--svg")
        svg_path = args[i + 1]
        del args[i:i + 2]
    if args:
        path = args[0]
    cells = load(path)
    if not cells:
        sys.exit(f"{path}: no rows")
    print(tables(cells))
    svg(cells, svg_path)
    print(f"\n<!-- generated by scripts/results_report.py from {path}; graph: {svg_path} -->")


if __name__ == "__main__":
    main(sys.argv[1:])
