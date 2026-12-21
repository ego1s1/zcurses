#!/usr/bin/env python3
"""Generate the C ABI stub shim, src/cabi.zig.

Every C function declared by include/curses.h is stubbed when the measured
system ncursesw baseline also exports it. Declarations the system library does
not export (platform-specific or internal helpers) are skipped, so the shim
never exports a symbol the baseline does not have.

Symbols with real implementations are listed in tools/cabi_implemented.txt
(one per line, '#' comments allowed) and are excluded from the stub table. The
modules that provide them are listed in tools/cabi_modules.txt as paths
relative to src/; each is imported in a comptime block so its `export fn`
symbols are analyzed and linked into the library.

The stub table is emitted as one `@export` per symbol inside a comptime block.
tools/symbol_diff.py reads that block to count stubs separately from real
implementations, which is why stubs are not written as plain `export fn`.

Usage:
    python3 tools/gen_cabi.py            # rewrite src/cabi.zig
    python3 tools/gen_cabi.py --check    # fail if src/cabi.zig is stale
"""

import argparse
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
DEFAULT_HEADER = ROOT / "include" / "curses.h"
DEFAULT_BASELINE = ROOT / "tools" / "baseline" / "libncursesw6-homebrew-macos-arm64.txt"
DEFAULT_IMPLEMENTED = ROOT / "tools" / "cabi_implemented.txt"
DEFAULT_MODULES = ROOT / "tools" / "cabi_modules.txt"
DEFAULT_OUTPUT = ROOT / "src" / "cabi.zig"

DECL_RE = re.compile(
    r"NCURSES_EXPORT\s*\(\s*([^)]*?)\s*\)\s*([A-Za-z_][A-Za-z0-9_]*)\s*\("
)

# Stub kind -> (helper function, Zig return type, returned expression, doc).
# Argument lists are omitted on purpose: the stubs ignore their arguments.
KINDS = {
    "int": ("stubInt", "c_int", "ERR", "integer-returning stubs report ERR"),
    "unsigned": ("stubUnsigned", "c_uint", "@bitCast(ERR)", "unsigned-returning stubs report ERR"),
    "bool": ("stubBool", "bool", "false", "predicate stubs report FALSE"),
    "char": ("stubChar", "c_char", "0", "character-returning stubs report NUL"),
    "chtype": ("stubChtype", "chtype", "@bitCast(ERR)", "chtype-returning stubs report ERR"),
    "attr": ("stubAttr", "attr_t", "@bitCast(ERR)", "attr_t-returning stubs report ERR"),
    "mmask": ("stubMmask", "mmask_t", "0", "event-mask stubs report no events"),
    "void": ("stubVoid", "void", "", "void-returning stubs do nothing"),
    "window": ("stubWindow", "?*WINDOW", "null", "WINDOW-returning stubs report NULL"),
    "screen": ("stubScreen", "?*SCREEN", "null", "SCREEN-returning stubs report NULL"),
    "pointer": ("stubPointer", "?*anyopaque", "null", "other pointer-returning stubs report NULL"),
}

KIND_ORDER = [
    "int", "bool", "void", "window", "screen", "pointer",
    "chtype", "attr", "mmask", "char", "unsigned",
]


def parse_header(path):
    """Return {function name: C return type} for every declaration."""
    text = path.read_text()
    # Join continuation lines, then drop comments so they cannot hide a decl.
    text = text.replace("\\\n", " ")
    text = re.sub(r"/\*.*?\*/", " ", text, flags=re.S)
    text = re.sub(r"//[^\n]*", " ", text)
    decls = {}
    for match in DECL_RE.finditer(text):
        c_type, name = match.group(1).strip(), match.group(2)
        if name.startswith("NCURSES_"):
            continue  # macro helper such as NCURSES_SP_NAME(name)
        previous = decls.setdefault(name, c_type)
        if previous != c_type:
            print(
                f"warning: {name} declared as {previous!r} and {c_type!r}; keeping the first",
                file=sys.stderr,
            )
    return decls


def load_baseline(path):
    return {
        line.strip()
        for line in path.read_text().splitlines()
        if line.strip() and not line.strip().startswith("#")
    }


def load_manifest(path):
    """Return the entries of a one-per-line manifest, dropping '#' comments."""
    if not path.exists():
        return []
    entries = []
    for line in path.read_text().splitlines():
        entry = line.split("#", 1)[0].strip()
        if entry:
            entries.append(entry)
    return entries


def zig_string(text):
    """Quote `text` as a Zig string literal."""
    return '"' + text.replace("\\", "\\\\").replace('"', '\\"') + '"'


def classify(c_type):
    """Map a C return type to a stub kind."""
    t = " ".join(c_type.replace("NCURSES_CONST", "const").split())
    if "*" in t:
        base = t.replace("*", " ")
        if "WINDOW" in base:
            return "window"
        if "SCREEN" in base:
            return "screen"
        return "pointer"
    if t == "void":
        return "void"
    if t == "bool":
        return "bool"
    if t == "char":
        return "char"
    if t == "chtype":
        return "chtype"
    if t == "attr_t":
        return "attr"
    if t == "mmask_t":
        return "mmask"
    if t == "unsigned":
        return "unsigned"
    return "int"  # int, short, long, wint_t, NCURSES_SIZE_T, ...


def render(stubs, modules):
    kinds = {}
    for name, c_type in stubs.items():
        kinds.setdefault(classify(c_type), []).append(name)
    for names in kinds.values():
        names.sort()

    out = []
    out.append("//! C ABI shim for libncursesw, the ncurses-compatible library built in Zig.")
    out.append("//!")
    out.append("//! Symbols in the stub table below are STUBS, not implementations: each ignores")
    out.append("//! its arguments and reports failure (ERR, NULL, FALSE or NUL).")
    out.append("//! tools/symbol_diff.py counts stubs separately, and feature PRs replace entries")
    out.append("//! with real shims as the core lands.")
    out.append("//!")
    out.append("//! Symbols with real implementations are listed in tools/cabi_implemented.txt")
    out.append("//! and excluded from the stub table; the modules providing them are imported in")
    out.append("//! a comptime block so their `export fn` symbols are linked into the library.")
    out.append("//!")
    out.append("//! Generated by tools/gen_cabi.py from include/curses.h and")
    out.append("//! tools/baseline/libncursesw6-homebrew-macos-arm64.txt. Do not edit by hand.")
    out.append("//!")
    out.append("//! Stub declarations intentionally carry no parameters. C callers compiled")
    out.append("//! against curses.h pass their arguments normally; on the C ABIs this project")
    out.append("//! targets the callee may ignore them, and a stub only has to get the return")
    out.append("//! convention right.")
    out.append("")
    out.append("const std = @import(\"std\");")
    out.append("const builtin = @import(\"builtin\");")
    out.append("")
    out.append("/// Opaque C handles: the header only exposes these through pointers.")
    out.append("pub const WINDOW = opaque {};")
    out.append("pub const SCREEN = opaque {};")
    out.append("")
    out.append("pub const ERR: c_int = -1;")
    out.append("pub const OK: c_int = 0;")
    out.append("pub const TRUE: c_int = 1;")
    out.append("pub const FALSE: c_int = 0;")
    out.append("")
    out.append("/// C value types used in stub return positions (see include/curses.h).")
    out.append("pub const chtype = c_uint;")
    out.append("pub const attr_t = c_uint;")
    out.append("pub const mmask_t = c_uint;")
    out.append("")
    for kind in KIND_ORDER:
        if kind not in kinds:
            continue
        helper, ret, expr, doc = KINDS[kind]
        out.append(f"/// {doc}.")
        out.append(f"fn {helper}() callconv(.c) {ret} {{")
        if expr:
            out.append(f"    return {expr};")
        out.append("}")
        out.append("")
    out.append("// One @export per stub symbol. tools/symbol_diff.py reads this table.")
    out.append("comptime {")
    for kind in KIND_ORDER:
        names = kinds.get(kind)
        if not names:
            continue
        helper = KINDS[kind][0]
        out.append(f"    // {kind}: {len(names)} symbols")
        for name in names:
            out.append(f"    @export(&{helper}, .{{ .name = \"{name}\" }});")
    out.append("}")
    out.append("")
    if modules:
        out.append("// Implementation modules from tools/cabi_modules.txt. Importing each")
        out.append("// one in a comptime block forces analysis of its `export fn` symbols.")
        out.append("// They use libc (allocator, getenv, termios), which Darwin always links")
        out.append("// and other targets get only when the build requests it.")
        out.append("comptime {")
        out.append("    if (builtin.link_libc or builtin.os.tag.isDarwin()) {")
        for module in modules:
            out.append(f"        _ = @import({zig_string(module)});")
        out.append("    }")
        out.append("}")
        out.append("")
    out.append("test \"stub helpers report failure\" {")
    checks = [
        ("int", "    try std.testing.expectEqual(ERR, stubInt());"),
        ("window", "    try std.testing.expectEqual(@as(?*WINDOW, null), stubWindow());"),
        ("screen", "    try std.testing.expectEqual(@as(?*SCREEN, null), stubScreen());"),
        ("pointer", "    try std.testing.expectEqual(@as(?*anyopaque, null), stubPointer());"),
        ("bool", "    try std.testing.expectEqual(false, stubBool());"),
        ("char", "    try std.testing.expectEqual(@as(c_char, 0), stubChar());"),
        ("mmask", "    try std.testing.expectEqual(@as(mmask_t, 0), stubMmask());"),
        ("chtype", "    try std.testing.expectEqual(@as(chtype, @bitCast(ERR)), stubChtype());"),
        ("attr", "    try std.testing.expectEqual(@as(attr_t, @bitCast(ERR)), stubAttr());"),
        ("unsigned", "    try std.testing.expectEqual(@as(c_uint, @bitCast(ERR)), stubUnsigned());"),
        ("void", "    stubVoid();"),
    ]
    # A kind whose last stub became a real implementation has no helper left.
    for kind, check in checks:
        if kind in kinds:
            out.append(check)
    out.append("}")
    return "\n".join(out) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--header", type=pathlib.Path, default=DEFAULT_HEADER)
    parser.add_argument("--baseline", type=pathlib.Path, default=DEFAULT_BASELINE)
    parser.add_argument("--implemented", type=pathlib.Path, default=DEFAULT_IMPLEMENTED)
    parser.add_argument("--modules", type=pathlib.Path, default=DEFAULT_MODULES)
    parser.add_argument("--output", type=pathlib.Path, default=DEFAULT_OUTPUT)
    parser.add_argument("--check", action="store_true", help="do not write; fail if stale")
    args = parser.parse_args()

    decls = parse_header(args.header)
    baseline = load_baseline(args.baseline)
    implemented = load_manifest(args.implemented)
    modules = load_manifest(args.modules)
    stubs = {
        name: c_type
        for name, c_type in decls.items()
        if name in baseline and name not in implemented
    }
    content = render(stubs, modules)
    summary = f"{len(stubs)} stubs, {len(implemented)} implemented"

    if args.check:
        if not args.output.exists() or args.output.read_text() != content:
            print(f"{args.output} is stale; run tools/gen_cabi.py", file=sys.stderr)
            return 1
        print(f"{args.output} is up to date ({summary})")
        return 0

    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(content)
    print(f"wrote {args.output}: {summary} from {len(decls)} declarations")
    return 0


if __name__ == "__main__":
    sys.exit(main())
