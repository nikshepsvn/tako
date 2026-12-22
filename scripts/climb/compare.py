#!/usr/bin/env python3
"""Compares two metrics.json files from measure.sh and says which changes are real.

  scripts/climb/compare.py base/metrics.json head/metrics.json [--markdown] [--noise noise.json]
  scripts/climb/compare.py --write-noise noise.json base/metrics.json head/metrics.json

A change is called real ("better", "worse") only when all of these hold:
  - no run of one side falls within the range of the other side's runs;
  - the medians differ by more than the runs of either side differ among themselves (their full
    range, times 1.5 with three runs, 1 with four, 0.5 with five or more: with few runs a small
    range is often luck);
    with eight runs or more, each side's highest and lowest run are left out of its range, so
    one launch that macOS held up doesn't hide a change;
  - the difference is over 2%, and over what two copies of the same app once differed by
    (noise.json, written from an A/A run with --write-noise).
A difference over 2% that passes the first but not the rest is "maybe": run it again. Sizes don't vary between runs,
so any difference in them is real. Exits 0 whatever it finds; 2 when the files can't be compared.
"""
import json, os, sys

EXACT = ("bundle_mb", "app_binary_mb", "mcp_")
MINIMUM = 0.02


def load(path):
    with open(path) as f:
        return json.load(f)


def run_range(samples):
    ordered = sorted(samples)
    return (ordered[1], ordered[-2]) if len(ordered) >= 8 else (ordered[0], ordered[-1])


def verdict(name, a, b, noise):
    old, new = a["median"], b["median"]
    if name.startswith(EXACT):
        return "same" if old == new else ("better" if new < old else "worse")
    runs = min(len(a["samples"]), len(b["samples"]))
    if runs < 3:
        return "too few runs"
    change = abs(new - old)
    (low, high), (other_low, other_high) = run_range(a["samples"]), run_range(b["samples"])
    apart = high < other_low or other_high < low
    if not apart or change <= MINIMUM * abs(old):
        return "no difference shown"
    factor = 1.5 if runs == 3 else 1 if runs == 4 else 0.5
    needed = max(factor * max(high - low, other_high - other_low), noise.get(name, 0))
    if change <= needed:
        return "maybe"
    return "better" if new < old else "worse"


def show(value):
    return f"{value:,.0f}" if abs(value) >= 1000 else f"{value:.1f}" if abs(value) >= 10 else f"{value:.2f}"


def rows(base, head, noise):
    names = [n for n in base["metrics"] if n in head["metrics"]]
    for name in names:
        a, b = base["metrics"][name], head["metrics"][name]
        change = b["median"] - a["median"]
        percent = f"{100 * change / a['median']:+.1f}%" if a["median"] else "n/a"
        yield (name, a["unit"], show(a["median"]), show(a["spread"]), show(b["median"]), show(b["spread"]),
               ("+" if change > 0 else "") + show(change), percent, f"{len(a['samples'])}/{len(b['samples'])}",
               verdict(name, a, b, noise))


def main(argv):
    markdown = "--markdown" in argv
    argv = [a for a in argv if a != "--markdown"]
    noise_file, write = None, None
    for flag in ("--noise", "--write-noise"):
        if flag in argv:
            at = argv.index(flag)
            value = argv[at + 1]
            del argv[at:at + 2]
            if flag == "--noise":
                noise_file = value
            else:
                write = value
    if len(argv) != 2:
        sys.exit(__doc__)
    base, head = load(argv[0]), load(argv[1])
    if base["schema"] != head["schema"] or base["conditions"] != head["conditions"]:
        print("these were measured under different conditions, so they can't be compared", file=sys.stderr)
        return 2
    if base["machine"] != head["machine"]:
        print("warning: measured on different machines; only a run that alternates both sides is fair", file=sys.stderr)
    if write:
        noise = {n: round(abs(head["metrics"][n]["median"] - m["median"]), 3) for n, m in base["metrics"].items()
                 if n in head["metrics"] and not n.startswith(EXACT)}
        # Across several A/A runs the largest difference counts.
        for name, was in (load(write) if os.path.exists(write) else {}).items():
            noise[name] = max(was, noise.get(name, 0))
        with open(write, "w") as f:
            f.write(json.dumps(noise, indent=1, sort_keys=True) + "\n")
        return 0
    noise = load(noise_file) if noise_file and os.path.exists(noise_file) else {}
    header = ("metric", "unit", "base", "spread", "head", "spread", "change", "%", "runs", "verdict")
    table = list(rows(base, head, noise))
    if markdown:
        print("| " + " | ".join(header) + " |\n|" + "---|" * len(header))
        for row in table:
            print("| " + " | ".join(f"**{c}**" if i == 9 and c in ("better", "worse") else c for i, c in enumerate(row)) + " |")
    else:
        widths = [max(len(r[i]) for r in [header, *table]) for i in range(len(header))]
        for row in [header, *table]:
            print("  ".join(c.ljust(w) if i in (0, 1, 9) else c.rjust(w) for i, (c, w) in enumerate(zip(row, widths))).rstrip())
    print("\nLower is better for every metric. Spread is the full range of a side's runs, outliers included.")
    context = [f"{n}: {base['context'][n]['median']} / {head['context'][n]['median']}"
               for n in ("busy_hooks_per_s", "machine_busy_idle_pct", "machine_busy_load_pct")
               if n in base["context"] and n in head["context"]]
    if context:
        print("Offered conditions, base / head (should match): " + "; ".join(context))
    for side in (base, head):
        if side["unavailable"]:
            print(f"Not measured for {side['side']}: {', '.join(side['unavailable'])}")
        for what, errors in side["problems"].items():
            print(f"Problem in {side['side']}: {what}, {len(errors)} time(s): {errors[0]}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
