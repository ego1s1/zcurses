//! Byte trie of terminal key sequences for keypad mode.
//! Mirrors ncurses base/tries.c and tinfo/add_tries.c: a node holds one byte,
//! a sibling chain holds the alternatives at that position and a child holds
//! the next byte, and a terminal node carries the KEY_* code the sequence
//! decodes to.
//!
//! `terminfo_keys` is the standard terminfo string index to keycode mapping
//! from tinfo/init_keytry.c. `initFromTermtype` builds a trie from a Termtype
//! through any such table, so a caller can add extended capabilities or a
//! custom set without changing the trie.

const std = @import("std");
const termtype = @import("../tinfo/termtype.zig");

/// Keycode constants from include/curses.h.
pub const KEY_CODE_YES: i32 = 0o400;
pub const KEY_MIN: i32 = 0o401;
pub const KEY_BREAK: i32 = 0o401;
pub const KEY_SRESET: i32 = 0o530;
pub const KEY_RESET: i32 = 0o531;
pub const KEY_DOWN: i32 = 0o402;
pub const KEY_UP: i32 = 0o403;
pub const KEY_LEFT: i32 = 0o404;
pub const KEY_RIGHT: i32 = 0o405;
pub const KEY_HOME: i32 = 0o406;
pub const KEY_BACKSPACE: i32 = 0o407;
pub const KEY_F0: i32 = 0o410;
pub const KEY_DL: i32 = 0o510;
pub const KEY_IL: i32 = 0o511;
pub const KEY_DC: i32 = 0o512;
pub const KEY_IC: i32 = 0o513;
pub const KEY_EIC: i32 = 0o514;
pub const KEY_CLEAR: i32 = 0o515;
pub const KEY_EOS: i32 = 0o516;
pub const KEY_EOL: i32 = 0o517;
pub const KEY_SF: i32 = 0o520;
pub const KEY_SR: i32 = 0o521;
pub const KEY_NPAGE: i32 = 0o522;
pub const KEY_PPAGE: i32 = 0o523;
pub const KEY_STAB: i32 = 0o524;
pub const KEY_CTAB: i32 = 0o525;
pub const KEY_CATAB: i32 = 0o526;
pub const KEY_ENTER: i32 = 0o527;
pub const KEY_PRINT: i32 = 0o532;
pub const KEY_LL: i32 = 0o533;
pub const KEY_A1: i32 = 0o534;
pub const KEY_A3: i32 = 0o535;
pub const KEY_B2: i32 = 0o536;
pub const KEY_C1: i32 = 0o537;
pub const KEY_C3: i32 = 0o540;
pub const KEY_BTAB: i32 = 0o541;
pub const KEY_BEG: i32 = 0o542;
pub const KEY_CANCEL: i32 = 0o543;
pub const KEY_CLOSE: i32 = 0o544;
pub const KEY_COMMAND: i32 = 0o545;
pub const KEY_COPY: i32 = 0o546;
pub const KEY_CREATE: i32 = 0o547;
pub const KEY_END: i32 = 0o550;
pub const KEY_EXIT: i32 = 0o551;
pub const KEY_FIND: i32 = 0o552;
pub const KEY_HELP: i32 = 0o553;
pub const KEY_MARK: i32 = 0o554;
pub const KEY_MESSAGE: i32 = 0o555;
pub const KEY_MOVE: i32 = 0o556;
pub const KEY_NEXT: i32 = 0o557;
pub const KEY_OPEN: i32 = 0o560;
pub const KEY_OPTIONS: i32 = 0o561;
pub const KEY_PREVIOUS: i32 = 0o562;
pub const KEY_REDO: i32 = 0o563;
pub const KEY_REFERENCE: i32 = 0o564;
pub const KEY_REFRESH: i32 = 0o565;
pub const KEY_REPLACE: i32 = 0o566;
pub const KEY_RESTART: i32 = 0o567;
pub const KEY_RESUME: i32 = 0o570;
pub const KEY_SAVE: i32 = 0o571;
pub const KEY_SBEG: i32 = 0o572;
pub const KEY_SCANCEL: i32 = 0o573;
pub const KEY_SCOMMAND: i32 = 0o574;
pub const KEY_SCOPY: i32 = 0o575;
pub const KEY_SCREATE: i32 = 0o576;
pub const KEY_SDC: i32 = 0o577;
pub const KEY_SDL: i32 = 0o600;
pub const KEY_SELECT: i32 = 0o601;
pub const KEY_SEND: i32 = 0o602;
pub const KEY_SEOL: i32 = 0o603;
pub const KEY_SEXIT: i32 = 0o604;
pub const KEY_SFIND: i32 = 0o605;
pub const KEY_SHELP: i32 = 0o606;
pub const KEY_SHOME: i32 = 0o607;
pub const KEY_SIC: i32 = 0o610;
pub const KEY_SLEFT: i32 = 0o611;
pub const KEY_SMESSAGE: i32 = 0o612;
pub const KEY_SMOVE: i32 = 0o613;
pub const KEY_SNEXT: i32 = 0o614;
pub const KEY_SOPTIONS: i32 = 0o615;
pub const KEY_SPREVIOUS: i32 = 0o616;
pub const KEY_SPRINT: i32 = 0o617;
pub const KEY_SREDO: i32 = 0o620;
pub const KEY_SREPLACE: i32 = 0o621;
pub const KEY_SRIGHT: i32 = 0o622;
pub const KEY_SRSUME: i32 = 0o623;
pub const KEY_SSAVE: i32 = 0o624;
pub const KEY_SSUSPEND: i32 = 0o625;
pub const KEY_SUNDO: i32 = 0o626;
pub const KEY_SUSPEND: i32 = 0o627;
pub const KEY_UNDO: i32 = 0o630;
pub const KEY_MOUSE: i32 = 0o631;
pub const KEY_RESIZE: i32 = 0o632;
pub const KEY_MAX: i32 = 0o777;

/// C KEY_F(n): function key n is KEY_F0 plus n.
pub fn KEY_F(n: i32) i32 {
    return KEY_F0 + n;
}

/// One terminfo string index and the keycode its sequence decodes to, as in
/// the generated `_nc_tinfo_fkeys` table.
pub const KeyIndex = struct {
    /// Index into Termtype.strings.
    index: usize,
    /// KEY_* value returned when the sequence matches.
    keycode: i32,
};

/// The standard terminfo keys in the order of the generated init_keytry
/// table. Extended capabilities (index >= STRCOUNT) are not listed.
pub const terminfo_keys: []const KeyIndex = &.{
    .{ .index = 139, .keycode = KEY_A1 },
    .{ .index = 140, .keycode = KEY_A3 },
    .{ .index = 141, .keycode = KEY_B2 },
    .{ .index = 55, .keycode = KEY_BACKSPACE },
    .{ .index = 158, .keycode = KEY_BEG },
    .{ .index = 148, .keycode = KEY_BTAB },
    .{ .index = 142, .keycode = KEY_C1 },
    .{ .index = 143, .keycode = KEY_C3 },
    .{ .index = 159, .keycode = KEY_CANCEL },
    .{ .index = 56, .keycode = KEY_CATAB },
    .{ .index = 57, .keycode = KEY_CLEAR },
    .{ .index = 160, .keycode = KEY_CLOSE },
    .{ .index = 161, .keycode = KEY_COMMAND },
    .{ .index = 162, .keycode = KEY_COPY },
    .{ .index = 163, .keycode = KEY_CREATE },
    .{ .index = 58, .keycode = KEY_CTAB },
    .{ .index = 59, .keycode = KEY_DC },
    .{ .index = 60, .keycode = KEY_DL },
    .{ .index = 61, .keycode = KEY_DOWN },
    .{ .index = 62, .keycode = KEY_EIC },
    .{ .index = 164, .keycode = KEY_END },
    .{ .index = 165, .keycode = KEY_ENTER },
    .{ .index = 63, .keycode = KEY_EOL },
    .{ .index = 64, .keycode = KEY_EOS },
    .{ .index = 166, .keycode = KEY_EXIT },
    .{ .index = 65, .keycode = KEY_F(0) },
    .{ .index = 66, .keycode = KEY_F(1) },
    .{ .index = 67, .keycode = KEY_F(10) },
    .{ .index = 216, .keycode = KEY_F(11) },
    .{ .index = 217, .keycode = KEY_F(12) },
    .{ .index = 218, .keycode = KEY_F(13) },
    .{ .index = 219, .keycode = KEY_F(14) },
    .{ .index = 220, .keycode = KEY_F(15) },
    .{ .index = 221, .keycode = KEY_F(16) },
    .{ .index = 222, .keycode = KEY_F(17) },
    .{ .index = 223, .keycode = KEY_F(18) },
    .{ .index = 224, .keycode = KEY_F(19) },
    .{ .index = 68, .keycode = KEY_F(2) },
    .{ .index = 225, .keycode = KEY_F(20) },
    .{ .index = 226, .keycode = KEY_F(21) },
    .{ .index = 227, .keycode = KEY_F(22) },
    .{ .index = 228, .keycode = KEY_F(23) },
    .{ .index = 229, .keycode = KEY_F(24) },
    .{ .index = 230, .keycode = KEY_F(25) },
    .{ .index = 231, .keycode = KEY_F(26) },
    .{ .index = 232, .keycode = KEY_F(27) },
    .{ .index = 233, .keycode = KEY_F(28) },
    .{ .index = 234, .keycode = KEY_F(29) },
    .{ .index = 69, .keycode = KEY_F(3) },
    .{ .index = 235, .keycode = KEY_F(30) },
    .{ .index = 236, .keycode = KEY_F(31) },
    .{ .index = 237, .keycode = KEY_F(32) },
    .{ .index = 238, .keycode = KEY_F(33) },
    .{ .index = 239, .keycode = KEY_F(34) },
    .{ .index = 240, .keycode = KEY_F(35) },
    .{ .index = 241, .keycode = KEY_F(36) },
    .{ .index = 242, .keycode = KEY_F(37) },
    .{ .index = 243, .keycode = KEY_F(38) },
    .{ .index = 244, .keycode = KEY_F(39) },
    .{ .index = 70, .keycode = KEY_F(4) },
    .{ .index = 245, .keycode = KEY_F(40) },
    .{ .index = 246, .keycode = KEY_F(41) },
    .{ .index = 247, .keycode = KEY_F(42) },
    .{ .index = 248, .keycode = KEY_F(43) },
    .{ .index = 249, .keycode = KEY_F(44) },
    .{ .index = 250, .keycode = KEY_F(45) },
    .{ .index = 251, .keycode = KEY_F(46) },
    .{ .index = 252, .keycode = KEY_F(47) },
    .{ .index = 253, .keycode = KEY_F(48) },
    .{ .index = 254, .keycode = KEY_F(49) },
    .{ .index = 71, .keycode = KEY_F(5) },
    .{ .index = 255, .keycode = KEY_F(50) },
    .{ .index = 256, .keycode = KEY_F(51) },
    .{ .index = 257, .keycode = KEY_F(52) },
    .{ .index = 258, .keycode = KEY_F(53) },
    .{ .index = 259, .keycode = KEY_F(54) },
    .{ .index = 260, .keycode = KEY_F(55) },
    .{ .index = 261, .keycode = KEY_F(56) },
    .{ .index = 262, .keycode = KEY_F(57) },
    .{ .index = 263, .keycode = KEY_F(58) },
    .{ .index = 264, .keycode = KEY_F(59) },
    .{ .index = 72, .keycode = KEY_F(6) },
    .{ .index = 265, .keycode = KEY_F(60) },
    .{ .index = 266, .keycode = KEY_F(61) },
    .{ .index = 267, .keycode = KEY_F(62) },
    .{ .index = 268, .keycode = KEY_F(63) },
    .{ .index = 73, .keycode = KEY_F(7) },
    .{ .index = 74, .keycode = KEY_F(8) },
    .{ .index = 75, .keycode = KEY_F(9) },
    .{ .index = 167, .keycode = KEY_FIND },
    .{ .index = 168, .keycode = KEY_HELP },
    .{ .index = 76, .keycode = KEY_HOME },
    .{ .index = 77, .keycode = KEY_IC },
    .{ .index = 78, .keycode = KEY_IL },
    .{ .index = 79, .keycode = KEY_LEFT },
    .{ .index = 80, .keycode = KEY_LL },
    .{ .index = 169, .keycode = KEY_MARK },
    .{ .index = 170, .keycode = KEY_MESSAGE },
    .{ .index = 355, .keycode = KEY_MOUSE },
    .{ .index = 171, .keycode = KEY_MOVE },
    .{ .index = 172, .keycode = KEY_NEXT },
    .{ .index = 81, .keycode = KEY_NPAGE },
    .{ .index = 173, .keycode = KEY_OPEN },
    .{ .index = 174, .keycode = KEY_OPTIONS },
    .{ .index = 82, .keycode = KEY_PPAGE },
    .{ .index = 175, .keycode = KEY_PREVIOUS },
    .{ .index = 176, .keycode = KEY_PRINT },
    .{ .index = 177, .keycode = KEY_REDO },
    .{ .index = 178, .keycode = KEY_REFERENCE },
    .{ .index = 179, .keycode = KEY_REFRESH },
    .{ .index = 180, .keycode = KEY_REPLACE },
    .{ .index = 181, .keycode = KEY_RESTART },
    .{ .index = 182, .keycode = KEY_RESUME },
    .{ .index = 83, .keycode = KEY_RIGHT },
    .{ .index = 183, .keycode = KEY_SAVE },
    .{ .index = 186, .keycode = KEY_SBEG },
    .{ .index = 187, .keycode = KEY_SCANCEL },
    .{ .index = 188, .keycode = KEY_SCOMMAND },
    .{ .index = 189, .keycode = KEY_SCOPY },
    .{ .index = 190, .keycode = KEY_SCREATE },
    .{ .index = 191, .keycode = KEY_SDC },
    .{ .index = 192, .keycode = KEY_SDL },
    .{ .index = 193, .keycode = KEY_SELECT },
    .{ .index = 194, .keycode = KEY_SEND },
    .{ .index = 195, .keycode = KEY_SEOL },
    .{ .index = 196, .keycode = KEY_SEXIT },
    .{ .index = 84, .keycode = KEY_SF },
    .{ .index = 197, .keycode = KEY_SFIND },
    .{ .index = 198, .keycode = KEY_SHELP },
    .{ .index = 199, .keycode = KEY_SHOME },
    .{ .index = 200, .keycode = KEY_SIC },
    .{ .index = 201, .keycode = KEY_SLEFT },
    .{ .index = 202, .keycode = KEY_SMESSAGE },
    .{ .index = 203, .keycode = KEY_SMOVE },
    .{ .index = 204, .keycode = KEY_SNEXT },
    .{ .index = 205, .keycode = KEY_SOPTIONS },
    .{ .index = 206, .keycode = KEY_SPREVIOUS },
    .{ .index = 207, .keycode = KEY_SPRINT },
    .{ .index = 85, .keycode = KEY_SR },
    .{ .index = 208, .keycode = KEY_SREDO },
    .{ .index = 209, .keycode = KEY_SREPLACE },
    .{ .index = 210, .keycode = KEY_SRIGHT },
    .{ .index = 211, .keycode = KEY_SRSUME },
    .{ .index = 212, .keycode = KEY_SSAVE },
    .{ .index = 213, .keycode = KEY_SSUSPEND },
    .{ .index = 86, .keycode = KEY_STAB },
    .{ .index = 214, .keycode = KEY_SUNDO },
    .{ .index = 184, .keycode = KEY_SUSPEND },
    .{ .index = 185, .keycode = KEY_UNDO },
    .{ .index = 87, .keycode = KEY_UP },
};

/// A byte trie of key sequences. Nodes are indices into one array so the
/// sibling and child links survive array growth; a value of 0 marks a
/// non-terminal node, as in C.
pub const Trie = struct {
    const Node = struct {
        ch: u8,
        value: i32 = 0,
        sibling: ?u32 = null,
        child: ?u32 = null,
    };

    /// Index of the root node, which holds no byte.
    pub const root: u32 = 0;

    allocator: std.mem.Allocator,
    nodes: std.ArrayList(Node) = .empty,

    /// Create an empty trie holding only the root node.
    pub fn init(allocator: std.mem.Allocator) !Trie {
        var trie = Trie{ .allocator = allocator };
        try trie.nodes.append(allocator, .{ .ch = 0 });
        return trie;
    }

    pub fn deinit(self: *Trie) void {
        self.nodes.deinit(self.allocator);
        self.* = undefined;
    }

    /// C _nc_add_to_try: map `sequence` to `keycode`, remapping a sequence
    /// already present. An empty sequence or a zero keycode is rejected,
    /// which is C ERR.
    pub fn insert(self: *Trie, sequence: []const u8, keycode: i32) !bool {
        if (sequence.len == 0 or keycode == 0) return false;
        var node: u32 = root;
        for (sequence) |byte| {
            node = try self.ensureChild(node, byte);
        }
        self.nodes.items[node].value = keycode;
        return true;
    }

    /// One step of a walk: the child of `node` matching `byte`, if any.
    pub fn step(self: *const Trie, node: u32, byte: u8) ?u32 {
        var child = self.nodes.items[node].child;
        while (child) |index| {
            const candidate = self.nodes.items[index];
            if (candidate.ch == byte) return index;
            child = candidate.sibling;
        }
        return null;
    }

    /// The keycode of a terminal node, or null when it is only a prefix.
    pub fn value(self: *const Trie, node: u32) ?i32 {
        const code = self.nodes.items[node].value;
        return if (code == 0) null else code;
    }

    pub const Match = struct {
        /// Keycode of the longest terminal node on the path, if any.
        keycode: ?i32 = null,
        /// Bytes of the input belonging to that match.
        consumed: usize = 0,
    };

    /// Walk `bytes` and report the longest terminal node on the way. wgetch
    /// stops at the first terminal node instead, so later bytes stay queued;
    /// this keeps walking to prefer a longer mapping.
    pub fn lookup(self: *const Trie, bytes: []const u8) Match {
        var node: u32 = root;
        var best = Match{};
        for (bytes, 0..) |byte, i| {
            node = self.step(node, byte) orelse break;
            if (self.value(node)) |keycode| best = .{ .keycode = keycode, .consumed = i + 1 };
        }
        return best;
    }

    /// C key_defined: the keycode mapped exactly to `sequence`, 0 when it is
    /// unknown and -1 (C ERR) when it is only a prefix of longer sequences.
    pub fn defined(self: *const Trie, sequence: []const u8) i32 {
        if (sequence.len == 0) return 0;
        var node: u32 = root;
        for (sequence) |byte| {
            node = self.step(node, byte) orelse return 0;
        }
        if (self.value(node)) |keycode| return keycode;
        return if (self.nodes.items[node].child != null) -1 else 0;
    }

    /// C define_key: a positive `keycode` maps `sequence`, replacing its old
    /// mapping and refusing a sequence that is only a prefix of a longer one;
    /// a zero keycode removes the sequence; a null sequence removes every
    /// mapping of the keycode.
    pub fn defineKey(self: *Trie, sequence: ?[]const u8, keycode: i32) !bool {
        if (keycode > 0) {
            const seq = sequence orelse return self.removeKey(keycode);
            _ = self.removeString(seq);
            if (self.defined(seq) != 0) return false;
            return self.insert(seq, keycode);
        }
        if (sequence) |seq| return self.removeString(seq);
        return false;
    }

    /// C _nc_remove_key: clear every terminal mapping to `keycode`.
    pub fn removeKey(self: *Trie, keycode: i32) bool {
        if (keycode == 0) return false;
        var removed = false;
        for (self.nodes.items) |*node| {
            if (node.value == keycode) {
                node.value = 0;
                removed = true;
            }
        }
        return removed;
    }

    /// C _nc_remove_string: unmap `sequence`. Unlike C, which frees a
    /// childless leaf, the node stays allocated so a later insert reuses it.
    pub fn removeString(self: *Trie, sequence: []const u8) bool {
        if (sequence.len == 0) return false;
        var node: u32 = root;
        for (sequence) |byte| {
            node = self.step(node, byte) orelse return false;
        }
        if (self.nodes.items[node].value == 0) return false;
        self.nodes.items[node].value = 0;
        return true;
    }

    fn ensureChild(self: *Trie, parent: u32, byte: u8) !u32 {
        var previous: ?u32 = null;
        var child = self.nodes.items[parent].child;
        while (child) |index| {
            const candidate = self.nodes.items[index];
            if (candidate.ch == byte) return index;
            previous = index;
            child = candidate.sibling;
        }
        const index: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(self.allocator, .{ .ch = byte });
        if (previous) |node| {
            self.nodes.items[node].sibling = index;
        } else {
            self.nodes.items[parent].child = index;
        }
        return index;
    }
};

/// Build a key trie for `tt` from an index mapping table: every mapped
/// terminfo string the entry defines is inserted under its keycode.
pub fn initFromTermtype(
    allocator: std.mem.Allocator,
    tt: *const termtype.Termtype,
    indexes: []const KeyIndex,
) !Trie {
    var trie = try Trie.init(allocator);
    errdefer trie.deinit();
    for (indexes) |entry| {
        const sequence = tt.stringBytes(entry.index) orelse continue;
        _ = try trie.insert(sequence, entry.keycode);
    }
    return trie;
}

fn testTrie() !Trie {
    return Trie.init(std.testing.allocator);
}

test "a terminal sequence maps to its keycode" {
    var trie = try testTrie();
    defer trie.deinit();

    try std.testing.expect(try trie.insert("\x1b[A", KEY_UP));
    try std.testing.expectEqual(@as(?i32, KEY_UP), trie.lookup("\x1b[A").keycode);
    try std.testing.expectEqual(@as(usize, 3), trie.lookup("\x1b[A").consumed);
    try std.testing.expectEqual(@as(?i32, null), trie.lookup("\x1b[B").keycode);
    try std.testing.expect(!try trie.insert("", KEY_UP));
    try std.testing.expect(!try trie.insert("\x1b[A", 0));
}

test "shared prefixes branch and the longest match wins" {
    var trie = try testTrie();
    defer trie.deinit();

    try std.testing.expect(try trie.insert("a", 1));
    try std.testing.expect(try trie.insert("ab", 2));
    try std.testing.expect(try trie.insert("abc", 3));
    try std.testing.expect(try trie.insert("abd", 4));

    try std.testing.expectEqual(@as(?i32, 3), trie.lookup("abcx").keycode);
    try std.testing.expectEqual(@as(usize, 3), trie.lookup("abcx").consumed);
    try std.testing.expectEqual(@as(?i32, 4), trie.lookup("abd").keycode);
    try std.testing.expectEqual(@as(?i32, 1), trie.lookup("ax").keycode);
    try std.testing.expectEqual(@as(usize, 1), trie.lookup("ax").consumed);
    try std.testing.expectEqual(@as(?i32, null), trie.lookup("z").keycode);
}

test "step walks single bytes without committing" {
    var trie = try testTrie();
    defer trie.deinit();
    try std.testing.expect(try trie.insert("\x1b[A", KEY_UP));

    const esc = trie.step(Trie.root, '\x1b').?;
    try std.testing.expectEqual(@as(?i32, null), trie.value(esc));
    const bracket = trie.step(esc, '[').?;
    try std.testing.expectEqual(@as(?i32, null), trie.value(bracket));
    const a = trie.step(bracket, 'A').?;
    try std.testing.expectEqual(@as(?i32, KEY_UP), trie.value(a));
    try std.testing.expectEqual(@as(?u32, null), trie.step(bracket, 'B'));
}

test "define_key inserts, overrides and removes" {
    var trie = try testTrie();
    defer trie.deinit();
    try std.testing.expect(try trie.insert("\x1b[A", KEY_UP));

    try std.testing.expect(try trie.defineKey("\x1b[Z", KEY_F(1)));
    try std.testing.expectEqual(@as(?i32, KEY_F(1)), trie.lookup("\x1b[Z").keycode);

    // The same sequence remapped decodes to the new key.
    try std.testing.expect(try trie.defineKey("\x1b[A", KEY_DOWN));
    try std.testing.expectEqual(@as(?i32, KEY_DOWN), trie.lookup("\x1b[A").keycode);

    // A null sequence removes by keycode, a zero keycode by sequence.
    try std.testing.expect(try trie.defineKey(null, KEY_DOWN));
    try std.testing.expectEqual(@as(?i32, null), trie.lookup("\x1b[A").keycode);
    try std.testing.expect(try trie.defineKey("\x1b[Z", 0));
    try std.testing.expectEqual(@as(?i32, null), trie.lookup("\x1b[Z").keycode);
}

test "a prefix-only sequence is refused" {
    var trie = try testTrie();
    defer trie.deinit();
    try std.testing.expect(try trie.insert("\x1b[A", KEY_UP));

    try std.testing.expectEqual(@as(i32, -1), trie.defined("\x1b["));
    try std.testing.expect(!try trie.defineKey("\x1b[", KEY_HOME));
    try std.testing.expectEqual(@as(?i32, null), trie.lookup("\x1b[").keycode);
    try std.testing.expectEqual(@as(i32, KEY_UP), trie.defined("\x1b[A"));
    try std.testing.expectEqual(@as(i32, 0), trie.defined("\x1b[B"));
}

test "initFromTermtype inserts the mapped key strings" {
    var tt: termtype.Termtype = .{};
    tt.strings[87] = .{ .value = "\x1b[A" };
    tt.strings[61] = .{ .value = "\x1b[B" };

    var trie = try initFromTermtype(std.testing.allocator, &tt, terminfo_keys);
    defer trie.deinit();

    try std.testing.expectEqual(@as(?i32, KEY_UP), trie.lookup("\x1b[A").keycode);
    try std.testing.expectEqual(@as(?i32, KEY_DOWN), trie.lookup("\x1b[B").keycode);
    // A key the Termtype leaves absent is skipped.
    try std.testing.expectEqual(@as(?i32, null), trie.lookup("\x1b[C").keycode);
}

test "initFromTermtype follows the injected index table" {
    var tt: termtype.Termtype = .{};
    tt.strings[5] = .{ .value = "xy" };
    const custom = [_]KeyIndex{.{ .index = 5, .keycode = 42 }};

    var trie = try initFromTermtype(std.testing.allocator, &tt, &custom);
    defer trie.deinit();

    try std.testing.expectEqual(@as(?i32, 42), trie.lookup("xy").keycode);
}
