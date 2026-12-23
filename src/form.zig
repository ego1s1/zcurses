//! Form and field lifecycle: FIELD and FORM storage, buffers, pages and
//! posting. Mirrors ncurses/form fld_def.c, fld_dup.c, fld_link.c, fld_move.c,
//! fld_attr.c, fld_just.c, fld_pad.c, fld_stat.c, fld_user.c, fld_page.c,
//! fld_max.c, frm_def.c, frm_post.c, frm_win.c, frm_data.c, frm_hook.c,
//! frm_opts.c, frm_page.c, frm_user.c and fld_current.c.
//!
//! A FIELD owns its buffer: `nbuf + 1` NUL-terminated byte strings of
//! `drows * dcols` cells, the same view C's field_buffer() hands to callers.
//! Wide cells stay in WINDOW rows; field buffers are bytes so the scalar
//! validators in form/fields.zig can read them directly. A FORM owns the
//! `[]*Field` array it was built from but not the FIELD objects: freeForm
//! detaches them and the caller frees them with freeField, matching the C
//! ownership contract of free_form.
//!
//! The form window slots are caller-owned WINDOWs. There is no stdscr to fall
//! back to without a SCREEN, so posting requires a window; the C default
//! arrives with the C shim integration.
//!
//! Field attributes, justification, pad character, status bits, user
//! pointers, form options, hooks, pages and growable/linked field flags are
//! stored with accessors; posting paints each field's buffer text with `fore`
//! and its padding cells with `back`, as C's field window does, but the
//! posting path does not invoke hooks. The per-field window, actual buffer
//! growth for dynamic fields, the field type driver and the key driver remain
//! later PRs. postForm here paints each field's buffer into the form window
//! through the merged base operations.

const std = @import("std");
const addch = @import("base/addch.zig");
const ops = @import("base/ops.zig");
const attr = @import("core/attr.zig");
const window = @import("core/window.zig");

pub const FieldOptions = u32;

// Field option bits from form.h.
pub const O_VISIBLE: FieldOptions = 0x0001;
pub const O_ACTIVE: FieldOptions = 0x0002;
pub const O_PUBLIC: FieldOptions = 0x0004;
pub const O_EDIT: FieldOptions = 0x0008;
pub const O_WRAP: FieldOptions = 0x0010;
pub const O_BLANK: FieldOptions = 0x0020;
pub const O_AUTOSKIP: FieldOptions = 0x0040;
pub const O_NULLOK: FieldOptions = 0x0080;
pub const O_PASSOK: FieldOptions = 0x0100;
pub const O_STATIC: FieldOptions = 0x0200;

/// STD_FIELD_OPTS: the options a fresh field starts with.
pub const STD_FIELD_OPTS: FieldOptions = O_VISIBLE | O_ACTIVE | O_PUBLIC |
    O_EDIT | O_WRAP | O_BLANK | O_AUTOSKIP | O_NULLOK | O_PASSOK | O_STATIC;

// ncurses extension field options from form.h.
pub const O_DYNAMIC_JUSTIFY: FieldOptions = 0x0400;
pub const O_NO_LEFT_STRIP: FieldOptions = 0x0800;
pub const O_EDGE_INSERT_STAY: FieldOptions = 0x1000;
pub const O_INPUT_LIMIT: FieldOptions = 0x2000;

/// ALL_FIELD_OPTS: every option bit form.h defines.
pub const ALL_FIELD_OPTS: FieldOptions = STD_FIELD_OPTS | O_DYNAMIC_JUSTIFY |
    O_NO_LEFT_STRIP | O_EDGE_INSERT_STAY | O_INPUT_LIMIT;

// Field status bits (form.priv.h).
/// _CHANGED: buffer 0 has been modified.
pub const CHANGED: u16 = 0x01;
/// _NEWTOP: vertical scrolling occurred.
pub const NEWTOP: u16 = 0x02;
/// _NEWPAGE: the field begins a new page.
pub const NEWPAGE: u16 = 0x04;
/// _MAY_GROW: a dynamic field may still grow.
pub const MAY_GROW: u16 = 0x08;

// Field justification values from form.h.
pub const NO_JUSTIFICATION: i16 = 0;
pub const JUSTIFY_LEFT: i16 = 1;
pub const JUSTIFY_CENTER: i16 = 2;
pub const JUSTIFY_RIGHT: i16 = 3;

/// Form options (form.h O_NL_OVERLOAD and O_BS_OVERLOAD).
pub const FormOptions = u32;
pub const O_NL_OVERLOAD: FormOptions = 0x0001;
pub const O_BS_OVERLOAD: FormOptions = 0x0002;
/// ALL_FORM_OPTS: every form option bit.
pub const ALL_FORM_OPTS: FormOptions = O_NL_OVERLOAD | O_BS_OVERLOAD;

/// Application hook (form.h Form_Hook), called with the form handle.
pub const FormHook = *const fn (form: *Form) callconv(.c) void;

/// Form status bit for a posted form (mf_common.h _POSTED).
pub const POSTED: u16 = 0x01;

/// Failures shared by the lifecycle entry points. They stand in for the C
/// E_* return codes; allocation failures stay in each function's error set.
pub const Error = error{
    BadArgument,
    Connected,
    NotConnected,
    Posted,
    NotPosted,
    NoRoom,
    RequestDenied,
};

/// A form field (C FIELD). The geometry mirrors the C members: `top`/`left`
/// are frow/fcol in the form window, `rows`/`cols` the visible size and
/// `drows`/`dcols` the buffer size.
pub const Field = struct {
    /// Position in the owning form's field array (C index).
    index: usize = 0,
    rows: usize,
    cols: usize,
    top: i32,
    left: i32,
    /// Buffer rows: rows + nrow.
    drows: usize,
    dcols: usize,
    nrow: usize,
    nbuf: usize,
    opts: FieldOptions = STD_FIELD_OPTS,
    /// Containing form, or null while disconnected (C field->form).
    form: ?*Form = null,
    /// C buf: nbuf + 1 buffers of bufferLength() cells plus a NUL each.
    buf: []u8,
    /// Driver cursor: byte offset into buffer 0. C keeps currow/curcol on the
    /// FORM and resets them on every field change; the merged driver
    /// remembers the position per field instead.
    cursor: usize = 0,
    /// C status: _CHANGED, _NEWTOP, _NEWPAGE and _MAY_GROW bits.
    status: u16 = 0,
    /// C just: one of the JUSTIFY_* values.
    just: i16 = NO_JUSTIFICATION,
    /// C page: index of the page the field is on, assigned by its form.
    page: i16 = 0,
    /// C pad: the character that fills the field.
    pad: u8 = ' ',
    /// C fore/back: display attributes for buffer text and padding cells.
    fore: attr.chtype = attr.A_NORMAL,
    back: attr.chtype = attr.A_NORMAL,
    /// C maxgrow: maximum growth of a dynamic field, 0 for no limit.
    maxgrow: i32 = 0,
    /// C usrptr: application data pointer.
    usrptr: ?*anyopaque = null,
    /// C arg: argument made for the field type (see the C ABI shim).
    arg: ?*anyopaque = null,
    /// C type: the field type descriptor. The C ABI shim keeps the full type
    /// table keyed by field; this slot only carries the descriptor pointer so
    /// a duplicated field keeps its type identity. Null when the field has no
    /// type, which leaves its driver validator slot null too.
    type_descriptor: ?*anyopaque = null,
    /// C link: the next field sharing this field's buffers, null when alone.
    /// null is this field itself, so a chain is a cycle like C's.
    link: ?*Field = null,

    /// Cells per buffer (C Buffer_Length).
    pub fn bufferLength(self: *const Field) usize {
        return self.drows * self.dcols;
    }

    /// C Single_Line_Field: one visible row and no off-screen rows.
    pub fn isSingleLine(self: *const Field) bool {
        return self.rows + self.nrow == 1;
    }

    /// C Growable: a dynamic field that may still grow.
    pub fn isGrowable(self: *const Field) bool {
        return self.status & MAY_GROW != 0;
    }

    /// C Field_Is_Selectable: both O_ACTIVE and O_VISIBLE.
    pub fn isSelectable(self: *const Field) bool {
        return self.opts & (O_ACTIVE | O_VISIBLE) == (O_ACTIVE | O_VISIBLE);
    }
};

/// One page of a form (C _PAGE): the range of field indices on it. The C
/// sorted-order bounds (smin/smax) are not kept because no merged entry point
/// uses them.
pub const Page = struct {
    pmin: usize,
    pmax: usize,
};

/// A form (C FORM). The fields array and the page ranges are owned by the
/// form; the Window slots are borrowed from the caller.
pub const Form = struct {
    status: u16 = 0,
    rows: usize = 0,
    cols: usize = 0,
    /// Cursor position in the form window (C currow/curcol).
    currow: i32 = 0,
    curcol: i32 = 0,
    win: ?*window.Window = null,
    sub: ?*window.Window = null,
    fields: []*Field,
    current: ?*Field = null,
    /// C opts: O_NL_OVERLOAD and O_BS_OVERLOAD (the driver does not read
    /// them yet).
    opts: FormOptions = ALL_FORM_OPTS,
    /// C usrptr: application data pointer.
    usrptr: ?*anyopaque = null,
    /// C page: the field index range of each page, empty without fields.
    pages: []Page = &.{},
    /// C curpage: the current page index, -1 when no page is connected.
    curpage: i32 = -1,
    /// C hooks, stored but not invoked by the merged posting path.
    forminit: ?FormHook = null,
    formterm: ?FormHook = null,
    fieldinit: ?FormHook = null,
    fieldterm: ?FormHook = null,

    pub fn isPosted(self: *const Form) bool {
        return self.status & POSTED != 0;
    }

    /// Number of connected fields (C field_count).
    pub fn fieldCount(self: *const Form) usize {
        return self.fields.len;
    }

    /// Index of a field in this form's array, or null when it is not one.
    pub fn fieldIndex(self: *const Form, field: *const Field) ?usize {
        for (self.fields, 0..) |candidate, index| {
            if (candidate == field) return index;
        }
        return null;
    }

    pub fn currentIndex(self: *const Form) ?usize {
        const current = self.current orelse return null;
        return self.fieldIndex(current);
    }

    /// Effective window (C Get_Form_Window): the subwindow when set, else the
    /// form window.
    pub fn targetWindow(self: *const Form) ?*window.Window {
        return self.sub orelse self.win;
    }

    /// Move to the next selectable field in array order, wrapping.
    pub fn nextField(self: *Form) Error!*Field {
        return self.stepField(.next);
    }

    /// Move to the previous selectable field in array order, wrapping.
    pub fn prevField(self: *Form) Error!*Field {
        return self.stepField(.prev);
    }

    const Direction = enum { next, prev };

    fn stepField(self: *Form, direction: Direction) Error!*Field {
        const len = self.fields.len;
        if (len == 0) return error.RequestDenied;

        // Starting outside the array (current is null or was set directly)
        // makes a next step start before index 0 and a prev step after the end.
        var index: usize = undefined;
        if (self.current) |current| {
            index = self.fieldIndex(current) orelse
                (if (direction == .next) len - 1 else 0);
        } else {
            index = if (direction == .next) len - 1 else 0;
        }

        var remaining = len;
        while (remaining > 0) : (remaining -= 1) {
            index = switch (direction) {
                .next => (index + 1) % len,
                .prev => (index + len - 1) % len,
            };
            const candidate = self.fields[index];
            if (candidate.isSelectable()) {
                self.current = candidate;
                return candidate;
            }
        }
        return error.RequestDenied;
    }

    /// C set_current_field outside the driver: the field must belong to this
    /// form and be selectable. A posted form also moves its cursor.
    pub fn setCurrentField(self: *Form, field: *Field) Error!void {
        if (field.form != self) return error.RequestDenied;
        if (!field.isSelectable()) return error.RequestDenied;

        // Resolve the window before changing state so a failure leaves the
        // current field alone.
        const win: ?*window.Window = if (self.isPosted())
            (self.targetWindow() orelse return error.BadArgument)
        else
            null;

        self.current = field;
        if (win) |target| {
            ops.wmove(target, field.top, field.left) catch return error.NoRoom;
            self.currow = field.top;
            self.curcol = field.left;
        }
    }

    /// C form_page: the current page index, -1 when none is connected.
    pub fn formPage(self: *const Form) i32 {
        return self.curpage;
    }

    /// C set_form_page: switch the current page. An unposted form just moves
    /// to the page's first active field; a posted form also repositions the
    /// cursor. C validates the field being left first; the merged model has no
    /// validator here, so that check belongs to the driver.
    pub fn setFormPage(self: *Form, page: i32) Error!void {
        if (page < 0 or self.pages.len == 0) return error.BadArgument;
        if (page >= @as(i32, @intCast(self.pages.len))) return error.BadArgument;
        if (self.curpage == page) return;

        const index: usize = @intCast(page);
        if (!self.isPosted()) {
            self.curpage = page;
            self.current = firstFieldOnPage(self, index);
            return;
        }

        const target = firstFieldOnPage(self, index) orelse return error.RequestDenied;
        const previous = self.curpage;
        self.curpage = page;
        self.setCurrentField(target) catch |err| {
            self.curpage = previous;
            return err;
        };
    }

    /// Scroll origin the C refresh would settle on for this field's cursor:
    /// a single-line field scrolls horizontally (form->begincol), a multi-row
    /// field vertically (form->toprow). The merged FORM has no separate
    /// toprow/begincol state, so the origin is derived from the per-field
    /// cursor the driver keeps. At the field origin both are zero, exactly
    /// like C before the cursor leaves the visible area.
    fn scrollOrigin(field: *const Field) struct { row: usize, col: usize } {
        if (field.bufferLength() == 0) return .{ .row = 0, .col = 0 };
        const cursor = @min(field.cursor, field.bufferLength() - 1);
        const row = cursor / field.dcols;
        const col = cursor % field.dcols;
        return .{
            .row = if (row >= field.rows) row - field.rows + 1 else 0,
            .col = if (col >= field.cols) col - field.cols + 1 else 0,
        };
    }

    /// C data_ahead: whether the current field of a posted form holds
    /// non-padding data outside the visible area. The visible area starts at
    /// the scroll origin, so the checked cells are the buffer rows past
    /// `toprow + rows` (multi-row fields) or the columns past
    /// `begincol + cols` (single-line fields), matching frm_data.c.
    pub fn dataAhead(self: *const Form) bool {
        if (!self.isPosted()) return false;
        const field = self.current orelse return false;
        const origin = scrollOrigin(field);

        if (field.isSingleLine()) {
            var pos = origin.col + field.cols;
            while (pos < field.dcols) {
                const check_len = @min(field.cols, field.dcols - pos);
                if (!onlyPadding(field.buf[0..field.dcols], pos, check_len, field.pad)) return true;
                pos += field.cols;
            }
            return false;
        }

        var row = origin.row + field.rows;
        while (row < field.drows) : (row += 1) {
            const start = row * field.dcols;
            if (!onlyPadding(field.buf[start..][0..field.dcols], 0, field.cols, field.pad)) return true;
        }
        return false;
    }

    /// C data_behind: whether the current field of a posted form is scrolled
    /// away from its beginning (form->toprow or form->begincol nonzero).
    pub fn dataBehind(self: *const Form) bool {
        if (!self.isPosted()) return false;
        const field = self.current orelse return false;
        const origin = scrollOrigin(field);
        return if (field.isSingleLine()) origin.col != 0 else origin.row != 0;
    }

    /// C form_opts: the option bits.
    pub fn formOpts(self: *const Form) FormOptions {
        return self.opts & ALL_FORM_OPTS;
    }

    /// C set_form_opts: replace the options; unknown bits are dropped as C does.
    pub fn setFormOpts(self: *Form, opts: FormOptions) void {
        self.opts = opts & ALL_FORM_OPTS;
    }

    /// C form_opts_on: turn option bits on.
    pub fn formOptsOn(self: *Form, opts: FormOptions) void {
        self.opts |= opts & ALL_FORM_OPTS;
    }

    /// C form_opts_off: turn option bits off.
    pub fn formOptsOff(self: *Form, opts: FormOptions) void {
        self.opts &= ~(opts & ALL_FORM_OPTS);
    }

    /// C form_init: the hook for posting and page changes.
    pub fn formInit(self: *const Form) ?FormHook {
        return self.forminit;
    }

    /// C set_form_init.
    pub fn setFormInit(self: *Form, hook: ?FormHook) void {
        self.forminit = hook;
    }

    /// C form_term: the hook for unposting and page changes.
    pub fn formTerm(self: *const Form) ?FormHook {
        return self.formterm;
    }

    /// C set_form_term.
    pub fn setFormTerm(self: *Form, hook: ?FormHook) void {
        self.formterm = hook;
    }

    /// C field_init: the hook for posting and field changes.
    pub fn fieldInit(self: *const Form) ?FormHook {
        return self.fieldinit;
    }

    /// C set_field_init.
    pub fn setFieldInit(self: *Form, hook: ?FormHook) void {
        self.fieldinit = hook;
    }

    /// C field_term: the hook for unposting and field changes.
    pub fn fieldTerm(self: *const Form) ?FormHook {
        return self.fieldterm;
    }

    /// C set_field_term.
    pub fn setFieldTerm(self: *Form, hook: ?FormHook) void {
        self.fieldterm = hook;
    }

    /// C form_userptr: the application pointer stored on the form.
    pub fn formUserptr(self: *const Form) ?*anyopaque {
        return self.usrptr;
    }

    /// C set_form_userptr.
    pub fn setFormUserptr(self: *Form, ptr: ?*anyopaque) void {
        self.usrptr = ptr;
    }
};

// ---------------------------------------------------------------------------
// FIELD lifecycle
// ---------------------------------------------------------------------------

/// C new_field: allocate a field of `rows` by `cols` at `top`/`left` with
/// `nrow` off-screen rows and `nbuf` extra buffers. Every buffer starts blank
/// and NUL-terminated.
pub fn newField(
    allocator: std.mem.Allocator,
    rows: usize,
    cols: usize,
    top: i32,
    left: i32,
    nrow: usize,
    nbuf: usize,
) !*Field {
    if (rows == 0 or cols == 0 or top < 0 or left < 0) return error.BadArgument;

    const drows = std.math.add(usize, rows, nrow) catch return error.BadArgument;
    const cells = std.math.mul(usize, drows, cols) catch return error.BadArgument;
    const per_buffer = std.math.add(usize, cells, 1) catch return error.BadArgument;
    const buffers = std.math.add(usize, nbuf, 1) catch return error.BadArgument;
    const total = std.math.mul(usize, per_buffer, buffers) catch return error.BadArgument;

    const field = try allocator.create(Field);
    errdefer allocator.destroy(field);

    const buf = try allocator.alloc(u8, total);
    errdefer allocator.free(buf);
    for (0..buffers) |b| {
        const base = b * per_buffer;
        @memset(buf[base .. base + cells], ' ');
        buf[base + cells] = 0;
    }

    field.* = .{
        .rows = rows,
        .cols = cols,
        .top = top,
        .left = left,
        .drows = drows,
        .dcols = cols,
        .nrow = nrow,
        .nbuf = nbuf,
        .buf = buf,
    };
    return field;
}

/// C free_field: release a disconnected field. Linked fields share one buffer,
/// so it is freed only when the last member of the chain goes; the others are
/// unlinked first.
pub fn freeField(field: *Field, allocator: std.mem.Allocator) Error!void {
    if (field.form != null) return error.Connected;

    const next = field.link orelse field;
    if (next == field) {
        allocator.free(field.buf);
    } else {
        var previous = field;
        while ((previous.link orelse previous) != field) {
            previous = previous.link orelse previous;
        }
        previous.link = field.link;
    }
    allocator.destroy(field);
}

/// C dup_field: copy a field's geometry, attributes, options, buffers and
/// type descriptor to a new independent field at `top`/`left`. The copy starts
/// disconnected and, like C, without a page or changed status.
pub fn dupField(
    field: *Field,
    allocator: std.mem.Allocator,
    top: i32,
    left: i32,
) !*Field {
    if (top < 0 or left < 0) return error.BadArgument;

    const copy = try allocator.create(Field);
    errdefer allocator.destroy(copy);
    const buf = try allocator.dupe(u8, field.buf);
    errdefer allocator.free(buf);

    copy.* = .{
        .rows = field.rows,
        .cols = field.cols,
        .top = top,
        .left = left,
        .drows = field.drows,
        .dcols = field.dcols,
        .nrow = field.nrow,
        .nbuf = field.nbuf,
        .opts = field.opts,
        .just = field.just,
        .fore = field.fore,
        .back = field.back,
        .pad = field.pad,
        .maxgrow = field.maxgrow,
        .usrptr = field.usrptr,
        .type_descriptor = field.type_descriptor,
        .buf = buf,
    };
    return copy;
}

/// C link_field: a field at `top`/`left` that shares `field`'s buffers but has
/// independent attributes. The chain is circular like C's, so the shared
/// buffer is released once by freeField.
pub fn linkField(
    field: *Field,
    allocator: std.mem.Allocator,
    top: i32,
    left: i32,
) !*Field {
    if (top < 0 or left < 0) return error.BadArgument;

    const copy = try allocator.create(Field);
    errdefer allocator.destroy(copy);

    copy.* = field.*;
    copy.top = top;
    copy.left = left;
    copy.index = 0;
    copy.page = 0;
    copy.form = null;
    copy.cursor = 0;
    copy.status = 0;
    copy.arg = null;
    copy.link = field.link orelse field;
    field.link = copy;
    return copy;
}

/// C move_field: reposition a disconnected field in the form window.
pub fn moveField(field: *Field, top: i32, left: i32) Error!void {
    if (top < 0 or left < 0) return error.BadArgument;
    if (field.form != null) return error.Connected;
    field.top = top;
    field.left = left;
}

// ---------------------------------------------------------------------------
// Field attributes, status and user data
// ---------------------------------------------------------------------------

/// C valid attribute test: A_NORMAL or only attribute bits, no stray
/// character bits.
fn validAttribute(value: attr.chtype) bool {
    return value == attr.A_NORMAL or (value & attr.A_ATTRIBUTES) == value;
}

/// C field_fore: the foreground attribute.
pub fn fieldFore(field: *const Field) attr.chtype {
    return field.fore & attr.A_ATTRIBUTES;
}

/// C set_field_fore.
pub fn setFieldFore(field: *Field, value: attr.chtype) Error!void {
    if (!validAttribute(value)) return error.BadArgument;
    field.fore = value;
}

/// C field_back: the background attribute.
pub fn fieldBack(field: *const Field) attr.chtype {
    return field.back & attr.A_ATTRIBUTES;
}

/// C set_field_back.
pub fn setFieldBack(field: *Field, value: attr.chtype) Error!void {
    if (!validAttribute(value)) return error.BadArgument;
    field.back = value;
}

/// C field_just: the justification.
pub fn fieldJust(field: *const Field) i16 {
    return field.just;
}

/// C set_field_just: one of the JUSTIFY_* values.
pub fn setFieldJust(field: *Field, just: i16) Error!void {
    switch (just) {
        NO_JUSTIFICATION, JUSTIFY_LEFT, JUSTIFY_CENTER, JUSTIFY_RIGHT => {},
        else => return error.BadArgument,
    }
    field.just = just;
}

/// C field_pad: the pad character.
pub fn fieldPad(field: *const Field) u8 {
    return field.pad;
}

/// C set_field_pad: the character must be printable.
pub fn setFieldPad(field: *Field, pad: u8) Error!void {
    if (!std.ascii.isPrint(pad)) return error.BadArgument;
    field.pad = pad;
}

/// C field_status: whether buffer 0 was changed.
pub fn fieldStatus(field: *const Field) bool {
    return field.status & CHANGED != 0;
}

/// C set_field_status.
pub fn setFieldStatus(field: *Field, changed: bool) void {
    if (changed) {
        field.status |= CHANGED;
    } else {
        field.status &= ~CHANGED;
    }
}

/// C field_userptr: the application pointer stored on the field.
pub fn fieldUserptr(field: *const Field) ?*anyopaque {
    return field.usrptr;
}

/// C set_field_userptr.
pub fn setFieldUserptr(field: *Field, ptr: ?*anyopaque) void {
    field.usrptr = ptr;
}

/// C new_page: whether the field starts a new page.
pub fn newPage(field: *const Field) bool {
    return field.status & NEWPAGE != 0;
}

/// C set_new_page: only a disconnected field can change its page break.
pub fn setNewPage(field: *Field, flag: bool) Error!void {
    if (field.form != null) return error.Connected;
    if (flag) {
        field.status |= NEWPAGE;
    } else {
        field.status &= ~NEWPAGE;
    }
}

/// C set_max_field: set the maximum growth of a dynamic field and refresh its
/// _MAY_GROW status. Actual growth is not part of this slice.
pub fn setMaxField(field: *Field, maxgrow: i32) Error!void {
    if (maxgrow < 0) return error.BadArgument;

    const single_line = field.isSingleLine();
    if (maxgrow > 0) {
        const limit: usize = if (single_line) field.dcols else field.drows;
        const below = @as(usize, @intCast(maxgrow)) < limit;
        if (below and field.opts & O_INPUT_LIMIT == 0) return error.BadArgument;
    }

    field.maxgrow = maxgrow;
    if (maxgrow > 0 and field.opts & O_INPUT_LIMIT != 0 and
        field.dcols > @as(usize, @intCast(maxgrow)))
    {
        field.dcols = @intCast(maxgrow);
    }

    field.status &= ~MAY_GROW;
    if (field.opts & O_STATIC == 0) {
        const can_grow = maxgrow == 0 or
            (single_line and field.dcols < @as(usize, @intCast(maxgrow))) or
            (!single_line and field.drows < @as(usize, @intCast(maxgrow)));
        if (can_grow) field.status |= MAY_GROW;
    }
}

// ---------------------------------------------------------------------------
// Field buffers
// ---------------------------------------------------------------------------

/// Byte offset of buffer `buffer` inside the field buffer, or null when the
/// index is beyond `nbuf`.
fn bufferStart(field: *const Field, buffer: usize) ?usize {
    if (buffer > field.nbuf) return null;
    return buffer * (field.bufferLength() + 1);
}

/// C set_field_buffer: copy at most one buffer of `value` into buffer
/// `buffer`, stop at its first NUL and blank the rest. The terminator is
/// always kept at the end.
pub fn setFieldBuffer(field: *Field, buffer: usize, value: []const u8) Error!void {
    const base = bufferStart(field, buffer) orelse return error.BadArgument;
    const cells = field.bufferLength();
    const slot = field.buf[base .. base + cells];

    var i: usize = 0;
    while (i < cells) : (i += 1) {
        if (i >= value.len or value[i] == 0) {
            @memset(slot[i..cells], ' ');
            break;
        }
        slot[i] = value[i];
    }

    // C set_field_buffer synchronizes buffer 0 and its linked fields, which
    // marks them changed.
    if (buffer == 0) markChanged(field);
}

/// C Synchronize_Field and Synchronize_Linked_Fields for the changed flag.
fn markChanged(field: *Field) void {
    field.status |= CHANGED;
    var next = field.link orelse return;
    while (next != field) : (next = next.link orelse next) {
        next.status |= CHANGED;
    }
}

/// C field_buffer: the content of buffer `buffer` as a C string, or null for
/// an invalid index. The returned slice includes the blank padding and ends at
/// the NUL.
pub fn getFieldBuffer(field: *const Field, buffer: usize) ?[]const u8 {
    const base = bufferStart(field, buffer) orelse return null;
    const cells = field.bufferLength();
    const slot = field.buf[base .. base + cells + 1];
    const end = std.mem.indexOfScalar(u8, slot, 0) orelse cells;
    return slot[0..end];
}

// ---------------------------------------------------------------------------
// FORM lifecycle
// ---------------------------------------------------------------------------

/// C new_form: connect `fields` to a new form. Takes ownership of the slice on
/// success (not of the FIELD objects); every field must be disconnected. The
/// form is sized to the furthest field edge and the first selectable field
/// becomes current.
pub fn newForm(allocator: std.mem.Allocator, fields: []*Field) !*Form {
    if (fields.len == 0) return error.BadArgument;
    for (fields) |field| {
        if (field.form != null) return error.Connected;
    }

    const size = try measureFields(fields);
    const pages = try buildPages(allocator, fields);
    errdefer allocator.free(pages);

    const form = try allocator.create(Form);
    errdefer allocator.destroy(form);
    form.* = .{
        .rows = size.rows,
        .cols = size.cols,
        .fields = fields,
        .pages = pages,
        .curpage = 0,
    };

    for (fields, 0..) |field, index| {
        field.form = form;
        field.index = index;
    }
    for (fields) |field| {
        if (field.isSelectable()) {
            form.current = field;
            break;
        }
    }
    return form;
}

/// C free_form: disconnect every field, release the field array, the pages and
/// the form. The FIELD objects stay alive for the caller.
pub fn freeForm(form: *Form, allocator: std.mem.Allocator) Error!void {
    if (form.isPosted()) return error.Posted;
    for (form.fields) |field| {
        if (field.form == form) field.form = null;
    }
    allocator.free(form.fields);
    if (form.pages.len > 0) allocator.free(form.pages);
    allocator.destroy(form);
}

/// C Connect_Fields' form size: the furthest field edge, rejecting negative
/// origins and overflow.
fn measureFields(fields: []*Field) !struct { rows: usize, cols: usize } {
    var rows: usize = 0;
    var cols: usize = 0;
    for (fields) |field| {
        if (field.top < 0 or field.left < 0) return error.BadArgument;
        const bottom = std.math.add(usize, @intCast(field.top), field.rows) catch
            return error.BadArgument;
        const right = std.math.add(usize, @intCast(field.left), field.cols) catch
            return error.BadArgument;
        rows = @max(rows, bottom);
        cols = @max(cols, right);
    }
    return .{ .rows = rows, .cols = cols };
}

/// C Connect_Fields' page setup: a field with _NEWPAGE starts a new page.
/// Assigns every field its page and returns the owned page ranges, which is
/// empty when there are no fields.
fn buildPages(allocator: std.mem.Allocator, fields: []*Field) ![]Page {
    if (fields.len == 0) return &.{};

    var count: usize = 1;
    for (fields[1..]) |field| {
        if (field.status & NEWPAGE != 0) count += 1;
    }

    const pages = try allocator.alloc(Page, count);
    errdefer allocator.free(pages);

    var page: usize = 0;
    var start: usize = 0;
    for (fields, 0..) |field, index| {
        if (index > 0 and field.status & NEWPAGE != 0) {
            pages[page] = .{ .pmin = start, .pmax = index - 1 };
            page += 1;
            start = index;
        }
        field.page = std.math.cast(i16, page) orelse return error.BadArgument;
    }
    pages[page] = .{ .pmin = start, .pmax = fields.len - 1 };
    return pages;
}

/// C Only_Padding for one buffer row: the field window holds the buffer up to
/// its last non-blank cell and the pad character after it, so a cell counts as
/// padding when it is the pad or sits past the data end.
fn onlyPadding(rowbuf: []const u8, start: usize, len: usize, pad: u8) bool {
    var end = rowbuf.len;
    while (end > 0 and (rowbuf[end - 1] == ' ' or rowbuf[end - 1] == '\t')) end -= 1;
    const stop = @min(start + len, rowbuf.len);
    var i = start;
    while (i < stop) : (i += 1) {
        const ch = if (i < end) rowbuf[i] else pad;
        if (ch != pad) return false;
    }
    return true;
}

/// C _nc_First_Active_Field: the first selectable field on a page, else the
/// first visible one, else the page's first field.
fn firstFieldOnPage(form: *Form, page: usize) ?*Field {
    const range = form.pages[page];
    const list = form.fields[range.pmin .. range.pmax + 1];
    if (list.len == 0) return null;
    for (list) |field| {
        if (field.isSelectable()) return field;
    }
    for (list) |field| {
        if (field.opts & O_VISIBLE != 0) return field;
    }
    return list[0];
}

/// C set_form_fields: replace the connected fields, taking ownership of
/// `fields` on success. An empty array disconnects every field. Every new
/// field must be disconnected (or already belong to this form) and appear
/// once; on failure nothing changes.
pub fn setFields(form: *Form, allocator: std.mem.Allocator, fields: []*Field) !void {
    if (form.isPosted()) return error.Posted;

    for (fields, 0..) |field, index| {
        if (field.form) |owner| {
            if (owner != form) return error.Connected;
        }
        for (fields[0..index]) |earlier| {
            if (earlier == field) return error.Connected;
        }
    }

    const size = try measureFields(fields);
    const pages = try buildPages(allocator, fields);
    errdefer if (pages.len > 0) allocator.free(pages);

    const old_fields = form.fields;
    const old_pages = form.pages;

    for (old_fields) |field| {
        if (field.form == form) field.form = null;
    }
    form.rows = size.rows;
    form.cols = size.cols;
    form.fields = fields;
    form.pages = pages;
    form.curpage = if (pages.len > 0) 0 else -1;
    for (fields, 0..) |field, index| {
        field.form = form;
        field.index = index;
    }
    form.current = if (form.pages.len > 0) firstFieldOnPage(form, 0) else null;

    if (old_fields.ptr != fields.ptr) allocator.free(old_fields);
    if (old_pages.len > 0) allocator.free(old_pages);
}

// ---------------------------------------------------------------------------
// Form window slots
// ---------------------------------------------------------------------------

/// C set_form_win: set the form window while the form is not posted. A null
/// window clears the slot instead of falling back to stdscr.
pub fn setFormWin(form: *Form, win: ?*window.Window) Error!void {
    if (form.isPosted()) return error.Posted;
    form.win = win;
}

/// C set_form_sub: set the form subwindow while the form is not posted.
pub fn setFormSub(form: *Form, sub: ?*window.Window) Error!void {
    if (form.isPosted()) return error.Posted;
    form.sub = sub;
}

// ---------------------------------------------------------------------------
// Posting
// ---------------------------------------------------------------------------

/// Paint one field's visible rows into `win` at its top/left offsets. C makes
/// a field window whose background is the field pad with `back` and whose
/// attributes are `fore`, erases it, then writes the buffer data; the merged
/// painter does the same per cell directly in the form window.
fn renderField(win: *window.Window, field: *Field) Error!void {
    const top: usize = @intCast(field.top);
    const left: usize = @intCast(field.left);
    // set_max_field with O_INPUT_LIMIT may shrink dcols below cols.
    const width = @min(field.cols, field.dcols);

    var row: usize = 0;
    while (row < field.rows) : (row += 1) {
        const start = row * field.dcols;
        const rowbuf = field.buf[start..][0..field.dcols];
        // Buffer_To_Window stops at the last non-blank cell; the rest of the
        // erased window keeps the pad/background cell.
        var data_end: usize = rowbuf.len;
        while (data_end > 0 and (rowbuf[data_end - 1] == ' ' or rowbuf[data_end - 1] == '\t')) data_end -= 1;

        const y = top + row;
        ops.wmove(win, @intCast(y), @intCast(left)) catch return error.NoRoom;
        var col: usize = 0;
        while (col < width) : (col += 1) {
            const in_data = col < data_end;
            const ch = if (in_data) rowbuf[col] else field.pad;
            const attrs = if (in_data) field.fore else field.back;
            addch.waddch(win, @as(attr.chtype, ch) | (attrs & attr.A_ATTRIBUTES)) catch |err| switch (err) {
                // The corner cell is written before the wrap is refused; C's
                // waddnstr stops at the first failure and resumes next row.
                error.CannotScroll => break,
                error.OutOfBounds => return error.NoRoom,
            };
        }
    }
}

/// C post_form: check the form fits its window, mark it posted and display
/// every field. The per-field window and page setup are later PRs.
pub fn postForm(form: *Form) Error!void {
    if (form.isPosted()) return error.Posted;
    if (form.fields.len == 0) return error.NotConnected;

    const win = form.targetWindow() orelse return error.BadArgument;
    if (form.cols > win.width() or form.rows > win.height()) return error.NoRoom;

    form.status |= POSTED;
    errdefer form.status &= ~POSTED;

    for (form.fields) |field| {
        try renderField(win, field);
    }

    if (form.current) |current| {
        ops.wmove(win, current.top, current.left) catch return error.NoRoom;
        form.currow = current.top;
        form.curcol = current.left;
    }
}

/// C unpost_form: erase the form window and clear the posted state. The
/// caller-owned window is not deleted.
pub fn unpostForm(form: *Form) Error!void {
    if (!form.isPosted()) return error.NotPosted;
    if (form.targetWindow()) |win| ops.werase(win);
    form.status &= ~POSTED;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn expectText(win: *window.Window, y: usize, x: usize, expected: []const u8) !void {
    for (expected, 0..) |ch, i| {
        try std.testing.expectEqual(@as(c_int, ch), (try win.getCell(y, x + i)).chars[0]);
    }
}

fn expectWindowRow(win: *window.Window, y: usize, expected: []const u8) !void {
    try std.testing.expectEqual(win.width(), expected.len);
    try expectText(win, y, 0, expected);
}

fn expectBlankWindow(win: *window.Window) !void {
    for (0..win.height()) |y| {
        for (0..win.width()) |x| {
            try std.testing.expectEqual(@as(c_int, ' '), (try win.getCell(y, x)).chars[0]);
        }
    }
}

fn expectCellAttr(win: *window.Window, y: usize, x: usize, expected: attr.chtype) !void {
    try std.testing.expectEqual(expected, (try win.getCell(y, x)).attr);
}

/// Test helper: give a field a wider buffer row, as dynamic growth would.
/// The C ABI grows the real buffer; the merged slice has no growth path yet,
/// so the test rewrites the owned buffer and dcols directly.
fn widenBuffer(allocator: std.mem.Allocator, field: *Field, new_dcols: usize) !void {
    const cells = field.drows * new_dcols;
    const buf = try allocator.alloc(u8, cells + 1);
    @memset(buf[0..cells], ' ');
    buf[cells] = 0;
    for (0..field.drows) |row| {
        const old = row * field.dcols;
        const new = row * new_dcols;
        const len = @min(field.dcols, new_dcols);
        @memcpy(buf[new..][0..len], field.buf[old..][0..len]);
    }
    allocator.free(field.buf);
    field.buf = buf;
    field.dcols = new_dcols;
}

test "newField allocates blank terminated buffers" {
    const allocator = std.testing.allocator;
    const field = try newField(allocator, 2, 3, 1, 2, 1, 2);
    defer freeField(field, allocator) catch unreachable;

    try std.testing.expectEqual(@as(usize, 2), field.rows);
    try std.testing.expectEqual(@as(usize, 3), field.cols);
    try std.testing.expectEqual(@as(i32, 1), field.top);
    try std.testing.expectEqual(@as(i32, 2), field.left);
    try std.testing.expectEqual(@as(usize, 3), field.drows);
    try std.testing.expectEqual(@as(usize, 3), field.dcols);
    try std.testing.expectEqual(@as(usize, 1), field.nrow);
    try std.testing.expectEqual(@as(usize, 2), field.nbuf);
    try std.testing.expectEqual(@as(usize, 9), field.bufferLength());
    try std.testing.expectEqual(@as(usize, 30), field.buf.len);
    try std.testing.expect(field.isSelectable());
    try std.testing.expectEqual(@as(?*Form, null), field.form);

    var b: usize = 0;
    while (b <= 2) : (b += 1) {
        const base = b * 10;
        for (field.buf[base .. base + 9]) |c| {
            try std.testing.expectEqual(@as(u8, ' '), c);
        }
        try std.testing.expectEqual(@as(u8, 0), field.buf[base + 9]);
    }
    try std.testing.expectEqual(@as(usize, 9), getFieldBuffer(field, 0).?.len);
    try std.testing.expectEqual(@as(?[]const u8, null), getFieldBuffer(field, 3));
}

test "newField rejects zero dimensions, negative origins and overflow" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.BadArgument, newField(allocator, 0, 3, 0, 0, 0, 0));
    try std.testing.expectError(error.BadArgument, newField(allocator, 2, 0, 0, 0, 0, 0));
    try std.testing.expectError(error.BadArgument, newField(allocator, 2, 3, -1, 0, 0, 0));
    try std.testing.expectError(error.BadArgument, newField(allocator, 2, 3, 0, -1, 0, 0));
    try std.testing.expectError(
        error.BadArgument,
        newField(allocator, std.math.maxInt(usize), 2, 0, 0, 0, 0),
    );
    try std.testing.expectError(
        error.BadArgument,
        newField(allocator, 1, 1, 0, 0, 0, std.math.maxInt(usize)),
    );
}

test "setFieldBuffer copies, truncates and blanks like C" {
    const allocator = std.testing.allocator;
    const field = try newField(allocator, 1, 5, 0, 0, 0, 1);
    defer freeField(field, allocator) catch unreachable;

    try setFieldBuffer(field, 0, "abc");
    try std.testing.expectEqualStrings("abc  ", getFieldBuffer(field, 0).?);
    try std.testing.expectEqual(@as(u8, 0), field.buf[5]);

    // Longer values are cut at the buffer length; the terminator stays.
    try setFieldBuffer(field, 0, "toolong");
    try std.testing.expectEqualStrings("toolo", getFieldBuffer(field, 0).?);
    try std.testing.expectEqual(@as(u8, 0), field.buf[5]);

    // An embedded NUL blanks the rest.
    try setFieldBuffer(field, 0, "xy\x00zz");
    try std.testing.expectEqualStrings("xy   ", getFieldBuffer(field, 0).?);

    // Buffers are independent.
    try setFieldBuffer(field, 1, "12345");
    try std.testing.expectEqualStrings("xy   ", getFieldBuffer(field, 0).?);
    try std.testing.expectEqualStrings("12345", getFieldBuffer(field, 1).?);

    try setFieldBuffer(field, 0, "");
    try std.testing.expectEqualStrings("     ", getFieldBuffer(field, 0).?);

    try std.testing.expectError(error.BadArgument, setFieldBuffer(field, 2, "x"));
}

test "setFieldBuffer fills rows across the buffer geometry" {
    const allocator = std.testing.allocator;
    const field = try newField(allocator, 2, 3, 0, 0, 0, 0);
    defer freeField(field, allocator) catch unreachable;

    try setFieldBuffer(field, 0, "abcdef");
    try std.testing.expectEqualStrings("abcdef", getFieldBuffer(field, 0).?);
    try std.testing.expectEqualStrings("abc", getFieldBuffer(field, 0).?[0..3]);
    try std.testing.expectEqualStrings("def", getFieldBuffer(field, 0).?[3..6]);
}

test "dupField copies geometry, options and buffers independently" {
    const allocator = std.testing.allocator;
    const original = try newField(allocator, 1, 4, 0, 0, 1, 1);
    defer freeField(original, allocator) catch unreachable;

    try setFieldBuffer(original, 0, "test");
    try setFieldBuffer(original, 1, "more");
    original.opts &= ~O_WRAP;

    const copy = try dupField(original, allocator, 2, 3);
    defer freeField(copy, allocator) catch unreachable;

    try std.testing.expectEqual(@as(i32, 2), copy.top);
    try std.testing.expectEqual(@as(i32, 3), copy.left);
    try std.testing.expectEqual(original.rows, copy.rows);
    try std.testing.expectEqual(original.cols, copy.cols);
    try std.testing.expectEqual(original.drows, copy.drows);
    try std.testing.expectEqual(original.nbuf, copy.nbuf);
    try std.testing.expectEqual(original.opts, copy.opts);
    try std.testing.expectEqual(@as(?*Form, null), copy.form);
    try std.testing.expectEqualStrings("test", getFieldBuffer(copy, 0).?[0..4]);
    try std.testing.expectEqualStrings("more", getFieldBuffer(copy, 1).?[0..4]);

    // The buffers are separate allocations.
    try setFieldBuffer(copy, 0, "zzzz");
    try std.testing.expectEqualStrings("test", getFieldBuffer(original, 0).?[0..4]);

    try std.testing.expectError(error.BadArgument, dupField(original, allocator, -1, 0));
}

test "moveField repositions only disconnected fields" {
    const allocator = std.testing.allocator;
    const field = try newField(allocator, 1, 2, 0, 0, 0, 0);

    try moveField(field, 3, 4);
    try std.testing.expectEqual(@as(i32, 3), field.top);
    try std.testing.expectEqual(@as(i32, 4), field.left);

    try std.testing.expectError(error.BadArgument, moveField(field, -1, 0));
    try std.testing.expectError(error.BadArgument, moveField(field, 0, -1));
    try std.testing.expectEqual(@as(i32, 3), field.top);

    const fields = try allocator.alloc(*Field, 1);
    fields[0] = field;
    const form = try newForm(allocator, fields);
    try std.testing.expectError(error.Connected, moveField(field, 1, 1));

    // After the form releases it the field is movable again.
    try freeForm(form, allocator);
    try moveField(field, 1, 1);
    try std.testing.expectEqual(@as(i32, 1), field.top);
    try freeField(field, allocator);
}

test "newForm connects fields, sizes the form and tracks the current field" {
    const allocator = std.testing.allocator;
    const first = try newField(allocator, 1, 5, 0, 0, 0, 0);
    defer freeField(first, allocator) catch unreachable;
    const second = try newField(allocator, 2, 3, 2, 1, 0, 0);
    defer freeField(second, allocator) catch unreachable;
    const third = try newField(allocator, 1, 2, 1, 6, 0, 0);
    defer freeField(third, allocator) catch unreachable;

    const fields = try allocator.alloc(*Field, 3);
    fields[0] = first;
    fields[1] = second;
    fields[2] = third;

    const form = try newForm(allocator, fields);

    try std.testing.expectEqual(@as(usize, 3), form.fieldCount());
    try std.testing.expectEqual(@as(usize, 4), form.rows);
    try std.testing.expectEqual(@as(usize, 8), form.cols);
    for (fields, 0..) |field, index| {
        try std.testing.expectEqual(form, field.form.?);
        try std.testing.expectEqual(index, field.index);
    }
    try std.testing.expectEqual(first, form.current.?);
    try std.testing.expectEqual(@as(?usize, 0), form.currentIndex());

    // Next and prev walk the array and wrap.
    try std.testing.expectEqual(second, try form.nextField());
    try std.testing.expectEqual(third, try form.nextField());
    try std.testing.expectEqual(first, try form.nextField());
    try std.testing.expectEqual(third, try form.prevField());
    try std.testing.expectEqual(second, try form.prevField());

    // A non-selectable field is skipped in both directions.
    third.opts &= ~O_ACTIVE;
    try std.testing.expect(!third.isSelectable());
    try std.testing.expectEqual(first, try form.nextField());
    try std.testing.expectEqual(second, try form.nextField());
    try std.testing.expectEqual(first, try form.prevField());

    try form.setCurrentField(first);
    try std.testing.expectEqual(first, form.current.?);
    try std.testing.expectError(error.RequestDenied, form.setCurrentField(third));

    // With no selectable field left, movement is denied and current stays.
    first.opts &= ~O_VISIBLE;
    second.opts &= ~O_ACTIVE;
    try std.testing.expectError(error.RequestDenied, form.nextField());
    try std.testing.expectError(error.RequestDenied, form.prevField());
    try std.testing.expectEqual(first, form.current.?);

    // Freeing detaches the fields without destroying them.
    try freeForm(form, allocator);
    for ([_]*Field{ first, second, third }) |field| {
        try std.testing.expectEqual(@as(?*Form, null), field.form);
    }
}

test "setCurrentField rejects fields from another form" {
    const allocator = std.testing.allocator;
    const mine = try newField(allocator, 1, 2, 0, 0, 0, 0);
    defer freeField(mine, allocator) catch unreachable;
    const theirs = try newField(allocator, 1, 2, 0, 0, 0, 0);
    defer freeField(theirs, allocator) catch unreachable;

    const a = try allocator.alloc(*Field, 1);
    a[0] = mine;
    const form_a = try newForm(allocator, a);
    defer freeForm(form_a, allocator) catch unreachable;

    const b = try allocator.alloc(*Field, 1);
    b[0] = theirs;
    const form_b = try newForm(allocator, b);
    defer freeForm(form_b, allocator) catch unreachable;

    try std.testing.expectError(error.RequestDenied, form_a.setCurrentField(theirs));
    try form_a.setCurrentField(mine);
}

test "newForm rejects empty arrays and already connected fields" {
    const allocator = std.testing.allocator;

    const empty = try allocator.alloc(*Field, 0);
    defer allocator.free(empty);
    try std.testing.expectError(error.BadArgument, newForm(allocator, empty));

    const connected = try newField(allocator, 1, 1, 0, 0, 0, 0);
    const other = try newField(allocator, 1, 1, 0, 0, 0, 0);
    const one = try allocator.alloc(*Field, 1);
    one[0] = connected;
    const form = try newForm(allocator, one);

    const two = try allocator.alloc(*Field, 2);
    two[0] = connected;
    two[1] = other;
    try std.testing.expectError(error.Connected, newForm(allocator, two));
    allocator.free(two);
    try std.testing.expectEqual(@as(?*Form, null), other.form);
    try std.testing.expectEqual(form, connected.form.?);

    try freeForm(form, allocator);
    try freeField(connected, allocator);
    try freeField(other, allocator);
}

test "postForm paints field buffers and unpostForm erases the window" {
    const allocator = std.testing.allocator;
    const win = try window.create(allocator, 5, 20, 0, 0, 0);
    defer window.destroy(win, allocator);

    const first = try newField(allocator, 1, 5, 0, 0, 0, 0);
    defer freeField(first, allocator) catch unreachable;
    const second = try newField(allocator, 2, 4, 1, 6, 0, 0);
    defer freeField(second, allocator) catch unreachable;

    try setFieldBuffer(first, 0, "hello");
    try setFieldBuffer(second, 0, "1234abcd");

    const fields = try allocator.alloc(*Field, 2);
    fields[0] = first;
    fields[1] = second;
    const form = try newForm(allocator, fields);
    defer freeForm(form, allocator) catch unreachable;

    try std.testing.expectEqual(@as(usize, 3), form.rows);
    try std.testing.expectEqual(@as(usize, 10), form.cols);
    try std.testing.expect(!form.isPosted());

    // Without a window slot there is nothing to post into.
    try std.testing.expectError(error.BadArgument, postForm(form));

    // A window smaller than the form is E_NO_ROOM.
    const small = try window.create(allocator, 2, 4, 0, 0, 0);
    defer window.destroy(small, allocator);
    try setFormWin(form, small);
    try std.testing.expectError(error.NoRoom, postForm(form));
    try std.testing.expect(!form.isPosted());

    try setFormWin(form, win);
    try postForm(form);
    try std.testing.expect(form.isPosted());
    try std.testing.expectError(error.Posted, postForm(form));
    try std.testing.expectError(error.Posted, setFormWin(form, small));

    try expectWindowRow(win, 0, "hello               ");
    try expectWindowRow(win, 1, "      1234          ");
    try expectWindowRow(win, 2, "      abcd          ");
    try expectWindowRow(win, 3, "                    ");
    try expectWindowRow(win, 4, "                    ");

    try unpostForm(form);
    try std.testing.expect(!form.isPosted());
    try expectBlankWindow(win);
    try std.testing.expectError(error.NotPosted, unpostForm(form));

    // Posting again repaints the same content.
    try postForm(form);
    try expectText(win, 0, 0, "hello");
    try expectText(win, 1, 6, "1234");
    try unpostForm(form);

    // A posted form cannot be freed.
    try postForm(form);
    try std.testing.expectError(error.Posted, freeForm(form, allocator));
    try unpostForm(form);
}

test "postForm paints buffer text with fore and padding with back" {
    const allocator = std.testing.allocator;
    const win = try window.create(allocator, 2, 8, 0, 0, 0);
    defer window.destroy(win, allocator);

    const field = try newField(allocator, 1, 6, 0, 0, 0, 0);
    defer freeField(field, allocator) catch unreachable;
    try setFieldFore(field, attr.A_BOLD);
    try setFieldBack(field, attr.A_UNDERLINE);
    try setFieldPad(field, '.');
    // "a b" is data, including the inner space, up to the last non-blank.
    try setFieldBuffer(field, 0, "a b");

    const list = try allocator.alloc(*Field, 1);
    list[0] = field;
    const form = try newForm(allocator, list);
    defer freeForm(form, allocator) catch unreachable;
    try setFormWin(form, win);
    try postForm(form);
    defer unpostForm(form) catch {};

    try expectText(win, 0, 0, "a b...");
    // Data cells carry fore, padding cells the pad with back.
    try expectCellAttr(win, 0, 0, attr.A_BOLD);
    try expectCellAttr(win, 0, 1, attr.A_BOLD);
    try expectCellAttr(win, 0, 2, attr.A_BOLD);
    try expectCellAttr(win, 0, 3, attr.A_UNDERLINE);
    try expectCellAttr(win, 0, 4, attr.A_UNDERLINE);
    try expectCellAttr(win, 0, 5, attr.A_UNDERLINE);
    // Cells outside the field rectangle are untouched.
    try expectCellAttr(win, 0, 6, attr.A_NORMAL);
}

test "postForm writes a field that ends in the window corner" {
    const allocator = std.testing.allocator;
    const win = try window.create(allocator, 2, 4, 0, 0, 0);
    defer window.destroy(win, allocator);

    const field = try newField(allocator, 1, 4, 1, 0, 0, 0);
    defer freeField(field, allocator) catch unreachable;
    try setFieldBuffer(field, 0, "wxyz");

    const fields = try allocator.alloc(*Field, 1);
    fields[0] = field;
    const form = try newForm(allocator, fields);
    defer freeForm(form, allocator) catch unreachable;

    try setFormWin(form, win);
    try postForm(form);
    try expectWindowRow(win, 1, "wxyz");
    try std.testing.expectEqual(@as(i32, 1), form.currow);
    try std.testing.expectEqual(@as(i32, 0), form.curcol);
    try unpostForm(form);
}

test "field attributes, justification, pad, status and userptr round-trip" {
    const allocator = std.testing.allocator;
    const field = try newField(allocator, 1, 4, 0, 0, 0, 0);
    defer freeField(field, allocator) catch unreachable;

    // Defaults match _nc_Default_Field.
    try std.testing.expectEqual(attr.A_NORMAL, fieldFore(field));
    try std.testing.expectEqual(attr.A_NORMAL, fieldBack(field));
    try std.testing.expectEqual(@as(i16, NO_JUSTIFICATION), fieldJust(field));
    try std.testing.expectEqual(@as(u8, ' '), fieldPad(field));
    try std.testing.expect(!fieldStatus(field));
    try std.testing.expectEqual(@as(?*anyopaque, null), fieldUserptr(field));
    try std.testing.expect(!newPage(field));

    try setFieldFore(field, attr.A_REVERSE | attr.A_BOLD);
    try setFieldBack(field, attr.A_UNDERLINE);
    try std.testing.expectEqual(attr.A_REVERSE | attr.A_BOLD, fieldFore(field));
    try std.testing.expectEqual(attr.A_UNDERLINE, fieldBack(field));

    // Character bits are not a valid attribute.
    try std.testing.expectError(error.BadArgument, setFieldFore(field, 0x1));
    try std.testing.expectError(error.BadArgument, setFieldBack(field, 0x1));

    try setFieldJust(field, JUSTIFY_RIGHT);
    try std.testing.expectEqual(@as(i16, JUSTIFY_RIGHT), fieldJust(field));
    try std.testing.expectError(error.BadArgument, setFieldJust(field, 4));

    try setFieldPad(field, '|');
    try std.testing.expectEqual(@as(u8, '|'), fieldPad(field));
    try std.testing.expectError(error.BadArgument, setFieldPad(field, 0x1));

    setFieldStatus(field, true);
    try std.testing.expect(fieldStatus(field));
    setFieldStatus(field, false);
    try std.testing.expect(!fieldStatus(field));

    var payload: u32 = 7;
    setFieldUserptr(field, &payload);
    try std.testing.expectEqual(@as(?*anyopaque, &payload), fieldUserptr(field));

    // Buffer 0 writes mark the field changed.
    try setFieldBuffer(field, 0, "abc");
    try std.testing.expect(fieldStatus(field));
    setFieldStatus(field, false);
    try setFieldBuffer(field, 0, "x");
    try std.testing.expect(fieldStatus(field));
}

test "dupField copies attributes and linkField shares buffers" {
    const allocator = std.testing.allocator;
    var field: ?*Field = try newField(allocator, 1, 4, 0, 0, 0, 0);
    defer if (field) |alive| freeField(alive, allocator) catch unreachable;
    const original = field.?;

    try setFieldFore(original, attr.A_BOLD);
    try setFieldJust(original, JUSTIFY_CENTER);
    try setFieldPad(original, '.');
    var payload: u32 = 9;
    setFieldUserptr(original, &payload);
    try setMaxField(original, 0);

    const copy = try dupField(original, allocator, 1, 2);
    defer freeField(copy, allocator) catch unreachable;
    try std.testing.expectEqual(attr.A_BOLD, fieldFore(copy));
    try std.testing.expectEqual(@as(i16, JUSTIFY_CENTER), fieldJust(copy));
    try std.testing.expectEqual(@as(u8, '.'), fieldPad(copy));
    try std.testing.expectEqual(@as(?*anyopaque, &payload), fieldUserptr(copy));
    try std.testing.expectEqual(@as(?*Field, null), copy.link);

    const linked = try linkField(original, allocator, 2, 0);
    defer freeField(linked, allocator) catch unreachable;
    try std.testing.expectEqual(@as(i32, 2), linked.top);
    try std.testing.expectEqual(original.buf.ptr, linked.buf.ptr);

    try setFieldBuffer(original, 0, "hi");
    try std.testing.expectEqualStrings("hi", getFieldBuffer(linked, 0).?[0..2]);
    // The linked write marks the whole chain changed.
    setFieldStatus(original, false);
    setFieldStatus(linked, false);
    try setFieldBuffer(linked, 0, "yo");
    try std.testing.expect(fieldStatus(original));
    try std.testing.expect(fieldStatus(linked));

    // Freeing one chain member keeps the shared buffer for the other.
    try freeField(original, allocator);
    field = null;
    try std.testing.expectEqualStrings("yo", getFieldBuffer(linked, 0).?[0..2]);
}

test "dupField carries the field type descriptor" {
    const allocator = std.testing.allocator;
    const field = try newField(allocator, 1, 2, 0, 0, 0, 0);
    defer freeField(field, allocator) catch unreachable;

    // Without a type the optional slot is null, so a driver's parallel
    // validators slice keeps a null entry for this field.
    try std.testing.expectEqual(@as(?*anyopaque, null), field.type_descriptor);

    var descriptor: u32 = 1; // Stands in for a C FIELDTYPE pointer.
    field.type_descriptor = &descriptor;
    const copy = try dupField(field, allocator, 1, 0);
    defer freeField(copy, allocator) catch unreachable;

    // The descriptor is copied by identity, like C's _nc_Copy_Type.
    try std.testing.expectEqual(@as(?*anyopaque, &descriptor), copy.type_descriptor);
}

test "pages split at new-page fields and setFormPage moves the current field" {
    const allocator = std.testing.allocator;
    const first = try newField(allocator, 1, 2, 0, 0, 0, 0);
    defer freeField(first, allocator) catch unreachable;
    const second = try newField(allocator, 1, 2, 1, 0, 0, 0);
    defer freeField(second, allocator) catch unreachable;
    const third = try newField(allocator, 1, 2, 2, 0, 0, 0);
    defer freeField(third, allocator) catch unreachable;

    try setNewPage(second, true);
    try std.testing.expect(newPage(second));

    const list = try allocator.alloc(*Field, 3);
    list[0] = first;
    list[1] = second;
    list[2] = third;
    const form = try newForm(allocator, list);
    defer freeForm(form, allocator) catch unreachable;

    // A connected field cannot change its page break.
    try std.testing.expectError(error.Connected, setNewPage(first, true));

    try std.testing.expectEqual(@as(usize, 2), form.pages.len);
    try std.testing.expectEqual(Page{ .pmin = 0, .pmax = 0 }, form.pages[0]);
    try std.testing.expectEqual(Page{ .pmin = 1, .pmax = 2 }, form.pages[1]);
    try std.testing.expectEqual(@as(i16, 0), first.page);
    try std.testing.expectEqual(@as(i16, 1), second.page);
    try std.testing.expectEqual(@as(i16, 1), third.page);
    try std.testing.expectEqual(@as(i32, 0), form.formPage());

    try form.setFormPage(1);
    try std.testing.expectEqual(@as(i32, 1), form.formPage());
    try std.testing.expectEqual(second, form.current.?);

    try std.testing.expectError(error.BadArgument, form.setFormPage(2));
    try std.testing.expectError(error.BadArgument, form.setFormPage(-1));
    try std.testing.expectEqual(@as(i32, 1), form.formPage());

    // Back to page 0 selects the first field there.
    try form.setFormPage(0);
    try std.testing.expectEqual(first, form.current.?);
}

test "setFields replaces the connected fields and an empty array disconnects" {
    const allocator = std.testing.allocator;
    const first = try newField(allocator, 1, 2, 0, 0, 0, 0);
    defer freeField(first, allocator) catch unreachable;
    const second = try newField(allocator, 1, 3, 1, 0, 0, 0);
    defer freeField(second, allocator) catch unreachable;

    const list = try allocator.alloc(*Field, 1);
    list[0] = first;
    const form = try newForm(allocator, list);
    defer freeForm(form, allocator) catch unreachable;

    const replacement = try allocator.alloc(*Field, 1);
    replacement[0] = second;
    try setFields(form, allocator, replacement);
    try std.testing.expectEqual(@as(?*Form, null), first.form);
    try std.testing.expectEqual(form, second.form.?);
    try std.testing.expectEqual(second, form.current.?);
    try std.testing.expectEqual(@as(usize, 1), form.fieldCount());
    // The form grew to the new field's extent.
    try std.testing.expectEqual(@as(usize, 2), form.rows);
    try std.testing.expectEqual(@as(usize, 3), form.cols);

    // A field connected to another form is refused and changes nothing.
    const other_field = try newField(allocator, 1, 1, 0, 0, 0, 0);
    const other_list = try allocator.alloc(*Field, 1);
    other_list[0] = other_field;
    const other = try newForm(allocator, other_list);
    defer freeField(other_field, allocator) catch unreachable;
    defer freeForm(other, allocator) catch unreachable;

    const foreign = try allocator.alloc(*Field, 1);
    foreign[0] = other_field;
    try std.testing.expectError(error.Connected, setFields(form, allocator, foreign));
    allocator.free(foreign);
    try std.testing.expectEqual(second, form.current.?);

    // NULL in C disconnects every field.
    const empty = try allocator.alloc(*Field, 0);
    try setFields(form, allocator, empty);
    try std.testing.expectEqual(@as(?*Form, null), second.form);
    try std.testing.expectEqual(@as(?*Field, null), form.current);
    try std.testing.expectEqual(@as(i32, -1), form.formPage());
    try std.testing.expectEqual(@as(usize, 0), form.fieldCount());
}

test "setMaxField tracks the may-grow status of dynamic fields" {
    const allocator = std.testing.allocator;
    const field = try newField(allocator, 1, 4, 0, 0, 0, 0);
    defer freeField(field, allocator) catch unreachable;

    // A static field rejects a maximum below its buffer width.
    try std.testing.expectError(error.BadArgument, setMaxField(field, 2));
    try std.testing.expectError(error.BadArgument, setMaxField(field, -1));

    field.opts &= ~O_STATIC;
    try setMaxField(field, 8);
    try std.testing.expectEqual(@as(i32, 8), field.maxgrow);
    try std.testing.expect(field.isGrowable());

    // Zero means unlimited growth.
    try setMaxField(field, 0);
    try std.testing.expect(field.isGrowable());

    // A maximum the field already fits stops growth.
    try setMaxField(field, 4);
    try std.testing.expect(!field.isGrowable());

    // Back to static clears growth.
    field.opts |= O_STATIC;
    try setMaxField(field, 0);
    try std.testing.expect(!field.isGrowable());
}

test "dataAhead reports off-screen rows of a posted multi-row field" {
    const allocator = std.testing.allocator;
    const win = try window.create(allocator, 6, 10, 0, 0, 0);
    defer window.destroy(win, allocator);

    const field = try newField(allocator, 1, 3, 0, 0, 1, 0);
    defer freeField(field, allocator) catch unreachable;
    const single = try newField(allocator, 1, 3, 3, 0, 0, 0);
    defer freeField(single, allocator) catch unreachable;

    const list = try allocator.alloc(*Field, 2);
    list[0] = field;
    list[1] = single;
    const form = try newForm(allocator, list);
    defer freeForm(form, allocator) catch unreachable;
    try setFormWin(form, win);

    // Not posted: no off-screen data is reported.
    try std.testing.expect(!form.dataAhead());
    try std.testing.expect(!form.dataBehind());

    try postForm(form);
    defer unpostForm(form) catch {};
    // The off-screen row starts blank.
    try std.testing.expect(!form.dataAhead());

    // Six cells fill both buffer rows, the second one off-screen.
    try setFieldBuffer(field, 0, "abcdef");
    try std.testing.expect(form.dataAhead());

    // A single-line field has no hidden columns.
    try form.setCurrentField(single);
    try setFieldBuffer(single, 0, "xyz");
    try std.testing.expect(!form.dataAhead());
}

test "dataAhead and dataBehind follow C's scroll origin truth table" {
    const allocator = std.testing.allocator;
    const win = try window.create(allocator, 6, 10, 0, 0, 0);
    defer window.destroy(win, allocator);

    // Multi-row field: 2 visible rows of 4 over 4 buffer rows.
    const multi = try newField(allocator, 2, 4, 0, 0, 2, 0);
    defer freeField(multi, allocator) catch unreachable;
    // Single-line field widened to 8 buffer columns over 4 visible ones,
    // standing in for a dynamic field.
    const single = try newField(allocator, 1, 4, 3, 0, 0, 0);
    defer freeField(single, allocator) catch unreachable;
    try widenBuffer(allocator, single, 8);

    const list = try allocator.alloc(*Field, 2);
    list[0] = multi;
    list[1] = single;
    const form = try newForm(allocator, list);
    defer freeForm(form, allocator) catch unreachable;
    try setFormWin(form, win);

    // Not posted: C returns false for both.
    try std.testing.expect(!form.dataAhead());
    try std.testing.expect(!form.dataBehind());

    try postForm(form);
    defer unpostForm(form) catch {};

    // At the origin with blank off-screen rows neither is set.
    try std.testing.expect(!form.dataAhead());
    try std.testing.expect(!form.dataBehind());

    // Data on an off-screen row is ahead, nothing is behind yet.
    try setFieldBuffer(multi, 0, "abcdefghijkl");
    try std.testing.expect(form.dataAhead());
    try std.testing.expect(!form.dataBehind());

    // A cursor past the visible rows scrolls the origin down...
    multi.cursor = 2 * multi.dcols;
    try std.testing.expect(form.dataBehind());
    // ...so only the last row is still checked for data ahead.
    try std.testing.expect(!form.dataAhead());
    try setFieldBuffer(multi, 0, "abcdefghijklmnop");
    try std.testing.expect(form.dataAhead());

    // A cursor inside the visible rows stays at the origin.
    multi.cursor = multi.dcols;
    try std.testing.expect(!form.dataBehind());

    // Single-line fields scroll by columns: 4 visible of 8, cursor at 4.
    try form.setCurrentField(single);
    try setFieldBuffer(single, 0, "abcdefgh");
    single.cursor = 0;
    try std.testing.expect(!form.dataBehind());
    try std.testing.expect(form.dataAhead());
    single.cursor = 4;
    try std.testing.expect(form.dataBehind());
    try std.testing.expect(form.dataAhead());

    // Trailing blanks are padding in the C window model even when the field
    // pad is not a space: the window keeps the pad past the data end.
    try setFieldPad(single, '.');
    try setFieldBuffer(single, 0, "abcd    ");
    single.cursor = 0;
    try std.testing.expect(!form.dataAhead());
    try std.testing.expect(!form.dataBehind());
}

test "form options, hooks and userptr round-trip" {
    const allocator = std.testing.allocator;
    const field = try newField(allocator, 1, 2, 0, 0, 0, 0);
    defer freeField(field, allocator) catch unreachable;
    const list = try allocator.alloc(*Field, 1);
    list[0] = field;
    const form = try newForm(allocator, list);
    defer freeForm(form, allocator) catch unreachable;

    try std.testing.expectEqual(ALL_FORM_OPTS, form.formOpts());
    form.setFormOpts(0);
    try std.testing.expectEqual(@as(FormOptions, 0), form.formOpts());
    form.formOptsOn(O_NL_OVERLOAD);
    try std.testing.expectEqual(O_NL_OVERLOAD, form.formOpts());
    form.formOptsOff(O_NL_OVERLOAD);
    try std.testing.expectEqual(@as(FormOptions, 0), form.formOpts());
    // Unknown bits are dropped, as the C implementation masks them.
    form.setFormOpts(0xff);
    try std.testing.expectEqual(ALL_FORM_OPTS, form.formOpts());

    const Hooks = struct {
        fn call(_: *Form) callconv(.c) void {}
    };
    form.setFormInit(Hooks.call);
    form.setFieldTerm(Hooks.call);
    try std.testing.expectEqual(@as(?FormHook, Hooks.call), form.formInit());
    try std.testing.expectEqual(@as(?FormHook, Hooks.call), form.fieldTerm());
    try std.testing.expectEqual(@as(?FormHook, null), form.formTerm());

    var payload: u32 = 3;
    form.setFormUserptr(&payload);
    try std.testing.expectEqual(@as(?*anyopaque, &payload), form.formUserptr());
}
