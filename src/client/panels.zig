//! Side panels, separate from the toolbar:
//! - Challenges (top right): every challenge, with a check mark once solved.
//!   Each user has one board of their own up at a time; this panel only
//!   ever deals with yours. Drag one onto the canvas to place its board
//!   (replacing yours); click to place it in view, or to jump to it if it's
//!   the one you have up. The active row has a close button that removes
//!   your board, and a SAVE button: grey while the board
//!   fails, green when it passes and isn't saved yet (nothing is saved until
//!   it's clicked) or differs from what's saved, SAVED when it matches.
//! - Components (top left): what you saved. One row per challenge
//!   component, then your custom components. Drag one onto the canvas (or
//!   click) to paste it. EDIT opens it on its board to change it (then
//!   SAVE). Every row also has a delete button (click twice: X, then
//!   DEL). NEW in the title puts up a custom board; while one is up, the
//!   panel's first rows are its controls: the name (click, then type) and
//!   +IN / +OUT (add a pin), SAVE and X (close the board).
//! Input handling lives in Editor (see `ui_drag`); this file does layout,
//! hit testing and drawing.
const std = @import("std");
const Editor = @import("Editor.zig");
const gpu = @import("gpu.zig");
const font = @import("font.zig");
const theme = @import("theme.zig");
const challenge = @import("challenge.zig");
const custom = @import("custom.zig");
const protocol = @import("shared").protocol;

pub const Item = union(enum) {
    /// Index into `challenge.list`.
    challenge: u8,
    /// A saved challenge component (same index).
    component: u8,
    /// A custom component (index into `Editor.customs`).
    custom: u8,
};

const Side = enum { left, right };

const Layout = struct {
    x: f32,
    y: f32,
    w: f32,
    pad: f32,
    title_h: f32,
    row: f32,
    rows: usize,
    cell: f32,

    fn height(l: Layout) f32 {
        return l.title_h + @as(f32, @floatFromInt(l.rows)) * l.row + l.pad;
    }

    fn rowY(l: Layout, i: usize) f32 {
        return l.y + l.title_h + @as(f32, @floatFromInt(i)) * l.row;
    }
};

fn layout(ed: *const Editor, side: Side, rows: usize) Layout {
    const d = ed.dpr();
    const w = @round(180 * d);
    const margin = @round(12 * d);
    return .{
        .x = if (side == .left) margin else ed.width - margin - w,
        .y = margin,
        .w = w,
        .pad = @round(6 * d),
        .title_h = @round(26 * d),
        .row = @round(24 * d),
        .rows = rows,
        .cell = @max(1, @round(2 * d)),
    };
}

fn challenges(ed: *const Editor) Layout {
    return layout(ed, .right, challenge.list.len);
}

/// A row of the components panel.
const CompRow = union(enum) {
    /// The custom board's name.
    name_field,
    /// +IN +OUT ... SAVE X for the custom board.
    controls,
    /// A challenge component (challenge id).
    component: u8,
    /// A custom component (index into `Editor.customs`).
    custom: u8,
    hint: []const u8,
};

const max_comp_rows = 3 + challenge.list.len + custom.max_count;

const CompRows = struct {
    rows: [max_comp_rows]CompRow = undefined,
    len: usize = 0,

    fn add(r: *CompRows, row: CompRow) void {
        r.rows[r.len] = row;
        r.len += 1;
    }

    fn slice(r: *const CompRows) []const CompRow {
        return r.rows[0..r.len];
    }
};

fn compRows(ed: *const Editor) CompRows {
    var r: CompRows = .{};
    if (ed.activeCustom() != null) {
        r.add(.name_field);
        r.add(.controls);
    }
    const first = r.len;
    for (ed.blueprints, 0..) |bp, id| if (bp != null) r.add(.{ .component = @intCast(id) });
    for (ed.customs.items, 0..) |_, i| r.add(.{ .custom = @intCast(i) });
    if (r.len == first) {
        r.add(.{ .hint = "SAVE A SOLVED" });
        r.add(.{ .hint = "CHALLENGE OR" });
        r.add(.{ .hint = "CLICK NEW" });
    }
    return r;
}

fn components(ed: *const Editor, rows: usize) Layout {
    return layout(ed, .left, rows);
}

/// A button at the right end of row `i`: x, y, w, h (screen px).
/// `right` = gap between the panel's right edge and the button.
fn rowButton(l: Layout, i: usize, right: f32, w: f32, d: f32) [4]f32 {
    return .{ l.x + l.w - right - w, l.rowY(i) + @round(3 * d), w, l.row - @round(6 * d) };
}

/// A button at `left` px from the panel's left edge in row `i`.
fn leftButton(l: Layout, i: usize, left: f32, w: f32, d: f32) [4]f32 {
    return .{ l.x + left, l.rowY(i) + @round(3 * d), w, l.row - @round(6 * d) };
}

fn textButtonWidth(l: Layout, label: []const u8, d: f32) f32 {
    return font.width(label, l.cell) + @round(10 * d);
}

fn closeButton(l: Layout, i: usize, d: f32) [4]f32 {
    return rowButton(l, i, @round(6 * d), l.row - @round(6 * d), d);
}

fn saveButton(l: Layout, i: usize, d: f32) [4]f32 {
    const close = closeButton(l, i, d);
    return rowButton(l, i, @round(10 * d) + close[2], textButtonWidth(l, "SAVED", d), d);
}

/// Component rows: delete at the right end, EDIT left of it.
fn deleteButton(l: Layout, i: usize, d: f32) [4]f32 {
    return rowButton(l, i, @round(6 * d), textButtonWidth(l, "DEL", d), d);
}

fn editButton(l: Layout, i: usize, d: f32) [4]f32 {
    const del = deleteButton(l, i, d);
    return rowButton(l, i, @round(10 * d) + del[2], textButtonWidth(l, "EDIT", d), d);
}

fn addInButton(l: Layout, i: usize, d: f32) [4]f32 {
    return leftButton(l, i, l.pad, textButtonWidth(l, "+IN", d), d);
}

fn addOutButton(l: Layout, i: usize, d: f32) [4]f32 {
    const in = addInButton(l, i, d);
    return leftButton(l, i, l.pad + in[2] + @round(4 * d), textButtonWidth(l, "+OUT", d), d);
}

/// NEW, at the right end of the components panel's title.
fn newButton(l: Layout, d: f32) [4]f32 {
    const w = textButtonWidth(l, "NEW", d);
    return .{ l.x + l.w - @round(6 * d) - w, l.y + @round(4 * d), w, l.title_h - @round(8 * d) };
}

/// The challenge that's up, if any.
fn activeChallenge(ed: *const Editor) ?u8 {
    const b = ed.activeBoard() orelse return null;
    return if (b.isCustom()) null else b.id;
}

fn inRect(sx: f32, sy: f32, x: f32, y: f32, w: f32, h: f32) bool {
    return sx >= x and sx < x + w and sy >= y and sy < y + h;
}

fn inButton(sx: f32, sy: f32, r: [4]f32) bool {
    return inRect(sx, sy, r[0], r[1], r[2], r[3]);
}

pub fn hit(ed: *const Editor, sx: f32, sy: f32) ?Editor.UiHit {
    const d = ed.dpr();
    const c = challenges(ed);
    if (inRect(sx, sy, c.x, c.y, c.w, c.height())) {
        for (0..c.rows) |i| {
            if (!inRect(sx, sy, c.x, c.rowY(i), c.w, c.row)) continue;
            const id: u8 = @intCast(i);
            if (activeChallenge(ed) == id) {
                if (inButton(sx, sy, closeButton(c, i, d))) return .close_challenge;
                if (inButton(sx, sy, saveButton(c, i, d))) return .save_challenge;
            }
            return .{ .item = .{ .challenge = id } };
        }
        return .panel;
    }
    const rows = compRows(ed);
    const p = components(ed, rows.len);
    if (inRect(sx, sy, p.x, p.y, p.w, p.height())) {
        if (inButton(sx, sy, newButton(p, d))) return .new_custom;
        for (rows.slice(), 0..) |row, i| {
            if (!inRect(sx, sy, p.x, p.rowY(i), p.w, p.row)) continue;
            switch (row) {
                .name_field => return .custom_name,
                .controls => {
                    if (inButton(sx, sy, addInButton(p, i, d))) return .{ .add_pin = .input };
                    if (inButton(sx, sy, addOutButton(p, i, d))) return .{ .add_pin = .output };
                    if (inButton(sx, sy, closeButton(p, i, d))) return .close_challenge;
                    if (inButton(sx, sy, saveButton(p, i, d))) return .save_challenge;
                },
                .component => |id| {
                    if (inButton(sx, sy, deleteButton(p, i, d))) return .{ .delete_component = id };
                    if (inButton(sx, sy, editButton(p, i, d))) return .{ .edit_component = id };
                    return .{ .item = .{ .component = id } };
                },
                .custom => |k| {
                    if (inButton(sx, sy, deleteButton(p, i, d))) return .{ .delete_custom = k };
                    if (inButton(sx, sy, editButton(p, i, d))) return .{ .edit_custom = k };
                    return .{ .item = .{ .custom = k } };
                },
                .hint => {},
            }
            return .panel;
        }
        return .panel;
    }
    return null;
}

fn drawPanel(b: *gpu.Batch, l: Layout, title: []const u8, d: f32) void {
    const border = @max(1, @round(d));
    const at: gpu.Anchor = .{ .screen = .{ l.x, l.y } };
    b.rect(at, .{ -border, -border }, .{ l.w + 2 * border, l.height() + 2 * border }, @round(9 * d), theme.surface0);
    b.rect(at, .{ 0, 0 }, .{ l.w, l.height() }, @round(8 * d), theme.mantle);
    b.text(at, .{ l.pad + @round(4 * d), @round((l.title_h - font.height(l.cell)) / 2) }, l.cell, title, theme.overlay0);
}

/// Row background, name on the left, `right` text ending `right_inset`
/// before the row's right padding.
fn drawRow(ed: *const Editor, b: *gpu.Batch, l: Layout, i: usize, item: ?Item, name: []const u8, name_color: u32, right: []const u8, right_color: u32, right_inset: f32) void {
    const d = ed.dpr();
    const at: gpu.Anchor = .{ .screen = .{ l.x, l.rowY(i) } };
    if (item) |it| {
        const dragged = if (ed.ui_drag) |drag| std.meta.eql(drag.item, it) else false;
        const hovered = if (ed.toolbar_hover) |h| h == .item and std.meta.eql(h.item, it) else false;
        if (dragged or hovered) b.rect(at, .{ @round(4 * d), 0 }, .{ l.w - @round(8 * d), l.row }, @round(5 * d), theme.surface0);
    }
    const ty = @round((l.row - font.height(l.cell)) / 2);
    b.text(at, .{ l.pad + @round(4 * d), ty }, l.cell, name, name_color);
    if (right.len > 0) {
        b.text(at, .{ l.w - l.pad - @round(4 * d) - right_inset - font.width(right, l.cell), ty }, l.cell, right, right_color);
    }
}

fn drawButton(b: *gpu.Batch, l: Layout, r: [4]f32, label: []const u8, color: u32, hovered: bool, d: f32) void {
    const at: gpu.Anchor = .{ .screen = .{ r[0], r[1] } };
    if (hovered) b.rect(at, .{ 0, 0 }, .{ r[2], r[3] }, @round(4 * d), theme.surface1);
    b.text(at, .{ @round((r[2] - font.width(label, l.cell)) / 2), @round((r[3] - font.height(l.cell)) / 2) }, l.cell, label, color);
}

fn hovering(ed: *const Editor, h: Editor.UiHit) bool {
    return if (ed.toolbar_hover) |cur| std.meta.eql(cur, h) else false;
}

/// SAVE / SAVED for the board that's up: green when there's something to
/// save (`new`: nothing saved yet; `unsaved`: changed), grey otherwise.
fn drawSave(ed: *const Editor, b: *gpu.Batch, l: Layout, r: [4]f32, d: f32) void {
    switch (ed.save_state) {
        .new, .unsaved => drawButton(b, l, r, "SAVE", theme.toggle_on, hovering(ed, .save_challenge), d),
        .saved => drawButton(b, l, r, "SAVED", theme.overlay0, false, d),
        .failing, .none => drawButton(b, l, r, "SAVE", theme.surface1, false, d),
    }
}

/// A component's delete button: X, then DEL once clicked (a second click
/// deletes).
fn drawDelete(ed: *const Editor, b: *gpu.Batch, l: Layout, r: [4]f32, item: Item, h: Editor.UiHit, d: f32) void {
    if (std.meta.eql(ed.pending_delete, @as(?Item, item))) {
        drawButton(b, l, r, "DEL", theme.red, true, d);
    } else {
        const dh = hovering(ed, h);
        drawButton(b, l, r, "X", if (dh) theme.red else theme.overlay0, dh, d);
    }
}

fn drawClose(ed: *const Editor, b: *gpu.Batch, l: Layout, r: [4]f32, d: f32) void {
    const h = hovering(ed, .close_challenge);
    drawButton(b, l, r, "X", if (h) theme.red else theme.overlay0, h, d);
}

pub fn draw(ed: *const Editor, b: *gpu.Batch) void {
    const d = ed.dpr();

    const c = challenges(ed);
    drawPanel(b, c, "CHALLENGES", d);
    for (challenge.list, 0..) |ch, i| {
        const id: u8 = @intCast(i);
        var buf: [16]u8 = undefined;
        const board = ed.boardFor(id);
        var right: []const u8 = "";
        var right_color = theme.subtext;
        // Score of the last PLAY run of the circuit as it is (none until run).
        const score = if (board) |bd| ed.lastRunScore(bd) else null;
        if (score != null and score.? < challenge.combos(&ch)) {
            right = std.fmt.bufPrint(&buf, "{d}/{d}", .{ score.?, challenge.combos(&ch) }) catch "";
        } else if (ed.blueprints[i] != null or score != null) {
            right = &.{font.check};
            right_color = theme.toggle_on;
        }
        if (activeChallenge(ed) != id) {
            drawRow(ed, b, c, i, .{ .challenge = id }, ch.name, theme.text, right, right_color, 0);
            continue;
        }
        // The challenge that's up: accent name, a close button and a save
        // button (live only when the board passes and isn't saved as is).
        const close = closeButton(c, i, d);
        const save = saveButton(c, i, d);
        drawClose(ed, b, c, close, d);
        drawSave(ed, b, c, save, d);
        drawRow(ed, b, c, i, .{ .challenge = id }, ch.name, theme.accent, right, right_color, close[2] + save[2] + @round(8 * d));
    }

    const rows = compRows(ed);
    const p = components(ed, rows.len);
    drawPanel(b, p, "COMPONENTS", d);
    const new = newButton(p, d);
    const new_h = hovering(ed, .new_custom);
    drawButton(b, p, new, "NEW", if (new_h) theme.accent else theme.subtext, new_h, d);
    for (rows.slice(), 0..) |row, i| switch (row) {
        .hint => |text| drawRow(ed, b, p, i, null, text, theme.overlay0, "", 0, 0),
        .name_field => {
            const board = ed.activeCustom().?;
            var buf: [16]u8 = undefined;
            const name = protocol.nameSlice(&board.name);
            const text = if (name.len == 0 and !ed.name_focus)
                "NAME: CLICK HERE"
            else
                std.fmt.bufPrint(&buf, "NAME: {s}", .{name}) catch "";
            const color = if (ed.name_focus) theme.accent else if (name.len == 0) theme.overlay0 else theme.text;
            drawRow(ed, b, p, i, null, text, color, "", 0, 0);
            if (ed.name_focus) {
                // Text cursor: a bar after the name.
                const x = p.pad + @round(4 * d) + font.width(text, p.cell) + p.cell;
                const y = @round((p.row - font.height(p.cell)) / 2);
                b.rect(.{ .screen = .{ p.x, p.rowY(i) } }, .{ x, y }, .{ p.cell, font.height(p.cell) }, 0, theme.accent);
            }
        },
        .controls => {
            inline for (.{ challenge.PinKind.input, challenge.PinKind.output }) |kind| {
                const r = if (kind == .input) addInButton(p, i, d) else addOutButton(p, i, d);
                const label = if (kind == .input) "+IN" else "+OUT";
                const h = hovering(ed, .{ .add_pin = kind });
                drawButton(b, p, r, label, if (!ed.canAddPin(kind)) theme.surface1 else if (h) theme.accent else theme.subtext, h, d);
            }
            drawClose(ed, b, p, closeButton(p, i, d), d);
            drawSave(ed, b, p, saveButton(p, i, d), d);
        },
        .component => |id| {
            var buf: [16]u8 = undefined;
            const gates = std.fmt.bufPrint(&buf, "{d}N", .{ed.blueprints[id].?.gates()}) catch "";
            const del = deleteButton(p, i, d);
            const edit = editButton(p, i, d);
            const editing = activeChallenge(ed) == id;
            drawRow(ed, b, p, i, .{ .component = id }, challenge.list[id].name, if (editing) theme.accent else theme.text, gates, theme.overlay0, edit[2] + del[2] + @round(8 * d));
            const h = hovering(ed, .{ .edit_component = id });
            drawButton(b, p, edit, "EDIT", if (h) theme.accent else theme.subtext, h, d);
            drawDelete(ed, b, p, del, .{ .component = id }, .{ .delete_component = id }, d);
        },
        .custom => |k| {
            const cc = &ed.customs.items[k];
            var buf: [16]u8 = undefined;
            const gates = std.fmt.bufPrint(&buf, "{d}N", .{cc.bp.gates()}) catch "";
            const del = deleteButton(p, i, d);
            const edit = editButton(p, i, d);
            const editing = if (ed.activeCustom()) |board| std.mem.eql(u8, protocol.nameSlice(&board.name), cc.nameText()) else false;
            drawRow(ed, b, p, i, .{ .custom = k }, cc.nameText(), if (editing) theme.accent else theme.text, gates, theme.overlay0, edit[2] + del[2] + @round(8 * d));
            const eh = hovering(ed, .{ .edit_custom = k });
            drawButton(b, p, edit, "EDIT", if (eh) theme.accent else theme.subtext, eh, d);
            drawDelete(ed, b, p, del, .{ .custom = k }, .{ .delete_custom = k }, d);
        },
    };
}
