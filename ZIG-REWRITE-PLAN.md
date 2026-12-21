# Zig rewrite plan for ncurses 6.4

Goal. Replace the C ncurses 6.4 library in ../ncurses with a Zig library in this repository through small verifiable PRs.
Scope. The core library plus tinfo and tic plus panel and menu and form plus the installed programs. C++ wrappers are deferred and Ada95 is dropped.
Execution starts only on an explicit operator go. This file is the deliverable of the planning pass and no code changes land with it.

## How to read this

- One box is one unit of work and each PR is one change with its own evidence.
- Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- Check a box only when its evidence exists. Every live lane names the evidence snapshot it saves and every perf box names the number that fails.
- Steps follow `playbooks/multi-phase-plan.md`. The operator owns the plan and execution starts on the explicit go in the Program checklist.
- Foundational types and the harness land before features. Scaffold first and subtraction before reshape and the C baseline before any treatment PR.

### Landing order and dependency graph

PRs land in numeric order. A PR branches from trunk only after every PR it depends on has landed. PRs that share no dependency may be prepared in parallel but merge in numeric order.

- `PR-001` build(scaffold) library target options license and CI skeleton. Depends on none.
- `PR-002` build(options) configure surface and generated headers. Depends on PR-001.
- `PR-003` build(cabi) C shim skeleton install layout and symbol diff gate. Depends on PR-001 and PR-002.
- `PR-004` test(harness) pty snapshot byte capture and perf baselines. Depends on PR-001 and PR-002.
- `PR-005` feat(core) cell and attribute types. Depends on PR-002 and PR-004.
- `PR-006` feat(core) WINDOW storage and SCREEN registry. Depends on PR-005.
- `PR-007` feat(core) subwindow aliasing delwin guards touch and box. Depends on PR-006.
- `PR-008` feat(render) virtual screen ops. Depends on PR-005 and PR-006.
- `PR-009` feat(render) virtual scroll and insdelln ops. Depends on PR-005 and PR-006.
- `PR-010` feat(color) narrow color pairs. Depends on PR-006.
- `PR-011` feat(color) extended pairs with hash map and LRU reuse. Depends on PR-010.
- `PR-012` feat(wide) cchar conversion and mb handling. Depends on PR-005 and PR-006.
- `PR-013` feat(tinfo) binary entry reader. Depends on PR-002 and PR-004.
- `PR-014` feat(tinfo) search paths setupterm and fallback. Depends on PR-006 and PR-013.
- `PR-015` feat(tinfo) binary entry writer. Depends on PR-013.
- `PR-016` feat(tinfo) source scanner and parser. Depends on PR-002 and PR-013.
- `PR-017` feat(tic) compiler CLI. Depends on PR-015 and PR-016.
- `PR-018` feat(tinfo) tparm tputs and tgoto runtime. Depends on PR-002 and PR-014.
- `PR-019` feat(captoinfo) termcap converter and hashed db drop. Depends on PR-016 and PR-017.
- `PR-020` feat(tty) termios modes raw cbreak echo and nl. Depends on PR-003 and PR-006.
- `PR-021` feat(tty) mvcur cost table and tactics. Depends on PR-014 and PR-018.
- `PR-022` feat(tty) vidputs attribute transitions. Depends on PR-014 and PR-018.
- `PR-023` feat(tty) doupdate TransformLine overwrite path. Depends on PR-008 and PR-021 and PR-022.
- `PR-024` feat(tty) insdel char ech and rep in transform. Depends on PR-023.
- `PR-025` feat(tty) clear paths and alternate screen. Depends on PR-023.
- `PR-026` feat(tty) scroll execution and hardscroll. Depends on PR-009 and PR-023.
- `PR-027` feat(tty) exact match scroll optimization. Depends on PR-026.
- `PR-028` feat(input) fifo ungetch wgetch and cooked line. Depends on PR-006 and PR-020.
- `PR-029` feat(input) timeouts nodelay wtimeout halfdelay notimeout. Depends on PR-028.
- `PR-030` feat(input) keypad trie ESCDELAY and define_key. Depends on PR-028 and PR-029.
- `PR-031` feat(resize) SIGWINCH wresize and KEY_RESIZE. Depends on PR-007 and PR-028.
- `PR-032` feat(pad) pads and prefresh. Depends on PR-007 and PR-023.
- `PR-033` feat(mouse) X10 and SGR1006 core. Depends on PR-030.
- `PR-034` feat(mouse) gestures wheel and transforms. Depends on PR-033.
- `PR-035` feat(wide) wide and combining output path. Depends on PR-012 and PR-023.
- `PR-036` feat(panel) lifecycle and rendering. Depends on PR-003 and PR-007 and PR-023.
- `PR-037` feat(menu) items options driver and posting. Depends on PR-003 and PR-007 and PR-023.
- `PR-038` feat(form) lifecycle and scalar field types. Depends on PR-003 and PR-007 and PR-023.
- `PR-039` feat(form) enum generic and regexp field types. Depends on PR-038.
- `PR-040` feat(form) narrow driver navigation and editing. Depends on PR-038 and PR-039.
- `PR-041` feat(form) wide driver. Depends on PR-040 and PR-012.
- `PR-042` feat(progs) toe clear and tabs. Depends on PR-014 and PR-020.
- `PR-043` feat(progs) tput. Depends on PR-007 and PR-018.
- `PR-044` feat(progs) tset and reset. Depends on PR-020 and PR-043.
- `PR-045` feat(progs) infocmp and dump_entry. Depends on PR-013 and PR-017.
- `PR-046` feat(core) scrfile getwin putwin and scr dump restore. Depends on PR-010 and PR-012.
- `PR-047` feat(core) tracing and visbuf. Depends on PR-005 and PR-006.
- `PR-048` build(packaging) staged install CI matrix and final audits. Depends on PR-003 and PR-017 and PR-036 and PR-037 and PR-041 and PR-042 and PR-043 and PR-044 and PR-045.

### Decisions that gate later PRs

- Opaque WINDOW and SCREEN pointers are the default from the start. Layout public structs are not promised and the field identical fallback is only taken by an explicit later decision.
- Compiled terminfo entries stay byte compatible with the system format. The hashed Berkeley DB backend and termcap source parsing are dropped at PR-019 pending operator sign-off.
- The C shim is primary for compatibility and every feature PR adds its exports to the shim in the same PR. Zig native callers use the same core modules.
- The mouse input queue choice is made at the PR-033 gate. The regexp engine choice for forms is made at the PR-039 gate. The scrfile byte format choice is confirmed at the PR-046 gate.
- Wide cells are the default through the wide build option. Narrow only builds are not a v1 promise and ext colors rides on wide.

## Program checklist

### Arm the program

- [ ] Run `git show origin/main:build.zig` and confirm the scaffold state matches the measured inventory in Appendix A before any branch opens.
- [ ] Record the C baselines by running the PR-004 harness against the trunk C build and pin the S1 to S5 numbers in the harness PR.
- [ ] Confirm the operator go for execution and the sign-off list of gated PRs from the decision section above.

### Spawn owners

- [ ] Spawn one owner per PR with fresh context and the PR section as its brief plus the worker rules file as its first read.
- [ ] Give each owner only the files its section lists and require PASS or ISSUES or BLOCKED with evidence links in its report.

### PR mechanics

- [ ] Open each PR ready for review when its boxes are checked. Titles use the type and scope form with the PR id in the body.
- [ ] Post a status message per PR with landed id and evidence links and any baseline deltas before the next PR starts.
- [ ] Branch from trunk at the dependency head named in the section and never stack feature work across PR ids.

### Verdict and merge

- [ ] An hourly audit tick reviews every open PR against its section boxes and records gaps without merging on trust.
- [ ] Merge only when unit and live and perf boxes are all checked and gated PRs carry the operator sign-off.

### Boot recipe

- [ ] Run `zig build test` on trunk and record the exit code and wall time as the starting baseline.
- [ ] Start execution with PR-001 and proceed in numeric order through the landing list above.

## PR-001 build(scaffold) library target options license and CI skeleton

**Depends on.** none.
- [ ] Depends on none landed on trunk.

**Files.**
- [ ] Edit only `build.zig`, `build.zig.zon`, `src/root.zig`, `src/main.zig`, `LICENSE`, `.gitignore` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Add addLibrary static and dynamic targets at version 6.4.0 and delete the template fuzz test and placeholder helpers from the scaffold.

**You see.**
- [ ] zig build produces the library artifacts and zig build test passes.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] zig build test passes and the version constants read 6.4.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run a C smoke program links the stub library and calls a stubbed newwin expecting ERR with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-001-lane1.snapshot`. Pass when link succeeds and the program prints ERR and exits 0.
- [ ] Lane 2. Run a C smoke program links the stub library and calls a stubbed newwin expecting ERR with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-001-lane2.snapshot`. Pass when link succeeds and the program prints ERR and exits 0.
- [ ] Lane 3. Run a C smoke program links the stub library and calls a stubbed newwin expecting ERR with TERM=screen under the PR-004 pty harness. Save `evidence/pr-001-lane3.snapshot`. Pass when link succeeds and the program prints ERR and exits 0.
- [ ] Lane 4. Run a C smoke program links the stub library and calls a stubbed newwin expecting ERR with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-001-lane4.snapshot`. Pass when link succeeds and the program prints ERR and exits 0.
- [ ] Lane 5. Run a C smoke program links the stub library and calls a stubbed newwin expecting ERR with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-001-lane5.snapshot`. Pass when link succeeds and the program prints ERR and exits 0.
- [ ] Lane 6. Run a C smoke program links the stub library and calls a stubbed newwin expecting ERR with TERM=linux under the PR-004 pty harness. Save `evidence/pr-001-lane6.snapshot`. Pass when link succeeds and the program prints ERR and exits 0.
- [ ] Lane 7. Run a C smoke program links the stub library and calls a stubbed newwin expecting ERR with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-001-lane7.snapshot`. Pass when link succeeds and the program prints ERR and exits 0.
- [ ] Lane 8. Run a C smoke program links the stub library and calls a stubbed newwin expecting ERR with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-001-lane8.snapshot`. Pass when link succeeds and the program prints ERR and exits 0.
- [ ] Lane 9. Run a C smoke program links the stub library and calls a stubbed newwin expecting ERR with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-001-lane9.snapshot`. Pass when link succeeds and the program prints ERR and exits 0.
- [ ] Lane 10. Run a C smoke program links the stub library and calls a stubbed newwin expecting ERR with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-001-lane10.snapshot`. Pass when link succeeds and the program prints ERR and exits 0.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. ReleaseSmall library size and zig build test wall time.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** None.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-002 build(options) configure surface and generated headers

**Depends on.** PR-001.
- [ ] Depends on PR-001 landed on trunk.

**Files.**
- [ ] Edit only `build.zig`, `src/gen/`, `include/` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Map the behavior changing configure axes to b.option values and generate curses.h and term.h and capability tables from Caps at build time.

**You see.**
- [ ] generated headers compile standalone and capability counts match the C generated headers.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] counts equal BOOLCOUNT and NUMCOUNT and STRCOUNT from the C build-wide headers.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run cc -fsyntax-only runs on each generated header and on a C file including curses.h and term.h together with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-002-lane1.snapshot`. Pass when both compiles exit 0.
- [ ] Lane 2. Run cc -fsyntax-only runs on each generated header and on a C file including curses.h and term.h together with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-002-lane2.snapshot`. Pass when both compiles exit 0.
- [ ] Lane 3. Run cc -fsyntax-only runs on each generated header and on a C file including curses.h and term.h together with TERM=screen under the PR-004 pty harness. Save `evidence/pr-002-lane3.snapshot`. Pass when both compiles exit 0.
- [ ] Lane 4. Run cc -fsyntax-only runs on each generated header and on a C file including curses.h and term.h together with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-002-lane4.snapshot`. Pass when both compiles exit 0.
- [ ] Lane 5. Run cc -fsyntax-only runs on each generated header and on a C file including curses.h and term.h together with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-002-lane5.snapshot`. Pass when both compiles exit 0.
- [ ] Lane 6. Run cc -fsyntax-only runs on each generated header and on a C file including curses.h and term.h together with TERM=linux under the PR-004 pty harness. Save `evidence/pr-002-lane6.snapshot`. Pass when both compiles exit 0.
- [ ] Lane 7. Run cc -fsyntax-only runs on each generated header and on a C file including curses.h and term.h together with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-002-lane7.snapshot`. Pass when both compiles exit 0.
- [ ] Lane 8. Run cc -fsyntax-only runs on each generated header and on a C file including curses.h and term.h together with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-002-lane8.snapshot`. Pass when both compiles exit 0.
- [ ] Lane 9. Run cc -fsyntax-only runs on each generated header and on a C file including curses.h and term.h together with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-002-lane9.snapshot`. Pass when both compiles exit 0.
- [ ] Lane 10. Run cc -fsyntax-only runs on each generated header and on a C file including curses.h and term.h together with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-002-lane10.snapshot`. Pass when both compiles exit 0.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. header generation wall time.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** None.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-003 build(cabi) C shim skeleton install layout and symbol diff gate

**Depends on.** PR-001 and PR-002.
- [ ] Depends on PR-001 and PR-002 landed on trunk.

**Files.**
- [ ] Edit only `src/cabi.zig`, `build.zig`, `misc/gen-pkgconfig.in`, `misc/ncurses-config.in` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Export stub ERR functions for the full measured symbol list and install libncursesw.6 with symlinks and headers and pkgconfig files and ncursesw6-config.

**You see.**
- [ ] a C program links with -lncursesw and the symbol diff lists every stub symbol by name.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the symbol diff against the measured 780 symbol Homebrew baseline shows zero unexpected symbols.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run stage an install into a temp prefix then compile and run the C smoke program against the staged prefix with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-003-lane1.snapshot`. Pass when the smoke program exits 0 and the nm diff has no unexpected names.
- [ ] Lane 2. Run stage an install into a temp prefix then compile and run the C smoke program against the staged prefix with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-003-lane2.snapshot`. Pass when the smoke program exits 0 and the nm diff has no unexpected names.
- [ ] Lane 3. Run stage an install into a temp prefix then compile and run the C smoke program against the staged prefix with TERM=screen under the PR-004 pty harness. Save `evidence/pr-003-lane3.snapshot`. Pass when the smoke program exits 0 and the nm diff has no unexpected names.
- [ ] Lane 4. Run stage an install into a temp prefix then compile and run the C smoke program against the staged prefix with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-003-lane4.snapshot`. Pass when the smoke program exits 0 and the nm diff has no unexpected names.
- [ ] Lane 5. Run stage an install into a temp prefix then compile and run the C smoke program against the staged prefix with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-003-lane5.snapshot`. Pass when the smoke program exits 0 and the nm diff has no unexpected names.
- [ ] Lane 6. Run stage an install into a temp prefix then compile and run the C smoke program against the staged prefix with TERM=linux under the PR-004 pty harness. Save `evidence/pr-003-lane6.snapshot`. Pass when the smoke program exits 0 and the nm diff has no unexpected names.
- [ ] Lane 7. Run stage an install into a temp prefix then compile and run the C smoke program against the staged prefix with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-003-lane7.snapshot`. Pass when the smoke program exits 0 and the nm diff has no unexpected names.
- [ ] Lane 8. Run stage an install into a temp prefix then compile and run the C smoke program against the staged prefix with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-003-lane8.snapshot`. Pass when the smoke program exits 0 and the nm diff has no unexpected names.
- [ ] Lane 9. Run stage an install into a temp prefix then compile and run the C smoke program against the staged prefix with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-003-lane9.snapshot`. Pass when the smoke program exits 0 and the nm diff has no unexpected names.
- [ ] Lane 10. Run stage an install into a temp prefix then compile and run the C smoke program against the staged prefix with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-003-lane10.snapshot`. Pass when the smoke program exits 0 and the nm diff has no unexpected names.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. staged install file list diff against the upstream manifest.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** None.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-004 test(harness) pty snapshot byte capture and perf baselines

**Depends on.** PR-001 and PR-002.
- [ ] Depends on PR-001 and PR-002 landed on trunk.

**Files.**
- [ ] Edit only `test/harness.zig`, `build.zig`, `test/scenarios/` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Build the pty runner that drives a binary with scripted keys and compares final screen snapshots and raw bytes and records C baselines for scenarios S1 to S5.

**You see.**
- [ ] the harness exits 0 on a known good snapshot and exits 1 on a corrupted snapshot.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the corrupted snapshot test fails and the good snapshot test passes.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run run the C demo_panels binary under the harness and replay the captured keys with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-004-lane1.snapshot`. Pass when the replay snapshot equals the C snapshot cell for cell.
- [ ] Lane 2. Run run the C demo_panels binary under the harness and replay the captured keys with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-004-lane2.snapshot`. Pass when the replay snapshot equals the C snapshot cell for cell.
- [ ] Lane 3. Run run the C demo_panels binary under the harness and replay the captured keys with TERM=screen under the PR-004 pty harness. Save `evidence/pr-004-lane3.snapshot`. Pass when the replay snapshot equals the C snapshot cell for cell.
- [ ] Lane 4. Run run the C demo_panels binary under the harness and replay the captured keys with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-004-lane4.snapshot`. Pass when the replay snapshot equals the C snapshot cell for cell.
- [ ] Lane 5. Run run the C demo_panels binary under the harness and replay the captured keys with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-004-lane5.snapshot`. Pass when the replay snapshot equals the C snapshot cell for cell.
- [ ] Lane 6. Run run the C demo_panels binary under the harness and replay the captured keys with TERM=linux under the PR-004 pty harness. Save `evidence/pr-004-lane6.snapshot`. Pass when the replay snapshot equals the C snapshot cell for cell.
- [ ] Lane 7. Run run the C demo_panels binary under the harness and replay the captured keys with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-004-lane7.snapshot`. Pass when the replay snapshot equals the C snapshot cell for cell.
- [ ] Lane 8. Run run the C demo_panels binary under the harness and replay the captured keys with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-004-lane8.snapshot`. Pass when the replay snapshot equals the C snapshot cell for cell.
- [ ] Lane 9. Run run the C demo_panels binary under the harness and replay the captured keys with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-004-lane9.snapshot`. Pass when the replay snapshot equals the C snapshot cell for cell.
- [ ] Lane 10. Run run the C demo_panels binary under the harness and replay the captured keys with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-004-lane10.snapshot`. Pass when the replay snapshot equals the C snapshot cell for cell.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. harness replay wall time per scenario.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** None.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-005 feat(core) cell and attribute types

**Depends on.** PR-002 and PR-004.
- [ ] Depends on PR-002 and PR-004 landed on trunk.

**Files.**
- [ ] Edit only `src/core/cell.zig`, `src/core/attr.zig`, `src/cabi.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Define chtype packing and cchar_t layout with CCHARW_MAX and round trip helpers as extern structs.

**You see.**
- [ ] cell tests prove pack and unpack round trip and sizeof matches the C structs.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] pack narrow roundtrip and pair number mask tests pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run a C program including generated curses.h prints sizeof cchar_t beside the Zig test value with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-005-lane1.snapshot`. Pass when both sizes equal and both programs exit 0.
- [ ] Lane 2. Run a C program including generated curses.h prints sizeof cchar_t beside the Zig test value with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-005-lane2.snapshot`. Pass when both sizes equal and both programs exit 0.
- [ ] Lane 3. Run a C program including generated curses.h prints sizeof cchar_t beside the Zig test value with TERM=screen under the PR-004 pty harness. Save `evidence/pr-005-lane3.snapshot`. Pass when both sizes equal and both programs exit 0.
- [ ] Lane 4. Run a C program including generated curses.h prints sizeof cchar_t beside the Zig test value with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-005-lane4.snapshot`. Pass when both sizes equal and both programs exit 0.
- [ ] Lane 5. Run a C program including generated curses.h prints sizeof cchar_t beside the Zig test value with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-005-lane5.snapshot`. Pass when both sizes equal and both programs exit 0.
- [ ] Lane 6. Run a C program including generated curses.h prints sizeof cchar_t beside the Zig test value with TERM=linux under the PR-004 pty harness. Save `evidence/pr-005-lane6.snapshot`. Pass when both sizes equal and both programs exit 0.
- [ ] Lane 7. Run a C program including generated curses.h prints sizeof cchar_t beside the Zig test value with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-005-lane7.snapshot`. Pass when both sizes equal and both programs exit 0.
- [ ] Lane 8. Run a C program including generated curses.h prints sizeof cchar_t beside the Zig test value with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-005-lane8.snapshot`. Pass when both sizes equal and both programs exit 0.
- [ ] Lane 9. Run a C program including generated curses.h prints sizeof cchar_t beside the Zig test value with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-005-lane9.snapshot`. Pass when both sizes equal and both programs exit 0.
- [ ] Lane 10. Run a C program including generated curses.h prints sizeof cchar_t beside the Zig test value with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-005-lane10.snapshot`. Pass when both sizes equal and both programs exit 0.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. median chareq bench time against the C memcmp baseline.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** None.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-006 feat(core) WINDOW storage and SCREEN registry

**Depends on.** PR-005.
- [ ] Depends on PR-005 landed on trunk.

**Files.**
- [ ] Edit only `src/core/window.zig`, `src/core/line.zig`, `src/core/screen.zig`, `src/cabi.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Implement owned WINDOW with ldat rows and the SCREEN registry with newterm and delscreen teardown order and a per screen allocator.

**You see.**
- [ ] two independent screens hold text without sharing state and delscreen leaves zero leaks under the testing allocator.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the 80 by 24 blank window test and the max index not size test and the two screens independent test pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run run the test_delwin scenario minus subwindows under the pty harness with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-006-lane1.snapshot`. Pass when exit 0 and no testing allocator leaks are reported.
- [ ] Lane 2. Run run the test_delwin scenario minus subwindows under the pty harness with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-006-lane2.snapshot`. Pass when exit 0 and no testing allocator leaks are reported.
- [ ] Lane 3. Run run the test_delwin scenario minus subwindows under the pty harness with TERM=screen under the PR-004 pty harness. Save `evidence/pr-006-lane3.snapshot`. Pass when exit 0 and no testing allocator leaks are reported.
- [ ] Lane 4. Run run the test_delwin scenario minus subwindows under the pty harness with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-006-lane4.snapshot`. Pass when exit 0 and no testing allocator leaks are reported.
- [ ] Lane 5. Run run the test_delwin scenario minus subwindows under the pty harness with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-006-lane5.snapshot`. Pass when exit 0 and no testing allocator leaks are reported.
- [ ] Lane 6. Run run the test_delwin scenario minus subwindows under the pty harness with TERM=linux under the PR-004 pty harness. Save `evidence/pr-006-lane6.snapshot`. Pass when exit 0 and no testing allocator leaks are reported.
- [ ] Lane 7. Run run the test_delwin scenario minus subwindows under the pty harness with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-006-lane7.snapshot`. Pass when exit 0 and no testing allocator leaks are reported.
- [ ] Lane 8. Run run the test_delwin scenario minus subwindows under the pty harness with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-006-lane8.snapshot`. Pass when exit 0 and no testing allocator leaks are reported.
- [ ] Lane 9. Run run the test_delwin scenario minus subwindows under the pty harness with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-006-lane9.snapshot`. Pass when exit 0 and no testing allocator leaks are reported.
- [ ] Lane 10. Run run the test_delwin scenario minus subwindows under the pty harness with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-006-lane10.snapshot`. Pass when exit 0 and no testing allocator leaks are reported.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. median 80 by 24 window alloc time against the C baseline.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** None.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-007 feat(core) subwindow aliasing delwin guards touch and box

**Depends on.** PR-006.
- [ ] Depends on PR-006 landed on trunk.

**Files.**
- [ ] Edit only `src/core/window.zig`, `src/core/box.zig`, `src/cabi.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port derwin and subwin row aliasing with parent lifetime guards plus touch tracking and wborder and mvwin.

**You see.**
- [ ] child writes appear in the parent and delwin on a parent with a live child returns ERR.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the subwin aliases parent row test and the delwin parent with subwin ERR test pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run draw a box holding a subwindow under the pty and scrape the output with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-007-lane1.snapshot`. Pass when the snapshot contains the four corners and the child text.
- [ ] Lane 2. Run draw a box holding a subwindow under the pty and scrape the output with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-007-lane2.snapshot`. Pass when the snapshot contains the four corners and the child text.
- [ ] Lane 3. Run draw a box holding a subwindow under the pty and scrape the output with TERM=screen under the PR-004 pty harness. Save `evidence/pr-007-lane3.snapshot`. Pass when the snapshot contains the four corners and the child text.
- [ ] Lane 4. Run draw a box holding a subwindow under the pty and scrape the output with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-007-lane4.snapshot`. Pass when the snapshot contains the four corners and the child text.
- [ ] Lane 5. Run draw a box holding a subwindow under the pty and scrape the output with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-007-lane5.snapshot`. Pass when the snapshot contains the four corners and the child text.
- [ ] Lane 6. Run draw a box holding a subwindow under the pty and scrape the output with TERM=linux under the PR-004 pty harness. Save `evidence/pr-007-lane6.snapshot`. Pass when the snapshot contains the four corners and the child text.
- [ ] Lane 7. Run draw a box holding a subwindow under the pty and scrape the output with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-007-lane7.snapshot`. Pass when the snapshot contains the four corners and the child text.
- [ ] Lane 8. Run draw a box holding a subwindow under the pty and scrape the output with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-007-lane8.snapshot`. Pass when the snapshot contains the four corners and the child text.
- [ ] Lane 9. Run draw a box holding a subwindow under the pty and scrape the output with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-007-lane9.snapshot`. Pass when the snapshot contains the four corners and the child text.
- [ ] Lane 10. Run draw a box holding a subwindow under the pty and scrape the output with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-007-lane10.snapshot`. Pass when the snapshot contains the four corners and the child text.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. delwin unlink time in bench with no list rescan.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** Operator review required before merge.
- [ ] Operator gate. The operator watches the video capture and reads the screenshot snapshot set attached to the PR before merge.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-008 feat(render) virtual screen ops

**Depends on.** PR-005 and PR-006.
- [ ] Depends on PR-005 and PR-006 landed on trunk.

**Files.**
- [ ] Edit only `src/base/addch.zig`, `src/base/ops.zig`, `src/cabi.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port waddch and waddstr and wmove and wclear and werase and winsch and wdelch and insnstr as pure buffer edits with changed range touches.

**You see.**
- [ ] scripted sequences produce final grids equal to C golden dumps.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the wrap at edge test and erase fill test and delete char shift test pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run replay an inserts style scripted sequence through the harness with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-008-lane1.snapshot`. Pass when the final grid hash equals the C golden hash.
- [ ] Lane 2. Run replay an inserts style scripted sequence through the harness with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-008-lane2.snapshot`. Pass when the final grid hash equals the C golden hash.
- [ ] Lane 3. Run replay an inserts style scripted sequence through the harness with TERM=screen under the PR-004 pty harness. Save `evidence/pr-008-lane3.snapshot`. Pass when the final grid hash equals the C golden hash.
- [ ] Lane 4. Run replay an inserts style scripted sequence through the harness with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-008-lane4.snapshot`. Pass when the final grid hash equals the C golden hash.
- [ ] Lane 5. Run replay an inserts style scripted sequence through the harness with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-008-lane5.snapshot`. Pass when the final grid hash equals the C golden hash.
- [ ] Lane 6. Run replay an inserts style scripted sequence through the harness with TERM=linux under the PR-004 pty harness. Save `evidence/pr-008-lane6.snapshot`. Pass when the final grid hash equals the C golden hash.
- [ ] Lane 7. Run replay an inserts style scripted sequence through the harness with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-008-lane7.snapshot`. Pass when the final grid hash equals the C golden hash.
- [ ] Lane 8. Run replay an inserts style scripted sequence through the harness with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-008-lane8.snapshot`. Pass when the final grid hash equals the C golden hash.
- [ ] Lane 9. Run replay an inserts style scripted sequence through the harness with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-008-lane9.snapshot`. Pass when the final grid hash equals the C golden hash.
- [ ] Lane 10. Run replay an inserts style scripted sequence through the harness with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-008-lane10.snapshot`. Pass when the final grid hash equals the C golden hash.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. S1 one char edit and S2 full line rewrite stay at zero output bytes before doupdate.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** None.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-009 feat(render) virtual scroll and insdelln ops

**Depends on.** PR-005 and PR-006.
- [ ] Depends on PR-005 and PR-006 landed on trunk.

**Files.**
- [ ] Edit only `src/base/scroll.zig`, `src/cabi.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port scroll window memcpy with oldindex propagation and NEWINDEX fills plus winsdelln and wscrl gating on scrollok.

**You see.**
- [ ] wscrl by plus 2 and minus 2 produce grids equal to C.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the oldindex equals NEWINDEX filled lines test passes.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run replay a scroll script through the harness with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-009-lane1.snapshot`. Pass when the final grid equals the C golden grid.
- [ ] Lane 2. Run replay a scroll script through the harness with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-009-lane2.snapshot`. Pass when the final grid equals the C golden grid.
- [ ] Lane 3. Run replay a scroll script through the harness with TERM=screen under the PR-004 pty harness. Save `evidence/pr-009-lane3.snapshot`. Pass when the final grid equals the C golden grid.
- [ ] Lane 4. Run replay a scroll script through the harness with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-009-lane4.snapshot`. Pass when the final grid equals the C golden grid.
- [ ] Lane 5. Run replay a scroll script through the harness with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-009-lane5.snapshot`. Pass when the final grid equals the C golden grid.
- [ ] Lane 6. Run replay a scroll script through the harness with TERM=linux under the PR-004 pty harness. Save `evidence/pr-009-lane6.snapshot`. Pass when the final grid equals the C golden grid.
- [ ] Lane 7. Run replay a scroll script through the harness with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-009-lane7.snapshot`. Pass when the final grid equals the C golden grid.
- [ ] Lane 8. Run replay a scroll script through the harness with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-009-lane8.snapshot`. Pass when the final grid equals the C golden grid.
- [ ] Lane 9. Run replay a scroll script through the harness with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-009-lane9.snapshot`. Pass when the final grid equals the C golden grid.
- [ ] Lane 10. Run replay a scroll script through the harness with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-009-lane10.snapshot`. Pass when the final grid equals the C golden grid.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. zero output bytes before doupdate on scroll scenarios.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** None.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-010 feat(color) narrow color pairs

**Depends on.** PR-006.
- [ ] Depends on PR-006 landed on trunk.

**Files.**
- [ ] Edit only `src/core/color.zig`, `src/cabi.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port start_color with the doubling pair table and init_pair and pair_content round trip.

**You see.**
- [ ] pair_content returns the colors passed to init_pair.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the reserve pairs doubles test and the init pair rejects out of bounds test pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run run the pair_content and color_content scenarios under the harness with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-010-lane1.snapshot`. Pass when exit 0 and the printed pair values match C.
- [ ] Lane 2. Run run the pair_content and color_content scenarios under the harness with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-010-lane2.snapshot`. Pass when exit 0 and the printed pair values match C.
- [ ] Lane 3. Run run the pair_content and color_content scenarios under the harness with TERM=screen under the PR-004 pty harness. Save `evidence/pr-010-lane3.snapshot`. Pass when exit 0 and the printed pair values match C.
- [ ] Lane 4. Run run the pair_content and color_content scenarios under the harness with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-010-lane4.snapshot`. Pass when exit 0 and the printed pair values match C.
- [ ] Lane 5. Run run the pair_content and color_content scenarios under the harness with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-010-lane5.snapshot`. Pass when exit 0 and the printed pair values match C.
- [ ] Lane 6. Run run the pair_content and color_content scenarios under the harness with TERM=linux under the PR-004 pty harness. Save `evidence/pr-010-lane6.snapshot`. Pass when exit 0 and the printed pair values match C.
- [ ] Lane 7. Run run the pair_content and color_content scenarios under the harness with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-010-lane7.snapshot`. Pass when exit 0 and the printed pair values match C.
- [ ] Lane 8. Run run the pair_content and color_content scenarios under the harness with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-010-lane8.snapshot`. Pass when exit 0 and the printed pair values match C.
- [ ] Lane 9. Run run the pair_content and color_content scenarios under the harness with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-010-lane9.snapshot`. Pass when exit 0 and the printed pair values match C.
- [ ] Lane 10. Run run the pair_content and color_content scenarios under the harness with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-010-lane10.snapshot`. Pass when exit 0 and the printed pair values match C.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. growth allocation count against the log2 doubling rule in bench.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** None.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-011 feat(color) extended pairs with hash map and LRU reuse

**Depends on.** PR-010.
- [ ] Depends on PR-010 landed on trunk.

**Files.**
- [ ] Edit only `src/core/pair_alloc.zig`, `src/cabi.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Replace the tsearch index with a hash map keyed by the fg bg pair and keep LRU reuse of the oldest pair with pair 0 pinned.

**You see.**
- [ ] allocating past the limit reuses the oldest non zero pair.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the alloc dedupes test and the free reuses oldest test pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run run the demo_new_pair scenario under the harness with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-011-lane1.snapshot`. Pass when exit 0 and the reused index equals the recorded oldest index.
- [ ] Lane 2. Run run the demo_new_pair scenario under the harness with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-011-lane2.snapshot`. Pass when exit 0 and the reused index equals the recorded oldest index.
- [ ] Lane 3. Run run the demo_new_pair scenario under the harness with TERM=screen under the PR-004 pty harness. Save `evidence/pr-011-lane3.snapshot`. Pass when exit 0 and the reused index equals the recorded oldest index.
- [ ] Lane 4. Run run the demo_new_pair scenario under the harness with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-011-lane4.snapshot`. Pass when exit 0 and the reused index equals the recorded oldest index.
- [ ] Lane 5. Run run the demo_new_pair scenario under the harness with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-011-lane5.snapshot`. Pass when exit 0 and the reused index equals the recorded oldest index.
- [ ] Lane 6. Run run the demo_new_pair scenario under the harness with TERM=linux under the PR-004 pty harness. Save `evidence/pr-011-lane6.snapshot`. Pass when exit 0 and the reused index equals the recorded oldest index.
- [ ] Lane 7. Run run the demo_new_pair scenario under the harness with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-011-lane7.snapshot`. Pass when exit 0 and the reused index equals the recorded oldest index.
- [ ] Lane 8. Run run the demo_new_pair scenario under the harness with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-011-lane8.snapshot`. Pass when exit 0 and the reused index equals the recorded oldest index.
- [ ] Lane 9. Run run the demo_new_pair scenario under the harness with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-011-lane9.snapshot`. Pass when exit 0 and the reused index equals the recorded oldest index.
- [ ] Lane 10. Run run the demo_new_pair scenario under the harness with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-011-lane10.snapshot`. Pass when exit 0 and the reused index equals the recorded oldest index.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. find_pair over 10000 pairs median time against the tsearch log baseline.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** None.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-012 feat(wide) cchar conversion and mb handling

**Depends on.** PR-005 and PR-006.
- [ ] Depends on PR-005 and PR-006 landed on trunk.

**Files.**
- [ ] Edit only `src/core/cchar.zig`, `src/core/mb.zig`, `src/cabi.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port setcchar and getcchar with truncation at spacing chars and widec extension tags plus mbtowc and wctomb wrappers.

**You see.**
- [ ] five char wide strings round trip and continuation cells carry extension tags.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the setcchar truncates at spacing test and the getcchar length plus NUL test pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run run the inch_wide scenario under the harness with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-012-lane1.snapshot`. Pass when exit 0 and the wide glyph cells match C.
- [ ] Lane 2. Run run the inch_wide scenario under the harness with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-012-lane2.snapshot`. Pass when exit 0 and the wide glyph cells match C.
- [ ] Lane 3. Run run the inch_wide scenario under the harness with TERM=screen under the PR-004 pty harness. Save `evidence/pr-012-lane3.snapshot`. Pass when exit 0 and the wide glyph cells match C.
- [ ] Lane 4. Run run the inch_wide scenario under the harness with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-012-lane4.snapshot`. Pass when exit 0 and the wide glyph cells match C.
- [ ] Lane 5. Run run the inch_wide scenario under the harness with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-012-lane5.snapshot`. Pass when exit 0 and the wide glyph cells match C.
- [ ] Lane 6. Run run the inch_wide scenario under the harness with TERM=linux under the PR-004 pty harness. Save `evidence/pr-012-lane6.snapshot`. Pass when exit 0 and the wide glyph cells match C.
- [ ] Lane 7. Run run the inch_wide scenario under the harness with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-012-lane7.snapshot`. Pass when exit 0 and the wide glyph cells match C.
- [ ] Lane 8. Run run the inch_wide scenario under the harness with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-012-lane8.snapshot`. Pass when exit 0 and the wide glyph cells match C.
- [ ] Lane 9. Run run the inch_wide scenario under the harness with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-012-lane9.snapshot`. Pass when exit 0 and the wide glyph cells match C.
- [ ] Lane 10. Run run the inch_wide scenario under the harness with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-012-lane10.snapshot`. Pass when exit 0 and the wide glyph cells match C.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. median setcchar five char bench time.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** None.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-013 feat(tinfo) binary entry reader

**Depends on.** PR-002 and PR-004.
- [ ] Depends on PR-002 and PR-004 landed on trunk.

**Files.**
- [ ] Edit only `src/tinfo/read.zig`, `src/tinfo/termtype.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port the compiled entry reader for both magics with extended capabilities and trimming zero fill and no file I/O inside the parser.

**You see.**
- [ ] the system xterm entry parses to the same fields infocmp prints.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the golden parse tests for xterm and MAGIC2 and extended fixtures match infocmp output.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run parse every entry under the system terminfo tree and count failures with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-013-lane1.snapshot`. Pass when the failure count is zero.
- [ ] Lane 2. Run parse every entry under the system terminfo tree and count failures with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-013-lane2.snapshot`. Pass when the failure count is zero.
- [ ] Lane 3. Run parse every entry under the system terminfo tree and count failures with TERM=screen under the PR-004 pty harness. Save `evidence/pr-013-lane3.snapshot`. Pass when the failure count is zero.
- [ ] Lane 4. Run parse every entry under the system terminfo tree and count failures with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-013-lane4.snapshot`. Pass when the failure count is zero.
- [ ] Lane 5. Run parse every entry under the system terminfo tree and count failures with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-013-lane5.snapshot`. Pass when the failure count is zero.
- [ ] Lane 6. Run parse every entry under the system terminfo tree and count failures with TERM=linux under the PR-004 pty harness. Save `evidence/pr-013-lane6.snapshot`. Pass when the failure count is zero.
- [ ] Lane 7. Run parse every entry under the system terminfo tree and count failures with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-013-lane7.snapshot`. Pass when the failure count is zero.
- [ ] Lane 8. Run parse every entry under the system terminfo tree and count failures with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-013-lane8.snapshot`. Pass when the failure count is zero.
- [ ] Lane 9. Run parse every entry under the system terminfo tree and count failures with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-013-lane9.snapshot`. Pass when the failure count is zero.
- [ ] Lane 10. Run parse every entry under the system terminfo tree and count failures with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-013-lane10.snapshot`. Pass when the failure count is zero.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. full system tree parse wall time against C infocmp.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** None.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-014 feat(tinfo) search paths setupterm and fallback

**Depends on.** PR-006 and PR-013.
- [ ] Depends on PR-006 and PR-013 landed on trunk.

**Files.**
- [ ] Edit only `src/tinfo/db.zig`, `src/tinfo/setup.zig`, `src/gen/fallback.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port the db_iterator order over TERMINFO and HOME and TERMINFO_DIRS and compiled dirs plus name validation and quickdump decode and the compiled in fallback table.

**You see.**
- [ ] TERM unset and unknown TERM take the documented branches and fallback selects the fallback entry when disk lookup fails.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the precedence tests over temp TERMINFO and HOME trees pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run call setupterm for xterm then screen then an unknown name with a fallback list with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-014-lane1.snapshot`. Pass when capability counts match the reader output for each name.
- [ ] Lane 2. Run call setupterm for xterm then screen then an unknown name with a fallback list with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-014-lane2.snapshot`. Pass when capability counts match the reader output for each name.
- [ ] Lane 3. Run call setupterm for xterm then screen then an unknown name with a fallback list with TERM=screen under the PR-004 pty harness. Save `evidence/pr-014-lane3.snapshot`. Pass when capability counts match the reader output for each name.
- [ ] Lane 4. Run call setupterm for xterm then screen then an unknown name with a fallback list with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-014-lane4.snapshot`. Pass when capability counts match the reader output for each name.
- [ ] Lane 5. Run call setupterm for xterm then screen then an unknown name with a fallback list with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-014-lane5.snapshot`. Pass when capability counts match the reader output for each name.
- [ ] Lane 6. Run call setupterm for xterm then screen then an unknown name with a fallback list with TERM=linux under the PR-004 pty harness. Save `evidence/pr-014-lane6.snapshot`. Pass when capability counts match the reader output for each name.
- [ ] Lane 7. Run call setupterm for xterm then screen then an unknown name with a fallback list with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-014-lane7.snapshot`. Pass when capability counts match the reader output for each name.
- [ ] Lane 8. Run call setupterm for xterm then screen then an unknown name with a fallback list with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-014-lane8.snapshot`. Pass when capability counts match the reader output for each name.
- [ ] Lane 9. Run call setupterm for xterm then screen then an unknown name with a fallback list with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-014-lane9.snapshot`. Pass when capability counts match the reader output for each name.
- [ ] Lane 10. Run call setupterm for xterm then screen then an unknown name with a fallback list with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-014-lane10.snapshot`. Pass when capability counts match the reader output for each name.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. 10000 setupterm xterm lookups against the C baseline.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** None.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-015 feat(tinfo) binary entry writer

**Depends on.** PR-013.
- [ ] Depends on PR-013 landed on trunk.

**Files.**
- [ ] Edit only `src/tinfo/write.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port the entry writer with trimming rules and per entry magic selection and extended sections.

**You see.**
- [ ] Zig writer output is byte identical to system tic output for a corpus sample.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the Zig writer to system infocmp round trip test passes.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run compile a ten entry corpus into two temp dirs with the Zig writer and with system tic and diff recursively with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-015-lane1.snapshot`. Pass when the recursive diff is empty.
- [ ] Lane 2. Run compile a ten entry corpus into two temp dirs with the Zig writer and with system tic and diff recursively with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-015-lane2.snapshot`. Pass when the recursive diff is empty.
- [ ] Lane 3. Run compile a ten entry corpus into two temp dirs with the Zig writer and with system tic and diff recursively with TERM=screen under the PR-004 pty harness. Save `evidence/pr-015-lane3.snapshot`. Pass when the recursive diff is empty.
- [ ] Lane 4. Run compile a ten entry corpus into two temp dirs with the Zig writer and with system tic and diff recursively with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-015-lane4.snapshot`. Pass when the recursive diff is empty.
- [ ] Lane 5. Run compile a ten entry corpus into two temp dirs with the Zig writer and with system tic and diff recursively with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-015-lane5.snapshot`. Pass when the recursive diff is empty.
- [ ] Lane 6. Run compile a ten entry corpus into two temp dirs with the Zig writer and with system tic and diff recursively with TERM=linux under the PR-004 pty harness. Save `evidence/pr-015-lane6.snapshot`. Pass when the recursive diff is empty.
- [ ] Lane 7. Run compile a ten entry corpus into two temp dirs with the Zig writer and with system tic and diff recursively with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-015-lane7.snapshot`. Pass when the recursive diff is empty.
- [ ] Lane 8. Run compile a ten entry corpus into two temp dirs with the Zig writer and with system tic and diff recursively with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-015-lane8.snapshot`. Pass when the recursive diff is empty.
- [ ] Lane 9. Run compile a ten entry corpus into two temp dirs with the Zig writer and with system tic and diff recursively with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-015-lane9.snapshot`. Pass when the recursive diff is empty.
- [ ] Lane 10. Run compile a ten entry corpus into two temp dirs with the Zig writer and with system tic and diff recursively with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-015-lane10.snapshot`. Pass when the recursive diff is empty.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. writer wall time on the corpus against system tic.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** None.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-016 feat(tinfo) source scanner and parser

**Depends on.** PR-002 and PR-013.
- [ ] Depends on PR-002 and PR-013 landed on trunk.

**Files.**
- [ ] Edit only `src/tinfo/scan.zig`, `src/tinfo/parse.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port the terminfo source scanner and parser including use equals and tc equals resolution.

**You see.**
- [ ] misc terminfo.src parses into fields that round trip through the writer.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the field level comparison against the C tic parse for sampled entries passes.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run parse the full misc terminfo.src and count resolved entries with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-016-lane1.snapshot`. Pass when the count equals the C tic count and the unresolved list is empty.
- [ ] Lane 2. Run parse the full misc terminfo.src and count resolved entries with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-016-lane2.snapshot`. Pass when the count equals the C tic count and the unresolved list is empty.
- [ ] Lane 3. Run parse the full misc terminfo.src and count resolved entries with TERM=screen under the PR-004 pty harness. Save `evidence/pr-016-lane3.snapshot`. Pass when the count equals the C tic count and the unresolved list is empty.
- [ ] Lane 4. Run parse the full misc terminfo.src and count resolved entries with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-016-lane4.snapshot`. Pass when the count equals the C tic count and the unresolved list is empty.
- [ ] Lane 5. Run parse the full misc terminfo.src and count resolved entries with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-016-lane5.snapshot`. Pass when the count equals the C tic count and the unresolved list is empty.
- [ ] Lane 6. Run parse the full misc terminfo.src and count resolved entries with TERM=linux under the PR-004 pty harness. Save `evidence/pr-016-lane6.snapshot`. Pass when the count equals the C tic count and the unresolved list is empty.
- [ ] Lane 7. Run parse the full misc terminfo.src and count resolved entries with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-016-lane7.snapshot`. Pass when the count equals the C tic count and the unresolved list is empty.
- [ ] Lane 8. Run parse the full misc terminfo.src and count resolved entries with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-016-lane8.snapshot`. Pass when the count equals the C tic count and the unresolved list is empty.
- [ ] Lane 9. Run parse the full misc terminfo.src and count resolved entries with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-016-lane9.snapshot`. Pass when the count equals the C tic count and the unresolved list is empty.
- [ ] Lane 10. Run parse the full misc terminfo.src and count resolved entries with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-016-lane10.snapshot`. Pass when the count equals the C tic count and the unresolved list is empty.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. full source parse wall time against C tic.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** None.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-017 feat(tic) compiler CLI

**Depends on.** PR-015 and PR-016.
- [ ] Depends on PR-015 and PR-016 landed on trunk.

**Files.**
- [ ] Edit only `src/progs/tic.zig`, `src/tinfo/write.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port tic with output dir handling and verbose mode and strict checks.

**You see.**
- [ ] tic compiles the full misc terminfo.src with an empty recursive diff against system tic.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the strict check rejects a crafted bad entry.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run compile the full source to a temp dir and diff against system tic output with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-017-lane1.snapshot`. Pass when the recursive diff is empty or the infocmp normalized diff is empty with an ordering note.
- [ ] Lane 2. Run compile the full source to a temp dir and diff against system tic output with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-017-lane2.snapshot`. Pass when the recursive diff is empty or the infocmp normalized diff is empty with an ordering note.
- [ ] Lane 3. Run compile the full source to a temp dir and diff against system tic output with TERM=screen under the PR-004 pty harness. Save `evidence/pr-017-lane3.snapshot`. Pass when the recursive diff is empty or the infocmp normalized diff is empty with an ordering note.
- [ ] Lane 4. Run compile the full source to a temp dir and diff against system tic output with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-017-lane4.snapshot`. Pass when the recursive diff is empty or the infocmp normalized diff is empty with an ordering note.
- [ ] Lane 5. Run compile the full source to a temp dir and diff against system tic output with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-017-lane5.snapshot`. Pass when the recursive diff is empty or the infocmp normalized diff is empty with an ordering note.
- [ ] Lane 6. Run compile the full source to a temp dir and diff against system tic output with TERM=linux under the PR-004 pty harness. Save `evidence/pr-017-lane6.snapshot`. Pass when the recursive diff is empty or the infocmp normalized diff is empty with an ordering note.
- [ ] Lane 7. Run compile the full source to a temp dir and diff against system tic output with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-017-lane7.snapshot`. Pass when the recursive diff is empty or the infocmp normalized diff is empty with an ordering note.
- [ ] Lane 8. Run compile the full source to a temp dir and diff against system tic output with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-017-lane8.snapshot`. Pass when the recursive diff is empty or the infocmp normalized diff is empty with an ordering note.
- [ ] Lane 9. Run compile the full source to a temp dir and diff against system tic output with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-017-lane9.snapshot`. Pass when the recursive diff is empty or the infocmp normalized diff is empty with an ordering note.
- [ ] Lane 10. Run compile the full source to a temp dir and diff against system tic output with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-017-lane10.snapshot`. Pass when the recursive diff is empty or the infocmp normalized diff is empty with an ordering note.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. full compile wall time against the system tic baseline recorded in the PR.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** None.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-018 feat(tinfo) tparm tputs and tgoto runtime

**Depends on.** PR-002 and PR-014.
- [ ] Depends on PR-002 and PR-014 landed on trunk.

**Files.**
- [ ] Edit only `src/tinfo/tparm.zig`, `src/tinfo/tputs.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port parameterized string expansion with padding handling and output with delay interpretation.

**You see.**
- [ ] cup style sequences expand byte identically to C for the golden cases.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the golden escape output tests for percent format cases pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run replay the tparm corpus comparing bytes against C with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-018-lane1.snapshot`. Pass when the byte diff is empty on the corpus.
- [ ] Lane 2. Run replay the tparm corpus comparing bytes against C with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-018-lane2.snapshot`. Pass when the byte diff is empty on the corpus.
- [ ] Lane 3. Run replay the tparm corpus comparing bytes against C with TERM=screen under the PR-004 pty harness. Save `evidence/pr-018-lane3.snapshot`. Pass when the byte diff is empty on the corpus.
- [ ] Lane 4. Run replay the tparm corpus comparing bytes against C with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-018-lane4.snapshot`. Pass when the byte diff is empty on the corpus.
- [ ] Lane 5. Run replay the tparm corpus comparing bytes against C with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-018-lane5.snapshot`. Pass when the byte diff is empty on the corpus.
- [ ] Lane 6. Run replay the tparm corpus comparing bytes against C with TERM=linux under the PR-004 pty harness. Save `evidence/pr-018-lane6.snapshot`. Pass when the byte diff is empty on the corpus.
- [ ] Lane 7. Run replay the tparm corpus comparing bytes against C with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-018-lane7.snapshot`. Pass when the byte diff is empty on the corpus.
- [ ] Lane 8. Run replay the tparm corpus comparing bytes against C with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-018-lane8.snapshot`. Pass when the byte diff is empty on the corpus.
- [ ] Lane 9. Run replay the tparm corpus comparing bytes against C with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-018-lane9.snapshot`. Pass when the byte diff is empty on the corpus.
- [ ] Lane 10. Run replay the tparm corpus comparing bytes against C with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-018-lane10.snapshot`. Pass when the byte diff is empty on the corpus.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. 100000 tparm expansions median time against C.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** None.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-019 feat(captoinfo) termcap converter and hashed db drop

**Depends on.** PR-016 and PR-017.
- [ ] Depends on PR-016 and PR-017 landed on trunk.

**Files.**
- [ ] Edit only `src/progs/captoinfo.zig`, `src/tinfo/termcap_shim.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port captoinfo and keep the tgetent shim over setupterm while dropping the hashed Berkeley DB backend and termcap source parsing by never porting them.

**You see.**
- [ ] captoinfo round trips a termcap sample and filesystem DB tests stay green with TERMCAP only entries documented unsupported.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the round trip text diffs against system captoinfo pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run run system captoinfo on the same sample input with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-019-lane1.snapshot`. Pass when the normalized diff is empty.
- [ ] Lane 2. Run run system captoinfo on the same sample input with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-019-lane2.snapshot`. Pass when the normalized diff is empty.
- [ ] Lane 3. Run run system captoinfo on the same sample input with TERM=screen under the PR-004 pty harness. Save `evidence/pr-019-lane3.snapshot`. Pass when the normalized diff is empty.
- [ ] Lane 4. Run run system captoinfo on the same sample input with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-019-lane4.snapshot`. Pass when the normalized diff is empty.
- [ ] Lane 5. Run run system captoinfo on the same sample input with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-019-lane5.snapshot`. Pass when the normalized diff is empty.
- [ ] Lane 6. Run run system captoinfo on the same sample input with TERM=linux under the PR-004 pty harness. Save `evidence/pr-019-lane6.snapshot`. Pass when the normalized diff is empty.
- [ ] Lane 7. Run run system captoinfo on the same sample input with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-019-lane7.snapshot`. Pass when the normalized diff is empty.
- [ ] Lane 8. Run run system captoinfo on the same sample input with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-019-lane8.snapshot`. Pass when the normalized diff is empty.
- [ ] Lane 9. Run run system captoinfo on the same sample input with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-019-lane9.snapshot`. Pass when the normalized diff is empty.
- [ ] Lane 10. Run run system captoinfo on the same sample input with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-019-lane10.snapshot`. Pass when the normalized diff is empty.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. conversion wall time against system captoinfo.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** Operator review required before merge.
- [ ] Operator gate. The operator signs off the hashed DB and termcap source drop after reading the screenshot set and watching the video capture attached to the PR.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-020 feat(tty) termios modes raw cbreak echo and nl

**Depends on.** PR-003 and PR-006.
- [ ] Depends on PR-003 and PR-006 landed on trunk.

**Files.**
- [ ] Edit only `src/tty/termios.zig`, `src/cabi.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port raw and cbreak and noraw termios save and restore plus echo and nl flags with restore on endwin.

**You see.**
- [ ] raw mode reads a byte without Enter and restore returns termios to the original state.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the saved termios buffer round trip test passes.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run send a byte in raw mode and Ctrl C in cbreak mode under the pty and diff stty before and after with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-020-lane1.snapshot`. Pass when the byte arrives without Enter and SIGINT fires in cbreak and the termios diff is empty after exit.
- [ ] Lane 2. Run send a byte in raw mode and Ctrl C in cbreak mode under the pty and diff stty before and after with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-020-lane2.snapshot`. Pass when the byte arrives without Enter and SIGINT fires in cbreak and the termios diff is empty after exit.
- [ ] Lane 3. Run send a byte in raw mode and Ctrl C in cbreak mode under the pty and diff stty before and after with TERM=screen under the PR-004 pty harness. Save `evidence/pr-020-lane3.snapshot`. Pass when the byte arrives without Enter and SIGINT fires in cbreak and the termios diff is empty after exit.
- [ ] Lane 4. Run send a byte in raw mode and Ctrl C in cbreak mode under the pty and diff stty before and after with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-020-lane4.snapshot`. Pass when the byte arrives without Enter and SIGINT fires in cbreak and the termios diff is empty after exit.
- [ ] Lane 5. Run send a byte in raw mode and Ctrl C in cbreak mode under the pty and diff stty before and after with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-020-lane5.snapshot`. Pass when the byte arrives without Enter and SIGINT fires in cbreak and the termios diff is empty after exit.
- [ ] Lane 6. Run send a byte in raw mode and Ctrl C in cbreak mode under the pty and diff stty before and after with TERM=linux under the PR-004 pty harness. Save `evidence/pr-020-lane6.snapshot`. Pass when the byte arrives without Enter and SIGINT fires in cbreak and the termios diff is empty after exit.
- [ ] Lane 7. Run send a byte in raw mode and Ctrl C in cbreak mode under the pty and diff stty before and after with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-020-lane7.snapshot`. Pass when the byte arrives without Enter and SIGINT fires in cbreak and the termios diff is empty after exit.
- [ ] Lane 8. Run send a byte in raw mode and Ctrl C in cbreak mode under the pty and diff stty before and after with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-020-lane8.snapshot`. Pass when the byte arrives without Enter and SIGINT fires in cbreak and the termios diff is empty after exit.
- [ ] Lane 9. Run send a byte in raw mode and Ctrl C in cbreak mode under the pty and diff stty before and after with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-020-lane9.snapshot`. Pass when the byte arrives without Enter and SIGINT fires in cbreak and the termios diff is empty after exit.
- [ ] Lane 10. Run send a byte in raw mode and Ctrl C in cbreak mode under the pty and diff stty before and after with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-020-lane10.snapshot`. Pass when the byte arrives without Enter and SIGINT fires in cbreak and the termios diff is empty after exit.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. mode switch wall time in bench.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** Operator review required before merge.
- [ ] Operator gate. The operator watches the video capture and reads the screenshot snapshot set attached to the PR before merge.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-021 feat(tty) mvcur cost table and tactics

**Depends on.** PR-014 and PR-018.
- [ ] Depends on PR-014 and PR-018 landed on trunk.

**Files.**
- [ ] Edit only `src/tty/mvcur.zig`, `src/tty/cost.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port the cost table with byte length costing and tactics cup and local only.

**You see.**
- [ ] cursor moves over a coordinate matrix land exactly with bytes at or under the C baseline.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the cost integer tests equal C for xterm-256color and vt100 cap sets.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run replay the dots_mvcur move matrix through the harness with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-021-lane1.snapshot`. Pass when the final cursor is exact on every move and bytes stay at or under baseline.
- [ ] Lane 2. Run replay the dots_mvcur move matrix through the harness with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-021-lane2.snapshot`. Pass when the final cursor is exact on every move and bytes stay at or under baseline.
- [ ] Lane 3. Run replay the dots_mvcur move matrix through the harness with TERM=screen under the PR-004 pty harness. Save `evidence/pr-021-lane3.snapshot`. Pass when the final cursor is exact on every move and bytes stay at or under baseline.
- [ ] Lane 4. Run replay the dots_mvcur move matrix through the harness with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-021-lane4.snapshot`. Pass when the final cursor is exact on every move and bytes stay at or under baseline.
- [ ] Lane 5. Run replay the dots_mvcur move matrix through the harness with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-021-lane5.snapshot`. Pass when the final cursor is exact on every move and bytes stay at or under baseline.
- [ ] Lane 6. Run replay the dots_mvcur move matrix through the harness with TERM=linux under the PR-004 pty harness. Save `evidence/pr-021-lane6.snapshot`. Pass when the final cursor is exact on every move and bytes stay at or under baseline.
- [ ] Lane 7. Run replay the dots_mvcur move matrix through the harness with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-021-lane7.snapshot`. Pass when the final cursor is exact on every move and bytes stay at or under baseline.
- [ ] Lane 8. Run replay the dots_mvcur move matrix through the harness with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-021-lane8.snapshot`. Pass when the final cursor is exact on every move and bytes stay at or under baseline.
- [ ] Lane 9. Run replay the dots_mvcur move matrix through the harness with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-021-lane9.snapshot`. Pass when the final cursor is exact on every move and bytes stay at or under baseline.
- [ ] Lane 10. Run replay the dots_mvcur move matrix through the harness with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-021-lane10.snapshot`. Pass when the final cursor is exact on every move and bytes stay at or under baseline.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. S1 bytes per frame against the recorded C baseline.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** Operator review required before merge.
- [ ] Operator gate. The operator watches the video capture and reads the screenshot snapshot set attached to the PR before merge.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-022 feat(tty) vidputs attribute transitions

**Depends on.** PR-014 and PR-018.
- [ ] Depends on PR-014 and PR-018 landed on trunk.

**Files.**
- [ ] Edit only `src/tty/vidattr.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port turn on and turn off selection across sgr0 and set_a and per attribute paths with magic cookie cap gating.

**You see.**
- [ ] bold and color and alt charset toggles produce sequences equal to C.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the attribute transition table tests pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run run an attribute toggle script under the harness with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-022-lane1.snapshot`. Pass when screen attrs equal C and the byte diff is empty.
- [ ] Lane 2. Run run an attribute toggle script under the harness with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-022-lane2.snapshot`. Pass when screen attrs equal C and the byte diff is empty.
- [ ] Lane 3. Run run an attribute toggle script under the harness with TERM=screen under the PR-004 pty harness. Save `evidence/pr-022-lane3.snapshot`. Pass when screen attrs equal C and the byte diff is empty.
- [ ] Lane 4. Run run an attribute toggle script under the harness with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-022-lane4.snapshot`. Pass when screen attrs equal C and the byte diff is empty.
- [ ] Lane 5. Run run an attribute toggle script under the harness with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-022-lane5.snapshot`. Pass when screen attrs equal C and the byte diff is empty.
- [ ] Lane 6. Run run an attribute toggle script under the harness with TERM=linux under the PR-004 pty harness. Save `evidence/pr-022-lane6.snapshot`. Pass when screen attrs equal C and the byte diff is empty.
- [ ] Lane 7. Run run an attribute toggle script under the harness with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-022-lane7.snapshot`. Pass when screen attrs equal C and the byte diff is empty.
- [ ] Lane 8. Run run an attribute toggle script under the harness with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-022-lane8.snapshot`. Pass when screen attrs equal C and the byte diff is empty.
- [ ] Lane 9. Run run an attribute toggle script under the harness with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-022-lane9.snapshot`. Pass when screen attrs equal C and the byte diff is empty.
- [ ] Lane 10. Run run an attribute toggle script under the harness with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-022-lane10.snapshot`. Pass when screen attrs equal C and the byte diff is empty.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. S5 attr heavy bytes per frame at or under baseline.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** Operator review required before merge.
- [ ] Operator gate. The operator watches the video capture and reads the screenshot snapshot set attached to the PR before merge.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-023 feat(tty) doupdate TransformLine overwrite path

**Depends on.** PR-008 and PR-021 and PR-022.
- [ ] Depends on PR-008 and PR-021 and PR-022 landed on trunk.

**Files.**
- [ ] Edit only `src/tty/update.zig`, `src/tty/putchar.zig`, `src/tty/transform.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port clear and bottom handling plus per line transform with overwrite and clr_eol and clr_bol choices and final cursor placement honoring leaveok.

**You see.**
- [ ] partial line edits render the correct final grid on a vt parser replay.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the changed range marking tests pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run replay S1 and S2 through a vt parser with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-023-lane1.snapshot`. Pass when the final grid equals the C golden grid on both scenarios.
- [ ] Lane 2. Run replay S1 and S2 through a vt parser with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-023-lane2.snapshot`. Pass when the final grid equals the C golden grid on both scenarios.
- [ ] Lane 3. Run replay S1 and S2 through a vt parser with TERM=screen under the PR-004 pty harness. Save `evidence/pr-023-lane3.snapshot`. Pass when the final grid equals the C golden grid on both scenarios.
- [ ] Lane 4. Run replay S1 and S2 through a vt parser with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-023-lane4.snapshot`. Pass when the final grid equals the C golden grid on both scenarios.
- [ ] Lane 5. Run replay S1 and S2 through a vt parser with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-023-lane5.snapshot`. Pass when the final grid equals the C golden grid on both scenarios.
- [ ] Lane 6. Run replay S1 and S2 through a vt parser with TERM=linux under the PR-004 pty harness. Save `evidence/pr-023-lane6.snapshot`. Pass when the final grid equals the C golden grid on both scenarios.
- [ ] Lane 7. Run replay S1 and S2 through a vt parser with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-023-lane7.snapshot`. Pass when the final grid equals the C golden grid on both scenarios.
- [ ] Lane 8. Run replay S1 and S2 through a vt parser with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-023-lane8.snapshot`. Pass when the final grid equals the C golden grid on both scenarios.
- [ ] Lane 9. Run replay S1 and S2 through a vt parser with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-023-lane9.snapshot`. Pass when the final grid equals the C golden grid on both scenarios.
- [ ] Lane 10. Run replay S1 and S2 through a vt parser with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-023-lane10.snapshot`. Pass when the final grid equals the C golden grid on both scenarios.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. S2 bytes per frame recorded against baseline with the optimization gate deferred to PR-024.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** Operator review required before merge.
- [ ] Operator gate. The operator watches the video capture and reads the screenshot snapshot set attached to the PR before merge.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-024 feat(tty) insdel char ech and rep in transform

**Depends on.** PR-023.
- [ ] Depends on PR-023 landed on trunk.

**Files.**
- [ ] Edit only `src/tty/transform.zig`, `src/tty/insdel_char.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port InsStr and DelChar selection against span costs and ech and rep run emission.

**You see.**
- [ ] mid line insert and delete cases match C bytes exactly.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the cost choice tests for insert and delete branches pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run run mid line insert and delete plus long blank run scenarios with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-024-lane1.snapshot`. Pass when the byte diff is empty on gated cases and the final grid is equal.
- [ ] Lane 2. Run run mid line insert and delete plus long blank run scenarios with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-024-lane2.snapshot`. Pass when the byte diff is empty on gated cases and the final grid is equal.
- [ ] Lane 3. Run run mid line insert and delete plus long blank run scenarios with TERM=screen under the PR-004 pty harness. Save `evidence/pr-024-lane3.snapshot`. Pass when the byte diff is empty on gated cases and the final grid is equal.
- [ ] Lane 4. Run run mid line insert and delete plus long blank run scenarios with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-024-lane4.snapshot`. Pass when the byte diff is empty on gated cases and the final grid is equal.
- [ ] Lane 5. Run run mid line insert and delete plus long blank run scenarios with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-024-lane5.snapshot`. Pass when the byte diff is empty on gated cases and the final grid is equal.
- [ ] Lane 6. Run run mid line insert and delete plus long blank run scenarios with TERM=linux under the PR-004 pty harness. Save `evidence/pr-024-lane6.snapshot`. Pass when the byte diff is empty on gated cases and the final grid is equal.
- [ ] Lane 7. Run run mid line insert and delete plus long blank run scenarios with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-024-lane7.snapshot`. Pass when the byte diff is empty on gated cases and the final grid is equal.
- [ ] Lane 8. Run run mid line insert and delete plus long blank run scenarios with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-024-lane8.snapshot`. Pass when the byte diff is empty on gated cases and the final grid is equal.
- [ ] Lane 9. Run run mid line insert and delete plus long blank run scenarios with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-024-lane9.snapshot`. Pass when the byte diff is empty on gated cases and the final grid is equal.
- [ ] Lane 10. Run run mid line insert and delete plus long blank run scenarios with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-024-lane10.snapshot`. Pass when the byte diff is empty on gated cases and the final grid is equal.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. S1 and S2 bytes per frame at or under baseline.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** Operator review required before merge.
- [ ] Operator gate. The operator watches the video capture and reads the screenshot snapshot set attached to the PR before merge.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-025 feat(tty) clear paths and alternate screen

**Depends on.** PR-023.
- [ ] Depends on PR-023 landed on trunk.

**Files.**
- [ ] Edit only `src/tty/clear.zig`, `src/tty/screen.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port ClearScreen fallback order and alternate screen enter and exit with scroll region reset and resume forcing a full redraw.

**You see.**
- [ ] clearok plus wclear blanks and redraws and suspend then resume restores the pre suspend grid.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the fallback order selection tests pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run run start and draw and SIGTSTP and resume and draw under the pty with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-025-lane1.snapshot`. Pass when the post resume grid equals the pre suspend grid.
- [ ] Lane 2. Run run start and draw and SIGTSTP and resume and draw under the pty with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-025-lane2.snapshot`. Pass when the post resume grid equals the pre suspend grid.
- [ ] Lane 3. Run run start and draw and SIGTSTP and resume and draw under the pty with TERM=screen under the PR-004 pty harness. Save `evidence/pr-025-lane3.snapshot`. Pass when the post resume grid equals the pre suspend grid.
- [ ] Lane 4. Run run start and draw and SIGTSTP and resume and draw under the pty with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-025-lane4.snapshot`. Pass when the post resume grid equals the pre suspend grid.
- [ ] Lane 5. Run run start and draw and SIGTSTP and resume and draw under the pty with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-025-lane5.snapshot`. Pass when the post resume grid equals the pre suspend grid.
- [ ] Lane 6. Run run start and draw and SIGTSTP and resume and draw under the pty with TERM=linux under the PR-004 pty harness. Save `evidence/pr-025-lane6.snapshot`. Pass when the post resume grid equals the pre suspend grid.
- [ ] Lane 7. Run run start and draw and SIGTSTP and resume and draw under the pty with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-025-lane7.snapshot`. Pass when the post resume grid equals the pre suspend grid.
- [ ] Lane 8. Run run start and draw and SIGTSTP and resume and draw under the pty with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-025-lane8.snapshot`. Pass when the post resume grid equals the pre suspend grid.
- [ ] Lane 9. Run run start and draw and SIGTSTP and resume and draw under the pty with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-025-lane9.snapshot`. Pass when the post resume grid equals the pre suspend grid.
- [ ] Lane 10. Run run start and draw and SIGTSTP and resume and draw under the pty with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-025-lane10.snapshot`. Pass when the post resume grid equals the pre suspend grid.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. full redraw bytes after resume at or under baseline.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** Operator review required before merge.
- [ ] Operator gate. The operator watches the video capture and reads the screenshot snapshot set attached to the PR before merge.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-026 feat(tty) scroll execution and hardscroll

**Depends on.** PR-009 and PR-023.
- [ ] Depends on PR-009 and PR-023 landed on trunk.

**Files.**
- [ ] Edit only `src/tty/scrolln.zig`, `src/tty/hardscroll.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port scroll region execution with CSR preference and idl fallback plus the two pass oldindex hardscroll optimization.

**You see.**
- [ ] scroll up one over 200 framed lines matches C bytes and grid.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the hardscroll documented vectors produce exact scroll call lists.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run replay S3 and S4 through the harness with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-026-lane1.snapshot`. Pass when the final grid is equal and bytes stay at or under baseline.
- [ ] Lane 2. Run replay S3 and S4 through the harness with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-026-lane2.snapshot`. Pass when the final grid is equal and bytes stay at or under baseline.
- [ ] Lane 3. Run replay S3 and S4 through the harness with TERM=screen under the PR-004 pty harness. Save `evidence/pr-026-lane3.snapshot`. Pass when the final grid is equal and bytes stay at or under baseline.
- [ ] Lane 4. Run replay S3 and S4 through the harness with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-026-lane4.snapshot`. Pass when the final grid is equal and bytes stay at or under baseline.
- [ ] Lane 5. Run replay S3 and S4 through the harness with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-026-lane5.snapshot`. Pass when the final grid is equal and bytes stay at or under baseline.
- [ ] Lane 6. Run replay S3 and S4 through the harness with TERM=linux under the PR-004 pty harness. Save `evidence/pr-026-lane6.snapshot`. Pass when the final grid is equal and bytes stay at or under baseline.
- [ ] Lane 7. Run replay S3 and S4 through the harness with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-026-lane7.snapshot`. Pass when the final grid is equal and bytes stay at or under baseline.
- [ ] Lane 8. Run replay S3 and S4 through the harness with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-026-lane8.snapshot`. Pass when the final grid is equal and bytes stay at or under baseline.
- [ ] Lane 9. Run replay S3 and S4 through the harness with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-026-lane9.snapshot`. Pass when the final grid is equal and bytes stay at or under baseline.
- [ ] Lane 10. Run replay S3 and S4 through the harness with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-026-lane10.snapshot`. Pass when the final grid is equal and bytes stay at or under baseline.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. S3 scroll bytes per frame at or under baseline and S4 beats redraw only output.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** Operator review required before merge.
- [ ] Operator gate. The operator watches the video capture and reads the screenshot snapshot set attached to the PR before merge.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-027 feat(tty) exact match scroll optimization

**Depends on.** PR-026.
- [ ] Depends on PR-026 landed on trunk.

**Files.**
- [ ] Edit only `src/tty/hashmap.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Replace the hash heuristic with exact line match search bounded by the hardscroll fallback.

**You see.**
- [ ] duplicate heavy frames still produce correct grids with bytes never worse than the hardscroll baseline.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the duplicate line cases produce the recorded call lists.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run replay S3 and S4 with duplicate lines injected with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-027-lane1.snapshot`. Pass when the final grid is equal and bytes stay at or under the PR-026 recorded bytes.
- [ ] Lane 2. Run replay S3 and S4 with duplicate lines injected with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-027-lane2.snapshot`. Pass when the final grid is equal and bytes stay at or under the PR-026 recorded bytes.
- [ ] Lane 3. Run replay S3 and S4 with duplicate lines injected with TERM=screen under the PR-004 pty harness. Save `evidence/pr-027-lane3.snapshot`. Pass when the final grid is equal and bytes stay at or under the PR-026 recorded bytes.
- [ ] Lane 4. Run replay S3 and S4 with duplicate lines injected with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-027-lane4.snapshot`. Pass when the final grid is equal and bytes stay at or under the PR-026 recorded bytes.
- [ ] Lane 5. Run replay S3 and S4 with duplicate lines injected with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-027-lane5.snapshot`. Pass when the final grid is equal and bytes stay at or under the PR-026 recorded bytes.
- [ ] Lane 6. Run replay S3 and S4 with duplicate lines injected with TERM=linux under the PR-004 pty harness. Save `evidence/pr-027-lane6.snapshot`. Pass when the final grid is equal and bytes stay at or under the PR-026 recorded bytes.
- [ ] Lane 7. Run replay S3 and S4 with duplicate lines injected with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-027-lane7.snapshot`. Pass when the final grid is equal and bytes stay at or under the PR-026 recorded bytes.
- [ ] Lane 8. Run replay S3 and S4 with duplicate lines injected with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-027-lane8.snapshot`. Pass when the final grid is equal and bytes stay at or under the PR-026 recorded bytes.
- [ ] Lane 9. Run replay S3 and S4 with duplicate lines injected with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-027-lane9.snapshot`. Pass when the final grid is equal and bytes stay at or under the PR-026 recorded bytes.
- [ ] Lane 10. Run replay S3 and S4 with duplicate lines injected with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-027-lane10.snapshot`. Pass when the final grid is equal and bytes stay at or under the PR-026 recorded bytes.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. S3 and S4 bytes per frame against the PR-026 run.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** None.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-028 feat(input) fifo ungetch wgetch and cooked line

**Depends on.** PR-006 and PR-020.
- [ ] Depends on PR-006 and PR-020 landed on trunk.

**Files.**
- [ ] Edit only `src/input/fifo.zig`, `src/input/getch.zig`, `src/input/getstr.zig`, `src/cabi.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port the byte FIFO with pushback and the wgetch paths including the cooked mode line edit path and refresh before blocking.

**You see.**
- [ ] an ungetch byte is reread first and cooked line input returns the edited line.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the fifo wrap and peek sentinel tests pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run echo bytes and submit a cooked line under the pty with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-028-lane1.snapshot`. Pass when the readback equals the sent bytes and the line equals the edited input.
- [ ] Lane 2. Run echo bytes and submit a cooked line under the pty with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-028-lane2.snapshot`. Pass when the readback equals the sent bytes and the line equals the edited input.
- [ ] Lane 3. Run echo bytes and submit a cooked line under the pty with TERM=screen under the PR-004 pty harness. Save `evidence/pr-028-lane3.snapshot`. Pass when the readback equals the sent bytes and the line equals the edited input.
- [ ] Lane 4. Run echo bytes and submit a cooked line under the pty with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-028-lane4.snapshot`. Pass when the readback equals the sent bytes and the line equals the edited input.
- [ ] Lane 5. Run echo bytes and submit a cooked line under the pty with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-028-lane5.snapshot`. Pass when the readback equals the sent bytes and the line equals the edited input.
- [ ] Lane 6. Run echo bytes and submit a cooked line under the pty with TERM=linux under the PR-004 pty harness. Save `evidence/pr-028-lane6.snapshot`. Pass when the readback equals the sent bytes and the line equals the edited input.
- [ ] Lane 7. Run echo bytes and submit a cooked line under the pty with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-028-lane7.snapshot`. Pass when the readback equals the sent bytes and the line equals the edited input.
- [ ] Lane 8. Run echo bytes and submit a cooked line under the pty with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-028-lane8.snapshot`. Pass when the readback equals the sent bytes and the line equals the edited input.
- [ ] Lane 9. Run echo bytes and submit a cooked line under the pty with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-028-lane9.snapshot`. Pass when the readback equals the sent bytes and the line equals the edited input.
- [ ] Lane 10. Run echo bytes and submit a cooked line under the pty with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-028-lane10.snapshot`. Pass when the readback equals the sent bytes and the line equals the edited input.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. 100000 ungetch and getch pairs in bench against the 50 ms bound.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** Operator review required before merge.
- [ ] Operator gate. The operator watches the video capture and reads the screenshot snapshot set attached to the PR before merge.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-029 feat(input) timeouts nodelay wtimeout halfdelay notimeout

**Depends on.** PR-028.
- [ ] Depends on PR-028 landed on trunk.

**Files.**
- [ ] Edit only `src/input/getch.zig`, `src/input/options.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port per window delay state and the timed wait branch with halfdelay ticks.

**You see.**
- [ ] wtimeout 100 returns ERR inside the bound and nodelay returns ERR immediately.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the delay state transition tests pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run run idle pty scenarios with wtimeout 100 and with nodelay windows with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-029-lane1.snapshot`. Pass when ERR arrives between 50 and 800 ms for wtimeout and under 50 ms for nodelay.
- [ ] Lane 2. Run run idle pty scenarios with wtimeout 100 and with nodelay windows with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-029-lane2.snapshot`. Pass when ERR arrives between 50 and 800 ms for wtimeout and under 50 ms for nodelay.
- [ ] Lane 3. Run run idle pty scenarios with wtimeout 100 and with nodelay windows with TERM=screen under the PR-004 pty harness. Save `evidence/pr-029-lane3.snapshot`. Pass when ERR arrives between 50 and 800 ms for wtimeout and under 50 ms for nodelay.
- [ ] Lane 4. Run run idle pty scenarios with wtimeout 100 and with nodelay windows with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-029-lane4.snapshot`. Pass when ERR arrives between 50 and 800 ms for wtimeout and under 50 ms for nodelay.
- [ ] Lane 5. Run run idle pty scenarios with wtimeout 100 and with nodelay windows with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-029-lane5.snapshot`. Pass when ERR arrives between 50 and 800 ms for wtimeout and under 50 ms for nodelay.
- [ ] Lane 6. Run run idle pty scenarios with wtimeout 100 and with nodelay windows with TERM=linux under the PR-004 pty harness. Save `evidence/pr-029-lane6.snapshot`. Pass when ERR arrives between 50 and 800 ms for wtimeout and under 50 ms for nodelay.
- [ ] Lane 7. Run run idle pty scenarios with wtimeout 100 and with nodelay windows with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-029-lane7.snapshot`. Pass when ERR arrives between 50 and 800 ms for wtimeout and under 50 ms for nodelay.
- [ ] Lane 8. Run run idle pty scenarios with wtimeout 100 and with nodelay windows with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-029-lane8.snapshot`. Pass when ERR arrives between 50 and 800 ms for wtimeout and under 50 ms for nodelay.
- [ ] Lane 9. Run run idle pty scenarios with wtimeout 100 and with nodelay windows with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-029-lane9.snapshot`. Pass when ERR arrives between 50 and 800 ms for wtimeout and under 50 ms for nodelay.
- [ ] Lane 10. Run run idle pty scenarios with wtimeout 100 and with nodelay windows with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-029-lane10.snapshot`. Pass when ERR arrives between 50 and 800 ms for wtimeout and under 50 ms for nodelay.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. timeout firing error against the requested delay in bench.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** Operator review required before merge.
- [ ] Operator gate. The operator watches the video capture and reads the screenshot snapshot set attached to the PR before merge.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-030 feat(input) keypad trie ESCDELAY and define_key

**Depends on.** PR-028 and PR-029.
- [ ] Depends on PR-028 and PR-029 landed on trunk.

**Files.**
- [ ] Edit only `src/input/tries.zig`, `src/input/keypad.zig`, `src/cabi.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port the key trie built from terminfo keys with ESCDELAY waiting and define_key mutation.

**You see.**
- [ ] ESC bracket A decodes to KEY_UP and lone ESC returns 27 after the delay.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the trie terminal node tests and the define_key tests pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run send an arrow sequence then lone ESC then a defined custom sequence under the pty with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-030-lane1.snapshot`. Pass when the decoded codes equal the expected values in order.
- [ ] Lane 2. Run send an arrow sequence then lone ESC then a defined custom sequence under the pty with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-030-lane2.snapshot`. Pass when the decoded codes equal the expected values in order.
- [ ] Lane 3. Run send an arrow sequence then lone ESC then a defined custom sequence under the pty with TERM=screen under the PR-004 pty harness. Save `evidence/pr-030-lane3.snapshot`. Pass when the decoded codes equal the expected values in order.
- [ ] Lane 4. Run send an arrow sequence then lone ESC then a defined custom sequence under the pty with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-030-lane4.snapshot`. Pass when the decoded codes equal the expected values in order.
- [ ] Lane 5. Run send an arrow sequence then lone ESC then a defined custom sequence under the pty with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-030-lane5.snapshot`. Pass when the decoded codes equal the expected values in order.
- [ ] Lane 6. Run send an arrow sequence then lone ESC then a defined custom sequence under the pty with TERM=linux under the PR-004 pty harness. Save `evidence/pr-030-lane6.snapshot`. Pass when the decoded codes equal the expected values in order.
- [ ] Lane 7. Run send an arrow sequence then lone ESC then a defined custom sequence under the pty with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-030-lane7.snapshot`. Pass when the decoded codes equal the expected values in order.
- [ ] Lane 8. Run send an arrow sequence then lone ESC then a defined custom sequence under the pty with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-030-lane8.snapshot`. Pass when the decoded codes equal the expected values in order.
- [ ] Lane 9. Run send an arrow sequence then lone ESC then a defined custom sequence under the pty with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-030-lane9.snapshot`. Pass when the decoded codes equal the expected values in order.
- [ ] Lane 10. Run send an arrow sequence then lone ESC then a defined custom sequence under the pty with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-030-lane10.snapshot`. Pass when the decoded codes equal the expected values in order.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. trie lookup median time in bench.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** Operator review required before merge.
- [ ] Operator gate. The operator watches the video capture and reads the screenshot snapshot set attached to the PR before merge.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-031 feat(resize) SIGWINCH wresize and KEY_RESIZE

**Depends on.** PR-007 and PR-028.
- [ ] Depends on PR-007 and PR-028 landed on trunk.

**Files.**
- [ ] Edit only `src/tty/sigwinch.zig`, `src/base/resize.zig`, `src/input/getch.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port flag only SIGWINCH handling with deferred resize in wgetch plus wresize and resizeterm with KEY_RESIZE pushback.

**You see.**
- [ ] resizing while blocked in wgetch returns KEY_RESIZE and applies the new size.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the sigwinch flag set test passes without a TTY.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run apply TIOCSWINSZ plus SIGWINCH under the pty while blocked in wgetch with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-031-lane1.snapshot`. Pass when KEY_RESIZE is delivered and the new size is applied with no allocation inside the handler by inspection.
- [ ] Lane 2. Run apply TIOCSWINSZ plus SIGWINCH under the pty while blocked in wgetch with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-031-lane2.snapshot`. Pass when KEY_RESIZE is delivered and the new size is applied with no allocation inside the handler by inspection.
- [ ] Lane 3. Run apply TIOCSWINSZ plus SIGWINCH under the pty while blocked in wgetch with TERM=screen under the PR-004 pty harness. Save `evidence/pr-031-lane3.snapshot`. Pass when KEY_RESIZE is delivered and the new size is applied with no allocation inside the handler by inspection.
- [ ] Lane 4. Run apply TIOCSWINSZ plus SIGWINCH under the pty while blocked in wgetch with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-031-lane4.snapshot`. Pass when KEY_RESIZE is delivered and the new size is applied with no allocation inside the handler by inspection.
- [ ] Lane 5. Run apply TIOCSWINSZ plus SIGWINCH under the pty while blocked in wgetch with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-031-lane5.snapshot`. Pass when KEY_RESIZE is delivered and the new size is applied with no allocation inside the handler by inspection.
- [ ] Lane 6. Run apply TIOCSWINSZ plus SIGWINCH under the pty while blocked in wgetch with TERM=linux under the PR-004 pty harness. Save `evidence/pr-031-lane6.snapshot`. Pass when KEY_RESIZE is delivered and the new size is applied with no allocation inside the handler by inspection.
- [ ] Lane 7. Run apply TIOCSWINSZ plus SIGWINCH under the pty while blocked in wgetch with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-031-lane7.snapshot`. Pass when KEY_RESIZE is delivered and the new size is applied with no allocation inside the handler by inspection.
- [ ] Lane 8. Run apply TIOCSWINSZ plus SIGWINCH under the pty while blocked in wgetch with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-031-lane8.snapshot`. Pass when KEY_RESIZE is delivered and the new size is applied with no allocation inside the handler by inspection.
- [ ] Lane 9. Run apply TIOCSWINSZ plus SIGWINCH under the pty while blocked in wgetch with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-031-lane9.snapshot`. Pass when KEY_RESIZE is delivered and the new size is applied with no allocation inside the handler by inspection.
- [ ] Lane 10. Run apply TIOCSWINSZ plus SIGWINCH under the pty while blocked in wgetch with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-031-lane10.snapshot`. Pass when KEY_RESIZE is delivered and the new size is applied with no allocation inside the handler by inspection.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. resize handling wall time in bench.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** Operator review required before merge.
- [ ] Operator gate. The operator watches the video capture and reads the screenshot snapshot set attached to the PR before merge.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-032 feat(pad) pads and prefresh

**Depends on.** PR-007 and PR-023.
- [ ] Depends on PR-007 and PR-023 landed on trunk.

**Files.**
- [ ] Edit only `src/base/pad.zig`, `src/cabi.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port newpad and subpad and prefresh and pnoutrefresh and pechochar with viewport clipping.

**You see.**
- [ ] an oversized pad viewport shows the expected slice.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the subpad requires pad test and the pnoutrefresh requires pad test pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run scroll an oversized pad under the pty with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-032-lane1.snapshot`. Pass when the scraped slice equals the expected rows.
- [ ] Lane 2. Run scroll an oversized pad under the pty with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-032-lane2.snapshot`. Pass when the scraped slice equals the expected rows.
- [ ] Lane 3. Run scroll an oversized pad under the pty with TERM=screen under the PR-004 pty harness. Save `evidence/pr-032-lane3.snapshot`. Pass when the scraped slice equals the expected rows.
- [ ] Lane 4. Run scroll an oversized pad under the pty with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-032-lane4.snapshot`. Pass when the scraped slice equals the expected rows.
- [ ] Lane 5. Run scroll an oversized pad under the pty with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-032-lane5.snapshot`. Pass when the scraped slice equals the expected rows.
- [ ] Lane 6. Run scroll an oversized pad under the pty with TERM=linux under the PR-004 pty harness. Save `evidence/pr-032-lane6.snapshot`. Pass when the scraped slice equals the expected rows.
- [ ] Lane 7. Run scroll an oversized pad under the pty with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-032-lane7.snapshot`. Pass when the scraped slice equals the expected rows.
- [ ] Lane 8. Run scroll an oversized pad under the pty with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-032-lane8.snapshot`. Pass when the scraped slice equals the expected rows.
- [ ] Lane 9. Run scroll an oversized pad under the pty with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-032-lane9.snapshot`. Pass when the scraped slice equals the expected rows.
- [ ] Lane 10. Run scroll an oversized pad under the pty with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-032-lane10.snapshot`. Pass when the scraped slice equals the expected rows.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. prefresh copy wall time for a 200 by 500 pad in bench.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** Operator review required before merge.
- [ ] Operator gate. The operator watches the video capture and reads the screenshot snapshot set attached to the PR before merge.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-033 feat(mouse) X10 and SGR1006 core

**Depends on.** PR-030.
- [ ] Depends on PR-030 landed on trunk.

**Files.**
- [ ] Edit only `src/input/mouse.zig`, `src/cabi.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port X10 and SGR1006 decode through the unified input queue and mousemask and getmouse and ungetmouse.

**You see.**
- [ ] injected X10 and SGR sequences return KEY_MOUSE with correct coordinates.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the decode coordinate and modifier tests pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run inject both sequence forms under the pty with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-033-lane1.snapshot`. Pass when getmouse x and y and bstate match the expected values.
- [ ] Lane 2. Run inject both sequence forms under the pty with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-033-lane2.snapshot`. Pass when getmouse x and y and bstate match the expected values.
- [ ] Lane 3. Run inject both sequence forms under the pty with TERM=screen under the PR-004 pty harness. Save `evidence/pr-033-lane3.snapshot`. Pass when getmouse x and y and bstate match the expected values.
- [ ] Lane 4. Run inject both sequence forms under the pty with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-033-lane4.snapshot`. Pass when getmouse x and y and bstate match the expected values.
- [ ] Lane 5. Run inject both sequence forms under the pty with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-033-lane5.snapshot`. Pass when getmouse x and y and bstate match the expected values.
- [ ] Lane 6. Run inject both sequence forms under the pty with TERM=linux under the PR-004 pty harness. Save `evidence/pr-033-lane6.snapshot`. Pass when getmouse x and y and bstate match the expected values.
- [ ] Lane 7. Run inject both sequence forms under the pty with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-033-lane7.snapshot`. Pass when getmouse x and y and bstate match the expected values.
- [ ] Lane 8. Run inject both sequence forms under the pty with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-033-lane8.snapshot`. Pass when getmouse x and y and bstate match the expected values.
- [ ] Lane 9. Run inject both sequence forms under the pty with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-033-lane9.snapshot`. Pass when getmouse x and y and bstate match the expected values.
- [ ] Lane 10. Run inject both sequence forms under the pty with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-033-lane10.snapshot`. Pass when getmouse x and y and bstate match the expected values.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. decode wall time per event in bench.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** Operator review required before merge.
- [ ] Operator gate. The operator confirms the unified queue choice over bug for bug fd bypass after reading the screenshot set and watching the video capture attached to the PR.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-034 feat(mouse) gestures wheel and transforms

**Depends on.** PR-033.
- [ ] Depends on PR-033 landed on trunk.

**Files.**
- [ ] Edit only `src/input/mouse.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port press release click collapse with double and triple timing plus wheel handling and wenclose and wmouse_trafo.

**You see.**
- [ ] press plus release inside the interval reports CLICKED and double click reports twice clicked.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the gesture run accumulation tests pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run inject timed press release pairs under the pty with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-034-lane1.snapshot`. Pass when the gesture flags match the expected sequence.
- [ ] Lane 2. Run inject timed press release pairs under the pty with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-034-lane2.snapshot`. Pass when the gesture flags match the expected sequence.
- [ ] Lane 3. Run inject timed press release pairs under the pty with TERM=screen under the PR-004 pty harness. Save `evidence/pr-034-lane3.snapshot`. Pass when the gesture flags match the expected sequence.
- [ ] Lane 4. Run inject timed press release pairs under the pty with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-034-lane4.snapshot`. Pass when the gesture flags match the expected sequence.
- [ ] Lane 5. Run inject timed press release pairs under the pty with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-034-lane5.snapshot`. Pass when the gesture flags match the expected sequence.
- [ ] Lane 6. Run inject timed press release pairs under the pty with TERM=linux under the PR-004 pty harness. Save `evidence/pr-034-lane6.snapshot`. Pass when the gesture flags match the expected sequence.
- [ ] Lane 7. Run inject timed press release pairs under the pty with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-034-lane7.snapshot`. Pass when the gesture flags match the expected sequence.
- [ ] Lane 8. Run inject timed press release pairs under the pty with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-034-lane8.snapshot`. Pass when the gesture flags match the expected sequence.
- [ ] Lane 9. Run inject timed press release pairs under the pty with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-034-lane9.snapshot`. Pass when the gesture flags match the expected sequence.
- [ ] Lane 10. Run inject timed press release pairs under the pty with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-034-lane10.snapshot`. Pass when the gesture flags match the expected sequence.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. gesture classification wall time in bench.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** Operator review required before merge.
- [ ] Operator gate. The operator watches the video capture and reads the screenshot snapshot set attached to the PR before merge.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-035 feat(wide) wide and combining output path

**Depends on.** PR-012 and PR-023.
- [ ] Depends on PR-012 and PR-023 landed on trunk.

**Files.**
- [ ] Edit only `src/tty/putchar.zig`, `src/base/addch.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port wide and combining cell emission with ACS translation at line edges.

**You see.**
- [ ] CJK and combining scripts render grids equal to C.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the wide char at last column tests pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run run a CJK plus combining scenario under the harness with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-035-lane1.snapshot`. Pass when the final grid equals the C golden grid.
- [ ] Lane 2. Run run a CJK plus combining scenario under the harness with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-035-lane2.snapshot`. Pass when the final grid equals the C golden grid.
- [ ] Lane 3. Run run a CJK plus combining scenario under the harness with TERM=screen under the PR-004 pty harness. Save `evidence/pr-035-lane3.snapshot`. Pass when the final grid equals the C golden grid.
- [ ] Lane 4. Run run a CJK plus combining scenario under the harness with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-035-lane4.snapshot`. Pass when the final grid equals the C golden grid.
- [ ] Lane 5. Run run a CJK plus combining scenario under the harness with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-035-lane5.snapshot`. Pass when the final grid equals the C golden grid.
- [ ] Lane 6. Run run a CJK plus combining scenario under the harness with TERM=linux under the PR-004 pty harness. Save `evidence/pr-035-lane6.snapshot`. Pass when the final grid equals the C golden grid.
- [ ] Lane 7. Run run a CJK plus combining scenario under the harness with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-035-lane7.snapshot`. Pass when the final grid equals the C golden grid.
- [ ] Lane 8. Run run a CJK plus combining scenario under the harness with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-035-lane8.snapshot`. Pass when the final grid equals the C golden grid.
- [ ] Lane 9. Run run a CJK plus combining scenario under the harness with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-035-lane9.snapshot`. Pass when the final grid equals the C golden grid.
- [ ] Lane 10. Run run a CJK plus combining scenario under the harness with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-035-lane10.snapshot`. Pass when the final grid equals the C golden grid.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. S2 wide bytes per frame at or under baseline.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** Operator review required before merge.
- [ ] Operator gate. The operator watches the video capture and reads the screenshot snapshot set attached to the PR before merge.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-036 feat(panel) lifecycle and rendering

**Depends on.** PR-003 and PR-007 and PR-023.
- [ ] Depends on PR-003 and PR-007 and PR-023 landed on trunk.

**Files.**
- [ ] Edit only `src/panel.zig`, `include/panel.h`, `src/cabi.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port the panel stack with hide and show and move and replace and update and the SCREEN hook.

**You see.**
- [ ] panels render in stack order and overlapping updates match C cell for cell.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the panel above and below chain after hide and show tests pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run run the demo_panels overlap scenario under the harness with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-036-lane1.snapshot`. Pass when the snapshot equals the C demo snapshot.
- [ ] Lane 2. Run run the demo_panels overlap scenario under the harness with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-036-lane2.snapshot`. Pass when the snapshot equals the C demo snapshot.
- [ ] Lane 3. Run run the demo_panels overlap scenario under the harness with TERM=screen under the PR-004 pty harness. Save `evidence/pr-036-lane3.snapshot`. Pass when the snapshot equals the C demo snapshot.
- [ ] Lane 4. Run run the demo_panels overlap scenario under the harness with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-036-lane4.snapshot`. Pass when the snapshot equals the C demo snapshot.
- [ ] Lane 5. Run run the demo_panels overlap scenario under the harness with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-036-lane5.snapshot`. Pass when the snapshot equals the C demo snapshot.
- [ ] Lane 6. Run run the demo_panels overlap scenario under the harness with TERM=linux under the PR-004 pty harness. Save `evidence/pr-036-lane6.snapshot`. Pass when the snapshot equals the C demo snapshot.
- [ ] Lane 7. Run run the demo_panels overlap scenario under the harness with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-036-lane7.snapshot`. Pass when the snapshot equals the C demo snapshot.
- [ ] Lane 8. Run run the demo_panels overlap scenario under the harness with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-036-lane8.snapshot`. Pass when the snapshot equals the C demo snapshot.
- [ ] Lane 9. Run run the demo_panels overlap scenario under the harness with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-036-lane9.snapshot`. Pass when the snapshot equals the C demo snapshot.
- [ ] Lane 10. Run run the demo_panels overlap scenario under the harness with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-036-lane10.snapshot`. Pass when the snapshot equals the C demo snapshot.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. update_panels wall time in bench.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** Operator review required before merge.
- [ ] Operator gate. The operator watches the video capture and reads the screenshot snapshot set attached to the PR before merge.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-037 feat(menu) items options driver and posting

**Depends on.** PR-003 and PR-007 and PR-023.
- [ ] Depends on PR-003 and PR-007 and PR-023 landed on trunk.

**Files.**
- [ ] Edit only `src/menu.zig`, `include/menu.h`, `src/cabi.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port MENU and ITEM with options and pattern plus post and unpost and driver and scale and spacing and format.

**You see.**
- [ ] menu_driver walks Down and Right and Toggle keys with results equal to C.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the REQ code return tests for denied and accepted requests pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run run the demo_menus key walk under the pty with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-037-lane1.snapshot`. Pass when the snapshot equals C after the key walk and scale dims equal C dims.
- [ ] Lane 2. Run run the demo_menus key walk under the pty with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-037-lane2.snapshot`. Pass when the snapshot equals C after the key walk and scale dims equal C dims.
- [ ] Lane 3. Run run the demo_menus key walk under the pty with TERM=screen under the PR-004 pty harness. Save `evidence/pr-037-lane3.snapshot`. Pass when the snapshot equals C after the key walk and scale dims equal C dims.
- [ ] Lane 4. Run run the demo_menus key walk under the pty with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-037-lane4.snapshot`. Pass when the snapshot equals C after the key walk and scale dims equal C dims.
- [ ] Lane 5. Run run the demo_menus key walk under the pty with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-037-lane5.snapshot`. Pass when the snapshot equals C after the key walk and scale dims equal C dims.
- [ ] Lane 6. Run run the demo_menus key walk under the pty with TERM=linux under the PR-004 pty harness. Save `evidence/pr-037-lane6.snapshot`. Pass when the snapshot equals C after the key walk and scale dims equal C dims.
- [ ] Lane 7. Run run the demo_menus key walk under the pty with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-037-lane7.snapshot`. Pass when the snapshot equals C after the key walk and scale dims equal C dims.
- [ ] Lane 8. Run run the demo_menus key walk under the pty with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-037-lane8.snapshot`. Pass when the snapshot equals C after the key walk and scale dims equal C dims.
- [ ] Lane 9. Run run the demo_menus key walk under the pty with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-037-lane9.snapshot`. Pass when the snapshot equals C after the key walk and scale dims equal C dims.
- [ ] Lane 10. Run run the demo_menus key walk under the pty with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-037-lane10.snapshot`. Pass when the snapshot equals C after the key walk and scale dims equal C dims.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. driver walk wall time in bench.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** Operator review required before merge.
- [ ] Operator gate. The operator watches the video capture and reads the screenshot snapshot set attached to the PR before merge.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-038 feat(form) lifecycle and scalar field types

**Depends on.** PR-003 and PR-007 and PR-023.
- [ ] Depends on PR-003 and PR-007 and PR-023 landed on trunk.

**Files.**
- [ ] Edit only `src/form.zig`, `src/form/fields.zig`, `include/form.h`, `src/cabi.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port FIELD and FORM lifecycle plus alpha and alnum and int and num and ipv4 field types.

**You see.**
- [ ] the dup_field and move_field scenarios match C buffer behavior.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the accept reject tables per scalar type pass against transcribed C cases.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run run a demo_forms scalar typing scenario under the pty with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-038-lane1.snapshot`. Pass when the field buffers equal the C buffers.
- [ ] Lane 2. Run run a demo_forms scalar typing scenario under the pty with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-038-lane2.snapshot`. Pass when the field buffers equal the C buffers.
- [ ] Lane 3. Run run a demo_forms scalar typing scenario under the pty with TERM=screen under the PR-004 pty harness. Save `evidence/pr-038-lane3.snapshot`. Pass when the field buffers equal the C buffers.
- [ ] Lane 4. Run run a demo_forms scalar typing scenario under the pty with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-038-lane4.snapshot`. Pass when the field buffers equal the C buffers.
- [ ] Lane 5. Run run a demo_forms scalar typing scenario under the pty with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-038-lane5.snapshot`. Pass when the field buffers equal the C buffers.
- [ ] Lane 6. Run run a demo_forms scalar typing scenario under the pty with TERM=linux under the PR-004 pty harness. Save `evidence/pr-038-lane6.snapshot`. Pass when the field buffers equal the C buffers.
- [ ] Lane 7. Run run a demo_forms scalar typing scenario under the pty with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-038-lane7.snapshot`. Pass when the field buffers equal the C buffers.
- [ ] Lane 8. Run run a demo_forms scalar typing scenario under the pty with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-038-lane8.snapshot`. Pass when the field buffers equal the C buffers.
- [ ] Lane 9. Run run a demo_forms scalar typing scenario under the pty with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-038-lane9.snapshot`. Pass when the field buffers equal the C buffers.
- [ ] Lane 10. Run run a demo_forms scalar typing scenario under the pty with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-038-lane10.snapshot`. Pass when the field buffers equal the C buffers.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. validation wall time per keystroke in bench.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** Operator review required before merge.
- [ ] Operator gate. The operator watches the video capture and reads the screenshot snapshot set attached to the PR before merge.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-039 feat(form) enum generic and regexp field types

**Depends on.** PR-038.
- [ ] Depends on PR-038 landed on trunk.

**Files.**
- [ ] Edit only `src/form/types_enum.zig`, `src/form/types_regex.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port enum and generic types and add the regexp type behind the engine decision recorded at this gate.

**You see.**
- [ ] choice lists cycle as in C and regexp validation matches the corpus or returns the documented stub error.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the enum choice tests and the generic validation tests pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run run the demo_forms type cycling scenario under the pty with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-039-lane1.snapshot`. Pass when the snapshot equals C for enum cycling and the regexp corpus matches the decision branch.
- [ ] Lane 2. Run run the demo_forms type cycling scenario under the pty with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-039-lane2.snapshot`. Pass when the snapshot equals C for enum cycling and the regexp corpus matches the decision branch.
- [ ] Lane 3. Run run the demo_forms type cycling scenario under the pty with TERM=screen under the PR-004 pty harness. Save `evidence/pr-039-lane3.snapshot`. Pass when the snapshot equals C for enum cycling and the regexp corpus matches the decision branch.
- [ ] Lane 4. Run run the demo_forms type cycling scenario under the pty with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-039-lane4.snapshot`. Pass when the snapshot equals C for enum cycling and the regexp corpus matches the decision branch.
- [ ] Lane 5. Run run the demo_forms type cycling scenario under the pty with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-039-lane5.snapshot`. Pass when the snapshot equals C for enum cycling and the regexp corpus matches the decision branch.
- [ ] Lane 6. Run run the demo_forms type cycling scenario under the pty with TERM=linux under the PR-004 pty harness. Save `evidence/pr-039-lane6.snapshot`. Pass when the snapshot equals C for enum cycling and the regexp corpus matches the decision branch.
- [ ] Lane 7. Run run the demo_forms type cycling scenario under the pty with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-039-lane7.snapshot`. Pass when the snapshot equals C for enum cycling and the regexp corpus matches the decision branch.
- [ ] Lane 8. Run run the demo_forms type cycling scenario under the pty with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-039-lane8.snapshot`. Pass when the snapshot equals C for enum cycling and the regexp corpus matches the decision branch.
- [ ] Lane 9. Run run the demo_forms type cycling scenario under the pty with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-039-lane9.snapshot`. Pass when the snapshot equals C for enum cycling and the regexp corpus matches the decision branch.
- [ ] Lane 10. Run run the demo_forms type cycling scenario under the pty with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-039-lane10.snapshot`. Pass when the snapshot equals C for enum cycling and the regexp corpus matches the decision branch.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. validation wall time in bench.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** Operator review required before merge.
- [ ] Operator gate. The operator picks vendored engine or documented stub for TYPE_REGEXP after reading the screenshot set and watching the video capture attached to the PR.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-040 feat(form) narrow driver navigation and editing

**Depends on.** PR-038 and PR-039.
- [ ] Depends on PR-038 and PR-039 landed on trunk.

**Files.**
- [ ] Edit only `src/form/driver.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port the narrow form_driver navigation and editing and validation requests as one driver over the scalar and enum types.

**You see.**
- [ ] REQ_NEXT_FIELD walks match C and byte editing matches scripted C outcomes.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the navigation request tests pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run run a demo_forms key walk plus the edit_field scenario under the pty with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-040-lane1.snapshot`. Pass when cursor positions and buffers equal C.
- [ ] Lane 2. Run run a demo_forms key walk plus the edit_field scenario under the pty with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-040-lane2.snapshot`. Pass when cursor positions and buffers equal C.
- [ ] Lane 3. Run run a demo_forms key walk plus the edit_field scenario under the pty with TERM=screen under the PR-004 pty harness. Save `evidence/pr-040-lane3.snapshot`. Pass when cursor positions and buffers equal C.
- [ ] Lane 4. Run run a demo_forms key walk plus the edit_field scenario under the pty with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-040-lane4.snapshot`. Pass when cursor positions and buffers equal C.
- [ ] Lane 5. Run run a demo_forms key walk plus the edit_field scenario under the pty with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-040-lane5.snapshot`. Pass when cursor positions and buffers equal C.
- [ ] Lane 6. Run run a demo_forms key walk plus the edit_field scenario under the pty with TERM=linux under the PR-004 pty harness. Save `evidence/pr-040-lane6.snapshot`. Pass when cursor positions and buffers equal C.
- [ ] Lane 7. Run run a demo_forms key walk plus the edit_field scenario under the pty with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-040-lane7.snapshot`. Pass when cursor positions and buffers equal C.
- [ ] Lane 8. Run run a demo_forms key walk plus the edit_field scenario under the pty with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-040-lane8.snapshot`. Pass when cursor positions and buffers equal C.
- [ ] Lane 9. Run run a demo_forms key walk plus the edit_field scenario under the pty with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-040-lane9.snapshot`. Pass when cursor positions and buffers equal C.
- [ ] Lane 10. Run run a demo_forms key walk plus the edit_field scenario under the pty with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-040-lane10.snapshot`. Pass when cursor positions and buffers equal C.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. driver keystroke wall time in bench.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** Operator review required before merge.
- [ ] Operator gate. The operator watches the video capture and reads the screenshot snapshot set attached to the PR before merge.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-041 feat(form) wide driver

**Depends on.** PR-040 and PR-012.
- [ ] Depends on PR-040 and PR-012 landed on trunk.

**Files.**
- [ ] Edit only `src/form/driver_w.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port form_driver_w by reusing the narrow implementation with wide input and output.

**You see.**
- [ ] the wide insert and delete scenario matches C.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the wide edit buffer tests pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run run the form_driver_w ported scenario under the pty with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-041-lane1.snapshot`. Pass when the snapshot equals C.
- [ ] Lane 2. Run run the form_driver_w ported scenario under the pty with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-041-lane2.snapshot`. Pass when the snapshot equals C.
- [ ] Lane 3. Run run the form_driver_w ported scenario under the pty with TERM=screen under the PR-004 pty harness. Save `evidence/pr-041-lane3.snapshot`. Pass when the snapshot equals C.
- [ ] Lane 4. Run run the form_driver_w ported scenario under the pty with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-041-lane4.snapshot`. Pass when the snapshot equals C.
- [ ] Lane 5. Run run the form_driver_w ported scenario under the pty with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-041-lane5.snapshot`. Pass when the snapshot equals C.
- [ ] Lane 6. Run run the form_driver_w ported scenario under the pty with TERM=linux under the PR-004 pty harness. Save `evidence/pr-041-lane6.snapshot`. Pass when the snapshot equals C.
- [ ] Lane 7. Run run the form_driver_w ported scenario under the pty with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-041-lane7.snapshot`. Pass when the snapshot equals C.
- [ ] Lane 8. Run run the form_driver_w ported scenario under the pty with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-041-lane8.snapshot`. Pass when the snapshot equals C.
- [ ] Lane 9. Run run the form_driver_w ported scenario under the pty with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-041-lane9.snapshot`. Pass when the snapshot equals C.
- [ ] Lane 10. Run run the form_driver_w ported scenario under the pty with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-041-lane10.snapshot`. Pass when the snapshot equals C.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. wide driver keystroke wall time in bench.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** Operator review required before merge.
- [ ] Operator gate. The operator watches the video capture and reads the screenshot snapshot set attached to the PR before merge.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-042 feat(progs) toe clear and tabs

**Depends on.** PR-014 and PR-020.
- [ ] Depends on PR-014 and PR-020 landed on trunk.

**Files.**
- [ ] Edit only `src/progs/toe.zig`, `src/progs/clear.zig`, `src/progs/tabs.zig`, `src/progs/tty_settings.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port toe and clear and tabs as native Zig executables over the terminfo reader and the termios helpers.

**You see.**
- [ ] toe lists the same names as system toe and clear and tabs bytes match C.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the entry name listing compares as sets against system toe.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run run TERM=xterm toe plus clear and tabs byte capture under the pty with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-042-lane1.snapshot`. Pass when the name sets are equal and the stdout byte diffs are empty.
- [ ] Lane 2. Run run TERM=xterm toe plus clear and tabs byte capture under the pty with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-042-lane2.snapshot`. Pass when the name sets are equal and the stdout byte diffs are empty.
- [ ] Lane 3. Run run TERM=xterm toe plus clear and tabs byte capture under the pty with TERM=screen under the PR-004 pty harness. Save `evidence/pr-042-lane3.snapshot`. Pass when the name sets are equal and the stdout byte diffs are empty.
- [ ] Lane 4. Run run TERM=xterm toe plus clear and tabs byte capture under the pty with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-042-lane4.snapshot`. Pass when the name sets are equal and the stdout byte diffs are empty.
- [ ] Lane 5. Run run TERM=xterm toe plus clear and tabs byte capture under the pty with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-042-lane5.snapshot`. Pass when the name sets are equal and the stdout byte diffs are empty.
- [ ] Lane 6. Run run TERM=xterm toe plus clear and tabs byte capture under the pty with TERM=linux under the PR-004 pty harness. Save `evidence/pr-042-lane6.snapshot`. Pass when the name sets are equal and the stdout byte diffs are empty.
- [ ] Lane 7. Run run TERM=xterm toe plus clear and tabs byte capture under the pty with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-042-lane7.snapshot`. Pass when the name sets are equal and the stdout byte diffs are empty.
- [ ] Lane 8. Run run TERM=xterm toe plus clear and tabs byte capture under the pty with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-042-lane8.snapshot`. Pass when the name sets are equal and the stdout byte diffs are empty.
- [ ] Lane 9. Run run TERM=xterm toe plus clear and tabs byte capture under the pty with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-042-lane9.snapshot`. Pass when the name sets are equal and the stdout byte diffs are empty.
- [ ] Lane 10. Run run TERM=xterm toe plus clear and tabs byte capture under the pty with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-042-lane10.snapshot`. Pass when the name sets are equal and the stdout byte diffs are empty.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. toe listing wall time against system toe.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** None.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-043 feat(progs) tput

**Depends on.** PR-007 and PR-018.
- [ ] Depends on PR-007 and PR-018 landed on trunk.

**Files.**
- [ ] Edit only `src/progs/tput.zig`, `src/progs/helpers.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port tput with the tparm_type and transform and clear_cmd helpers over the runtime expansion.

**You see.**
- [ ] tput cols and cup and clear outputs are byte identical to C.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the tparm corpus checks through tput pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run run a fixed capability and param table against system tput with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-043-lane1.snapshot`. Pass when the byte diff is empty on every row.
- [ ] Lane 2. Run run a fixed capability and param table against system tput with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-043-lane2.snapshot`. Pass when the byte diff is empty on every row.
- [ ] Lane 3. Run run a fixed capability and param table against system tput with TERM=screen under the PR-004 pty harness. Save `evidence/pr-043-lane3.snapshot`. Pass when the byte diff is empty on every row.
- [ ] Lane 4. Run run a fixed capability and param table against system tput with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-043-lane4.snapshot`. Pass when the byte diff is empty on every row.
- [ ] Lane 5. Run run a fixed capability and param table against system tput with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-043-lane5.snapshot`. Pass when the byte diff is empty on every row.
- [ ] Lane 6. Run run a fixed capability and param table against system tput with TERM=linux under the PR-004 pty harness. Save `evidence/pr-043-lane6.snapshot`. Pass when the byte diff is empty on every row.
- [ ] Lane 7. Run run a fixed capability and param table against system tput with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-043-lane7.snapshot`. Pass when the byte diff is empty on every row.
- [ ] Lane 8. Run run a fixed capability and param table against system tput with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-043-lane8.snapshot`. Pass when the byte diff is empty on every row.
- [ ] Lane 9. Run run a fixed capability and param table against system tput with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-043-lane9.snapshot`. Pass when the byte diff is empty on every row.
- [ ] Lane 10. Run run a fixed capability and param table against system tput with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-043-lane10.snapshot`. Pass when the byte diff is empty on every row.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. tput invocation wall time against system tput.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** None.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-044 feat(progs) tset and reset

**Depends on.** PR-020 and PR-043.
- [ ] Depends on PR-020 and PR-043 landed on trunk.

**Files.**
- [ ] Edit only `src/progs/tset.zig`, `src/progs/reset_cmd.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port tset and reset including transform and tty_settings termios effects.

**You see.**
- [ ] stty deltas after tset match C deltas.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the reset symlink exists after install in the staged tree test.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run run tset and reset under the pty and diff stty before and after against the C binary with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-044-lane1.snapshot`. Pass when the termios deltas are identical and the reset symlink works.
- [ ] Lane 2. Run run tset and reset under the pty and diff stty before and after against the C binary with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-044-lane2.snapshot`. Pass when the termios deltas are identical and the reset symlink works.
- [ ] Lane 3. Run run tset and reset under the pty and diff stty before and after against the C binary with TERM=screen under the PR-004 pty harness. Save `evidence/pr-044-lane3.snapshot`. Pass when the termios deltas are identical and the reset symlink works.
- [ ] Lane 4. Run run tset and reset under the pty and diff stty before and after against the C binary with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-044-lane4.snapshot`. Pass when the termios deltas are identical and the reset symlink works.
- [ ] Lane 5. Run run tset and reset under the pty and diff stty before and after against the C binary with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-044-lane5.snapshot`. Pass when the termios deltas are identical and the reset symlink works.
- [ ] Lane 6. Run run tset and reset under the pty and diff stty before and after against the C binary with TERM=linux under the PR-004 pty harness. Save `evidence/pr-044-lane6.snapshot`. Pass when the termios deltas are identical and the reset symlink works.
- [ ] Lane 7. Run run tset and reset under the pty and diff stty before and after against the C binary with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-044-lane7.snapshot`. Pass when the termios deltas are identical and the reset symlink works.
- [ ] Lane 8. Run run tset and reset under the pty and diff stty before and after against the C binary with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-044-lane8.snapshot`. Pass when the termios deltas are identical and the reset symlink works.
- [ ] Lane 9. Run run tset and reset under the pty and diff stty before and after against the C binary with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-044-lane9.snapshot`. Pass when the termios deltas are identical and the reset symlink works.
- [ ] Lane 10. Run run tset and reset under the pty and diff stty before and after against the C binary with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-044-lane10.snapshot`. Pass when the termios deltas are identical and the reset symlink works.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. tset wall time in bench.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** Operator review required before merge.
- [ ] Operator gate. The operator watches the video capture and reads the screenshot snapshot set attached to the PR before merge.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-045 feat(progs) infocmp and dump_entry

**Depends on.** PR-013 and PR-017.
- [ ] Depends on PR-013 and PR-017 landed on trunk.

**Files.**
- [ ] Edit only `src/progs/infocmp.zig`, `src/progs/dump_entry.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port dump_entry once and share it between infocmp and the tic listing paths.

**You see.**
- [ ] infocmp output matches C after sorting normalization.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the sorted capability dump tests pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run run infocmp for xterm and screen and tmux-256color against system infocmp with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-045-lane1.snapshot`. Pass when the normalized diff is empty for all three names.
- [ ] Lane 2. Run run infocmp for xterm and screen and tmux-256color against system infocmp with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-045-lane2.snapshot`. Pass when the normalized diff is empty for all three names.
- [ ] Lane 3. Run run infocmp for xterm and screen and tmux-256color against system infocmp with TERM=screen under the PR-004 pty harness. Save `evidence/pr-045-lane3.snapshot`. Pass when the normalized diff is empty for all three names.
- [ ] Lane 4. Run run infocmp for xterm and screen and tmux-256color against system infocmp with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-045-lane4.snapshot`. Pass when the normalized diff is empty for all three names.
- [ ] Lane 5. Run run infocmp for xterm and screen and tmux-256color against system infocmp with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-045-lane5.snapshot`. Pass when the normalized diff is empty for all three names.
- [ ] Lane 6. Run run infocmp for xterm and screen and tmux-256color against system infocmp with TERM=linux under the PR-004 pty harness. Save `evidence/pr-045-lane6.snapshot`. Pass when the normalized diff is empty for all three names.
- [ ] Lane 7. Run run infocmp for xterm and screen and tmux-256color against system infocmp with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-045-lane7.snapshot`. Pass when the normalized diff is empty for all three names.
- [ ] Lane 8. Run run infocmp for xterm and screen and tmux-256color against system infocmp with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-045-lane8.snapshot`. Pass when the normalized diff is empty for all three names.
- [ ] Lane 9. Run run infocmp for xterm and screen and tmux-256color against system infocmp with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-045-lane9.snapshot`. Pass when the normalized diff is empty for all three names.
- [ ] Lane 10. Run run infocmp for xterm and screen and tmux-256color against system infocmp with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-045-lane10.snapshot`. Pass when the normalized diff is empty for all three names.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. infocmp wall time against system infocmp.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** None.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-046 feat(core) scrfile getwin putwin and scr dump restore

**Depends on.** PR-010 and PR-012.
- [ ] Depends on PR-010 and PR-012 landed on trunk.

**Files.**
- [ ] Edit only `src/core/scrfile.zig`, `src/cabi.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port getwin and putwin and scr_dump and scr_restore and scr_init and scr_set with the byte compatible text format required by the C shim decision.

**You see.**
- [ ] putwin then getwin round trips and dump text matches the C predicate.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the round trip dump equal tests pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run run the savescreen and dump_window scenarios under the harness with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-046-lane1.snapshot`. Pass when exit 0 and the dump text matches the predicate.
- [ ] Lane 2. Run run the savescreen and dump_window scenarios under the harness with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-046-lane2.snapshot`. Pass when exit 0 and the dump text matches the predicate.
- [ ] Lane 3. Run run the savescreen and dump_window scenarios under the harness with TERM=screen under the PR-004 pty harness. Save `evidence/pr-046-lane3.snapshot`. Pass when exit 0 and the dump text matches the predicate.
- [ ] Lane 4. Run run the savescreen and dump_window scenarios under the harness with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-046-lane4.snapshot`. Pass when exit 0 and the dump text matches the predicate.
- [ ] Lane 5. Run run the savescreen and dump_window scenarios under the harness with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-046-lane5.snapshot`. Pass when exit 0 and the dump text matches the predicate.
- [ ] Lane 6. Run run the savescreen and dump_window scenarios under the harness with TERM=linux under the PR-004 pty harness. Save `evidence/pr-046-lane6.snapshot`. Pass when exit 0 and the dump text matches the predicate.
- [ ] Lane 7. Run run the savescreen and dump_window scenarios under the harness with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-046-lane7.snapshot`. Pass when exit 0 and the dump text matches the predicate.
- [ ] Lane 8. Run run the savescreen and dump_window scenarios under the harness with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-046-lane8.snapshot`. Pass when exit 0 and the dump text matches the predicate.
- [ ] Lane 9. Run run the savescreen and dump_window scenarios under the harness with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-046-lane9.snapshot`. Pass when exit 0 and the dump text matches the predicate.
- [ ] Lane 10. Run run the savescreen and dump_window scenarios under the harness with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-046-lane10.snapshot`. Pass when exit 0 and the dump text matches the predicate.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. putwin 80 by 24 bytes per ms in bench.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** Operator review required before merge.
- [ ] Operator gate. The operator confirms the byte compatible scrfile format before merge after reading the screenshot set and watching the video capture attached to the PR.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-047 feat(core) tracing and visbuf

**Depends on.** PR-005 and PR-006.
- [ ] Depends on PR-005 and PR-006 landed on trunk.

**Files.**
- [ ] Edit only `src/core/trace.zig`, `src/core/visbuf.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Port comptime gated tracing with the runtime mask from NCURSES_TRACE and rotating visbuf buffers.

**You see.**
- [ ] NCURSES_TRACE runs log newwin and delwin calls and disabled builds emit nothing.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the disabled trace emits nothing test and the enabled trace contains newwin test pass.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run run a window scenario with NCURSES_TRACE set to 1 with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-047-lane1.snapshot`. Pass when the log contains delwin and the program exits 0.
- [ ] Lane 2. Run run a window scenario with NCURSES_TRACE set to 1 with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-047-lane2.snapshot`. Pass when the log contains delwin and the program exits 0.
- [ ] Lane 3. Run run a window scenario with NCURSES_TRACE set to 1 with TERM=screen under the PR-004 pty harness. Save `evidence/pr-047-lane3.snapshot`. Pass when the log contains delwin and the program exits 0.
- [ ] Lane 4. Run run a window scenario with NCURSES_TRACE set to 1 with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-047-lane4.snapshot`. Pass when the log contains delwin and the program exits 0.
- [ ] Lane 5. Run run a window scenario with NCURSES_TRACE set to 1 with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-047-lane5.snapshot`. Pass when the log contains delwin and the program exits 0.
- [ ] Lane 6. Run run a window scenario with NCURSES_TRACE set to 1 with TERM=linux under the PR-004 pty harness. Save `evidence/pr-047-lane6.snapshot`. Pass when the log contains delwin and the program exits 0.
- [ ] Lane 7. Run run a window scenario with NCURSES_TRACE set to 1 with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-047-lane7.snapshot`. Pass when the log contains delwin and the program exits 0.
- [ ] Lane 8. Run run a window scenario with NCURSES_TRACE set to 1 with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-047-lane8.snapshot`. Pass when the log contains delwin and the program exits 0.
- [ ] Lane 9. Run run a window scenario with NCURSES_TRACE set to 1 with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-047-lane9.snapshot`. Pass when the log contains delwin and the program exits 0.
- [ ] Lane 10. Run run a window scenario with NCURSES_TRACE set to 1 with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-047-lane10.snapshot`. Pass when the log contains delwin and the program exits 0.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. disabled path overhead under 1 percent on the window alloc bench.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** None.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## PR-048 build(packaging) staged install CI matrix and final audits

**Depends on.** PR-003 and PR-017 and PR-036 and PR-037 and PR-041 and PR-042 and PR-043 and PR-044 and PR-045.
- [ ] Depends on PR-003 and PR-017 and PR-036 and PR-037 and PR-041 and PR-042 and PR-043 and PR-044 and PR-045 landed on trunk.

**Files.**
- [ ] Edit only `build.zig`, `.github/workflows/ci.yml`, `tools/symbol_diff.zig`, `tools/size_probe.zig` plus the matching C shim exports in `src/cabi.zig` where the section says so.

**Build.**
- [ ] Add prefix and DESTDIR staged installs for libraries and headers and programs and terminfo plus the cross compile matrix and the final symbol and size audits.

**You see.**
- [ ] the staged install tree matches the upstream manifest file list and uninstall leaves nothing behind.

**Verify, unit.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] the header standalone compile checks pass for curses and panel and menu and form.

**Verify, live.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked. Ten lanes on `opencode-go/deepseek-v4.1-flash-fast` at the PR head.
- [ ] Lane 1. Run install to a temp prefix then build the C smoke program and a pty demo against the staged prefix with TERM=xterm-256color under the PR-004 pty harness. Save `evidence/pr-048-lane1.snapshot`. Pass when smoke and demo exit 0 and the symbol audit shows zero unexpected symbols and size sits at or under the 342K baseline or carries a recorded waiver.
- [ ] Lane 2. Run install to a temp prefix then build the C smoke program and a pty demo against the staged prefix with TERM=xterm under the PR-004 pty harness. Save `evidence/pr-048-lane2.snapshot`. Pass when smoke and demo exit 0 and the symbol audit shows zero unexpected symbols and size sits at or under the 342K baseline or carries a recorded waiver.
- [ ] Lane 3. Run install to a temp prefix then build the C smoke program and a pty demo against the staged prefix with TERM=screen under the PR-004 pty harness. Save `evidence/pr-048-lane3.snapshot`. Pass when smoke and demo exit 0 and the symbol audit shows zero unexpected symbols and size sits at or under the 342K baseline or carries a recorded waiver.
- [ ] Lane 4. Run install to a temp prefix then build the C smoke program and a pty demo against the staged prefix with TERM=tmux-256color under the PR-004 pty harness. Save `evidence/pr-048-lane4.snapshot`. Pass when smoke and demo exit 0 and the symbol audit shows zero unexpected symbols and size sits at or under the 342K baseline or carries a recorded waiver.
- [ ] Lane 5. Run install to a temp prefix then build the C smoke program and a pty demo against the staged prefix with TERM=vt100 under the PR-004 pty harness. Save `evidence/pr-048-lane5.snapshot`. Pass when smoke and demo exit 0 and the symbol audit shows zero unexpected symbols and size sits at or under the 342K baseline or carries a recorded waiver.
- [ ] Lane 6. Run install to a temp prefix then build the C smoke program and a pty demo against the staged prefix with TERM=linux under the PR-004 pty harness. Save `evidence/pr-048-lane6.snapshot`. Pass when smoke and demo exit 0 and the symbol audit shows zero unexpected symbols and size sits at or under the 342K baseline or carries a recorded waiver.
- [ ] Lane 7. Run install to a temp prefix then build the C smoke program and a pty demo against the staged prefix with TERM=rxvt-unicode-256color under the PR-004 pty harness. Save `evidence/pr-048-lane7.snapshot`. Pass when smoke and demo exit 0 and the symbol audit shows zero unexpected symbols and size sits at or under the 342K baseline or carries a recorded waiver.
- [ ] Lane 8. Run install to a temp prefix then build the C smoke program and a pty demo against the staged prefix with TERM=ansi under the PR-004 pty harness. Save `evidence/pr-048-lane8.snapshot`. Pass when smoke and demo exit 0 and the symbol audit shows zero unexpected symbols and size sits at or under the 342K baseline or carries a recorded waiver.
- [ ] Lane 9. Run install to a temp prefix then build the C smoke program and a pty demo against the staged prefix with TERM=cygwin under the PR-004 pty harness. Save `evidence/pr-048-lane9.snapshot`. Pass when smoke and demo exit 0 and the symbol audit shows zero unexpected symbols and size sits at or under the 342K baseline or carries a recorded waiver.
- [ ] Lane 10. Run install to a temp prefix then build the C smoke program and a pty demo against the staged prefix with TERM=unknown-zzscratch with a recorded skip when no entry exists. Save `evidence/pr-048-lane10.snapshot`. Pass when smoke and demo exit 0 and the symbol audit shows zero unexpected symbols and size sits at or under the 342K baseline or carries a recorded waiver.

**Verify, perf.** Tests alone are not sufficient verification. A PR is verified only when its unit, live, and perf boxes are all checked.
- [ ] Metric. ReleaseSmall size against the 342K Homebrew baseline and the symbol diff count.
- [ ] Probe. Run the PR-004 bench for this slice at the PR head and record the median of 5 runs with the raw log linked.
- [ ] Baseline. The C trunk baseline recorded by the PR-004 harness on its first run.
- [ ] Rule. Fails when the metric is worse than baseline by more than 10 percent without a measured note in the PR body.

**Review gate.** None.

**Merge.**
- [ ] Merge. Land on trunk only after every box above is checked and the evidence links are posted in the PR.

## Close the program

- [ ] Every PR id above is landed or explicitly dropped with a recorded reason and a replacement evidence link.
- [ ] The final symbol audit and size probe from PR-048 pass against the recorded baselines or carry signed waivers.
- [ ] The dropped surface list of hashed DB and termcap source parsing and Ada95 and C++ wrappers is recorded as unsupported with migration notes.
- [ ] A fresh checkout builds and tests and installs from the staged prefix with no step outside this plan.

## Appendix A Prototype evidence and open decisions

- Measured C size. 142784 lines over 381 C files plus 24475 header lines by wc across the ncurses tree and version 6.4 patch 20230311 in VERSION.
- Measured compat baseline. The Homebrew libncursesw.6 carries 780 exported text symbols and a 342K file size by nm and ls with the macOS SDK stub library excluded as a probe.
- Measured terminfo format. The system xterm entry parses with the documented 12 byte header and both magics and the hashed DB is a Berkeley DB container with no system .db files present.
- Measured test state. Upstream make check states the test programs are interactive and there is no automated runner to reuse so PR-004 builds the harness.
- Measured scaffold state. The zcurses scaffold is the unmodified Zig template with no library target and no options and the placeholder junk named in PR-001.
- Slice verdicts. Terminfo and core and renderer returned ISSUES with path corrections and load bearing hazards. Input and addons and build returned PASS. Every ISSUES item is folded into a gate or a correction in the sections above.
- Open and unproven. The opaque versus layout public ABI cost is unproven until PR-003 symbol diffs run. The mouse queue unification cost is unproven until PR-033. The regexp engine cost is unproven until PR-039. Wide by default deviates from the upstream default and is flagged for the PR-002 review.
- Dropped surface. Ada95 generation and the C++ wrapper layer and the win32con and tputs OS specific drivers and profiling library models have no PR. Each returns only through a new plan section with its own evidence.
