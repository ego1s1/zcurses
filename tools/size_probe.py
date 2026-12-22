#!/usr/bin/env python3
"""Report the built ncursesw dynamic library size against the parity baseline.

The original baseline was the 342 KiB Homebrew libncursesw.6 from Appendix A
of ZIG-REWRITE-PLAN.md, measured when the library was mostly stubs. Real
implementations legitimately outgrew it, so the baseline was ratcheted first
to the measured ReleaseSmall size at 420 implemented exports (493944 bytes,
main 0abf92a) and again at full parity (676424 bytes, 578 implemented plus
capability variables and name tables, macOS arm64, main 0ba3c73). The probe
still fails when the library grows more than
10 percent past the ratcheted baseline, unless waived with
--max-growth-percent and documented in the PR. Run it on the ReleaseSmall
artifact (`zig build -Doptimize=ReleaseSmall`).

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

BASELINE_BYTES = 676424  # measured ReleaseSmall at 578 implemented plus cap tables, main 0ba3c73
DEFAULT_MAX_GROWTH_PERCENT = 10.0


def kibibytes(n):
    return n / 1024


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--lib", required=True, type=pathlib.Path,
                        help="built dynamic library to measure")
    parser.add_argument("--baseline-bytes", type=int, default=BASELINE_BYTES,
                        help=f"baseline size in bytes (default {BASELINE_BYTES})")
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
