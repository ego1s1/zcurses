#!/usr/bin/env python3
"""Differential pty tests: same probe C program against zcurses and,
when available, system ncurses. Assertions are on observable behaviour
(screen escapes a terminal would show, exit codes), never byte equality.

Usage (repo root):  python3 test/differential/run_differential.py
Builds zcurses into zig-out/, compiles the probe against both libraries,
drives each through a pty with chunked key writes, and reports PASS/FAIL
per scenario. Exit status is non-zero if any scenario fails.
"""
import os, pty, re, select, struct, subprocess, sys, termios, time, fcntl

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
TMP = os.path.join(os.path.dirname(__file__), ".build")
os.makedirs(TMP, exist_ok=True)

def run(cmd, **kw):
    r = subprocess.run(cmd, capture_output=True, text=True, **kw)
    if r.returncode != 0:
        print("FAIL build:", " ".join(cmd)); print(r.stdout[-2000:], r.stderr[-2000:]); sys.exit(2)
    return r

def build():
    run(["zig", "build", "--prefix", "zig-out", "-Doptimize=ReleaseSafe"], cwd=ROOT)
    run(["cc", "-std=c11", "-Wall", "-Wextra", "-O2",
         f"-I{ROOT}/zig-out/include", f"{ROOT}/test/differential/probe.c",
         f"-L{ROOT}/zig-out/lib", "-lncursesw",
         f"-Wl,-rpath,{ROOT}/zig-out/lib", "-o", f"{TMP}/probe_zcurses"])
    bins = [("zcurses", f"{TMP}/probe_zcurses")]
    sys_nc = subprocess.run(["brew", "--prefix", "ncurses"], capture_output=True, text=True)
    prefix = sys_nc.stdout.strip() if sys_nc.returncode == 0 else "/opt/homebrew/opt/ncurses"
    if os.path.exists(f"{prefix}/lib/libncursesw.dylib"):
        run(["cc", "-std=c11", "-Wall", "-Wextra", "-O2",
             f"-I{prefix}/include", f"{ROOT}/test/differential/probe.c",
             f"-L{prefix}/lib", "-lncursesw",
             f"-Wl,-rpath,{prefix}/lib", "-o", f"{TMP}/probe_system"])
        bins.append(("system", f"{TMP}/probe_system"))
    else:
        print("note: system ncurses not found; running zcurses arm only")
    return bins

def drive(binary, term, chunks):
    """Run binary on a pty (80x24), write each chunk, return (outputs, exitcode)."""
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
    env = dict(os.environ, TERM=term)
    p = subprocess.Popen([binary], stdin=slave, stdout=slave, stderr=slave, env=env, close_fds=True)
    os.close(slave)
    def drain(dur):
        out = b""; end = time.time() + dur
        while time.time() < end:
            r, _, _ = select.select([master], [], [], 0.1)
            if master in r:
                try: d = os.read(master, 65536)
                except OSError: break
                if not d: break
                out += d
        return out
    outs = [drain(1.2)]
    for chunk in chunks:
        if p.poll() is not None: outs.append(b""); continue
        os.write(master, chunk)
        outs.append(drain(0.9))
    # Wait for actual exit (a process that printed its exit marker may
    # still be tearing down); only then declare it stuck.
    try:
        code = p.wait(timeout=3)
        outs[-1] += drain(0.3)
    except subprocess.TimeoutExpired:
        p.kill(); code = -99
    os.close(master)
    return outs, code

FG = re.compile(rb"(\x1b\[3[0-9]m|\x1b\[38;5;\d+m|\x1b\[9[0-9]m)")
BG = re.compile(rb"(\x1b\[4[0-9]m|\x1b\[48;5;\d+m|\x1b\[10[0-9]m)")
REV = rb"(\x1b\[0;7m|\x1b\[7m)"

ITEMS = (b"alpha", b"beta", b"gamma", b"delta")

def reversed_item(out):
    # System ncurses emits colour resets between the reverse-on escape and
    # the text, so find the item nearest after the reverse escape.
    m = re.search(REV, out)
    if not m:
        return None
    tail = out[m.end():m.end() + 120]
    best = None
    for item in ITEMS:
        i = tail.find(item)
        if i >= 0 and (best is None or i < best[0]):
            best = (i, item)
    return best[1].decode() if best else None

failures = []
def check(name, ok, detail=""):
    print(("PASS " if ok else "FAIL ") + name + ("" if ok else f"  {detail}"))
    if not ok: failures.append(name)

def scenario(binary_label, binary, term):
    tag = f"{binary_label}:{term}"
    color_term = term not in ("vt100", "dumb")
    # Combined session: startup, CSI down, app-mode down, CSI up, j, k, q
    outs, code = drive(binary, term, [b"\x1b[B", b"\x1bOB", b"\x1b[A", b"j", b"k", b"q"])
    start = outs[0]
    if term == "dumb":
        check(f"{tag} dumb exits on q", code == 0, f"exit={code}")
        return
    has_smcup = term not in ("vt100",)
    if has_smcup:
        check(f"{tag} alt-screen entered", b"\x1b[?1049h" in start)
    if term != "vt100":
        check(f"{tag} smkx emitted (keypad on)", b"\x1b[?1h" in start, repr(start[:80]))
    if color_term:
        check(f"{tag} foreground colour emitted", FG.search(start) is not None, repr(start[:160]))
        check(f"{tag} background colour emitted", BG.search(start) is not None, repr(start[:160]))
    check(f"{tag} initial selection reversed=alpha", reversed_item(start) == "alpha", repr(reversed_item(start)))
    # After smkx, system ncurses only decodes application-mode arrows;
    # zcurses additionally accepts CSI arrows. App-mode must always move.
    after_csi = reversed_item(outs[1])
    if binary_label == "zcurses":
        check(f"{tag} CSI down -> beta", after_csi == "beta", repr(after_csi))
        check(f"{tag} app-mode down -> gamma", reversed_item(outs[2]) == "gamma", repr(reversed_item(outs[2])))
        check(f"{tag} CSI up -> beta", reversed_item(outs[3]) == "beta", repr(reversed_item(outs[3])))
    else:
        check(f"{tag} CSI down ignored after smkx (alpha)", after_csi == "alpha", repr(after_csi))
        check(f"{tag} app-mode down -> beta", reversed_item(outs[2]) == "beta", repr(reversed_item(outs[2])))
        check(f"{tag} CSI up ignored (beta)", reversed_item(outs[3]) == "beta", repr(reversed_item(outs[3])))
    check(f"{tag} j/k move", reversed_item(outs[4]) == "gamma" and reversed_item(outs[5]) == "beta",
          f"{reversed_item(outs[4])}/{reversed_item(outs[5])}")
    # No tty echo: output for a keypress must not begin with the raw byte echoed back.
    check(f"{tag} no tty echo on j", not outs[4].startswith(b"j"), repr(outs[4][:20]))
    check(f"{tag} q exits 0", code == 0, f"exit={code}")
    if has_smcup:
        check(f"{tag} rmkx+rmcup on exit", b"\x1b[?1l" in outs[6] and b"\x1b[?1049l" in outs[6], repr(outs[6][:80]))
    check(f"{tag} clean-exit marker", b"PROBE-EXIT" in outs[6])
    # Ctrl-C and Ctrl-D (raw mode: bytes 3/4) exit cleanly
    for label, byte in (("Ctrl-C", b"\x03"), ("Ctrl-D", b"\x04")):
        o, c = drive(binary, term, [byte])
        check(f"{tag} {label} exits 0 cleanly", c == 0 and b"PROBE-EXIT" in o[-1], f"exit={c}")

def build_checks():
    out = {}
    run(["cc", "-std=c11", "-Wall", "-Wextra", "-O2",
         f"-I{ROOT}/zig-out/include", f"{ROOT}/test/differential/probe_checks.c",
         f"-L{ROOT}/zig-out/lib", "-lncursesw",
         f"-Wl,-rpath,{ROOT}/zig-out/lib", "-o", f"{TMP}/checks_zcurses"])
    out["zcurses"] = f"{TMP}/checks_zcurses"
    prefix = subprocess.run(["brew", "--prefix", "ncurses"], capture_output=True, text=True).stdout.strip()
    if os.path.exists(f"{prefix}/lib/libncursesw.dylib"):
        run(["cc", "-std=c11", "-Wall", "-Wextra", "-O2",
             f"-I{prefix}/include", f"{ROOT}/test/differential/probe_checks.c",
             f"-L{prefix}/lib", "-lncursesw",
             f"-Wl,-rpath,{prefix}/lib", "-o", f"{TMP}/checks_system"])
        out["system"] = f"{TMP}/checks_system"
    return out

def drive_args(binary, term, args, rows=24, cols=80, env_extra=None):
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
    env = dict(os.environ, TERM=term)
    if env_extra: env.update(env_extra)
    p = subprocess.Popen([binary] + args, stdin=slave, stdout=slave, stderr=slave, env=env, close_fds=True)
    os.close(slave)
    out = b""
    end = time.time() + 4
    while time.time() < end:
        if p.poll() is not None:
            r, _, _ = select.select([master], [], [], 0.2)
            if master in r:
                try: out += os.read(master, 65536)
                except OSError: pass
            break
        r, _, _ = select.select([master], [], [], 0.1)
        if master in r:
            try: out += os.read(master, 65536)
            except OSError: break
    code = p.poll()
    if code is None: p.kill(); code = -99
    os.close(master)
    return out, code

ESC_SEQ = re.compile(rb"\x1b\[[0-9;?]*[A-Za-z@~]|\x1b[()][0-9A-B]|\x1b[=>]")

def kv_lines(out):
    vals = {}
    clean = ESC_SEQ.sub(b" ", out)
    for m in re.finditer(rb"([a-z][a-z0-9_]*)=(-?\d+)", clean):
        vals[m.group(1).decode()] = m.group(2).decode()
    m = re.search(rb"size=(\d+x\d+)", clean)
    if m: vals["size"] = m.group(1).decode()
    return vals

CHECKS_MAIN = ["size", "colors", "pairs", "dupwin_bold", "subwin_bold", "attron_pair",
               "pair0_fg", "pair0_bg", "reset_pair1_fg", "erase_char", "erase_rev"]

def checks_scenario(checks):
    if "system" not in checks:
        print("note: checks differential skipped (no system ncurses)")
        return
    # 40x100 pty: size must follow the tty, not the terminfo entry.
    out_z, code_z = drive_args(checks["zcurses"], "xterm-256color", ["main"], rows=40, cols=100)
    out_s, code_s = drive_args(checks["system"], "xterm-256color", ["main"], rows=40, cols=100)
    vz, vs = kv_lines(out_z), kv_lines(out_s)
    for key in CHECKS_MAIN:
        check(f"checks {key} matches system ({vs.get(key)})", vz.get(key) == vs.get(key) and key in vz,
              f"zcurses={vz.get(key)}")
    check("checks corner X emitted (zcurses)", b"X" in out_z)
    check("checks exit 0 both", code_z == 0 and code_s == 0, f"{code_z}/{code_s}")
    # LINES/COLUMNS env override (use_env default on)
    out_z, _ = drive_args(checks["zcurses"], "xterm-256color", ["main"], env_extra={"LINES": "33", "COLUMNS": "111"})
    check("checks LINES/COLUMNS env honoured", kv_lines(out_z).get("size") == "33x111", repr(kv_lines(out_z).get("size")))
    # slk_init before initscr steals the bottom line
    for label in ("zcurses", "system"):
        out, code = drive_args(checks[label], "xterm-256color", ["slkpre"])
        v = kv_lines(out)
        check(f"checks slkpre {label} ret=0 lines shrunk", v.get("slk_init_ret") == "0" and v.get("lines") == "23" and v.get("stdscr_y") == "0",
              repr(v))

def termerr_scenario(checks):
    for label, binary in checks.items():
        for termval, envmod in (("unset", {"TERM": None}), ("bad", {"TERM": "zz-no-such-term"})):
            env = dict(os.environ)
            if envmod["TERM"] is None: env.pop("TERM", None)
            else: env.update(envmod)
            r = subprocess.run([binary, "main"], capture_output=True, env=env, timeout=10)
            merged = r.stdout + r.stderr
            want = b"cannot initialize terminal type"
            check(f"termerr {label} TERM={termval} exits 1 with diagnostic",
                  r.returncode == 1 and want in merged, f"exit={r.returncode} out={merged[:120]!r}")

def main():
    bins = build()
    for label, binary in bins:
        for term in ("xterm-256color", "xterm", "screen", "vt100", "dumb"):
            scenario(label, binary, term)
    checks = build_checks()
    checks_scenario(checks)
    termerr_scenario(checks)
    print()
    if failures:
        print(f"RESULT: FAIL ({len(failures)} scenario checks failed)")
        return 1
    print("RESULT: PASS (all differential scenarios)")
    return 0

if __name__ == "__main__":
    sys.exit(main())
