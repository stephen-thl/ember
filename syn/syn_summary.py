#!/usr/bin/env python3
# =============================================================================
# syn_summary.py -- one comparison table from the DC reports of each variant
#
#   python3 syn_summary.py runs/v0_850 runs/v6_650   (directories made by make syn)
#
# Per run: clock period, critical path (start/end, arrival, slack), area
# (combinational / sequential / total), power (internal / switching /
# leakage / total, in mW) and, from the Transformation cycle count of the
# variant (tb_transformation, start -> done):
#   latency = cycles x clock period
#   energy  = total power x latency      (power at that clock, DC default
#                                          switching activity)
# The variant is taken from the directory name (v<N>_...). A value that is
# not found prints as "?".
# =============================================================================

import re
import sys
from pathlib import Path

# Transformation cycles per variant, measured by tb_transformation
CYCLES = {0: 43, 1: 43, 2: 331, 3: 331, 4: 331, 5: 133, 6: 133, 7: 61, 8: 23}

POWER_UNIT = {"pW": 1e-9, "nW": 1e-6, "uW": 1e-3, "mW": 1.0, "W": 1e3}


def read(path):
    try:
        return Path(path).read_text(errors="replace")
    except OSError:
        return ""


def first(pattern, text, group=1):
    m = re.search(pattern, text, re.MULTILINE)
    return m.group(group).strip() if m else None


def timing(d):
    # timing.rpt (1000 paths) if present, else timing_wc5.rpt (kept in git);
    # both start with the worst path
    t = read(d / "reports" / "timing.rpt") or read(d / "reports" / "timing_wc5.rpt")
    return {
        "start":   first(r"^\s*Startpoint:\s*(\S+)", t),
        "end":     first(r"^\s*Endpoint:\s*(\S+)", t),
        "arrival": first(r"^\s*data arrival time\s+(-?[\d.]+)", t),
        "slack":   first(r"^\s*slack \((?:MET|VIOLATED)[^)]*\)\s+(-?[\d.]+)", t),
        "status":  first(r"^\s*slack \((MET|VIOLATED)", t),
        "period":  clock_period(t),
    }


def clock_period(t):
    # second "clock clk (rise edge)" line of the first path = capture edge
    edges = re.findall(r"^\s*clock \S+ \(rise edge\)\s+([\d.]+)\s+([\d.]+)", t, re.MULTILINE)
    return float(edges[1][1]) if len(edges) >= 2 else None


def area(d):
    a = read(d / "reports" / "area.rpt")
    return {
        "comb":  first(r"^Combinational area:\s+([\d.]+)", a),
        "seq":   first(r"^Noncombinational area:\s+([\d.]+)", a),
        "total": first(r"^Total cell area:\s+([\d.]+)", a),
    }


def violations(d):
    # report_constraint -all_violators: count violated paths by type
    v = read(d / "reports" / "violators.rpt")
    if not v:
        return {"setup": None, "hold": None}
    setup = hold = 0
    for block in re.split(r"\n(?=\s*Startpoint:)", v):
        if "slack (VIOLATED)" not in block:
            continue
        if re.search(r"Path Type:\s*min", block):
            hold += 1
        else:
            setup += 1
    return {"setup": str(setup), "hold": str(hold)}


def gating(d):
    # report_clock_gating summary (CLOCK_GATING=1 runs only)
    g = read(d / "reports" / "clock_gating.rpt")
    if not g:
        return {"gated": "-", "ungated": "-"}
    return {
        "gated":   first(r"Number of Gated registers\s*\|\s*(\d+(?:\s*\([\d.]+%\))?)", g),
        "ungated": first(r"Number of Ungated registers\s*\|\s*(\d+(?:\s*\([\d.]+%\))?)", g),
    }


def power_value(label, text):
    m = re.search(label + r"\s*=\s*([\d.eE+-]+)\s*(pW|nW|uW|mW|W)\b", text)
    return float(m.group(1)) * POWER_UNIT[m.group(2)] if m else None


def power(d):
    p = read(d / "reports" / "power.rpt")
    out = {
        "internal":  power_value(r"Cell Internal Power", p),
        "switching": power_value(r"Net Switching Power", p),
        "leakage":   power_value(r"Cell Leakage Power", p),
    }
    parts = [v for v in out.values() if v is not None]
    out["total"] = sum(parts) if len(parts) == 3 else None
    return out


def fmt(v, spec="{:.4f}"):
    if v is None:
        return "?"
    return spec.format(v) if isinstance(v, float) else v


def main(dirs):
    rows = []
    for name in dirs:
        d = Path(name)
        rows.append((d.name, timing(d), area(d), power(d), gating(d), violations(d)))

    def variant(name):
        m = re.match(r"v(\d)", name)
        return int(m.group(1)) if m else None

    def latency(r):            # ns
        cyc = CYCLES.get(variant(r[0]))
        per = r[1]["period"]
        return cyc * per / 1000 if cyc and per else None

    def energy(r):             # pJ = mW x ns
        lat, pw = latency(r), r[3]["total"]
        return lat * pw if lat and pw else None

    cols = [r[0] for r in rows]
    lines = [
        ("Clock period (ps)",        [fmt(r[1]["period"], "{:.0f}") for r in rows]),
        ("Critical-path arrival",    [r[1]["arrival"] for r in rows]),
        ("Slack",                    [f'{fmt(r[1]["slack"])} ({fmt(r[1]["status"])})' for r in rows]),
        ("Setup violations",         [r[5]["setup"] for r in rows]),
        ("Hold violations",          [r[5]["hold"] for r in rows]),
        ("Startpoint",               [r[1]["start"] for r in rows]),
        ("Endpoint",                 [r[1]["end"] for r in rows]),
        ("Combinational area",       [r[2]["comb"] for r in rows]),
        ("Sequential area",          [r[2]["seq"] for r in rows]),
        ("Total cell area",          [r[2]["total"] for r in rows]),
        ("Internal power (mW)",      [fmt(r[3]["internal"]) for r in rows]),
        ("Switching power (mW)",     [fmt(r[3]["switching"]) for r in rows]),
        ("Leakage power (mW)",       [fmt(r[3]["leakage"]) for r in rows]),
        ("Total power (mW)",         [fmt(r[3]["total"]) for r in rows]),
        ("Clock-gated registers",    [r[4]["gated"] for r in rows]),
        ("Ungated registers",        [r[4]["ungated"] for r in rows]),
        ("Transformation cycles",    [str(CYCLES.get(variant(r[0]), "?")) for r in rows]),
        ("Latency (ns)",             [fmt(latency(r), "{:.1f}") for r in rows]),
        ("Energy per inference (pJ)", [fmt(energy(r), "{:.1f}") for r in rows]),
    ]

    print("| Metric | " + " | ".join(cols) + " |")
    print("|---|" + "---:|" * len(cols))
    for label, vals in lines:
        print(f"| {label} | " + " | ".join(fmt(v) for v in vals) + " |")


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit("usage: syn_summary.py <variant dir> ...")
    main(sys.argv[1:])
