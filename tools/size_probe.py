#!/usr/bin/env python3
"""Report the built ncursesw dynamic library size against the parity baseline.

The original baseline was the 342 KiB Homebrew libncursesw.6 from Appendix A
of ZIG-REWRITE-PLAN.md, measured when the library was mostly stubs. Real
implementations legitimately outgrew it, so the baseline was ratcheted first
to the measured ReleaseSmall size at 420 implemented exports (493944 bytes,
main 0abf92a) and again at full parity (676424 bytes, 578 implemented plus
capability variables and name tables, macOS arm64, main 0ba3c73).

The baseline is chosen from the artifact's magic bytes, because the same
source builds to different sizes per object format:

    Mach-O  676424 bytes  macOS arm64 dylib
    ELF     779904 bytes  x86_64-linux-gnu shared object, ReleaseSmall at
                          d0ab1ed (cross build; deterministic across runs)

The probe still fails when the library grows more than 10 percent past the
ratcheted baseline for its format, unless waived with --max-growth-percent
and documented in the PR. --baseline-bytes overrides the detected baseline.
Run it on the ReleaseSmall artifact (`zig build -Doptimize=ReleaseSmall`).

Exit status:
    0  size is at or under baseline * (1 + max growth)
    1  size exceeds the threshold
    2  usage, unknown artifact format, or I/O error

Usage:
    python3 tools/size_probe.py --lib zig-out/lib/libncursesw.6.4.0.dylib
    python3 tools/size_probe.py --lib zig-out/lib/libncursesw.so.6.4.0
"""

import argparse
import pathlib
import sys

# Measured ReleaseSmall sizes per object format.
BASELINES = {
    "Mach-O": 676424,  # 578 implemented plus cap tables, macOS arm64, main 0ba3c73
    "ELF": 779904,  # x86_64-linux-gnu cross build at d0ab1ed
}
DEFAULT_MAX_GROWTH_PERCENT = 10.0

# First four bytes of each supported container. Mach-O covers 64-bit
# little/big endian and universal binaries.
MAGIC = {
    b"\x7fELF": "ELF",
    b"\xcf\xfa\xed\xfe": "Mach-O",
    b"\xfe\xed\xfa\xcf": "Mach-O",
    b"\xca\xfe\xba\xbe": "Mach-O",
    b"\xbe\xba\xfe\xca": "Mach-O",
}


def artifact_format(path):
    """Return the object format named by the artifact's magic bytes."""
    try:
        with path.open("rb") as handle:
            magic = handle.read(4)
    except OSError as exc:
        print(f"size probe: cannot read {path}: {exc}", file=sys.stderr)
        return None
    return MAGIC.get(magic)


def kibibytes(n):
    return n / 1024


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--lib", required=True, type=pathlib.Path,
                        help="built dynamic library to measure")
    parser.add_argument("--baseline-bytes", type=int, default=None,
                        help="baseline size in bytes, overriding the "
                             "per-format default")
    parser.add_argument("--max-growth-percent", type=float, default=DEFAULT_MAX_GROWTH_PERCENT,
                        help="allowed growth over the baseline in percent "
                             f"(default {DEFAULT_MAX_GROWTH_PERCENT:g})")
    args = parser.parse_args()

    try:
        size = args.lib.stat().st_size
    except OSError as exc:
        print(f"size probe: cannot stat {args.lib}: {exc}", file=sys.stderr)
        return 2

    if args.baseline_bytes is not None:
        baseline = args.baseline_bytes
        source = "override"
    else:
        fmt = artifact_format(args.lib)
        if fmt is None:
            print(f"size probe: unrecognized artifact format for {args.lib} "
                  "(expected Mach-O or ELF); pass --baseline-bytes",
                  file=sys.stderr)
            return 2
        baseline = BASELINES[fmt]
        source = fmt

    if baseline <= 0 or args.max_growth_percent < 0:
        print("size probe: baseline must be positive and growth non-negative", file=sys.stderr)
        return 2

    limit = int(baseline * (1 + args.max_growth_percent / 100))
    delta = size - baseline

    print(f"size probe         : {args.lib}")
    print(f"size               : {size} bytes ({kibibytes(size):.1f} KiB)")
    print(f"baseline           : {baseline} bytes ({kibibytes(baseline):.1f} KiB) [{source}]")
    print(f"delta              : {delta:+d} bytes ({kibibytes(delta):+.1f} KiB)")
    print(f"threshold          : +{args.max_growth_percent:g}% -> {limit} bytes")
    if size > limit:
        print(f"result             : FAIL (over threshold by {size - limit} bytes)")
        return 1
    print(f"result             : PASS ({limit - size} bytes under the threshold)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
