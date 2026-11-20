//! Client-side state: camera, our cursor, remote cursors, input routing to
//! tools, and preparation of GPU data for each frame.
//!
//! Challenge boards are tested by PLAY (see playback.zig), not on every
//! edit: `run` steps through the active board's truth table, and while it
//! plays the board is drawn from `run_powered` / `run_gates` (that row's
//! circuit state, computed locally) instead of the live `powered` /
//! `gate_states`. Nothing is sent to the server for it, so other users keep
//! seeing the real pins. Any edit to the board's circuit drops the results;
//! `passedLastRun` is the one predicate save gating goes through.
//! Components (see "Challenges, boards and blueprints") are only created
//! when the user asks: a passing challenge board offers a green SAVE (and
//! a prompt on the board), and nothing is kept until it's clicked. NEW (in
//! the components panel) puts up a custom board: the user adds pins with
//! +IN / +OUT, types a name while the name field has focus, and SAVEs it as
//! a custom component, which pastes, opens (EDIT) and deletes like the rest.
const std = @import("std");
const protocol = @import("shared").protocol;

const Camera = @import("Camera.zig");
const gpu = @import("gpu.zig");
const grid = @import("grid.zig");
const circuit = @import("circuit.zig");
const gate = @import("gate.zig");
const challenge = @import("challenge.zig");
const playback = @import("playback.zig");
const selection = @import("selection.zig");
const blueprint = @import("blueprint.zig");
const clipboard = @import("clipboard.zig");
const custom = @import("custom.zig");
const panels = @import("panels.zig");
const frame_mod = @import("frame.zig");
const pinwire = @import("pinwire.zig");
const font = @import("font.zig");
const input = @import("input.zig");
const tools = @import("tools.zig");
const bindings = @import("bindings.zig");
const theme = @import("theme.zig");
const Tool = @import("Tool.zig");
const platform = @import("platform.zig");

const Editor = @This();

comptime {
    std.debug.assert(theme.wire_palette.len == protocol.wire_color_count);
}

gpa: std.mem.Allocator,
camera: Camera = .{},

/// Viewport in device pixels.
width: f32 = 1,
height: f32 = 1,

/// Our user id, assigned by the server (0 = not connected yet).
my_id: u32 = 0,
connected: bool = false,

active_tool: tools.Id = .pointer,
/// Tool used while a key is held (see `bindings.Action.hold_tool`).
held_tool: ?tools.Id = null,
held_key_buf: [16]u8 = undefined,
held_key_len: usize = 0,
/// The tool that received pointerDown keeps the pointer until pointerUp.
pointer_owner: ?tools.Id = null,
/// A press that started on the toolbar; swallowed until release.
pointer_on_toolbar: bool = false,
/// Toolbar element under the pointer (for hover styling).
toolbar_hover: ?UiHit = null,
/// Canvas cell under the pointer (null when off-canvas or over the UI).
hover_cell: ?grid.Cell = null,

/// Last pointer position in device pixels.
pointer_sx: f32 = 0,
pointer_sy: f32 = 0,
pointer_inside: bool = false,

remote: std.AutoArrayHashMapUnmanaged(u32, RemoteCursor) = .empty,
/// What we last told the server (null = hidden).
sent_cursor: ?[2]f32 = null,
/// Local replica of the shared tiles (wires, toggles, ...), per cell layer.
tiles: std.AutoArrayHashMapUnmanaged(grid.Node, protocol.Tile) = .empty,
/// Local replica of the explicit connections between tiles.
links: std.AutoArrayHashMapUnmanaged(grid.Link, void) = .empty,
/// Nodes carrying power (derived from tiles + links; see circuit.zig).
powered: circuit.Powered = .empty,
/// Gate outputs, kept between evaluations so latches hold state.
gate_states: circuit.GateStates = .empty,
power_dirty: bool = true,
/// Challenge boards on the canvas (recomputed together with `powered`).
boards: std.ArrayList(challenge.Board) = .empty,
/// The PLAY run of the active board (`boards.items[0]`) and its results.
run: playback.Run = .{},
/// Fingerprint of the active board's circuit (see challenge.fingerprint)
/// as of the last recompute.
board_fingerprint: u64 = 0,
/// The circuit's state for the row on show while `run` plays (drawn
/// instead of `powered` / `gate_states`).
run_powered: circuit.Powered = .empty,
run_gates: circuit.GateStates = .empty,
/// A truth table row clicked to show on the board (see `peekRow`).
peek: ?struct { uid: u32, fingerprint: u64, row: usize } = null,
/// PLAY was refused for this board and circuit: an output isn't wired.
unwired: ?struct { uid: u32, fingerprint: u64 } = null,
/// What's selected with the pointer tool (see selection.zig).
selected: selection.Selection = .{},
/// What Ctrl/Cmd+C copied (see clipboard.zig): cells relative to its
/// top-left, no pins. Pasted as often as you like.
clip: ?blueprint.Blueprint = null,
/// Ctrl/Cmd+V is waiting for a click to place `clip` (cursor tool).
pasting: bool = false,
/// Local replica of the frames (challenge boards, pasted components).
frames: frame_mod.Frames = .empty,
/// Counter for new frame uids (see `newFrameUid`).
next_frame: u16 = 0,
/// Your copy of the passing circuit for each challenge you saved (by
/// challenge id), pasted from the components panel. Saved in the browser.
blueprints: [challenge.list.len]?blueprint.Blueprint = @splat(null),
/// Components you designed on a custom board, in panel order. Saved in the
/// browser (see custom.zig).
customs: std.ArrayList(Custom) = .empty,
/// Keys typed go to the custom board's name (see `typeName`).
name_focus: bool = false,
/// A custom component whose delete button was clicked once; a second click
/// deletes it.
pending_delete: ?u8 = null,
/// A press on a side-panel item; dragging it onto the canvas places it.
ui_drag: ?UiDrag = null,
/// Whether the challenge that's up could be saved (see `updateSaveState`).
save_state: SaveState = .none,

/// Color index for newly placed wires (`theme.wire_palette`).
wire_color: u8 = 0,
/// Rotation for newly placed gates (quarter turns clockwise from east).
gate_rot: gate.Rot = 0,
/// Modifier keys as of the latest input event (tools read this for
/// previews, e.g. Shift = place wire under).
mods: input.Mods = .{},

// ---- GPU state ----
frame_uniforms: gpu.Frame = undefined,
batch: gpu.Batch,
/// Instance data must be rebuilt and re-uploaded.
batch_dirty: bool = true,
/// Something changed that needs a redraw (camera, resize, ...).
needs_redraw: bool = true,
/// Keep drawing until this time (ms) for GPU-side animations.
animate_until: f64 = 0,
/// Times sent to the GPU are f32 ms relative to this, to keep precision.
epoch: f64 = 0,
now: f64 = 0,
last_time: f64 = 0,
status_buf: [96]u8 = undefined,
status_len: usize = 0,
/// A short message shown in the status bar until `flash_until` (see `flash`).
flash_buf: [40]u8 = undefined,
flash_len: usize = 0,
flash_until: f64 = 0,

css_cursor: []const u8 = "",

/// A remote cursor moves linearly from `from` to `to` over [t0, t1]. The
/// vertex shader evaluates this every frame, so the CPU only touches it when
/// a network update arrives.
const RemoteCursor = struct {
    from: [2]f32,
    to: [2]f32,
    t0: f64,
    t1: f64,

    fn at(rc: RemoteCursor, t: f64) [2]f32 {
        const span = rc.t1 - rc.t0;
        const k: f32 = if (span <= 0) 1 else @floatCast(std.math.clamp((t - rc.t0) / span, 0, 1));
        return .{ rc.from[0] + (rc.to[0] - rc.from[0]) * k, rc.from[1] + (rc.to[1] - rc.from[1]) * k };
    }
};

pub fn init(gpa: std.mem.Allocator) Editor {
    return .{ .gpa = gpa, .batch = .{ .gpa = gpa } };
}

pub const SaveState = enum {
    /// No board is up.
    none,
    /// Nothing can be saved: a challenge board that doesn't pass, or a
    /// custom board without a usable name or pins.
    failing,
    /// Could be saved, and no component exists for it yet (the user is
    /// offered SAVE; nothing is created until they click it).
    new,
    /// Could be saved, and differs from the saved component.
    unsaved,
    /// Matches the saved component.
    saved,
};

pub const Custom = struct {
    name: protocol.Name,
    bp: blueprint.Blueprint,

    pub fn nameText(c: *const Custom) []const u8 {
        return protocol.nameSlice(&c.name);
    }
};

pub const UiDrag = struct {
    item: panels.Item,
    /// Press position (device px).
    start: [2]f32,
    /// Moved far enough to count as a drag (otherwise it's a click).
    dragging: bool = false,
};

// ============================================================
// Challenges, boards and blueprints
// ============================================================

const store_prefix = "nand-canvas/blueprint/";
const b64 = std.base64.standard;

fn storeKey(buf: []u8, id: usize) []const u8 {
    return std.fmt.bufPrint(buf, store_prefix ++ "{s}", .{challenge.list[id].name}) catch unreachable;
}

/// Load saved blueprints (call once at startup).
pub fn loadBlueprints(ed: *Editor) void {
    for (0..challenge.list.len) |id| {
        var key_buf: [64]u8 = undefined;
        const text = platform.storeGet(ed.gpa, storeKey(&key_buf, id)) orelse continue;
        defer ed.gpa.free(text);
        const len = b64.Decoder.calcSizeForSlice(text) catch continue;
        const bytes = ed.gpa.alloc(u8, len) catch continue;
        defer ed.gpa.free(bytes);
        b64.Decoder.decode(bytes, text) catch continue;
        ed.blueprints[id] = blueprint.Blueprint.decode(ed.gpa, bytes, @intCast(id)) catch null;
    }
    ed.loadCustoms();
}

/// Decode a stored base64 blueprint (null if missing, blank or broken).
fn loadStored(ed: *Editor, key: []const u8, id: u8) ?blueprint.Blueprint {
    const text = platform.storeGet(ed.gpa, key) orelse return null;
    defer ed.gpa.free(text);
    if (text.len == 0) return null;
    const len = b64.Decoder.calcSizeForSlice(text) catch return null;
    const bytes = ed.gpa.alloc(u8, len) catch return null;
    defer ed.gpa.free(bytes);
    b64.Decoder.decode(bytes, text) catch return null;
    return blueprint.Blueprint.decode(ed.gpa, bytes, id) catch null;
}

fn loadCustoms(ed: *Editor) void {
    const text = platform.storeGet(ed.gpa, custom.index_key) orelse return;
    defer ed.gpa.free(text);
    var names: [custom.max_count]protocol.Name = undefined;
    const n = custom.parseIndex(text, &names);
    for (names[0..n]) |*name| {
        var key_buf: [64]u8 = undefined;
        const bp = ed.loadStored(custom.storeKey(&key_buf, protocol.nameSlice(name)), protocol.custom_challenge) orelse continue;
        ed.customs.append(ed.gpa, .{ .name = name.*, .bp = bp }) catch {
            var tmp = bp;
            tmp.deinit(ed.gpa);
        };
    }
}

/// Write the list of custom component names.
fn storeCustomIndex(ed: *Editor) void {
    var names: [custom.max_count]protocol.Name = undefined;
    for (ed.customs.items, 0..) |c, i| names[i] = c.name;
    var buf: [custom.max_count * (protocol.max_name_len + 1)]u8 = undefined;
    platform.storeSet(custom.index_key, custom.formatIndex(&buf, names[0..ed.customs.items.len]));
}

/// Store a blueprint as base64 under `key`.
fn storeBytes(ed: *Editor, key: []const u8, bp: *const blueprint.Blueprint) void {
    const bytes = bp.encode(ed.gpa) catch return;
    defer ed.gpa.free(bytes);
    const text = ed.gpa.alloc(u8, b64.Encoder.calcSize(bytes.len)) catch return;
    defer ed.gpa.free(text);
    platform.storeSet(key, b64.Encoder.encode(text, bytes));
}

/// The custom component called `name`.
pub fn customIndex(ed: *const Editor, name: []const u8) ?u8 {
    for (ed.customs.items, 0..) |*c, i| if (std.mem.eql(u8, c.nameText(), name)) return @intCast(i);
    return null;
}

/// The shared state selection and blueprints work on.
pub fn world(ed: *const Editor) selection.World {
    return .{ .tiles = &ed.tiles, .links = &ed.links, .frames = &ed.frames };
}

/// A frame uid nobody else picks: our user id in the high bits.
fn newFrameUid(ed: *Editor) u32 {
    ed.next_frame +%= 1;
    return (ed.my_id << 16) | ed.next_frame;
}

/// Create, change (same uid) or remove a frame, and sync it.
pub fn setFrame(ed: *Editor, f: frame_mod.Frame, on: bool) void {
    if (!ed.connected or ed.my_id == 0) return;
    if (on) {
        if (ed.frames.get(f.uid)) |cur| if (std.meta.eql(cur, f)) return;
        ed.frames.put(ed.gpa, f.uid, f) catch return;
    } else {
        if (!ed.frames.swapRemove(f.uid)) return;
    }
    var buf: [1 + @sizeOf(protocol.FrameOp)]u8 = undefined;
    const op: protocol.FrameOp = .{ .frame = f, .on = @intFromBool(on) };
    platform.send(protocol.encode(&buf, @backingInt(protocol.ClientTag.frame), op));
    ed.power_dirty = true; // boards depend on frames
    ed.rebuild();
}

/// Whether the board currently counts as passing its challenge: its last
/// PLAY run passed and the circuit is unchanged since. This is the one
/// predicate that gates saving a challenge's component (and updating it);
/// custom boards have no truth table and don't use it.
pub fn boardPasses(ed: *const Editor, board: *const challenge.Board) bool {
    return ed.passedLastRun(board);
}

/// Whether the board may be saved as a component: a challenge board that
/// passes, or a custom board with a usable name and at least one pin.
fn canSave(ed: *const Editor, board: *const challenge.Board) bool {
    if (!board.isCustom()) return ed.boardPasses(board);
    if (custom.nameProblem(protocol.nameSlice(&board.name)) != null) return false;
    return board.inputCount() + board.outputCount() > 0;
}

/// The saved component the board would replace, if any: its challenge's,
/// or for a custom board the custom component with its name.
fn savedFor(ed: *Editor, board: *const challenge.Board) ?*blueprint.Blueprint {
    if (board.isCustom()) {
        const i = ed.customIndex(protocol.nameSlice(&board.name)) orelse return null;
        return &ed.customs.items[i].bp;
    }
    return if (ed.blueprints[board.id]) |*bp| bp else null;
}

/// Save the board (size, pins, circuit) as a component: its challenge's, or
/// for a custom board the custom component with its name (replacing one
/// with that name). Only called when the user clicks SAVE.
fn store(ed: *Editor, board: *const challenge.Board) void {
    if (!ed.canSave(board)) return;
    var bp = blueprint.capture(ed.gpa, &ed.tiles, &ed.links, &ed.frames, board) catch return;
    var key_buf: [64]u8 = undefined;
    if (board.isCustom()) {
        const name = protocol.nameSlice(&board.name);
        if (ed.customIndex(name)) |i| {
            ed.customs.items[i].bp.deinit(ed.gpa);
            ed.customs.items[i].bp = bp;
        } else {
            if (ed.customs.items.len >= custom.max_count) return bp.deinit(ed.gpa);
            ed.customs.append(ed.gpa, .{ .name = board.name, .bp = bp }) catch return bp.deinit(ed.gpa);
            ed.storeCustomIndex();
        }
        ed.storeBytes(custom.storeKey(&key_buf, name), &bp);
        return;
    }
    if (ed.blueprints[board.id]) |*old| old.deinit(ed.gpa);
    ed.blueprints[board.id] = bp;
    ed.storeBytes(storeKey(&key_buf, board.id), &bp);
}

/// Delete custom component `i` (from the panel and from storage).
pub fn deleteCustom(ed: *Editor, i: u8) void {
    if (i >= ed.customs.items.len) return;
    var c = ed.customs.orderedRemove(i);
    defer c.bp.deinit(ed.gpa);
    var key_buf: [64]u8 = undefined;
    platform.storeSet(custom.storeKey(&key_buf, c.nameText()), "");
    ed.storeCustomIndex();
    ed.pending_delete = null;
    ed.power_dirty = true; // save state may change
    ed.rebuild();
}

/// Whether the board (size, pins, circuit) is the saved component.
fn matchesSaved(ed: *Editor, board: *const challenge.Board) bool {
    const saved = ed.savedFor(board) orelse return false;
    var bp = blueprint.capture(ed.gpa, &ed.tiles, &ed.links, &ed.frames, board) catch return false;
    defer bp.deinit(ed.gpa);
    const a = bp.encode(ed.gpa) catch return false;
    defer ed.gpa.free(a);
    const b = saved.encode(ed.gpa) catch return false;
    defer ed.gpa.free(b);
    return std.mem.eql(u8, a, b);
}

/// Recompute `save_state` for the board that's up. Nothing is ever saved
/// here: a board that could be saved is only offered (`new` / `unsaved`),
/// and kept when the user presses SAVE.
fn updateSaveState(ed: *Editor) void {
    const board = ed.activeBoard() orelse {
        ed.save_state = .none;
        ed.name_focus = false;
        return;
    };
    if (!board.isCustom()) ed.name_focus = false;
    if (!ed.canSave(board)) {
        ed.save_state = .failing;
    } else if (ed.savedFor(board) == null) {
        ed.save_state = .new;
    } else {
        ed.save_state = if (ed.matchesSaved(board)) .saved else .unsaved;
    }
}

/// Whether `board` passed its last PLAY run and is unchanged since: every
/// row of a completed run passed, for this board and circuit. Saving is
/// gated on this alone.
pub fn passedLastRun(ed: *const Editor, board: *const challenge.Board) bool {
    return ed.isActive(board) and ed.run.passed() and ed.run.isFor(board.uid, ed.board_fingerprint);
}

/// Rows that passed in `board`'s last completed run (null: no completed
/// run of the circuit as it is).
pub fn lastRunScore(ed: *const Editor, board: *const challenge.Board) ?usize {
    if (!ed.isActive(board) or ed.run.state != .done or !ed.run.isFor(board.uid, ed.board_fingerprint)) return null;
    return ed.run.passedRows();
}

/// Whether `board` is the one that's up (the only one PLAY runs on).
fn isActive(ed: *const Editor, board: *const challenge.Board) bool {
    return ed.boards.items.len > 0 and ed.boards.items[0].uid == board.uid;
}

/// PLAY / STOP on the active board: start a run, or stop the one playing
/// (dropping its results). With `instant`, every remaining row runs at once
/// (skip to the end).
pub fn togglePlay(ed: *Editor, instant: bool) void {
    ed.refreshPower(); // boards and fingerprint as of now
    if (ed.run.running() and !instant) {
        ed.run.clear();
    } else if (ed.boards.items.len > 0) {
        const board = &ed.boards.items[0];
        if (board.isCustom()) return; // no truth table to run
        if (!ed.run.running()) {
            // An unwired output reads 0 and would pass rows by accident.
            if (challenge.unwiredOutput(&ed.links, board) != null) {
                ed.unwired = .{ .uid = board.uid, .fingerprint = ed.board_fingerprint };
                ed.flash("OUTPUT NOT WIRED");
                return;
            }
            ed.run.start(board.uid, ed.board_fingerprint, board.challenge().table);
        }
        if (instant) ed.run.finish(ed, rowBits);
    }
    ed.peek = null;
    ed.updateSaveState();
    ed.rebuild();
}

/// Whether PLAY was refused on `board`, as it is, for an unwired output.
fn refusedUnwired(ed: *const Editor, board: *const challenge.Board) bool {
    const u = ed.unwired orelse return false;
    return ed.isActive(board) and u.uid == board.uid and u.fingerprint == ed.board_fingerprint;
}

/// A click on truth table row `k`: show that row on the active board, as one
/// PLAY step would (locally; nothing is sent, so others keep seeing the real
/// pins). Clicking the row on show again goes back to the live circuit.
/// Ignored while PLAY runs.
pub fn peekRow(ed: *Editor, k: usize) void {
    ed.refreshPower();
    if (ed.run.running()) return;
    const board = ed.activeBoard() orelse return;
    if (board.isCustom() or k >= challenge.combos(board.challenge())) return;
    ed.rebuild();
    if (ed.peekedRow() == k) {
        ed.peek = null;
        return;
    }
    _ = ed.rowBits(k);
    ed.peek = .{ .uid = board.uid, .fingerprint = ed.board_fingerprint, .row = k };
}

/// The clicked row on show (see `peekRow`), if it's still for the active
/// board's circuit as it is.
fn peekedRow(ed: *const Editor) ?usize {
    const p = ed.peek orelse return null;
    const board = ed.activeBoard() orelse return null;
    if (p.uid != board.uid or p.fingerprint != ed.board_fingerprint) return null;
    return p.row;
}

/// The row drawn on the active board instead of the live circuit: PLAY's
/// row on show, or a clicked one.
fn shownRow(ed: *const Editor) ?usize {
    if (ed.boards.items.len == 0) return null;
    return ed.run.current() orelse ed.peekedRow();
}

/// Evaluate row `k` of the active board into `run_powered` / `run_gates`.
fn rowBits(ed: *Editor, k: usize) u16 {
    return challenge.evalCombo(ed.gpa, &ed.tiles, &ed.links, &ed.boards.items[0], k, &ed.run_gates, &ed.run_powered) catch 0;
}

/// Advance a PLAY run. Rebuilds only when the row on show changes.
fn updateRun(ed: *Editor) void {
    if (!ed.run.running()) return;
    ed.refreshPower(); // an edit since last frame stops the run first
    switch (ed.run.tick(ed.now)) {
        .none => {},
        .show_row => {
            if (ed.boards.items.len == 0) {
                ed.run.clear();
            } else {
                ed.run.record(ed.rowBits(ed.run.row));
            }
            ed.rebuild();
        },
        .finished => {
            ed.updateSaveState();
            ed.rebuild();
        },
    }
}

/// Whether the board is drawn from the PLAY run (or a clicked row), not
/// the live circuit.
fn showingRun(ed: *const Editor) bool {
    return ed.shownRow() != null;
}

/// The board that's up (only one is at a time), if any.
pub fn activeBoard(ed: *const Editor) ?*const challenge.Board {
    return if (ed.boards.items.len > 0) &ed.boards.items[0] else null;
}

/// The custom board that's up, if any.
pub fn activeCustom(ed: *const Editor) ?*const challenge.Board {
    const b = ed.activeBoard() orelse return null;
    return if (b.isCustom()) b else null;
}

/// SAVE: keep the board that's up as a component, if it can be saved.
pub fn saveActive(ed: *Editor) void {
    if (ed.save_state != .new and ed.save_state != .unsaved) return;
    ed.store(&ed.boards.items[0]);
    ed.name_focus = false;
    ed.power_dirty = true; // recompute the save state
    ed.rebuild();
}

/// Default size of a new custom board.
const custom_size: grid.Cell = .{ .x = 12, .y = 9 };

/// NEW: put up an empty, unnamed custom board in view (replacing the board
/// that's up), with the name field focused. Steps right until the board's
/// area is clear.
pub fn newCustomBoard(ed: *Editor) bool {
    const start = ed.viewCenter();
    for (0..12) |k| {
        const center: grid.Cell = .{ .x = start.x + @as(i32, @intCast(k)) * (custom_size.x + 4), .y = start.y };
        const anchor: grid.Cell = .{ .x = center.x - @divTrunc(custom_size.x, 2), .y = center.y - @divTrunc(custom_size.y, 2) };
        if (!ed.areaFree(anchor, custom_size)) continue;
        ed.putBoard(.{ .uid = ed.newFrameUid(), .kind = .board, .challenge = protocol.custom_challenge, .anchor = anchor, .size = custom_size }, &.{});
        if (k > 0) ed.focus(center);
        ed.name_focus = true;
        return true;
    }
    return false;
}

/// Whether every cell of the rectangle is free (challenge pins count as
/// free: putting a board up removes them).
fn areaFree(ed: *const Editor, anchor: grid.Cell, size: grid.Cell) bool {
    var y = anchor.y;
    while (y < anchor.y + size.y) : (y += 1) {
        var x = anchor.x;
        while (x < anchor.x + size.x) : (x += 1) if (!ed.cellFree(.{ .x = x, .y = y }, true)) return false;
    }
    return true;
}

/// Whether the custom board that's up can take another pin of `kind`.
pub fn canAddPin(ed: *const Editor, kind: challenge.PinKind) bool {
    const board = ed.activeCustom() orelse return false;
    return switch (kind) {
        .input => board.inputCount() < protocol.max_challenge_inputs,
        .output => board.outputCount() < protocol.max_challenge_outputs,
    };
}

/// +IN / +OUT: add the next pin to the custom board that's up, on the first
/// free cell of its left (inputs) or right (outputs) edge, odd rows first so
/// pins start out spaced. Drag it elsewhere on the border afterwards.
pub fn addCustomPin(ed: *Editor, kind: challenge.PinKind) bool {
    if (!ed.canAddPin(kind)) return false;
    const board = ed.activeCustom().?;
    const index = if (kind == .input) board.inputCount() else board.outputCount();
    const x = if (kind == .input) board.anchor.x else board.anchor.x + board.size.x - 1;
    for ([_]i32{ 1, 0 }) |parity| {
        var dy: i32 = 1;
        while (dy < board.size.y - 1) : (dy += 1) {
            if (@mod(dy, 2) != parity) continue;
            const c: grid.Cell = .{ .x = x, .y = board.anchor.y + dy };
            if (!ed.cellFree(c, false)) continue;
            ed.setTile(.top(c), challenge.pinTile(protocol.custom_challenge, kind, index));
            return true;
        }
    }
    return false;
}

/// Remove a custom board's pin; later pins of its kind move down one index
/// (so the numbering stays 0, 1, 2...).
pub fn removeCustomPin(ed: *Editor, cell: grid.Cell) bool {
    const t = ed.tileAt(cell) orelse return false;
    const pin = challenge.pinOf(t) orelse return false;
    if (pin.id != protocol.custom_challenge) return false;
    const f = frame_mod.boardAt(&ed.frames, cell) orelse return false;
    ed.setTile(.top(cell), .{ .kind = .none });
    var later: std.ArrayList(grid.Cell) = .empty;
    defer later.deinit(ed.gpa);
    for (ed.tiles.keys(), ed.tiles.values()) |n, other| {
        if (n.layer != .top or !frame_mod.onBorder(f, n.cell)) continue;
        const p = challenge.pinOf(other) orelse continue;
        if (p.id == pin.id and p.kind == pin.kind and p.index > pin.index) later.append(ed.gpa, n.cell) catch {};
    }
    for (later.items) |c| {
        var moved = ed.tileAt(c).?;
        moved.part -= 1;
        ed.setTile(.top(c), moved);
    }
    return true;
}

/// A key typed while the custom board's name has focus. Returns whether it
/// was used: name characters (see custom.nameChar) are added, up to
/// `protocol.max_name_len`; Backspace deletes; Enter / Escape end editing.
fn typeName(ed: *Editor, k: input.Key) bool {
    if (!ed.name_focus or k.mods.primary() or k.mods.alt) return false;
    const board = ed.activeCustom() orelse {
        ed.name_focus = false;
        return false;
    };
    // The frame itself, not `board` (boards are only refreshed on redraw,
    // and several keys can arrive before that).
    var f = ed.frames.get(board.uid) orelse return false;
    const len = f.nameText().len;
    if (std.mem.eql(u8, k.key, "Enter") or std.mem.eql(u8, k.key, "Escape")) {
        ed.name_focus = false;
    } else if (std.mem.eql(u8, k.key, "Backspace")) {
        if (len > 0) f.name[len - 1] = 0;
    } else if (custom.nameChar(k.key)) |c| {
        if (len < protocol.max_name_len) f.name[len] = c;
    } else return false;
    ed.setFrame(f, true);
    ed.rebuild();
    return true;
}

/// Put up a board: replaces any board on the canvas, then adds the frame
/// and its pins (cells relative to the frame's anchor).
fn putBoard(ed: *Editor, f: frame_mod.Frame, pins: []const blueprint.Pin) void {
    ed.removeBoards();
    ed.setFrame(f, true);
    for (pins) |p| ed.setTile(.top(blueprint.shift(p.cell, f.anchor)), challenge.pinTile(f.challenge, p.pinKind(), p.index));
}

/// EDIT: put the component's challenge up (replacing the current one) at its
/// saved size, with its pins where they were and the saved circuit wired to
/// them, in view. Returns false if there's no room for it.
pub fn openComponent(ed: *Editor, id: u8) bool {
    const bp = if (ed.blueprints[id]) |*bp| bp else return false;
    return ed.openBlueprint(bp, id, @splat(0));
}

/// EDIT on custom component `i`: its custom board, named, with its pins and
/// circuit (save changes with SAVE).
pub fn openCustom(ed: *Editor, i: u8) bool {
    if (i >= ed.customs.items.len) return false;
    const c = &ed.customs.items[i];
    return ed.openBlueprint(&c.bp, protocol.custom_challenge, c.name);
}

fn openBlueprint(ed: *Editor, bp: *const blueprint.Blueprint, id: u8, name: protocol.Name) bool {
    const start = ed.viewCenter();
    for (0..12) |k| {
        const center: grid.Cell = .{ .x = start.x + @as(i32, @intCast(k)) * (bp.size.x + 4), .y = start.y };
        const origin = bp.originForCenter(center);
        if (!bp.fits(&ed.tiles, origin, true)) continue;
        ed.putBoard(.{ .uid = ed.newFrameUid(), .kind = .board, .challenge = id, .anchor = origin, .size = bp.size, .name = name }, bp.pins.items);
        ed.pasteCircuit(bp, origin);
        ed.focus(center);
        return true;
    }
    return false;
}

/// Place a blueprint's circuit (tiles, links, the links to its pins, and the
/// modules it contains) with the board's top-left at `origin`.
fn pasteCircuit(ed: *Editor, bp: *const blueprint.Blueprint, origin: grid.Cell) void {
    for (bp.frames.items) |sf| ed.setFrame(sf.frame(ed.newFrameUid(), origin), true);
    for (bp.tiles.items) |op| ed.setTile(blueprint.shiftNode(op.node, origin), op.tile);
    for (bp.links.items) |l| {
        const e = blueprint.shiftLink(l, origin).ends();
        ed.setLink(e[0], e[1], true);
    }
    for (bp.pin_links.items) |l| {
        const e = blueprint.shiftLink(l, origin).ends();
        ed.setLink(e[0], e[1], true);
    }
}

/// The first board on the canvas for challenge `id`.
pub fn boardFor(ed: *const Editor, id: u8) ?*const challenge.Board {
    for (ed.boards.items) |*board| if (board.id == id) return board;
    return null;
}

/// Paste component `id` centered on `center`: a module frame the size of its
/// board, a port where each pin was, and a copy of the circuit wired to
/// them. Returns false (placing nothing) if any of its cells is taken. The
/// pasted module is selected, ready to be moved with the cursor tool.
pub fn pasteBlueprint(ed: *Editor, id: u8, center: grid.Cell) bool {
    const bp = if (ed.blueprints[id]) |*bp| bp else return false;
    return ed.pasteModule(bp, id, @splat(0), center);
}

/// Paste custom component `i` (as `pasteBlueprint`). The module frame
/// carries the name, so other clients show it too.
pub fn pasteCustom(ed: *Editor, i: u8, center: grid.Cell) bool {
    if (i >= ed.customs.items.len) return false;
    const c = &ed.customs.items[i];
    return ed.pasteModule(&c.bp, protocol.custom_challenge, c.name, center);
}

/// Whether a component fits as a module at `origin`: its area is empty
/// and overlaps no other module.
fn moduleFits(ed: *const Editor, bp: *const blueprint.Blueprint, origin: grid.Cell) bool {
    return clipboard.moduleFits(ed.world(), origin, bp.size);
}

fn pasteModule(ed: *Editor, bp: *const blueprint.Blueprint, id: u8, name: protocol.Name, center: grid.Cell) bool {
    const origin = bp.originForCenter(center);
    if (!ed.moduleFits(bp, origin)) return false;
    ed.setFrame(.{ .uid = ed.newFrameUid(), .kind = .module, .challenge = id, .anchor = origin, .size = bp.size, .name = name }, true);
    for (bp.pins.items) |p| ed.setTile(.top(blueprint.shift(p.cell, origin)), .{ .kind = .port, .color = id, .part = p.index, .rot = p.kind });
    ed.pasteCircuit(bp, origin);
    ed.setTool(.pointer);
    ed.selected.clear();
    _ = selection.addItem(ed.gpa, ed.world(), origin, &ed.selected) catch {};
    ed.rebuild();
    return true;
}

/// The blueprint behind a component item (null for challenges).
fn itemBlueprint(ed: *const Editor, item: panels.Item) ?*const blueprint.Blueprint {
    return switch (item) {
        .challenge => null,
        .component => |id| if (ed.blueprints[id]) |*bp| bp else null,
        .custom => |i| if (i < ed.customs.items.len) &ed.customs.items[i].bp else null,
    };
}

/// Place a panel item centered on `center`.
fn placeItem(ed: *Editor, item: panels.Item, center: grid.Cell) bool {
    return switch (item) {
        .challenge => |id| ed.placeBoard(challenge.anchorForCenter(center, id), id),
        .component => |id| ed.pasteBlueprint(id, center),
        .custom => |i| ed.pasteCustom(i, center),
    };
}

/// The cell at the middle of the screen.
fn viewCenter(ed: *const Editor) grid.Cell {
    const w = ed.camera.toWorld(ed.width / 2, ed.height / 2);
    return grid.cellAt(w[0], w[1]);
}

/// Center the view on a cell.
fn focus(ed: *Editor, c: grid.Cell) void {
    const o = grid.origin(c);
    const s = ed.camera.scale();
    ed.camera.stop();
    ed.camera.x = o[0] + grid.size / 2 - ed.width / 2 / s;
    ed.camera.y = o[1] + grid.size / 2 - ed.height / 2 / s;
    ed.redraw();
    ed.rebuild();
}

/// A click (not a drag) on a panel item: jump to the challenge's board if
/// there is one, otherwise place the item in view, stepping right until it
/// fits.
fn clickItem(ed: *Editor, item: panels.Item) void {
    if (item == .challenge) if (ed.boardFor(item.challenge)) |board| {
        ed.focus(.{ .x = board.anchor.x + @divTrunc(board.size.x, 2), .y = board.anchor.y + @divTrunc(board.size.y, 2) });
        return;
    };
    const step: i32 = switch (item) {
        .challenge => |id| challenge.boardSize(&challenge.list[id]).x + 4,
        .component, .custom => if (ed.itemBlueprint(item)) |bp| bp.size.x + 3 else return,
    };
    const start = ed.viewCenter();
    for (0..12) |k| {
        const c: grid.Cell = .{ .x = start.x + @as(i32, @intCast(k)) * step, .y = start.y };
        if (ed.placeItem(item, c)) {
            if (k > 0) ed.focus(c);
            return;
        }
    }
    ed.flash("NO ROOM");
}

/// Ghost of what dropping `item` on `cell` would place.
fn drawItemGhost(ed: *Editor, b: *gpu.Batch, item: panels.Item, cell: grid.Cell) void {
    const d = ed.camera.dpr;
    switch (item) {
        .challenge => |id| {
            const anchor = challenge.anchorForCenter(cell, id);
            const fits = ed.boardFits(anchor, id);
            drawBoardBackground(b, anchor, challenge.boardSize(&challenge.list[id]), if (fits) theme.surface0 else theme.red, 0.25, d);
            var it = challenge.defaultPins(anchor, id);
            while (it.next()) |pin| drawTile(b, grid.origin(pin.cell), grid.size, pin.tile, .top, 0, false, theme.preview_alpha);
            drawBoardTitle(b, anchor, challenge.list[id].name, if (fits) "" else "NO ROOM", theme.red, theme.preview_alpha);
        },
        .component, .custom => {
            const bp = ed.itemBlueprint(item) orelse return;
            const id = if (item == .component) item.component else protocol.custom_challenge;
            const name: protocol.Name = if (item == .custom) ed.customs.items[item.custom].name else @splat(0);
            const origin = bp.originForCenter(cell);
            const fits = ed.moduleFits(bp, origin);
            drawModule(b, .{ .uid = 0, .kind = .module, .challenge = id, .anchor = origin, .size = bp.size, .name = name }, if (fits) theme.gate else theme.red, theme.preview_alpha, d);
            drawBlueprint(b, bp, id, origin, true);
        },
    }
}

/// A blueprint's circuit drawn translucently at `origin` (with ports where
/// its pins were, if `ports`).
fn drawBlueprint(b: *gpu.Batch, bp: *const blueprint.Blueprint, id: u8, origin: grid.Cell, ports: bool) void {
    for (bp.frames.items) |sf| drawModule(b, sf.frame(0, origin), theme.gate, theme.preview_alpha, 1);
    const Has = struct {
        fn has(p: *const blueprint.Blueprint, l: grid.Link) bool {
            return p.hasLink(l);
        }
    };
    if (ports) for (bp.pins.items) |p| {
        const n: grid.Node = .top(p.cell);
        drawTile(b, grid.origin(blueprint.shift(p.cell, origin)), grid.size, .{ .kind = .port, .color = id, .part = p.index, .rot = p.kind }, .top, grid.linkedSides(n, bp, Has.has), false, theme.preview_alpha);
    };
    for (bp.tiles.items) |op| {
        if (op.tile.kind == .nand) {
            if (op.tile.part == 0) {
                const rot = gate.rotOf(op.tile);
                drawGate(b, blueprint.shift(gate.anchorOf(op.node.cell, 0, rot), origin), 0, rot, theme.gate, theme.preview_alpha);
            }
            continue;
        }
        const pos = grid.origin(blueprint.shift(op.node.cell, origin));
        drawTile(b, pos, grid.size, op.tile, op.node.layer, grid.linkedSides(op.node, bp, Has.has), false, theme.preview_alpha);
    }
}

// ============================================================
// API for tools
// ============================================================

pub fn tool(ed: *const Editor) tools.Id {
    return ed.held_tool orelse ed.active_tool;
}

pub fn setTool(ed: *Editor, id: tools.Id) void {
    if (id == ed.active_tool) return;
    tools.get(ed.active_tool).deactivate(ed);
    ed.active_tool = id;
    ed.syncCursor();
    ed.rebuild();
}

/// Override the CSS cursor (tools call this e.g. while dragging).
pub fn setCursor(ed: *Editor, css: []const u8) void {
    if (std.mem.eql(u8, css, ed.css_cursor)) return;
    ed.css_cursor = css;
    platform.setCursor(css);
}

/// Request a redraw (camera or uniforms changed).
pub fn redraw(ed: *Editor) void {
    ed.needs_redraw = true;
}

/// Request rebuilding the sprite batch (overlay/content changed).
pub fn rebuild(ed: *Editor) void {
    ed.batch_dirty = true;
}

pub fn dpr(ed: *const Editor) f32 {
    return ed.camera.dpr;
}

pub fn syncCursor(ed: *Editor) void {
    ed.setCursor(tools.get(ed.tool()).css_cursor);
}

/// The cell under the pointer, if the pointer is on the canvas (not the UI).
/// Tools use this to preview what a click would do.
pub fn hoveredCell(ed: *const Editor) ?grid.Cell {
    return ed.hover_cell;
}

/// The top tile of a cell.
pub fn tileAt(ed: *const Editor, cell: grid.Cell) ?protocol.Tile {
    return ed.tiles.get(.top(cell));
}

/// Whether the cell's top layer is occupied.
pub fn hasTile(ed: *const Editor, cell: grid.Cell) bool {
    return ed.tiles.contains(.top(cell));
}

pub fn hasNode(ed: *const Editor, n: grid.Node) bool {
    return ed.tiles.contains(n);
}

/// Set a node's tile locally and sync it to everyone (no-op offline, since
/// the server's snapshot replaces local state on reconnect). `.none` clears
/// the node and removes its links; replacing one tile with another keeps them.
pub fn setTile(ed: *Editor, node: grid.Node, tile: protocol.Tile) void {
    if (!ed.connected or ed.my_id == 0) return;
    if (tile.kind == .none) {
        if (!ed.tiles.contains(node)) return;
        ed.clearNodeLocal(node);
    } else {
        if (ed.tiles.get(node)) |cur| if (std.meta.eql(cur, tile)) return;
        ed.tiles.put(ed.gpa, node, tile) catch return;
    }
    var buf: [1 + @sizeOf(protocol.TileOp)]u8 = undefined;
    const op: protocol.TileOp = .{ .node = node, .tile = tile };
    platform.send(protocol.encode(&buf, @backingInt(protocol.ClientTag.tile), op));
    ed.power_dirty = true;
    ed.rebuild();
}

/// Whether `c` is inside a pasted module. Its cells change only with the
/// module as a whole (move, delete, copy), never one at a time: tools don't
/// erase or place there.
pub fn locked(ed: *const Editor, c: grid.Cell) bool {
    return frame_mod.moduleAt(&ed.frames, c) != null;
}

/// Whether both cells are inside the same (outermost) module, so a link
/// between them would change its interior.
pub fn sameModule(ed: *const Editor, a: grid.Cell, b: grid.Cell) bool {
    const ma = frame_mod.moduleAt(&ed.frames, a) orelse return false;
    const mb = frame_mod.moduleAt(&ed.frames, b) orelse return false;
    return ma.uid == mb.uid;
}

/// Clear both layers of a cell (and every link touching them). If the top
/// tile is part of a gate, the whole gate goes. Cells inside a module are
/// left alone (see `locked`).
pub fn clearCell(ed: *Editor, cell: grid.Cell) void {
    if (ed.locked(cell)) return;
    ed.setTile(.under(cell), .{ .kind = .none });
    // Challenge pins go with their board, and a component's ports with the
    // component.
    if (ed.tileAt(cell)) |t| if (challenge.pinOf(t) != null or t.kind == .port) return;
    if (ed.tileAt(cell)) |t| if (t.kind == .nand) {
        const rot = gate.rotOf(t);
        const anchor = gate.anchorOf(cell, t.part, rot);
        for (0..gate.parts) |p| {
            const part: u8 = @intCast(p);
            const c = gate.partCell(anchor, part, rot);
            // Only remove cells that still belong to this gate.
            if (ed.tileAt(c)) |pt| if (pt.kind == .nand and pt.part == part and gate.rotOf(pt) == rot) ed.setTile(.top(c), .{ .kind = .none });
        }
        return;
    };
    ed.setTile(.top(cell), .{ .kind = .none });
}

/// Place a NAND gate in the square whose top-left cell is `anchor`, turned
/// `rot` quarter turns clockwise. Returns false (and places nothing) unless
/// all of its cells are free on the top layer.
pub fn placeGate(ed: *Editor, anchor: grid.Cell, rot: gate.Rot) bool {
    if (!ed.gateFits(anchor)) return false;
    for (0..gate.parts) |p| {
        const part: u8 = @intCast(p);
        ed.setTile(.top(gate.partCell(anchor, part, rot)), .{ .kind = .nand, .part = part, .rot = rot });
    }
    return true;
}

/// Whether the gate square at `anchor` is free (the same for any rotation)
/// and outside modules.
pub fn gateFits(ed: *const Editor, anchor: grid.Cell) bool {
    for (0..gate.parts) |p| {
        const c = gate.partCell(anchor, @intCast(p), 0);
        if (ed.hasTile(c) or ed.locked(c)) return false;
    }
    return true;
}

/// Whether a link may attach to node `n` from the neighbour across `side`.
/// Gate cells accept links only at their pins, from the pin's outer side.
fn acceptsLink(ed: *const Editor, n: grid.Node, side: protocol.Side) bool {
    if (n.layer != .top) return true;
    const t = ed.tiles.get(n) orelse return false;
    if (t.kind != .nand) return true;
    const pin = gate.pinOf(t.part) orelse return false;
    return gate.pinSide(pin, gate.rotOf(t)) == side;
}

fn sideToward(from: grid.Cell, to: grid.Cell) protocol.Side {
    if (to.x > from.x) return .east;
    if (to.x < from.x) return .west;
    if (to.y > from.y) return .south;
    return .north;
}

/// Whether clicking `cell` flips something (a toggle or a challenge input).
pub fn isFlippable(ed: *const Editor, cell: grid.Cell) bool {
    const t = ed.tileAt(cell) orelse return false;
    return t.kind == .toggle or t.kind == .input;
}

/// Flip a toggle or challenge input. Returns false if `cell` holds neither.
pub fn flipToggle(ed: *Editor, cell: grid.Cell) bool {
    if (!ed.isFlippable(cell)) return false;
    var t = ed.tileAt(cell).?;
    t.on = @intFromBool(t.on == 0);
    ed.setTile(.top(cell), t);
    return true;
}

/// Move everything selected by `d` cells, keeping links between moved nodes.
/// Returns false (and changes nothing) if a destination cell is taken. The
/// selection follows the move.
pub fn moveSelection(ed: *Editor, d: grid.Cell) bool {
    selection.prune(ed.world(), &ed.selected);
    if (d.x == 0 and d.y == 0) return true;
    return ed.transformSelection(.shift(d));
}

/// Turn the selection a quarter turn about its center (`dir` 1 = clockwise,
/// -1 = counter-clockwise): gates turn, wires, links and modules follow.
/// Refused, with a message, if a cell it would land on is taken.
pub fn rotateSelection(ed: *Editor, dir: i8) bool {
    selection.prune(ed.world(), &ed.selected);
    const t = selection.rotation(ed.world(), &ed.selected, dir) orelse return false;
    if (ed.transformSelection(t)) return true;
    ed.flash("NO ROOM TO ROTATE");
    return false;
}

/// Move / turn everything selected by `t` (see selection.Transform), keeping
/// links between moved nodes. Returns false (and changes nothing) if a
/// destination cell is taken.
fn transformSelection(ed: *Editor, t: selection.Transform) bool {
    const w = ed.world();
    if (!selection.canApply(w, &ed.selected, t)) return false;
    var p = selection.plan(ed.gpa, w, &ed.selected) catch return false;
    defer p.deinit(ed.gpa);
    // Remove first (dropping every touching link), then place, then relink,
    // so overlapping source and destination cells work out.
    for (p.nodes.items) |op| ed.setTile(op.node, .{ .kind = .none });
    for (p.nodes.items) |op| ed.setTile(t.node(op.node), t.tile(op.tile));
    for (p.links.items) |l| {
        const e = t.link(l).ends();
        ed.setLink(e[0], e[1], true);
    }
    for (p.frames.items) |f| ed.setFrame(t.frame(f), true);
    var cells: selection.Cells = .empty;
    for (ed.selected.cells.keys()) |c| cells.put(ed.gpa, t.cell(c), {}) catch {};
    ed.selected.cells.deinit(ed.gpa);
    ed.selected.cells = cells;
    ed.rebuild();
    return true;
}

/// Delete everything selected (tiles and module frames).
pub fn deleteSelection(ed: *Editor) void {
    selection.prune(ed.world(), &ed.selected);
    for (ed.selected.cells.keys()) |c| {
        ed.setTile(.under(c), .{ .kind = .none });
        ed.setTile(.top(c), .{ .kind = .none });
    }
    for (ed.selected.frames.keys()) |uid| if (ed.frames.get(uid)) |f| ed.setFrame(f, false);
    ed.selected.clear();
    ed.rebuild();
}

/// Copy the selection to the clipboard. Returns false if nothing is selected.
pub fn copySelection(ed: *Editor) bool {
    selection.prune(ed.world(), &ed.selected);
    const copy = (clipboard.capture(ed.gpa, ed.world(), &ed.selected) catch return false) orelse return false;
    if (ed.clip) |*old| old.deinit(ed.gpa);
    ed.clip = copy.bp;
    return true;
}

/// Copy the selection, then delete it.
pub fn cutSelection(ed: *Editor) void {
    if (ed.copySelection()) ed.deleteSelection();
}

/// Start pasting the clipboard: a ghost follows the pointer until a click
/// places it (see tools/pointer.zig) or Escape cancels.
pub fn startPaste(ed: *Editor) void {
    if (ed.clip == null) return;
    ed.setTool(.pointer);
    ed.pasting = true;
    ed.rebuild();
}

pub fn cancelPaste(ed: *Editor) void {
    ed.pasting = false;
    ed.rebuild();
}

/// Paste a copy with its top-left at `origin`, with new module uids, and
/// select it. Returns false (placing nothing) if it doesn't fit.
fn placeCopy(ed: *Editor, bp: *const blueprint.Blueprint, origin: grid.Cell) bool {
    if (!ed.connected or ed.my_id == 0) return false;
    if (!clipboard.fits(ed.world(), bp, origin)) return false;
    ed.pasteCircuit(bp, origin);
    clipboard.selectPasted(ed.gpa, ed.world(), bp, origin, &ed.selected) catch {};
    ed.rebuild();
    return true;
}

/// Place the clipboard centered on `center` and stop pasting. Returns false
/// (still pasting) if it doesn't fit there.
pub fn pasteAt(ed: *Editor, center: grid.Cell) bool {
    const bp = if (ed.clip) |*bp| bp else return false;
    if (!ed.placeCopy(bp, bp.originForCenter(center))) return false;
    ed.pasting = false;
    return true;
}

/// Paste a copy of the selection next to it (right of it, else below, else
/// further right) and select the copy. The clipboard is left alone.
pub fn duplicateSelection(ed: *Editor) bool {
    selection.prune(ed.world(), &ed.selected);
    var copy = (clipboard.capture(ed.gpa, ed.world(), &ed.selected) catch return false) orelse return false;
    defer copy.bp.deinit(ed.gpa);
    const o = copy.origin;
    const s = copy.bp.size;
    if (ed.placeCopy(&copy.bp, .{ .x = o.x + s.x + 1, .y = o.y })) return true;
    if (ed.placeCopy(&copy.bp, .{ .x = o.x, .y = o.y + s.y + 1 })) return true;
    for (2..10) |k| {
        if (ed.placeCopy(&copy.bp, .{ .x = o.x + @as(i32, @intCast(k)) * (s.x + 1), .y = o.y })) return true;
    }
    return false;
}

/// Ghost of the clipboard centered on `center`: red on cells that are taken
/// (and on its modules if it doesn't fit).
pub fn drawPasteGhost(ed: *const Editor, b: *gpu.Batch, center: grid.Cell) void {
    const bp = if (ed.clip) |*bp| bp else return;
    const origin = bp.originForCenter(center);
    const fits = clipboard.fits(ed.world(), bp, origin);
    if (!fits) for (bp.frames.items) |sf| {
        b.rectWorld(grid.origin(blueprint.shift(sf.anchor, origin)), cellsToWorld(sf.size), 0, withAlpha(theme.red, 0.25));
    };
    for (bp.tiles.items) |op| {
        const c = blueprint.shift(op.node.cell, origin);
        const taken = ed.tiles.contains(.top(c)) or ed.tiles.contains(.under(c));
        b.rectWorld(grid.origin(c), .{ grid.size, grid.size }, 0, if (taken) withAlpha(theme.red, 0.45) else withAlpha(theme.accent, 0.12));
    }
    drawBlueprint(b, bp, 0, origin, false);
}

/// Delete the (outermost) module containing `cell`, with everything in it.
pub fn removeModuleAt(ed: *Editor, cell: grid.Cell) bool {
    if (frame_mod.moduleAt(&ed.frames, cell) == null) return false;
    ed.selected.clear();
    _ = selection.addItem(ed.gpa, ed.world(), cell, &ed.selected) catch return false;
    ed.deleteSelection();
    return true;
}

/// Place a challenge board (default size and pin layout) with its top-left
/// at `anchor`. Returns false (and places nothing) unless every pin cell is
/// free. Only one challenge is up at a time: any board already on the
/// canvas is removed first (your circuits stay).
pub fn placeBoard(ed: *Editor, anchor: grid.Cell, id: u8) bool {
    if (!ed.boardFits(anchor, id)) return false;
    var pins: [protocol.max_challenge_inputs + protocol.max_challenge_outputs]blueprint.Pin = undefined;
    var n: usize = 0;
    var it = challenge.defaultPins(.{ .x = 0, .y = 0 }, id);
    while (it.next()) |p| : (n += 1) {
        const pin = challenge.pinOf(p.tile).?;
        pins[n] = .{ .cell = p.cell, .kind = @intFromBool(pin.kind == .output), .index = pin.index };
    }
    ed.putBoard(.{ .uid = ed.newFrameUid(), .kind = .board, .challenge = id, .anchor = anchor, .size = challenge.boardSize(&challenge.list[id]) }, pins[0..n]);
    return true;
}

/// Whether a new board fits at `anchor`, counting cells held by the current
/// board's pins as free (placing replaces it).
pub fn boardFits(ed: *const Editor, anchor: grid.Cell, id: u8) bool {
    var it = challenge.defaultPins(anchor, id);
    while (it.next()) |p| if (!ed.cellFree(p.cell, true)) return false;
    return true;
}

/// Whether nothing occupies `c` (with `pins_free`, challenge pins don't
/// count).
fn cellFree(ed: *const Editor, c: grid.Cell, pins_free: bool) bool {
    if (ed.tiles.contains(.under(c))) return false;
    const t = ed.tileAt(c) orelse return true;
    return pins_free and challenge.pinOf(t) != null;
}

/// Remove every challenge board (frames and pins). Circuits stay.
pub fn removeBoards(ed: *Editor) void {
    var pins: std.ArrayList(grid.Cell) = .empty;
    defer pins.deinit(ed.gpa);
    for (ed.tiles.keys(), ed.tiles.values()) |n, t| {
        if (n.layer == .top and challenge.pinOf(t) != null) pins.append(ed.gpa, n.cell) catch {};
    }
    for (pins.items) |c| ed.setTile(.top(c), .{ .kind = .none });
    var boards: std.ArrayList(frame_mod.Frame) = .empty;
    defer boards.deinit(ed.gpa);
    for (ed.frames.values()) |f| if (f.kind == .board) boards.append(ed.gpa, f) catch {};
    for (boards.items) |f| ed.setFrame(f, false);
}

/// Remove the board if `cell` holds one of its pins. On a custom board,
/// only that pin goes (see `removeCustomPin`).
pub fn removeBoardAt(ed: *Editor, cell: grid.Cell) bool {
    const t = ed.tileAt(cell) orelse return false;
    const pin = challenge.pinOf(t) orelse return false;
    if (pin.id == protocol.custom_challenge) return ed.removeCustomPin(cell);
    ed.removeBoards();
    return true;
}

/// Whether the pin at `from` can move to `to`: a free cell on the border of
/// the board it's on.
pub fn canMovePin(ed: *const Editor, from: grid.Cell, to: grid.Cell) bool {
    const t = ed.tileAt(from) orelse return false;
    if (challenge.pinOf(t) == null) return false;
    const f = frame_mod.boardAt(&ed.frames, from) orelse return false;
    if (grid.eql(from, to)) return true;
    return frame_mod.onBorder(f, to) and ed.cellFree(to, false);
}

/// Move a challenge pin along its board's border. Its wires follow where
/// they can (see pinwire.zig); `pinPlan` says how many links would be lost.
pub fn movePin(ed: *Editor, from: grid.Cell, to: grid.Cell) bool {
    if (!ed.canMovePin(from, to)) return false;
    if (grid.eql(from, to)) return true;
    ed.applyPinMoves(&.{.{ .from = from, .to = to }});
    return true;
}

pub const PinMove = pinwire.Move;

/// How moving pins keeps their wires attached (null if out of memory).
/// Free it with `deinit(ed.gpa)`.
pub fn pinPlan(ed: *const Editor, moves: []const PinMove) ?pinwire.Plan {
    return pinwire.plan(ed.gpa, &ed.tiles, &ed.links, moves) catch null;
}

/// Move pins all at once (every destination checked free), laying wire so
/// their links survive where possible.
fn applyPinMoves(ed: *Editor, moves: []const PinMove) void {
    var p = ed.pinPlan(moves) orelse pinwire.Plan{};
    defer p.deinit(ed.gpa);
    var tiles: [max_pins]protocol.Tile = undefined;
    for (moves, 0..) |m, i| tiles[i] = ed.tileAt(m.from).?;
    for (moves) |m| if (!grid.eql(m.from, m.to)) ed.setTile(.top(m.from), .{ .kind = .none });
    for (moves, 0..) |m, i| if (!grid.eql(m.from, m.to)) ed.setTile(.top(m.to), tiles[i]);
    for (p.wires.items) |w| ed.setTile(.top(w.cell), .{ .kind = .wire, .color = w.color });
    for (p.links.items) |l| {
        const e = l.ends();
        ed.setLink(e[0], e[1], true);
    }
}
pub const max_pins = protocol.max_challenge_inputs + protocol.max_challenge_outputs;

/// Where each pin of `board` goes if it's resized to `size`: pins on the
/// right and bottom edges follow those edges; the rest stay. Returns how
/// many entries of `out` are filled, or null if the new size doesn't work
/// (a pin would end up off the border, two pins would share a cell, or a
/// pin would land on something).
pub fn resizePlan(ed: *const Editor, board: *const challenge.Board, size: grid.Cell, out: *[max_pins]PinMove) ?usize {
    if (size.x < challenge.min_size or size.y < challenge.min_size or size.x > protocol.max_frame_size or size.y > protocol.max_frame_size) return null;
    const n_in = board.inputCount();
    var f = board.frame();
    const right = f.anchor.x + f.size.x - 1;
    const bottom = f.anchor.y + f.size.y - 1;
    f.size = size;
    var n: usize = 0;
    for (0..n_in + board.outputCount()) |k| {
        const from = if (k < n_in) board.pinCell(.input, k) else board.pinCell(.output, k - n_in);
        var to = from;
        if (from.x == right) to.x = f.anchor.x + size.x - 1;
        if (from.y == bottom) to.y = f.anchor.y + size.y - 1;
        if (!frame_mod.onBorder(f, to)) return null;
        out[n] = .{ .from = from, .to = to };
        n += 1;
    }
    for (out[0..n], 0..) |m, i| {
        for (out[0..i]) |o| if (grid.eql(o.to, m.to)) return null;
        // The destination may hold another pin of this board that's moving.
        const vacated = for (out[0..n]) |o| {
            if (grid.eql(o.from, m.to)) break true;
        } else false;
        if (!vacated and !ed.cellFree(m.to, false)) return null;
    }
    return n;
}

/// Resize `board` to `size` (see `resizePlan`). Moved pins keep their wires
/// where they can (see `applyPinMoves`).
pub fn resizeBoard(ed: *Editor, board: challenge.Board, size: grid.Cell) bool {
    var moves: [max_pins]PinMove = undefined;
    const n = ed.resizePlan(&board, size, &moves) orelse return false;
    ed.applyPinMoves(moves[0..n]);
    var f = board.frame();
    f.size = size;
    ed.setFrame(f, true);
    return true;
}

/// Connect (or disconnect) nodes in two adjacent cells. Both must exist.
pub fn setLink(ed: *Editor, a: grid.Node, b: grid.Node, on: bool) void {
    if (!ed.connected or ed.my_id == 0) return;
    const l = grid.Link.between(a, b) orelse return;
    if (on == ed.links.contains(l)) return;
    if (on) {
        if (!ed.tiles.contains(a) or !ed.tiles.contains(b)) return;
        if (!ed.acceptsLink(a, sideToward(a.cell, b.cell)) or !ed.acceptsLink(b, sideToward(b.cell, a.cell))) return;
        ed.links.put(ed.gpa, l, {}) catch return;
    } else {
        _ = ed.links.swapRemove(l);
    }
    var buf: [1 + @sizeOf(protocol.LinkOp)]u8 = undefined;
    const op: protocol.LinkOp = .{ .link = l, .on = @intFromBool(on) };
    platform.send(protocol.encode(&buf, @backingInt(protocol.ClientTag.link), op));
    ed.power_dirty = true;
    ed.rebuild();
}

fn clearNodeLocal(ed: *Editor, node: grid.Node) void {
    _ = ed.tiles.swapRemove(node);
    for (grid.Link.aroundNode(node)) |l| _ = ed.links.swapRemove(l);
}

/// Track modifier changes; tool previews can depend on them.
fn setMods(ed: *Editor, m: input.Mods) void {
    if (@as(u8, @bitCast(m)) == @as(u8, @bitCast(ed.mods))) return;
    ed.mods = m;
    ed.rebuild();
}

/// Anchor for a fixed world-space point (for tool overlays).
pub fn worldPoint(_: *const Editor, p: [2]f32) gpu.Anchor {
    return .{ .world = .{ .from = p, .to = p, .t0 = 0, .t1 = 0 } };
}

fn rel(ed: *const Editor, t: f64) f32 {
    return @floatCast(t - ed.epoch);
}

// ============================================================
// Network
// ============================================================

pub fn onConnected(ed: *Editor) void {
    ed.connected = true;
    ed.rebuild();
}

pub fn onDisconnected(ed: *Editor) void {
    ed.connected = false;
    ed.my_id = 0;
    ed.remote.clearRetainingCapacity();
    ed.rebuild();
}

pub fn onMessage(ed: *Editor, data: []const u8, now: f64) void {
    if (data.len < 1) return;
    const tag: protocol.ServerTag = @fromBackingInt(data[0]);
    const payload = data[1..];
    switch (tag) {
        .welcome => {
            ed.my_id = protocol.read(u32, payload) orelse return;
            ed.sent_cursor = null;
            ed.tiles.clearRetainingCapacity();
            ed.links.clearRetainingCapacity();
            ed.frames.clearRetainingCapacity();
            ed.selected.clear();
            const tile_count = protocol.read(u32, payload[4..]) orelse return;
            const tile_bytes = @min(payload.len - 8, @as(usize, tile_count) * @sizeOf(protocol.TileOp));
            var ops = protocol.readSlice(protocol.TileOp, payload[8..][0..tile_bytes]);
            while (ops.next()) |op| ed.tiles.put(ed.gpa, op.node, op.tile) catch {};
            var rest = payload[8 + tile_bytes ..];
            const frame_count = protocol.read(u32, rest) orelse return;
            const frame_bytes = @min(rest.len - 4, @as(usize, frame_count) * @sizeOf(protocol.Frame));
            var frames = protocol.readSlice(protocol.Frame, rest[4..][0..frame_bytes]);
            while (frames.next()) |f| ed.frames.put(ed.gpa, f.uid, f) catch {};
            rest = rest[4 + frame_bytes ..];
            var links = protocol.readSlice(protocol.Link, rest);
            while (links.next()) |l| ed.links.put(ed.gpa, l, {}) catch {};
            ed.power_dirty = true;
        },
        .tile => {
            const op = protocol.read(protocol.TileOp, payload) orelse return;
            if (op.tile.kind == .none) {
                ed.clearNodeLocal(op.node);
            } else {
                ed.tiles.put(ed.gpa, op.node, op.tile) catch {};
            }
            ed.power_dirty = true;
        },
        .frame => {
            const op = protocol.read(protocol.FrameOp, payload) orelse return;
            if (op.on != 0) {
                ed.frames.put(ed.gpa, op.frame.uid, op.frame) catch {};
            } else {
                _ = ed.frames.swapRemove(op.frame.uid);
            }
            ed.power_dirty = true;
        },
        .link => {
            const op = protocol.read(protocol.LinkOp, payload) orelse return;
            if (op.on != 0) {
                ed.links.put(ed.gpa, op.link, {}) catch {};
            } else {
                _ = ed.links.swapRemove(op.link);
            }
            ed.power_dirty = true;
        },
        .cursors => {
            // The frame lists every visible cursor; anyone missing is hidden.
            var seen: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
            defer seen.deinit(ed.gpa);
            var it = protocol.readSlice(protocol.CursorEntry, payload);
            while (it.next()) |c| {
                if (c.user == ed.my_id) continue;
                seen.put(ed.gpa, c.user, {}) catch {};
                const target: [2]f32 = .{ c.x, c.y };
                const gop = ed.remote.getOrPut(ed.gpa, c.user) catch continue;
                if (!gop.found_existing) {
                    gop.value_ptr.* = .{ .from = target, .to = target, .t0 = now, .t1 = now };
                } else if (gop.value_ptr.to[0] != target[0] or gop.value_ptr.to[1] != target[1]) {
                    // Start a new segment from wherever the cursor is drawn now.
                    gop.value_ptr.* = .{
                        .from = gop.value_ptr.at(now),
                        .to = target,
                        .t0 = now,
                        .t1 = now + protocol.interp_ms,
                    };
                    ed.animate_until = @max(ed.animate_until, now + protocol.interp_ms);
                }
            }
            var i: usize = ed.remote.count();
            while (i > 0) {
                i -= 1;
                if (!seen.contains(ed.remote.keys()[i])) ed.remote.swapRemoveAt(i);
            }
        },
        .user_left => {
            const id = protocol.read(u32, payload) orelse return;
            _ = ed.remote.swapRemove(id);
        },
        _ => return,
    }
    ed.rebuild();
}

/// Tell the server where our cursor is, if it changed. Runs once per frame,
/// so sends are naturally throttled to the display refresh rate.
fn flush(ed: *Editor) void {
    if (!ed.connected or ed.my_id == 0) return;
    var buf: [16]u8 = undefined;

    if (!ed.pointer_inside) {
        if (ed.sent_cursor != null) {
            ed.sent_cursor = null;
            platform.send(&.{@backingInt(protocol.ClientTag.cursor_hide)});
        }
        return;
    }
    // Recomputed every frame so camera motion also moves our cursor in
    // world space.
    const w = ed.camera.toWorld(ed.pointer_sx, ed.pointer_sy);
    if (ed.sent_cursor) |s| if (s[0] == w[0] and s[1] == w[1]) return;
    ed.sent_cursor = w;
    const p: protocol.CursorPayload = .{ .x = w[0], .y = w[1] };
    platform.send(protocol.encode(&buf, @backingInt(protocol.ClientTag.cursor), p));
}

// ============================================================
// Input routing
// ============================================================

fn makePointer(ed: *Editor, sx: f32, sy: f32, button: input.Button, mods: input.Mods, t: f64) input.Pointer {
    const w = ed.camera.toWorld(sx, sy);
    return .{ .sx = sx, .sy = sy, .wx = w[0], .wy = w[1], .button = button, .mods = mods, .time = t };
}

pub fn pointerDown(ed: *Editor, sx: f32, sy: f32, button: input.Button, mods: input.Mods, t: f64) void {
    ed.pointer_sx = sx;
    ed.pointer_sy = sy;
    ed.pointer_inside = true;
    ed.setMods(mods);
    if (ed.pointer_owner != null or ed.pointer_on_toolbar or ed.ui_drag != null) return; // already pressed

    // Any press ends name editing and cancels a half-done delete (unless
    // it's on the name field / that delete button again).
    const pending = ed.pending_delete;
    if (ed.name_focus or pending != null) ed.rebuild();
    ed.name_focus = false;
    ed.pending_delete = null;

    if (button == .left) {
        if (ed.uiHit(sx, sy)) |hit| {
            switch (hit) {
                .tool => |i| ed.setTool(bindings.toolbar[i]),
                .option => |i| ed.selectOption(i),
                .item => |it| {
                    ed.ui_drag = .{ .item = it, .start = .{ sx, sy } };
                    ed.rebuild();
                    return;
                },
                .close_challenge => ed.removeBoards(),
                .save_challenge => ed.saveActive(),
                .play => ed.togglePlay(mods.shift),
                .table_row => |k| ed.peekRow(k),
                .edit_component => |id| if (!ed.openComponent(id)) ed.flash("NO ROOM"),
                .edit_custom => |i| if (!ed.openCustom(i)) ed.flash("NO ROOM"),
                .delete_custom => |i| {
                    if (pending == i) ed.deleteCustom(i) else ed.pending_delete = i;
                },
                .new_custom => if (!ed.newCustomBoard()) ed.flash("NO ROOM"),
                .custom_name => ed.name_focus = ed.activeCustom() != null,
                .add_pin => |kind| _ = ed.addCustomPin(kind),
                .panel => {},
            }
            ed.pointer_on_toolbar = true;
            ed.rebuild();
            return;
        }
    }

    const override: ?tools.Id = switch (button) {
        .left => bindings.button_tool.left,
        .middle => bindings.button_tool.middle,
        .right => bindings.button_tool.right,
        _ => null,
    };
    const id = override orelse ed.tool();
    ed.pointer_owner = id;
    tools.get(id).pointerDown(ed, ed.makePointer(sx, sy, button, mods, t));
}

pub fn pointerMove(ed: *Editor, sx: f32, sy: f32, mods: input.Mods, t: f64) void {
    ed.pointer_sx = sx;
    ed.pointer_sy = sy;
    ed.pointer_inside = true;
    ed.setMods(mods);
    if (ed.ui_drag) |*drag| {
        // Dragging a panel item: the canvas hover cell is where it would go.
        const limit = 4 * ed.camera.dpr;
        if (@abs(sx - drag.start[0]) >= limit or @abs(sy - drag.start[1]) >= limit) drag.dragging = true;
        ed.toolbar_hover = ed.uiHit(sx, sy);
        ed.setCursor(if (drag.dragging) "grabbing" else "pointer");
        ed.rebuild();
        return;
    }
    if (ed.pointer_owner == null) {
        const hit = ed.uiHit(sx, sy);
        const was_on_toolbar = ed.toolbar_hover != null;
        if (!std.meta.eql(hit, ed.toolbar_hover)) {
            ed.toolbar_hover = hit;
            ed.rebuild();
        }
        if (hit != null or ed.pointer_on_toolbar) {
            ed.setCursor("pointer");
            return;
        }
        // Back on the canvas: restore the tool's cursor (tools may refine it
        // in their pointerMove).
        if (was_on_toolbar) ed.syncCursor();
    }
    const id = ed.pointer_owner orelse ed.tool();
    tools.get(id).pointerMove(ed, ed.makePointer(sx, sy, .left, mods, t));
}

pub fn pointerUp(ed: *Editor, sx: f32, sy: f32, button: input.Button, mods: input.Mods, t: f64) void {
    if (ed.ui_drag) |drag| {
        ed.ui_drag = null;
        ed.updateHover();
        if (!drag.dragging) {
            ed.clickItem(drag.item);
        } else if (ed.hover_cell) |cell| {
            if (!ed.placeItem(drag.item, cell)) ed.flash("NO ROOM");
        }
        ed.toolbar_hover = ed.uiHit(sx, sy);
        if (ed.toolbar_hover != null) ed.setCursor("pointer") else ed.syncCursor();
        ed.rebuild();
        return;
    }
    if (ed.pointer_on_toolbar) {
        ed.pointer_on_toolbar = false;
        return;
    }
    const id = ed.pointer_owner orelse return;
    ed.pointer_owner = null;
    tools.get(id).pointerUp(ed, ed.makePointer(sx, sy, button, mods, t));
    ed.syncCursor();
}

pub fn pointerLeave(ed: *Editor) void {
    ed.pointer_inside = false;
    if (ed.toolbar_hover != null) {
        ed.toolbar_hover = null;
        ed.rebuild();
    }
}

pub fn wheel(ed: *Editor, sx: f32, sy: f32, dx: f32, dy: f32, mods: input.Mods) void {
    const action = if (mods.primary()) bindings.wheel.ctrl else bindings.wheel.plain;
    // Mouse-wheel notches are big discrete jumps: ease them. Trackpads send
    // a stream of small deltas that already look smooth: apply directly.
    const notch = @max(@abs(dx), @abs(dy)) >= bindings.wheel.notch_threshold * ed.camera.dpr;
    switch (action) {
        .pan => {
            const d: [2]f32 = if (mods.shift and dx == 0) .{ -dy, 0 } else .{ -dx, -dy };
            if (notch) ed.camera.panSmooth(d[0], d[1]) else ed.camera.panBy(d[0], d[1]);
        },
        .zoom => {
            const factor = @exp(-dy * bindings.wheel.zoom_speed);
            if (notch) ed.camera.zoomSmooth(sx, sy, factor) else ed.camera.zoomAt(sx, sy, factor);
        },
    }
    ed.redraw();
}

/// Returns true if the key was handled (JS then calls preventDefault).
pub fn keyDown(ed: *Editor, k: input.Key) bool {
    ed.setMods(k.mods);
    // While the custom board's name has focus, typing goes there (before
    // tool shortcuts, which are letters too).
    if (ed.typeName(k)) return true;
    for (bindings.keys) |b| {
        if (!bindings.match(b, k)) continue;
        ed.runAction(b.action, k);
        return true;
    }
    return false;
}

pub fn keyUp(ed: *Editor, k: input.Key) bool {
    ed.setMods(k.mods);
    const held = ed.held_tool orelse return false;
    if (!std.ascii.eqlIgnoreCase(ed.held_key_buf[0..ed.held_key_len], k.key)) return false;
    if (ed.pointer_owner == null) tools.get(held).deactivate(ed);
    ed.held_tool = null;
    ed.syncCursor();
    ed.rebuild();
    return true;
}

/// Escape: abandon a panel item drag, the tool's drag (marquee, move, pin,
/// resize) or a pending paste, changing nothing; with none of those, clear
/// the selection.
fn cancel(ed: *Editor) void {
    if (ed.ui_drag != null) {
        ed.ui_drag = null;
        ed.syncCursor();
        ed.rebuild();
        return;
    }
    if (ed.pointer_owner) |id| if (tools.get(id).cancel(ed)) {
        ed.syncCursor();
        return;
    };
    if (ed.pasting) return ed.cancelPaste();
    if (ed.tool() == .pointer) {
        ed.selected.clear();
        ed.rebuild();
    }
}

/// How long a `flash` message stays up (ms).
const flash_ms: f64 = 2000;

/// Show a short message (e.g. NO ROOM) in the status bar for a moment.
pub fn flash(ed: *Editor, msg: []const u8) void {
    const n = @min(msg.len, ed.flash_buf.len);
    @memcpy(ed.flash_buf[0..n], msg[0..n]);
    ed.flash_len = n;
    ed.flash_until = ed.now + flash_ms;
    ed.rebuild();
}

fn flashing(ed: *const Editor) bool {
    return ed.flash_len > 0 and ed.now < ed.flash_until;
}

fn runAction(ed: *Editor, action: bindings.Action, k: input.Key) void {
    const cx = ed.width / 2;
    const cy = ed.height / 2;
    switch (action) {
        .tool => |id| ed.setTool(id),
        .hold_tool => |id| {
            if (k.repeat or ed.held_tool != null) return;
            if (k.key.len > ed.held_key_buf.len) return;
            @memcpy(ed.held_key_buf[0..k.key.len], k.key);
            ed.held_key_len = k.key.len;
            ed.held_tool = id;
            ed.syncCursor();
            ed.rebuild();
        },
        .tool_option => |i| ed.selectOption(i),
        .rotate => |dir| if (ed.ui_drag != null) {} else if (tools.get(ed.active_tool).rotate) |rotate| {
            rotate(ed, dir);
            ed.rebuild();
        },
        .delete => if (ed.tool() == .pointer) ed.deleteSelection(),
        .copy => _ = ed.copySelection(),
        .cut => if (ed.tool() == .pointer) ed.cutSelection(),
        .paste => ed.startPaste(),
        .duplicate => if (ed.tool() == .pointer) {
            if (!ed.duplicateSelection() and !ed.selected.isEmpty()) ed.flash("NO ROOM");
        },
        .cancel => ed.cancel(),
        .play => |instant| if (!k.repeat) ed.togglePlay(instant),
        .zoom_in => ed.camera.zoomSmooth(cx, cy, 1.25),
        .zoom_out => ed.camera.zoomSmooth(cx, cy, 0.8),
        .zoom_reset => ed.camera.zoomTo(cx, cy, 1),
        .home => ed.camera = .{ .dpr = ed.camera.dpr },
    }
    ed.redraw();
}

// ============================================================
// Frame
// ============================================================

pub fn resize(ed: *Editor, w: f32, h: f32, device_pixel_ratio: f32) void {
    ed.width = @max(w, 1);
    ed.height = @max(h, 1);
    ed.camera.dpr = @max(device_pixel_ratio, 0.5);
    ed.rebuild();
}

pub const FrameResult = packed struct(u32) {
    /// Draw this frame.
    draw: bool = false,
    /// The instance buffer changed and must be re-uploaded.
    upload: bool = false,
    _pad: u30 = 0,
};

/// Called every animation frame.
pub fn frame(ed: *Editor, now: f64) FrameResult {
    const dt: f32 = if (ed.last_time == 0) 1.0 / 60.0 else @floatCast(std.math.clamp((now - ed.last_time) / 1000, 0, 0.1));
    ed.last_time = now;
    ed.now = now;
    if (ed.epoch == 0 or now - ed.epoch > 600_000) {
        // Rebase GPU time every 10 minutes so f32 keeps sub-ms precision.
        ed.epoch = now;
        ed.rebuild();
    }

    if (ed.camera.update(dt, bindings.camera.motion)) ed.needs_redraw = true;
    ed.flush();
    ed.updateHover();
    ed.updateStatus();
    ed.updateRun();

    var result: FrameResult = .{};
    if (ed.batch_dirty) {
        ed.buildBatch();
        ed.batch_dirty = false;
        result.upload = true;
        ed.needs_redraw = true;
    }
    if (ed.animate_until != 0) {
        // GPU animations in flight. Keep drawing, including the first frame
        // past the end so everything lands exactly on its final position.
        ed.needs_redraw = true;
        if (now >= ed.animate_until) ed.animate_until = 0;
    }
    if (ed.needs_redraw) {
        ed.needs_redraw = false;
        ed.fillUniforms();
        result.draw = true;
    }
    return result;
}

/// Track the cell under our pointer. Tool previews depend on it, so the
/// sprite batch is rebuilt only when it actually changes.
fn updateHover(ed: *Editor) void {
    const over_ui = ed.pointer_on_toolbar or ed.toolbar_hover != null;
    var cell: ?grid.Cell = null;
    if (ed.pointer_inside and !over_ui) {
        const w = ed.camera.toWorld(ed.pointer_sx, ed.pointer_sy);
        cell = grid.cellAt(w[0], w[1]);
    }
    if (!std.meta.eql(cell, ed.hover_cell)) {
        ed.hover_cell = cell;
        ed.rebuild();
    }
}

fn fillUniforms(ed: *Editor) void {
    ed.frame_uniforms = .{
        .view = .{ ed.width, ed.height, ed.camera.x, ed.camera.y },
        .params = .{ ed.camera.scale(), ed.rel(ed.now), ed.camera.dpr, grid.size },
        .bg = gpu.vec4(theme.base),
        .dot = gpu.vec4(theme.surface1),
        .origin = gpu.vec4(theme.overlay0),
        .outline = gpu.vec4(theme.crust),
        .fg = gpu.vec4(theme.text),
        .wire = gpu.vec4(theme.wire),
    };
}

fn updateStatus(ed: *Editor) void {
    var buf: [96]u8 = undefined;
    const msg = if (!ed.connected)
        "OFFLINE - RECONNECTING"
    else if (ed.my_id == 0)
        "CONNECTING"
    else if (ed.flashing())
        ed.flash_buf[0..ed.flash_len]
    else
        std.fmt.bufPrint(&buf, "YOU: USER {d}   {d} OTHERS   {d}%   TOOL: {s}", .{
            ed.my_id,
            ed.remote.count(),
            @as(u32, @intFromFloat(@round(ed.camera.zoom * 100))),
            tools.get(ed.tool()).name,
        }) catch "";
    if (std.mem.eql(u8, msg, ed.status_buf[0..ed.status_len])) return;
    @memcpy(ed.status_buf[0..msg.len], msg);
    ed.status_len = msg.len;
    ed.rebuild();
}

/// After tiles, links or frames changed: recompute power and find the
/// boards. No live checking: an edit to the active board's circuit (or a
/// different board) only drops the results of its last PLAY run.
fn refreshPower(ed: *Editor) void {
    if (!ed.power_dirty) return;
    ed.power_dirty = false;
    circuit.computePowered(ed.gpa, &ed.tiles, &ed.links, &ed.gate_states, &ed.powered) catch {};
    challenge.findBoards(ed.gpa, &ed.tiles, &ed.frames, &ed.boards) catch {};
    if (ed.boards.items.len > 0 and !ed.boards.items[0].isCustom()) {
        const board = &ed.boards.items[0];
        // On failure, a value no run has: drop the results to be safe.
        ed.board_fingerprint = challenge.fingerprint(ed.gpa, &ed.tiles, &ed.links, board) catch ed.board_fingerprint +% 1;
        if (ed.run.sync(board.uid, ed.board_fingerprint)) ed.rebuild();
    } else {
        // No board, or a custom one (no truth table): no run to keep.
        if (ed.run.sync(null, 0)) ed.rebuild();
    }
    ed.updateSaveState();
}

fn buildBatch(ed: *Editor) void {
    const b = &ed.batch;
    b.clear();
    const d = ed.camera.dpr;
    const cell = @max(1, @round(2 * d));

    // Tiles (world-sized, under everything else). A tile's shape depends on
    // its links, which also shape the cell on the other end: rebuilding the
    // whole list keeps that trivially correct.
    ed.refreshPower();
    const run_view = ed.showingRun();
    const powered = if (run_view) &ed.run_powered else &ed.powered;
    const gate_states = if (run_view) &ed.run_gates else &ed.gate_states;
    // Frames behind tiles. A board whose pins aren't all on its border still
    // shows (so it can be fixed or closed).
    for (ed.frames.values()) |f| switch (f.kind) {
        .board => drawBoardBackground(b, f.anchor, f.size, theme.surface0, 0.35, d),
        .module => drawModule(b, f, theme.gate, 1, d),
        _ => {},
    };
    // Under-layer wires first, so top tiles draw over them.
    inline for (.{ grid.Layer.under, grid.Layer.top }) |layer| {
        for (ed.tiles.keys(), ed.tiles.values()) |n, live| {
            if (n.layer != layer) continue;
            var tile = live;
            // During PLAY, pins and toggles show the row on show (locally).
            if (run_view and (tile.kind == .toggle or tile.kind == .input)) {
                tile.on = @intFromBool(challenge.sourceOnDuring(&ed.boards.items[0], ed.shownRow().?, tile));
            }
            if (tile.kind == .nand) {
                // One sprite for the whole gate, emitted from its anchor.
                if (tile.part == 0) {
                    const rot = gate.rotOf(tile);
                    const anchor = gate.anchorOf(n.cell, 0, rot);
                    var bits: u32 = 0;
                    if (powered.contains(.top(gate.pinCell(anchor, .in1, rot)))) bits |= 1;
                    if (powered.contains(.top(gate.pinCell(anchor, .in2, rot)))) bits |= 2;
                    if (gate_states.get(anchor) orelse true) bits |= 4;
                    drawGate(b, anchor, bits, rot, theme.gate, 1);
                }
                continue;
            }
            const sides = grid.linkedSides(n, ed, struct {
                fn has(e: *const Editor, l: grid.Link) bool {
                    return e.links.contains(l);
                }
            }.has);
            drawTile(b, grid.origin(n.cell), grid.size, tile, layer, sides, powered.contains(n), 1);
        }
    }

    for (ed.boards.items) |*board| ed.drawBoardResults(b, board);
    for (ed.frames.values()) |f| if (f.kind == .board) drawResizeHandle(b, f, d);

    // Tool overlay (placement previews) above wires, below cursors and UI;
    // while a panel item is dragged, its ghost instead.
    if (ed.ui_drag) |drag| {
        if (drag.dragging) if (ed.hover_cell) |hc| ed.drawItemGhost(b, drag.item, hc);
    } else {
        tools.get(ed.tool()).drawOverlay(ed, b);
    }

    for (ed.remote.keys(), ed.remote.values()) |user, rc| {
        const anchor: gpu.Anchor = .{ .world = .{
            .from = rc.from,
            .to = rc.to,
            .t0 = ed.rel(rc.t0),
            .t1 = ed.rel(rc.t1),
        } };
        const color = theme.userColor(user);
        b.cursor(anchor, color, d);

        var label_buf: [24]u8 = undefined;
        const label = std.fmt.bufPrint(&label_buf, "USER {d}", .{user}) catch continue;
        const pad = @round(3 * d);
        const off: [2]f32 = .{ @round(12 * d), @round(18 * d) };
        b.rect(anchor, off, .{ font.width(label, cell) + 2 * pad, font.height(cell) + 2 * pad }, @round(3 * d), color);
        b.text(anchor, .{ off[0] + pad, off[1] + pad }, cell, label, theme.crust);
    }

    // Status bar (screen space, bottom-left).
    const status = ed.status_buf[0..ed.status_len];
    const margin = @round(12 * d);
    const pad = @round(6 * d);
    const th = font.height(cell);
    const swatch: f32 = if (ed.my_id != 0) th + pad else 0;
    const box_w = swatch + font.width(status, cell) + 2 * pad;
    const box_h = th + 2 * pad;
    const origin: gpu.Anchor = .{ .screen = .{ margin, ed.height - margin - box_h } };
    b.rect(origin, .{ 0, 0 }, .{ box_w, box_h }, @round(4 * d), theme.mantle);
    if (ed.my_id != 0) b.rect(origin, .{ pad, pad }, .{ th, th }, @round(d), theme.userColor(ed.my_id));
    b.text(origin, .{ pad + swatch, pad }, cell, status, if (ed.connected and !ed.flashing()) theme.subtext else theme.red);

    ed.drawToolbar();
    ed.drawOptionsBar();
    panels.draw(ed, b);
}

/// Draw one tile into the world rect at `pos`. `alpha` < 1 for previews.
pub fn drawTile(b: *gpu.Batch, pos: [2]f32, side: f32, tile: protocol.Tile, layer: grid.Layer, linked: u4, powered: bool, alpha: f32) void {
    const power: u32 = if (powered) gpu.wire_powered else 0;
    if (layer == .under) {
        // Passes beneath the top tile: gap in the middle, never a dot.
        const color = theme.wire_palette[tile.color % theme.wire_palette.len];
        b.wire(pos, side, @as(u32, grid.underShape(linked).bits()) | power | gpu.wire_under, withAlpha(color, alpha));
        return;
    }
    switch (tile.kind) {
        .toggle => {
            // Wire arms to each connection, with the switch body on top.
            if (linked != 0) b.wire(pos, side, @as(u32, linked) | power, withAlpha(theme.wire, alpha));
            const body = if (tile.on != 0) theme.toggle_on else theme.toggle_off;
            b.toggle(pos, side, tile.on != 0, withAlpha(body, alpha));
        },
        .port => {
            // A component's connection point: conducts like a wire, with a
            // small label where the original pin was.
            const color = withAlpha(theme.wire, alpha);
            b.wire(pos, side, @as(u32, grid.shape(linked).bits()) | power, color);
            const inset = side * 0.22;
            b.rectWorld(.{ pos[0] + inset, pos[1] + inset }, .{ side - 2 * inset, side - 2 * inset }, 0, withAlpha(if (powered) theme.wire else theme.surface1, alpha));
            const name = challenge.pinName(tile.color, if (tile.rot == 0) .input else .output, tile.part);
            drawLabel(b, .{ pos[0] + inset, pos[1] + inset }, side - 2 * inset, name, withAlpha(theme.crust, alpha));
        },
        .input, .output => {
            // A labelled square: inputs green when on, outputs yellow when
            // powered. Wire arms run under it to each connection.
            const lit = if (tile.kind == .input) tile.on != 0 else powered;
            if (linked != 0) b.wire(pos, side, @as(u32, linked) | (if (lit) gpu.wire_powered else 0), withAlpha(theme.wire, alpha));
            const inset = side * 0.12;
            const fill = if (tile.kind == .input)
                (if (lit) theme.toggle_on else theme.toggle_off)
            else
                (if (lit) theme.wire else theme.surface1);
            b.rectWorld(.{ pos[0] + inset, pos[1] + inset }, .{ side - 2 * inset, side - 2 * inset }, 0, withAlpha(fill, alpha));
            const name = challenge.pinName(tile.color, if (tile.kind == .input) .input else .output, tile.part);
            drawLabel(b, .{ pos[0] + inset, pos[1] + inset }, side - 2 * inset, name, withAlpha(theme.crust, alpha));
        },
        else => {
            const color = theme.wire_palette[tile.color % theme.wire_palette.len];
            b.wire(pos, side, @as(u32, grid.shape(linked).bits()) | power, withAlpha(color, alpha));
        },
    }
}

/// Draw a NAND gate in the square whose top-left cell is `anchor`.
/// `bits`: 1 = in1 powered, 2 = in2 powered, 4 = output on.
pub fn drawGate(b: *gpu.Batch, anchor: grid.Cell, bits: u32, rot: gate.Rot, outline: u32, alpha: f32) void {
    const side = grid.size * @as(f32, @floatFromInt(gate.size));
    b.gate(grid.origin(anchor), side, bits | gpu.gateRotation(rot), withAlpha(outline, alpha));
}

fn cellsToWorld(size: grid.Cell) [2]f32 {
    return .{ @as(f32, @floatFromInt(size.x)) * grid.size, @as(f32, @floatFromInt(size.y)) * grid.size };
}

/// The board area behind a challenge's pins.
pub fn drawBoardBackground(b: *gpu.Batch, anchor: grid.Cell, size: grid.Cell, color: u32, alpha: f32, d: f32) void {
    b.rectWorld(grid.origin(anchor), cellsToWorld(size), 8 * d, withAlpha(color, alpha));
}

/// Side of a board's resize handle (world units), centered on its
/// bottom-right corner.
pub const handle_size: f32 = 12;

pub fn resizeCorner(f: frame_mod.Frame) [2]f32 {
    return grid.origin(.{ .x = f.anchor.x + f.size.x, .y = f.anchor.y + f.size.y });
}

fn drawResizeHandle(b: *gpu.Batch, f: frame_mod.Frame, d: f32) void {
    const c = resizeCorner(f);
    b.rectWorld(.{ c[0] - handle_size / 2, c[1] - handle_size / 2 }, .{ handle_size, handle_size }, 3 * d, theme.overlay0);
}

/// A rectangle outline (world units; `t` = line thickness).
pub fn drawOutline(b: *gpu.Batch, pos: [2]f32, size: [2]f32, t: f32, color: u32) void {
    b.rectWorld(pos, .{ size[0], t }, 0, color);
    b.rectWorld(.{ pos[0], pos[1] + size[1] - t }, .{ size[0], t }, 0, color);
    b.rectWorld(pos, .{ t, size[1] }, 0, color);
    b.rectWorld(.{ pos[0] + size[0] - t, pos[1] }, .{ t, size[1] }, 0, color);
}

/// A pasted component: a tinted box with an outline and its name above.
pub fn drawModule(b: *gpu.Batch, f: frame_mod.Frame, outline: u32, alpha: f32, d: f32) void {
    _ = d;
    const pos = grid.origin(f.anchor);
    const size = cellsToWorld(f.size);
    b.rectWorld(pos, size, 0, withAlpha(theme.mantle, 0.55 * alpha));
    drawOutline(b, pos, size, 1.5, withAlpha(outline, 0.8 * alpha));
    // Custom components carry their name in the frame (synced), so this
    // works without the blueprint.
    const name = if (challenge.get(f.challenge)) |c| c.name else if (f.nameText().len > 0) f.nameText() else "?";
    const g: f32 = 2;
    b.textWorld(.{ pos[0] + 2, pos[1] - font.rows * g - 3 }, g, name, withAlpha(outline, alpha));
}

/// World-space font cell for board labels.
const board_text: f32 = 3;

/// Title above a board: its name and a status (how many rows pass, or a
/// hint).
pub fn drawBoardTitle(b: *gpu.Batch, anchor: grid.Cell, name: []const u8, status: []const u8, status_color: u32, alpha: f32) void {
    const o = grid.origin(anchor);
    const y = o[1] - font.rows * board_text - 6;
    b.textWorld(.{ o[0], y }, board_text, name, withAlpha(theme.text, alpha));
    const x = o[0] + font.width(name, board_text) + 3 * font.advance * board_text;
    b.textWorld(.{ x, y }, board_text, status, withAlpha(status_color, alpha));
}

/// The PLAY / STOP button above a board's top-right corner: x, y, w, h in
/// world units. Kept clear of the title and its status.
pub fn playButton(board: *const challenge.Board) [4]f32 {
    const o = grid.origin(board.anchor);
    const w = font.width("PLAY", board_text) + 4 * board_text;
    const h = font.rows * board_text + 4 * board_text;
    const right = o[0] + @as(f32, @floatFromInt(board.size.x)) * grid.size;
    // Name, gap, and the longest status ("RUN 64/64").
    const title_end = o[0] + font.width(board.challenge().name, board_text) + 3 * font.advance * board_text + font.width("RUN 64/64", board_text) + 2 * board_text;
    return .{ @max(right - w, title_end), o[1] - h - 2, w, h };
}

fn drawPlayButton(ed: *const Editor, b: *gpu.Batch, board: *const challenge.Board) void {
    const r = playButton(board);
    const hovered = std.meta.eql(ed.toolbar_hover, @as(?UiHit, .play));
    const playing = ed.run.running();
    const bg = if (hovered) theme.accent else theme.surface1;
    b.rectWorld(.{ r[0], r[1] }, .{ r[2], r[3] }, 2 * board_text, bg);
    const label = if (playing) "STOP" else "PLAY";
    const fg = if (hovered) theme.crust else if (playing) theme.red else theme.text;
    b.textWorld(.{ r[0] + 2 * board_text, r[1] + 2 * board_text }, board_text, label, fg);
}

/// A custom board's title: its name and what to do next.
fn drawCustomTitle(b: *gpu.Batch, board: *const challenge.Board, state: SaveState) void {
    const name = protocol.nameSlice(&board.name);
    const problem = custom.nameProblem(name);
    const status: []const u8 = if (board.inputCount() + board.outputCount() == 0)
        "ADD PINS: +IN +OUT"
    else if (problem == .empty)
        "TYPE A NAME"
    else if (problem == .challenge)
        "NAME TAKEN BY A CHALLENGE"
    else switch (state) {
        .new => "CLICK SAVE TO KEEP IT",
        .unsaved => "UNSAVED CHANGES",
        .saved => "SAVED",
        .none, .failing => "",
    };
    const color = if (state == .new or state == .unsaved) theme.toggle_on else theme.subtext;
    drawBoardTitle(b, board.anchor, if (name.len > 0) name else "NEW", status, color, 1);
}

/// The truth table, right of the board: one row per input combination.
/// Until PLAY runs, rows are neutral (not run). During a run the row on
/// show is highlighted, and rows turn green or red as they're evaluated.
/// Clicking a row shows it on the board (see `peekRow`).
fn drawBoardResults(ed: *const Editor, b: *gpu.Batch, board: *const challenge.Board) void {
    if (board.isCustom()) return drawCustomTitle(b, board, if (ed.isActive(board)) ed.save_state else .none);
    const c = board.challenge();
    const total = challenge.combos(c);
    var rows = ed.tableRows(board);
    const run = &rows.run;

    var buf: [32]u8 = undefined;
    const status: []const u8, const status_color: u32 = switch (run.state) {
        .not_run => if (ed.refusedUnwired(board)) .{ "NOT WIRED", theme.red } else .{ "NOT RUN", theme.overlay0 },
        .running => .{ std.fmt.bufPrint(&buf, "RUN {d}/{d}", .{ run.row + 1, total }) catch "", theme.accent },
        .done => if (run.passed())
            // Passing, nothing saved yet: offer to keep it.
            .{ if (ed.isActive(board) and ed.save_state == .new) "PASS: CLICK SAVE TO KEEP IT" else "PASS", theme.toggle_on }
        else
            .{ std.fmt.bufPrint(&buf, "{d}/{d}", .{ run.passedRows(), total }) catch "", theme.red },
    };
    drawBoardTitle(b, board.anchor, c.name, status, status_color, 1);
    if (ed.isActive(board)) ed.drawPlayButton(b, board);

    const t = tableLayout(board);
    var y = t.y;
    var row: [96]u8 = undefined;
    var w: std.Io.Writer = .fixed(&row);

    // Small tables: one spaced column per pin, e.g. "S1 S0 > 0 1 2 3".
    // Big ones: a legend, then rows of bits ("0110 > 0000001000000000").
    if (t.compact) {
        w.writeAll("IN:") catch {};
        for (0..c.inputs) |i| w.print(" {s}", .{challenge.inputName(c, i)}) catch {};
        b.textWorld(.{ t.x, y }, board_text, w.buffered(), theme.subtext);
        y += t.line;
        w = .fixed(&row);
        w.writeAll("OUT:") catch {};
        for (0..c.outputs) |j| w.print(" {s}", .{challenge.outputName(c, j)}) catch {};
        b.textWorld(.{ t.x, y }, board_text, w.buffered(), theme.subtext);
    } else {
        for (0..c.inputs) |i| w.print("{s} ", .{challenge.inputName(c, i)}) catch {};
        w.writeAll(">") catch {};
        for (0..c.outputs) |j| w.print(" {s}", .{challenge.outputName(c, j)}) catch {};
        b.textWorld(.{ t.x, y }, board_text, w.buffered(), theme.subtext);
    }

    var failing: usize = 0;
    for (0..total) |k| failing += @intFromBool(run.rowEvaluated(k) and !run.rowOk(k));
    while (rows.next()) |k| {
        w = .fixed(&row);
        const text = rowText(&w, c, k, run, t.compact);
        const ry = t.rowY(rows.listed - 1);
        if (rows.on_show == k) {
            const pad = board_text;
            b.rectWorld(.{ t.x - pad, ry - pad }, .{ font.width(text, board_text) + 2 * pad, font.rows * board_text + 2 * pad }, pad, theme.surface1);
        }
        const color = if (!run.rowEvaluated(k)) theme.overlay0 else if (run.rowOk(k)) theme.toggle_on else theme.red;
        b.textWorld(.{ t.x, ry }, board_text, text, color);
    }
    if (!rows.all) {
        w = .fixed(&row);
        var color = theme.subtext;
        switch (run.state) {
            .not_run => {
                w.print("{d} ROWS NOT RUN", .{total}) catch {};
                color = theme.overlay0;
            },
            .running => w.print("ROW {d} OF {d}", .{ run.row + 1, total }) catch {},
            .done => if (failing == 0) {
                w.print("ALL {d} ROWS PASS", .{total}) catch {};
                color = theme.toggle_on;
            } else if (failing > TableRows.max_listed) {
                w.print("+{d} MORE FAILING", .{failing - TableRows.max_listed}) catch {};
            } else {
                w.print("{d} OF {d} ROWS FAIL", .{ failing, total }) catch {};
            },
        }
        b.textWorld(.{ t.x, t.rowY(rows.listed) }, board_text, w.buffered(), color);
    }
}

/// Where a board's truth table goes (world units).
const TableLayout = struct {
    /// Left edge of the text, and the top of the legend.
    x: f32,
    y: f32,
    line: f32,
    /// Bits-only rows, after an IN / OUT legend (more than 4 pins a side).
    compact: bool,

    /// Top of the `i`th listed row.
    fn rowY(t: TableLayout, i: usize) f32 {
        const legend: f32 = if (t.compact) 2 else 1;
        return t.y + legend * t.line + 4 + @as(f32, @floatFromInt(i)) * t.line;
    }
};

fn tableLayout(board: *const challenge.Board) TableLayout {
    const c = board.challenge();
    const o = grid.origin(.{ .x = board.anchor.x + board.size.x, .y = board.anchor.y });
    return .{ .x = o[0] + grid.size, .y = o[1] + grid.size, .line = font.rows * board_text + 7, .compact = c.inputs > 4 or c.outputs > 4 };
}

/// The rows a board's table lists, in order. Up to 16 rows show in full;
/// bigger tables list only the row on show and the failing rows so far.
const TableRows = struct {
    /// The results shown (empty unless they're for this board's circuit).
    run: playback.Run,
    total: usize,
    all: bool,
    /// The row highlighted: PLAY's row on show, or the clicked one.
    on_show: ?usize,
    k: usize = 0,
    listed: usize = 0,

    const max_listed = 12;

    fn next(it: *TableRows) ?usize {
        while (it.k < it.total) {
            const k = it.k;
            it.k += 1;
            const listable = it.all or it.on_show == k or (it.run.rowEvaluated(k) and !it.run.rowOk(k) and it.listed < max_listed);
            if (!listable) continue;
            it.listed += 1;
            return k;
        }
        return null;
    }
};

fn tableRows(ed: *const Editor, board: *const challenge.Board) TableRows {
    const total = challenge.combos(board.challenge());
    // Results only count for the active board's circuit as it is.
    const have = ed.isActive(board) and ed.run.isFor(board.uid, ed.board_fingerprint);
    const run: playback.Run = if (have) ed.run else .{};
    const on_show = run.current() orelse if (ed.isActive(board)) ed.peekedRow() else null;
    return .{ .run = run, .total = total, .all = total <= 16, .on_show = on_show };
}

/// Row `k` of the table as listed, e.g. "1 0 > 1" (and, in a compact table,
/// what the circuit got if the row failed).
fn rowText(w: *std.Io.Writer, c: *const challenge.Challenge, k: usize, run: *const playback.Run, compact: bool) []const u8 {
    if (compact) {
        for (0..c.inputs) |i| w.print("{d}", .{@intFromBool(challenge.inputOn(c, k, i))}) catch {};
        w.writeAll(" > ") catch {};
        for (0..c.outputs) |j| w.print("{d}", .{(c.table[k] >> @intCast(j)) & 1}) catch {};
        if (run.rowEvaluated(k) and !run.rowOk(k)) {
            w.writeAll("  GOT ") catch {};
            for (0..c.outputs) |j| w.print("{d}", .{(run.got[k] >> @intCast(j)) & 1}) catch {};
        }
    } else {
        for (0..c.inputs) |i| {
            w.print("{d}", .{@intFromBool(challenge.inputOn(c, k, i))}) catch {};
            w.splatByteAll(' ', challenge.inputName(c, i).len) catch {};
        }
        w.writeAll(">") catch {};
        for (0..c.outputs) |j| {
            w.splatByteAll(' ', challenge.outputName(c, j).len) catch {};
            w.print("{d}", .{(c.table[k] >> @intCast(j)) & 1}) catch {};
        }
    }
    return w.buffered();
}

/// The active board's table row under world point `p`, if any.
fn tableRowAt(ed: *const Editor, p: [2]f32) ?usize {
    const board = ed.activeBoard() orelse return null;
    if (board.isCustom()) return null;
    const t = tableLayout(board);
    var rows = ed.tableRows(board);
    var row: [96]u8 = undefined;
    while (rows.next()) |k| {
        var w: std.Io.Writer = .fixed(&row);
        const text = rowText(&w, board.challenge(), k, &rows.run, t.compact);
        const pad = board_text;
        const y = t.rowY(rows.listed - 1);
        if (inRect(p[0], p[1], t.x - pad, y - pad, font.width(text, board_text) + 2 * pad, t.line)) return k;
    }
    return null;
}

/// A 1-2 character label centered in the square at `pos` of side `box`.
fn drawLabel(b: *gpu.Batch, pos: [2]f32, box: f32, text: []const u8, color: u32) void {
    if (text.len == 0) return;
    const cols: f32 = @floatFromInt(text.len * font.advance - 1);
    const g = @min(box * 0.16, box * 0.8 / cols);
    b.textWorld(.{ pos[0] + (box - cols * g) / 2, pos[1] + (box - 5 * g) / 2 }, g, text, color);
}

fn withAlpha(argb: u32, alpha: f32) u32 {
    const a: u32 = @intFromFloat(std.math.clamp(@round(alpha * 255), 0, 255));
    return (argb & 0x00ffffff) | (a << 24);
}

// ============================================================
// Toolbar (top center; items from `bindings.toolbar`)
// ============================================================

const Toolbar = struct {
    x: f32,
    y: f32,
    btn: f32,
    gap: f32,
    pad: f32,

    fn width(t: Toolbar) f32 {
        const n: f32 = @floatFromInt(bindings.toolbar.len);
        return 2 * t.pad + n * t.btn + (n - 1) * t.gap;
    }

    fn height(t: Toolbar) f32 {
        return 2 * t.pad + t.btn;
    }

    fn button(t: Toolbar, i: usize) [2]f32 {
        return .{ t.x + t.pad + @as(f32, @floatFromInt(i)) * (t.btn + t.gap), t.y + t.pad };
    }
};

fn toolbar(ed: *const Editor) Toolbar {
    const d = ed.camera.dpr;
    var t: Toolbar = .{ .x = 0, .y = @round(12 * d), .btn = @round(36 * d), .gap = @round(4 * d), .pad = @round(5 * d) };
    t.x = @round((ed.width - t.width()) / 2);
    return t;
}

/// An element of the toolbar UI.
pub const UiHit = union(enum) {
    /// Row in a side panel (challenges / components).
    item: panels.Item,
    /// The close button on the active challenge's row (or the custom board's
    /// controls): removes the board.
    close_challenge,
    /// The save button on the active challenge's row (or the custom board's
    /// controls).
    save_challenge,
    /// PLAY / STOP above the active board (in world space).
    play,
    /// A row of the active board's truth table (in world space).
    table_row: usize,
    /// The edit button on a component's row (challenge id).
    edit_component: u8,
    /// The edit / delete buttons on a custom component's row (index into
    /// `customs`).
    edit_custom: u8,
    delete_custom: u8,
    /// NEW in the components panel's title: put up a custom board.
    new_custom,
    /// The custom board's name field (click to type a name).
    custom_name,
    /// +IN / +OUT on the custom board's controls.
    add_pin: challenge.PinKind,
    /// Toolbar button (index into `bindings.toolbar`).
    tool: usize,
    /// Item in the active tool's options row.
    option: usize,
    /// Panel background between buttons.
    panel,
};

/// The active tool's options row, laid out under the toolbar.
const OptionsBar = struct {
    opts: Tool.Options,
    x: f32,
    y: f32,
    item: f32,
    gap: f32,
    pad: f32,

    fn width(o: OptionsBar) f32 {
        const n: f32 = @floatFromInt(o.opts.count);
        return 2 * o.pad + n * o.item + (n - 1) * o.gap;
    }

    fn height(o: OptionsBar) f32 {
        return 2 * o.pad + o.item;
    }

    fn itemPos(o: OptionsBar, i: usize) [2]f32 {
        return .{ o.x + o.pad + @as(f32, @floatFromInt(i)) * (o.item + o.gap), o.y + o.pad };
    }
};

fn optionsBar(ed: *const Editor) ?OptionsBar {
    // Follows the selected tool (not a held one), so holding space to pan
    // doesn't make the row flicker.
    const opts = tools.get(ed.active_tool).options orelse return null;
    if (opts.count == 0) return null;
    const d = ed.camera.dpr;
    const t = ed.toolbar();
    var o: OptionsBar = .{ .opts = opts, .x = 0, .y = t.y + t.height() + @round(6 * d), .item = @round(24 * d), .gap = @round(4 * d), .pad = @round(4 * d) };
    o.x = @round((ed.width - o.width()) / 2);
    return o;
}

fn selectOption(ed: *Editor, i: usize) void {
    const opts = tools.get(ed.active_tool).options orelse return;
    if (i >= opts.count) return;
    opts.select(ed, i);
    ed.rebuild();
}

fn inRect(sx: f32, sy: f32, x: f32, y: f32, w: f32, h: f32) bool {
    return sx >= x and sx < x + w and sy >= y and sy < y + h;
}

fn uiHit(ed: *const Editor, sx: f32, sy: f32) ?UiHit {
    const t = ed.toolbar();
    if (inRect(sx, sy, t.x, t.y, t.width(), t.height())) {
        for (0..bindings.toolbar.len) |i| {
            const p = t.button(i);
            if (inRect(sx, sy, p[0], p[1], t.btn, t.btn)) return .{ .tool = i };
        }
        return .panel;
    }
    if (ed.optionsBar()) |o| {
        if (inRect(sx, sy, o.x, o.y, o.width(), o.height())) {
            for (0..o.opts.count) |i| {
                const p = o.itemPos(i);
                if (inRect(sx, sy, p[0], p[1], o.item, o.item)) return .{ .option = i };
            }
            return .panel;
        }
    }
    if (panels.hit(ed, sx, sy)) |h| return h;
    if (ed.boards.items.len > 0 and !ed.boards.items[0].isCustom()) {
        const r = playButton(&ed.boards.items[0]);
        const w = ed.camera.toWorld(sx, sy);
        if (inRect(w[0], w[1], r[0], r[1], r[2], r[3])) return .play;
        if (ed.tableRowAt(w)) |k| return .{ .table_row = k };
    }
    return null;
}

fn drawPanel(b: *gpu.Batch, x: f32, y: f32, w: f32, h: f32, d: f32) void {
    const border = @max(1, @round(d));
    const at: gpu.Anchor = .{ .screen = .{ x, y } };
    b.rect(at, .{ -border, -border }, .{ w + 2 * border, h + 2 * border }, @round(9 * d), theme.surface0);
    b.rect(at, .{ 0, 0 }, .{ w, h }, @round(8 * d), theme.mantle);
}

fn drawToolbar(ed: *Editor) void {
    const b = &ed.batch;
    const d = ed.camera.dpr;
    const t = ed.toolbar();
    drawPanel(b, t.x, t.y, t.width(), t.height(), d);

    const hint_cell = @max(1, @round(d));
    for (bindings.toolbar, 0..) |id, i| {
        const p = t.button(i);
        const tl = tools.get(id);
        const active = id == ed.tool();
        const hovered = std.meta.eql(ed.toolbar_hover, UiHit{ .tool = i });
        const at: gpu.Anchor = .{ .screen = p };
        if (active) {
            b.rect(at, .{ 0, 0 }, .{ t.btn, t.btn }, @round(6 * d), theme.accent);
        } else if (hovered) {
            b.rect(at, .{ 0, 0 }, .{ t.btn, t.btn }, @round(6 * d), theme.surface0);
        }
        tl.drawIcon(b, p, t.btn, if (active) theme.crust else theme.text, d);
        if (tl.hint.len > 0) {
            const hx = t.btn - font.width(tl.hint, hint_cell) - @round(3 * d);
            const hy = t.btn - font.height(hint_cell) - @round(3 * d);
            b.text(at, .{ hx, hy }, hint_cell, tl.hint, if (active) theme.crust else theme.overlay0);
        }
    }
}

fn drawOptionsBar(ed: *Editor) void {
    const o = ed.optionsBar() orelse return;
    const b = &ed.batch;
    const d = ed.camera.dpr;
    drawPanel(b, o.x, o.y, o.width(), o.height(), d);
    for (0..o.opts.count) |i| {
        const p = o.itemPos(i);
        const at: gpu.Anchor = .{ .screen = p };
        if (o.opts.isSelected(ed, i)) {
            b.rect(at, .{ 0, 0 }, .{ o.item, o.item }, @round(5 * d), theme.accent);
        } else if (std.meta.eql(ed.toolbar_hover, UiHit{ .option = i })) {
            b.rect(at, .{ 0, 0 }, .{ o.item, o.item }, @round(5 * d), theme.surface1);
        }
        const inset = @round(3 * d);
        o.opts.drawItem(ed, b, i, .{ p[0] + inset, p[1] + inset }, o.item - 2 * inset);
    }
}
