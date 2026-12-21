#!/usr/bin/env python3
"""Diff the function symbols of the built ncursesw shim against the system baseline.

The baseline is a snapshot of the function symbols exported by the system
Homebrew libncursesw (see tools/baseline/). The shim's exports are read from
`nm -g` on the built dynamic library. Symbols declared in the stub table of
src/cabi.zig are reported as STUBS, never as implementations, so the summary
cannot pass stubs off as real work. The implemented count is the manifest in
tools/cabi_implemented.txt intersected with the symbols actually exported.

nm prints C symbols of a Mach-O image with one extra leading underscore
(__nc_access for the C name _nc_access); ELF names carry no prefix. The
baseline file is stored as plain C names, so exactly one prefix is removed
from Mach-O output and none from ELF output, whatever the host platform is.

Exit status:
    0  every exported symbol is in the baseline (and every stub is exported)
    1  unexpected symbols, a stub that is missing from the library, or
       --strict-missing with missing baseline symbols

Usage:
    python3 tools/symbol_diff.py --lib zig-out/lib/libncursesw.6.4.0.dylib
    python3 tools/symbol_diff.py --lib ... --list all --strict-missing
"""

import argparse
import collections
import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
DEFAULT_BASELINE = ROOT / "tools" / "baseline" / "libncursesw6-homebrew-macos-arm64.txt"
DEFAULT_CABI = ROOT / "src" / "cabi.zig"
DEFAULT_IMPLEMENTED = ROOT / "tools" / "cabi_implemented.txt"

EXPORT_RE = re.compile(r'@export\(&\w+, \.\{ \.name = "([^"]+)" \}\);')

# nm prints the Mach-O C symbol marker as one extra leading underscore.
MACHO_PREFIX = "_"

# Mach-O magics: 32- and 64-bit in both byte orders, plus universal binaries.
MACHO_MAGICS = frozenset({
    b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe",
    b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe",
    b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca",
})


def is_macho(path):
    """True when the file starts with a Mach-O magic."""
    with open(path, "rb") as image:
        return image.read(4) in MACHO_MAGICS


def normalize(name, strip_underscore):
    """Return the plain C name, dropping exactly one Mach-O prefix if present.

    The same function is applied to every name source. Only nm output from a
    Mach-O image is stripped: the baseline, the stub table and the implemented
    manifest already hold plain C names, and stripping those would turn
    _nc_visbuf into nc_visbuf and make it mismatch on macOS.
    """
    if strip_underscore and name.startswith(MACHO_PREFIX):
        return name[len(MACHO_PREFIX):]
    return name


def nm_output(args):
    """Run nm and return its stdout; a format nm cannot read yields nothing."""
    return subprocess.run(["nm", *args], capture_output=True, text=True).stdout


def parse_nm(out, strip_underscore):
    symbols = set()
    for line in out.splitlines():
        fields = line.split()
        if len(fields) == 3 and fields[1] == "T":
            symbols.add(normalize(fields[2], strip_underscore))
    return symbols


def nm_functions(lib, strip_underscore):
    """Return the set of externally visible function (T) symbols."""
    symbols = parse_nm(nm_output(["-g", str(lib)]), strip_underscore)
    if not symbols and not strip_underscore:
        # A stripped ELF keeps only .dynsym, which nm lists with -D.
        symbols = parse_nm(nm_output(["-g", "-D", str(lib)]), strip_underscore)
    return symbols


def load_baseline(path):
    return {
        line.strip()
        for line in path.read_text().splitlines()
        if line.strip() and not line.strip().startswith("#")
    }


def load_stubs(path):
    names = EXPORT_RE.findall(path.read_text())
    duplicates = sorted(name for name, count in collections.Counter(names).items() if count > 1)
    return names, duplicates


def load_manifest(path):
    """Return the entries of a one-per-line manifest, dropping '#' comments."""
    if not path.exists():
        return set()
    return {
        line.split("#", 1)[0].strip()
        for line in path.read_text().splitlines()
        if line.split("#", 1)[0].strip()
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--lib", required=True, type=pathlib.Path,
                        help="built dynamic library to inspect")
    parser.add_argument("--baseline", type=pathlib.Path, default=DEFAULT_BASELINE)
    parser.add_argument("--cabi", type=pathlib.Path, default=DEFAULT_CABI)
    parser.add_argument("--implemented", type=pathlib.Path, default=DEFAULT_IMPLEMENTED,
                        help="manifest of symbols with real implementations")
    parser.add_argument("--no-stubs", action="store_true",
                        help="skip stub and implemented counting (for libraries without a stub table)")
    parser.add_argument("--list", choices=["none", "stubs", "missing", "unexpected", "all"],
                        default="stubs", help="symbol lists to print (default: stubs)")
    parser.add_argument("--strict-missing", action="store_true",
                        help="fail when the baseline has symbols the shim does not export")
    args = parser.parse_args()

    strip_underscore = is_macho(args.lib)
    baseline = load_baseline(args.baseline)
    exported = nm_functions(args.lib, strip_underscore)
    stub_names, duplicate_stubs = ([], []) if args.no_stubs else load_stubs(args.cabi)
    stubs = set(stub_names)
    implemented_manifest = set() if args.no_stubs else load_manifest(args.implemented)

    missing = baseline - exported
    unexpected = exported - baseline
    stub_exported = stubs & exported
    stub_not_exported = stubs - exported
    implemented = implemented_manifest & exported

    failures = []
    if unexpected:
        failures.append(f"{len(unexpected)} unexpected symbol(s) not in the baseline")
    if stub_not_exported:
        failures.append(f"{len(stub_not_exported)} stub(s) declared but not exported")
    if duplicate_stubs:
        failures.append(f"{len(duplicate_stubs)} duplicate stub name(s)")
    if args.strict_missing and missing:
        failures.append(f"{len(missing)} baseline symbol(s) missing (--strict-missing)")

    print(f"symbol diff        : {args.lib}")
    print(f"baseline           : {len(baseline)} functions ({args.baseline})")
    if args.no_stubs:
        print(f"exported           : {len(exported)}")
    else:
        print(f"exported by zcurses: {len(exported)}")
        print(f"  stubs            : {len(stub_exported)}")
        print(f"  implemented      : {len(implemented)}")
    print(f"missing            : {len(missing)}")
    print(f"unexpected         : {len(unexpected)}")

    lists = {args.list} if args.list != "all" else {"stubs", "missing", "unexpected"}
    if "stubs" in lists and not args.no_stubs:
        print("\nstub symbols (declared in src/cabi.zig, not implemented):")
        for name in sorted(stub_exported):
            print(f"  stub {name}")
    if "missing" in lists:
        print("\nmissing baseline symbols:")
        for name in sorted(missing):
            print(f"  missing {name}")
    if "unexpected" in lists:
        print("\nunexpected symbols:")
        for name in sorted(unexpected):
            print(f"  unexpected {name}")

    if failures:
        print("\nresult             : FAIL")
        for failure in failures:
            print(f"  - {failure}")
        return 1
    if args.no_stubs:
        print(f"\nresult             : PASS ({len(exported)} exported, 0 unexpected symbols)")
    else:
        print(
            f"\nresult             : PASS "
            f"({len(stub_exported)} stubs, {len(implemented)} implemented, 0 unexpected symbols)"
        )
    return 0


if __name__ == "__main__":
    sys.exit(main())
