#!/usr/bin/env python3
"""Report the built ncursesw dynamic library size against the 342K baseline.

The baseline is the size recorded in ZIG-REWRITE-PLAN.md Appendix A for the
Homebrew libncursesw.6 measured on macOS arm64: 342 KiB (350208 bytes). The
probe fails when the built library grows more than 10 percent past that
baseline, the same tolerance the plan uses for its perf rules, unless the
growth is waived with --max-growth-percent and documented in the PR. Run it on
the ReleaseSmall artifact (`zig build -Doptimize=ReleaseSmall`), which is the
size the plan's baseline was measured against.

Exit status:
    0  size is at or under baseline * (1 + max growth)
    1  size exceeds the threshold
    2  usage or I/O error

Usage:
    python3 tools/size_probe.py --lib zig-out/lib/libncursesw.6.4.0.dylib
"""

import argparse
import pathlib
import sys

BASELINE_BYTES = 342 * 1024  # 342 KiB, Appendix A of the rewrite plan
DEFAULT_MAX_GROWTH_PERCENT = 10.0


def kibibytes(n):
    return n / 1024


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--lib", required=True, type=pathlib.Path,
                        help="built dynamic library to measure")
    parser.add_argument("--baseline-bytes", type=int, default=BASELINE_BYTES,
                        help=f"baseline size in bytes (default {BASELINE_BYTES}, 342K)")
    parser.add_argument("--max-growth-percent", type=float, default=DEFAULT_MAX_GROWTH_PERCENT,
                        help="allowed growth over the baseline in percent "
                             f"(default {DEFAULT_MAX_GROWTH_PERCENT:g})")
    args = parser.parse_args()

    try:
        size = args.lib.stat().st_size
    except OSError as exc:
        print(f"size probe: cannot stat {args.lib}: {exc}", file=sys.stderr)
        return 2
    if args.baseline_bytes <= 0 or args.max_growth_percent < 0:
        print("size probe: baseline must be positive and growth non-negative", file=sys.stderr)
        return 2

    limit = int(args.baseline_bytes * (1 + args.max_growth_percent / 100))
    delta = size - args.baseline_bytes

    print(f"size probe         : {args.lib}")
    print(f"size               : {size} bytes ({kibibytes(size):.1f} KiB)")
    print(f"baseline           : {args.baseline_bytes} bytes ({kibibytes(args.baseline_bytes):.1f} KiB)")
    print(f"delta              : {delta:+d} bytes ({kibibytes(delta):+.1f} KiB)")
    print(f"threshold          : +{args.max_growth_percent:g}% -> {limit} bytes")
    if size > limit:
        print(f"result             : FAIL (over threshold by {size - limit} bytes)")
        return 1
    print(f"result             : PASS ({limit - size} bytes under the threshold)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
