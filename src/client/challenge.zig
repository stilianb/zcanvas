//! NAND-only logic challenges.
//!
//! A challenge is a truth table: for every combination of its inputs, the
//! value each output must have. Placing a challenge drops a *board* on the
//! canvas: input pins down its left edge and output pins down its right
//! edge. The player wires NAND gates between them.
//!
//! The board is checked when the player presses PLAY (see playback.zig):
//! each input combination is applied in turn and the outputs are compared
//! with the table. `evalCombo` evaluates one combination (also giving the
//! circuit's state for it, to draw); `check` runs them all. During a check,
//! every other power source (toggles, other boards' inputs) is switched
//! off, so a solution has to be built from the board's inputs and NAND
//! gates alone. `fingerprint` hashes what a check depends on, so results
//! can be dropped as soon as the circuit changes.
//!
//! A board is a frame (see frame.zig: position and size, synced by the
//! server) plus pin tiles on its border. Each pin's tile records the
//! challenge id (`color`) and pin index (`part`); pins can sit anywhere on
//! the border, and the board can be resized.
//!
//! A *custom* board (`protocol.custom_challenge`) is a board with no truth
//! table, where a user designs a component of their own: it has however many
//! pins the user added (indices 0, 1, 2... per kind, labelled A, B, C... and
//! Y, Z, U...), and is never checked. Its name is in its frame.
//!
//! To add a challenge, append it to `list`. Never reorder or remove entries:
//! a challenge's index is its id on the wire.
const std = @import("std");
const protocol = @import("shared").protocol;
const circuit = @import("circuit.zig");
const frame_mod = @import("frame.zig");
const gate = @import("gate.zig");

const Cell = protocol.Cell;
const Node = protocol.Node;
const Tile = protocol.Tile;

pub const Challenge = struct {
    name: []const u8,
    inputs: u8,
    outputs: u8,
    /// `table[combo]`: output bits (bit j = output j) for input combination
    /// `combo` (see `inputOn`).
    table: []const u16,
    /// Pin labels (at most 2 characters each); null = A, B, C... / Y, Z...
    in_names: ?[]const []const u8 = null,
    out_names: ?[]const []const u8 = null,
    /// Size of a newly placed board (null = `width` x `height`).
    size: ?Cell = null,
};

/// A truth table from a function of the combo (input A = high bit).
fn tableOf(comptime inputs: u8, comptime f: fn (u32) u16) [1 << inputs]u16 {
    var t: [1 << inputs]u16 = undefined;
    for (&t, 0..) |*row, c| row.* = f(c);
    return t;
}

const tables = struct {
    /// Y = S ? B : A   (inputs A, B, S)
    fn mux(c: u32) u16 {
        const a = (c >> 2) & 1;
        const b = (c >> 1) & 1;
        return @intCast(if (c & 1 != 0) b else a);
    }
    /// D to output S   (inputs D, S)
    fn demux(c: u32) u16 {
        if (c & 2 == 0) return 0;
        return if (c & 1 != 0) 0b10 else 0b01;
    }
    /// One-hot: output n is on when the inputs spell n in binary.
    fn decode(c: u32) u16 {
        return @as(u16, 1) << @intCast(c);
    }
    /// Y = D[S]   (inputs D0, D1, D2, D3, S1, S0)
    fn mux4(c: u32) u16 {
        const sel = c & 3;
        return @intCast((c >> @intCast(5 - sel)) & 1);
    }
};

const mux_table = tableOf(3, tables.mux);
const demux_table = tableOf(2, tables.demux);
const dec2_table = tableOf(2, tables.decode);
const mux4_table = tableOf(6, tables.mux4);
const dec4_table = tableOf(4, tables.decode);

const hex = [_][]const u8{ "0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "A", "B", "C", "D", "E", "F" };

pub const list = [_]Challenge{
    .{ .name = "NOT", .inputs = 1, .outputs = 1, .table = &.{ 1, 0 } },
    .{ .name = "AND", .inputs = 2, .outputs = 1, .table = &.{ 0, 0, 0, 1 } },
    .{ .name = "OR", .inputs = 2, .outputs = 1, .table = &.{ 0, 1, 1, 1 } },
    .{ .name = "NOR", .inputs = 2, .outputs = 1, .table = &.{ 1, 0, 0, 0 } },
    .{ .name = "XOR", .inputs = 2, .outputs = 1, .table = &.{ 0, 1, 1, 0 } },
    .{ .name = "XNOR", .inputs = 2, .outputs = 1, .table = &.{ 1, 0, 0, 1 } },
    // Picks B when S is on, otherwise A.
    .{ .name = "MUX", .inputs = 3, .outputs = 1, .table = &mux_table, .in_names = &.{ "A", "B", "S" } },
    // Sends D to output 0 or 1, chosen by S.
    .{ .name = "DEMUX", .inputs = 2, .outputs = 2, .table = &demux_table, .in_names = &.{ "D", "S" }, .out_names = hex[0..2] },
    // 2-to-4 decoder: exactly one output on, the one S1 S0 spell.
    .{ .name = "DEC2", .inputs = 2, .outputs = 4, .table = &dec2_table, .in_names = &.{ "S1", "S0" }, .out_names = hex[0..4] },
    // 4-to-1 mux: Y is the data input S1 S0 select.
    .{ .name = "MUX4", .inputs = 6, .outputs = 1, .table = &mux4_table, .in_names = &.{ "0", "1", "2", "3", "S1", "S0" }, .size = .{ .x = 24, .y = 15 } },
    // 4-to-16 decoder.
    .{ .name = "DEC4", .inputs = 4, .outputs = 16, .table = &dec4_table, .in_names = &.{ "S3", "S2", "S1", "S0" }, .out_names = &hex, .size = .{ .x = 26, .y = 34 } },
};

comptime {
    for (list) |c| {
        std.debug.assert(c.inputs >= 1 and c.inputs <= protocol.max_challenge_inputs);
        std.debug.assert(c.outputs >= 1 and c.outputs <= protocol.max_challenge_outputs);
        std.debug.assert(c.table.len == @as(usize, 1) << @intCast(c.inputs));
        if (c.in_names) |n| std.debug.assert(n.len == c.inputs);
        if (c.out_names) |n| std.debug.assert(n.len == c.outputs);
        // Default pins must land on distinct cells.
        std.debug.assert(boardSize(&c).y - 1 >= @as(i32, @max(c.inputs, c.outputs)) + 1);
    }
}

pub fn get(id: u8) ?*const Challenge {
    return if (id < list.len) &list[id] else null;
}

pub fn combos(c: *const Challenge) usize {
    return @as(usize, 1) << @intCast(c.inputs);
}

/// Input `i` in combination `combo`. The first input is the most
/// significant bit, so combos count up like a written truth table.
pub fn inputOn(c: *const Challenge, combo: usize, i: usize) bool {
    return (combo >> @intCast(c.inputs - 1 - i)) & 1 != 0;
}

const default_in = [_][]const u8{ "A", "B", "C", "D", "E", "F" };
const default_out = [_][]const u8{ "Y", "Z", "U", "V" };

fn defaultInputName(i: usize) []const u8 {
    return if (i < default_in.len) default_in[i] else "?";
}

fn defaultOutputName(i: usize) []const u8 {
    return if (i < default_out.len) default_out[i] else hex[i % 16];
}

pub fn inputName(c: *const Challenge, i: usize) []const u8 {
    if (c.in_names) |n| return n[i];
    return defaultInputName(i);
}

pub fn outputName(c: *const Challenge, i: usize) []const u8 {
    if (c.out_names) |n| return n[i];
    return defaultOutputName(i);
}

/// Label of a pin (or port) of challenge `id`. Custom components' pins are
/// labelled by index (A, B, C... and Y, Z, U...), so every client can draw
/// them without the blueprint.
pub fn pinName(id: u8, kind: PinKind, i: usize) []const u8 {
    if (id == protocol.custom_challenge) return switch (kind) {
        .input => defaultInputName(i),
        .output => defaultOutputName(i),
    };
    const c = get(id) orelse return "?";
    return switch (kind) {
        .input => if (i < c.inputs) inputName(c, i) else "?",
        .output => if (i < c.outputs) outputName(c, i) else "?",
    };
}

// ---------------------------------------------------------------- layout

/// Default size of a newly placed board, in cells. Boards can be resized,
/// and pins moved anywhere along the border, afterwards.
pub const width: i32 = 18;
pub const height: i32 = 13;
/// Smallest board.
pub const min_size: i32 = 3;

pub fn boardSize(c: *const Challenge) Cell {
    return c.size orelse .{ .x = width, .y = height };
}

pub const PinKind = enum { input, output };

fn spread(i: usize, n: usize, h: i32) i32 {
    return @intCast((i + 1) * @as(usize, @intCast(h - 1)) / (n + 1));
}

/// Where pin `i` goes on a newly placed board whose top-left is `anchor`:
/// inputs down the left edge, outputs down the right.
pub fn defaultPinCell(anchor: Cell, c: *const Challenge, kind: PinKind, i: usize) Cell {
    const size = boardSize(c);
    return switch (kind) {
        .input => .{ .x = anchor.x, .y = anchor.y + spread(i, c.inputs, size.y) },
        .output => .{ .x = anchor.x + size.x - 1, .y = anchor.y + spread(i, c.outputs, size.y) },
    };
}

/// Anchor for a new board of challenge `id` centered on `center`.
pub fn anchorForCenter(center: Cell, id: u8) Cell {
    const size = boardSize(get(id).?);
    return .{ .x = center.x - @divTrunc(size.x, 2), .y = center.y - @divTrunc(size.y, 2) };
}

/// A challenge pin's tile, if `t` is one.
pub const Pin = struct { id: u8, kind: PinKind, index: u8 };

pub fn pinOf(t: Tile) ?Pin {
    return switch (t.kind) {
        .input => .{ .id = t.color, .kind = .input, .index = t.part },
        .output => .{ .id = t.color, .kind = .output, .index = t.part },
        else => null,
    };
}

pub fn pinTile(id: u8, kind: PinKind, i: usize) Tile {
    return .{ .kind = if (kind == .input) .input else .output, .color = id, .part = @intCast(i) };
}

/// Every pin of a newly placed board, in order: inputs, then outputs.
pub const PinIter = struct {
    anchor: Cell,
    c: *const Challenge,
    id: u8,
    i: usize = 0,

    pub const Item = struct { cell: Cell, tile: Tile };

    pub fn next(it: *PinIter) ?Item {
        defer it.i += 1;
        if (it.i < it.c.inputs) {
            return .{ .cell = defaultPinCell(it.anchor, it.c, .input, it.i), .tile = pinTile(it.id, .input, it.i) };
        }
        const o = it.i - it.c.inputs;
        if (o < it.c.outputs) {
            return .{ .cell = defaultPinCell(it.anchor, it.c, .output, o), .tile = pinTile(it.id, .output, o) };
        }
        return null;
    }
};

pub fn defaultPins(anchor: Cell, id: u8) PinIter {
    return .{ .anchor = anchor, .c = get(id).?, .id = id };
}

// ---------------------------------------------------------------- checking

pub const Board = struct {
    /// The board's frame.
    uid: u32,
    anchor: Cell,
    size: Cell,
    /// Challenge id, or `protocol.custom_challenge`.
    id: u8,
    /// Custom boards: the name, and how many pins of each kind there are.
    name: protocol.Name = @splat(0),
    n_in: u8 = 0,
    n_out: u8 = 0,
    /// Where each pin is.
    inputs: [protocol.max_challenge_inputs]Cell = undefined,
    outputs: [protocol.max_challenge_outputs]Cell = undefined,
    /// `got[combo]`: the output bits the circuit produced for that combo.
    got: [1 << protocol.max_challenge_inputs]u16 = @splat(0),

    pub fn isCustom(b: *const Board) bool {
        return b.id == protocol.custom_challenge;
    }

    /// The board's challenge. Not for custom boards.
    pub fn challenge(b: *const Board) *const Challenge {
        return &list[b.id];
    }

    pub fn inputCount(b: *const Board) usize {
        return if (get(b.id)) |c| c.inputs else b.n_in;
    }

    pub fn outputCount(b: *const Board) usize {
        return if (get(b.id)) |c| c.outputs else b.n_out;
    }

    pub fn frame(b: *const Board) protocol.Frame {
        return .{ .uid = b.uid, .kind = .board, .challenge = b.id, .anchor = b.anchor, .size = b.size, .name = b.name };
    }

    pub fn pinCell(b: *const Board, kind: PinKind, i: usize) Cell {
        return if (kind == .input) b.inputs[i] else b.outputs[i];
    }

    pub fn rowOk(b: *const Board, combo: usize) bool {
        return b.got[combo] == b.challenge().table[combo];
    }

    /// Rows that pass (0 for a custom board: it has no table).
    pub fn passed(b: *const Board) usize {
        if (b.isCustom()) return 0;
        var n: usize = 0;
        for (0..combos(b.challenge())) |k| n += @intFromBool(b.rowOk(k));
        return n;
    }

    /// Every row passes. Never true for a custom board.
    pub fn solved(b: *const Board) bool {
        if (b.isCustom()) return false;
        return b.passed() == combos(b.challenge());
    }
};

/// Find every complete board: a board frame with all of its challenge's pins
/// on its border. Custom boards always count, with the pins on their border
/// numbered 0, 1, 2... (a pin past a gap in the numbering is left out).
pub fn findBoards(gpa: std.mem.Allocator, tiles: *const circuit.Tiles, frames: *const frame_mod.Frames, out: *std.ArrayList(Board)) !void {
    out.clearRetainingCapacity();
    for (frames.values()) |f| {
        if (f.kind != .board) continue;
        if (f.challenge == protocol.custom_challenge) {
            try out.append(gpa, customBoard(tiles, f));
            continue;
        }
        const c = get(f.challenge) orelse continue;
        var b: Board = .{ .uid = f.uid, .anchor = f.anchor, .size = f.size, .id = f.challenge };
        var have_in: u32 = 0;
        var have_out: u32 = 0;
        for (tiles.keys(), tiles.values()) |n, t| {
            if (n.layer != .top or !frame_mod.onBorder(f, n.cell)) continue;
            const pin = pinOf(t) orelse continue;
            if (pin.id != f.challenge) continue;
            switch (pin.kind) {
                .input => if (pin.index < c.inputs) {
                    b.inputs[pin.index] = n.cell;
                    have_in |= @as(u32, 1) << @intCast(pin.index);
                },
                .output => if (pin.index < c.outputs) {
                    b.outputs[pin.index] = n.cell;
                    have_out |= @as(u32, 1) << @intCast(pin.index);
                },
            }
        }
        const all_in = (@as(u32, 1) << @intCast(c.inputs)) - 1;
        const all_out = (@as(u32, 1) << @intCast(c.outputs)) - 1;
        if (have_in == all_in and have_out == all_out) try out.append(gpa, b);
    }
}

/// A custom board frame and the pins on its border.
fn customBoard(tiles: *const circuit.Tiles, f: protocol.Frame) Board {
    var b: Board = .{ .uid = f.uid, .anchor = f.anchor, .size = f.size, .id = f.challenge, .name = f.name };
    var have_in: u32 = 0;
    var have_out: u32 = 0;
    for (tiles.keys(), tiles.values()) |n, t| {
        if (n.layer != .top or !frame_mod.onBorder(f, n.cell)) continue;
        const pin = pinOf(t) orelse continue;
        if (pin.id != f.challenge) continue;
        switch (pin.kind) {
            .input => if (pin.index < protocol.max_challenge_inputs) {
                b.inputs[pin.index] = n.cell;
                have_in |= @as(u32, 1) << @intCast(pin.index);
            },
            .output => if (pin.index < protocol.max_challenge_outputs) {
                b.outputs[pin.index] = n.cell;
                have_out |= @as(u32, 1) << @intCast(pin.index);
            },
        }
    }
    b.n_in = @intCast(@ctz(~have_in));
    b.n_out = @intCast(@ctz(~have_out));
    return b;
}

/// The first output pin with no link at all, if any. PLAY refuses to run
/// then: an unwired output reads 0, which would pass rows by accident.
pub fn unwiredOutput(links: *const circuit.Links, board: *const Board) ?usize {
    for (0..board.outputCount()) |j| {
        const n: Node = .top(board.pinCell(.output, j));
        const linked = for (protocol.Link.aroundNode(n)) |l| {
            if (links.contains(l)) break true;
        } else false;
        if (!linked) return j;
    }
    return null;
}

/// Run the board's truth table against the circuit, filling `board.got`.
/// Tile states are changed temporarily and restored before returning.
pub fn check(gpa: std.mem.Allocator, tiles: *circuit.Tiles, links: *const circuit.Links, board: *Board) !void {
    const c = board.challenge();
    const saved = try forceSources(gpa, tiles);
    defer restore(gpa, tiles, saved);

    var gates: circuit.GateStates = .empty;
    defer gates.deinit(gpa);
    var powered: circuit.Powered = .empty;
    defer powered.deinit(gpa);
    var scratch: circuit.Scratch = .{};
    defer scratch.deinit(gpa);

    for (0..combos(c)) |combo| {
        board.got[combo] = try evalForced(gpa, tiles, links, board, combo, &gates, &powered, &scratch, null);
    }
}

/// Evaluate one input combination the way `check` does, returning the
/// output bits. Also leaves the circuit's state for that combination in
/// `gates` and `powered` (for drawing it). Tile states are changed
/// temporarily and restored before returning. `scratch` is reused across
/// rows; `slots` is the maintained neighbour index, or null to build one.
pub fn evalCombo(gpa: std.mem.Allocator, tiles: *circuit.Tiles, links: *const circuit.Links, board: *const Board, combo: usize, gates: *circuit.GateStates, powered: *circuit.Powered, scratch: *circuit.Scratch, slots: ?*const circuit.SlotMap) !u16 {
    const saved = try forceSources(gpa, tiles);
    defer restore(gpa, tiles, saved);
    return evalForced(gpa, tiles, links, board, combo, gates, powered, scratch, slots);
}

/// Whether a toggle or input tile is on while `combo` of `board` is
/// evaluated: only the board's own inputs are, as the combo says.
pub fn sourceOnDuring(board: *const Board, combo: usize, t: Tile) bool {
    const pin = pinOf(t) orelse return false;
    const c = board.challenge();
    if (pin.kind != .input or pin.id != board.id or pin.index >= c.inputs) return false;
    return inputOn(c, combo, pin.index);
}

/// A toggle or input whose `on` byte is not already zero.
const SavedSource = struct {
    index: u32,
    on: u8,
};

/// Switch every power source (toggles, inputs) off. Returns only the bits
/// that were on, to put back with `restore`.
fn forceSources(gpa: std.mem.Allocator, tiles: *circuit.Tiles) ![]SavedSource {
    var n: usize = 0;
    for (tiles.values()) |t| {
        if ((t.kind == .toggle or t.kind == .input) and t.on != 0) n += 1;
    }
    const saved = try gpa.alloc(SavedSource, n);
    var i: usize = 0;
    for (tiles.values(), 0..) |*t, idx| {
        if (t.kind != .toggle and t.kind != .input) continue;
        if (t.on != 0) {
            saved[i] = .{ .index = @intCast(idx), .on = t.on };
            i += 1;
        }
        t.on = 0;
    }
    return saved;
}

fn restore(gpa: std.mem.Allocator, tiles: *circuit.Tiles, saved: []SavedSource) void {
    const vals = tiles.values();
    // Eval turned some pins on. Put every source back to off, then the
    // bits that were on before.
    for (vals) |*t| {
        if (t.kind == .toggle or t.kind == .input) t.on = 0;
    }
    for (saved) |s| vals[s.index].on = s.on;
    gpa.free(saved);
}

/// One combination, with every other source already off.
fn evalForced(gpa: std.mem.Allocator, tiles: *circuit.Tiles, links: *const circuit.Links, board: *const Board, combo: usize, gates: *circuit.GateStates, powered: *circuit.Powered, scratch: *circuit.Scratch, slots: ?*const circuit.SlotMap) !u16 {
    const c = board.challenge();
    for (0..c.inputs) |i| {
        tiles.getPtr(.top(board.pinCell(.input, i))).?.on = @intFromBool(inputOn(c, combo, i));
    }
    // Fresh gate states: a combinational answer mustn't depend on history.
    gates.clearRetainingCapacity();
    try circuit.computePoweredReuse(gpa, tiles, links, gates, powered, scratch, slots);
    var bits: u16 = 0;
    for (0..c.outputs) |j| {
        if (powered.contains(.top(board.pinCell(.output, j)))) bits |= @as(u16, 1) << @intCast(j);
    }
    return bits;
}

/// A hash of everything the board's test result depends on: its frame, and
/// every tile and link connected to its pins (through wires, ports, links
/// and gates), ignoring toggle and input on/off states (the test sets
/// those). Edits elsewhere on the canvas don't change it; any edit to the
/// board's circuit does (barring a hash collision).
pub fn fingerprint(gpa: std.mem.Allocator, tiles: *const circuit.Tiles, links: *const circuit.Links, board: *const Board) !u64 {
    // Order-independent: a sum of per-item hashes.
    var sum: u64 = std.hash.Wyhash.hash(1, std.mem.asBytes(&board.frame()));
    var seen: std.AutoArrayHashMapUnmanaged(Node, void) = .empty;
    defer seen.deinit(gpa);
    const c = board.challenge();
    for (0..c.inputs) |i| try seen.put(gpa, .top(board.pinCell(.input, i)), {});
    for (0..c.outputs) |j| try seen.put(gpa, .top(board.pinCell(.output, j)), {});
    // `seen` doubles as the BFS queue: index `i` is the next node to visit.
    var i: usize = 0;
    while (i < seen.count()) : (i += 1) {
        const n = seen.keys()[i];
        var t = tiles.get(n) orelse continue;
        if (t.kind == .toggle or t.kind == .input) t.on = 0;
        var h: std.hash.Wyhash = .init(2);
        h.update(std.mem.asBytes(&n));
        h.update(std.mem.asBytes(&t));
        sum +%= h.final();
        for (protocol.Link.aroundNode(n)) |l| {
            if (!links.contains(l)) continue;
            // Each link is counted from both of its ends, consistently.
            sum +%= std.hash.Wyhash.hash(3, std.mem.asBytes(&l));
            const e = l.ends();
            try seen.put(gpa, if (std.meta.eql(e[0], n)) e[1] else e[0], {});
        }
        if (t.kind == .nand and n.layer == .top) {
            // A gate joins its pins: the rest of the gate comes along.
            const rot = gate.rotOf(t);
            const anchor = gate.anchorOf(n.cell, t.part, rot);
            for (0..gate.parts) |p| try seen.put(gpa, .top(gate.partCell(anchor, @intCast(p), rot)), {});
        }
    }
    return sum;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const Fixture = struct {
    tiles: circuit.Tiles = .empty,
    links: circuit.Links = .empty,
    frames: frame_mod.Frames = .empty,

    fn deinit(f: *Fixture) void {
        f.tiles.deinit(testing.allocator);
        f.links.deinit(testing.allocator);
        f.frames.deinit(testing.allocator);
    }

    fn put(f: *Fixture, c: Cell, t: Tile) !void {
        try f.tiles.put(testing.allocator, .top(c), t);
    }

    fn board(f: *Fixture, anchor: Cell, id: u8) !void {
        try f.frames.put(testing.allocator, 1, .{ .uid = 1, .kind = .board, .challenge = id, .anchor = anchor, .size = boardSize(&list[id]) });
        var it = defaultPins(anchor, id);
        while (it.next()) |p| try f.put(p.cell, p.tile);
    }

    fn nand(f: *Fixture, a: Cell) !void {
        for (0..gate.parts) |p| {
            const part: u8 = @intCast(p);
            try f.put(gate.partCell(a, part, 0), .{ .kind = .nand, .part = part });
        }
    }

    /// Lay a wire along an orthogonal path of cells (endpoints included,
    /// placing wires only on empty cells) and link consecutive cells.
    fn path(f: *Fixture, cells: []const Cell) !void {
        for (cells, 0..) |c, i| {
            if (!f.tiles.contains(.top(c))) try f.put(c, .{ .kind = .wire });
            if (i > 0) try f.links.put(testing.allocator, protocol.Link.between(.top(cells[i - 1]), .top(c)).?, {});
        }
    }

    fn line(f: *Fixture, from: Cell, to: Cell) !void {
        var cells: std.ArrayList(Cell) = .empty;
        defer cells.deinit(testing.allocator);
        var c = from;
        try cells.append(testing.allocator, c);
        while (c.x != to.x) : (try cells.append(testing.allocator, c)) c.x += if (to.x > c.x) 1 else -1;
        while (c.y != to.y) : (try cells.append(testing.allocator, c)) c.y += if (to.y > c.y) 1 else -1;
        try f.path(cells.items);
    }

    fn checkOnly(f: *Fixture) !Board {
        var boards: std.ArrayList(Board) = .empty;
        defer boards.deinit(testing.allocator);
        try findBoards(testing.allocator, &f.tiles, &f.frames, &boards);
        try testing.expectEqual(@as(usize, 1), boards.items.len);
        try check(testing.allocator, &f.tiles, &f.links, &boards.items[0]);
        return boards.items[0];
    }
};

test "default pins sit on the board's border" {
    const a: Cell = .{ .x = -7, .y = 3 };
    for (list, 0..) |_, id| {
        const f: protocol.Frame = .{ .uid = 1, .kind = .board, .challenge = @intCast(id), .anchor = a, .size = boardSize(&list[id]) };
        var it = defaultPins(a, @intCast(id));
        while (it.next()) |p| try testing.expect(frame_mod.onBorder(f, p.cell));
    }
}

test "pins moved along the border, on a resized board, are found" {
    var f: Fixture = .{};
    defer f.deinit();
    const a: Cell = .{ .x = 0, .y = 0 };
    try f.frames.put(testing.allocator, 1, .{ .uid = 1, .kind = .board, .challenge = 1, .anchor = a, .size = .{ .x = 6, .y = 4 } });
    try f.put(.{ .x = 2, .y = 0 }, pinTile(1, .input, 0)); // top edge
    try f.put(.{ .x = 0, .y = 3 }, pinTile(1, .input, 1)); // bottom-left corner
    try f.put(.{ .x = 5, .y = 1 }, pinTile(1, .output, 0));
    var boards: std.ArrayList(Board) = .empty;
    defer boards.deinit(testing.allocator);
    try findBoards(testing.allocator, &f.tiles, &f.frames, &boards);
    try testing.expectEqual(@as(usize, 1), boards.items.len);
    try testing.expectEqual(Cell{ .x = 0, .y = 3 }, boards.items[0].pinCell(.input, 1));
    // A pin off the border doesn't count.
    _ = f.tiles.swapRemove(.top(.{ .x = 5, .y = 1 }));
    try f.put(.{ .x = 3, .y = 2 }, pinTile(1, .output, 0));
    try findBoards(testing.allocator, &f.tiles, &f.frames, &boards);
    try testing.expectEqual(@as(usize, 0), boards.items.len);
}

test "an empty board fails every row that expects a 1" {
    var f: Fixture = .{};
    defer f.deinit();
    try f.board(.{ .x = 0, .y = 0 }, 1); // AND
    const b = try f.checkOnly();
    try testing.expectEqual(@as(usize, 3), b.passed());
    try testing.expect(!b.solved());
}

test "an output with no link is reported as not wired" {
    var f: Fixture = .{};
    defer f.deinit();
    const a: Cell = .{ .x = 0, .y = 0 };
    try f.board(a, 0); // NOT
    const b = try f.checkOnly();
    try testing.expectEqual(@as(?usize, 0), unwiredOutput(&f.links, &b));
    // A wire into the output counts, wherever it leads.
    const out = defaultPinCell(a, get(0).?, .output, 0);
    try f.line(.{ .x = out.x - 2, .y = out.y }, out);
    try testing.expectEqual(@as(?usize, null), unwiredOutput(&f.links, &b));
}

test "NOT from one NAND with tied inputs" {
    var f: Fixture = .{};
    defer f.deinit();
    const a: Cell = .{ .x = 0, .y = 0 };
    try f.board(a, 0);
    const c = get(0).?;
    const in_a = defaultPinCell(a, c, .input, 0); // (0, 6)
    const out = defaultPinCell(a, c, .output, 0); // (17, 6)
    // Gate with in1 at (5,5), in2 at (5,7), output (7,6).
    const g: Cell = .{ .x = 5, .y = 5 };
    try f.nand(g);
    try f.line(in_a, .{ .x = 4, .y = 6 });
    try f.path(&.{ .{ .x = 4, .y = 6 }, .{ .x = 4, .y = 5 }, gate.pinCell(g, .in1, 0) });
    try f.path(&.{ .{ .x = 4, .y = 6 }, .{ .x = 4, .y = 7 }, gate.pinCell(g, .in2, 0) });
    try f.line(gate.pinCell(g, .out, 0), out);
    const b = try f.checkOnly();
    try testing.expect(b.solved());
}

test "wiring the input straight to the output fails NOT, and toggles don't help" {
    var f: Fixture = .{};
    defer f.deinit();
    const a: Cell = .{ .x = 0, .y = 0 };
    try f.board(a, 0);
    const c = get(0).?;
    try f.line(defaultPinCell(a, c, .input, 0), defaultPinCell(a, c, .output, 0));
    // An "on" toggle feeding the output can't fake the A=0 row.
    try f.put(.{ .x = 17, .y = 7 }, .{ .kind = .toggle, .on = 1 });
    try f.links.put(testing.allocator, protocol.Link.between(.top(.{ .x = 17, .y = 7 }), .top(.{ .x = 17, .y = 6 })).?, {});
    const b = try f.checkOnly();
    try testing.expectEqual(@as(usize, 0), b.passed());
    // The live state is restored afterwards.
    try testing.expectEqual(@as(u8, 1), f.tiles.get(.top(.{ .x = 17, .y = 7 })).?.on);
}

test "AND from two NANDs" {
    var f: Fixture = .{};
    defer f.deinit();
    const a: Cell = .{ .x = 0, .y = 0 };
    try f.board(a, 1);
    const c = get(1).?;
    const g1: Cell = .{ .x = 3, .y = 3 }; // in1 (3,3), in2 (3,5), out (5,4)
    const g2: Cell = .{ .x = 8, .y = 3 }; // in1 (8,3), in2 (8,5), out (10,4)
    try f.nand(g1);
    try f.nand(g2);
    try f.line(defaultPinCell(a, c, .input, 0), .{ .x = 2, .y = 4 }); // A at (0,4)
    try f.line(.{ .x = 2, .y = 4 }, .{ .x = 2, .y = 3 });
    try f.path(&.{ .{ .x = 2, .y = 3 }, gate.pinCell(g1, .in1, 0) });
    try f.line(defaultPinCell(a, c, .input, 1), .{ .x = 2, .y = 8 }); // B at (0,8)
    try f.line(.{ .x = 2, .y = 8 }, .{ .x = 2, .y = 5 });
    try f.path(&.{ .{ .x = 2, .y = 5 }, gate.pinCell(g1, .in2, 0) });
    // g1's output into both of g2's inputs (NOT).
    try f.path(&.{ gate.pinCell(g1, .out, 0), .{ .x = 6, .y = 4 }, .{ .x = 7, .y = 4 }, .{ .x = 7, .y = 3 }, gate.pinCell(g2, .in1, 0) });
    try f.path(&.{ .{ .x = 7, .y = 4 }, .{ .x = 7, .y = 5 }, gate.pinCell(g2, .in2, 0) });
    try f.line(gate.pinCell(g2, .out, 0), .{ .x = 16, .y = 4 });
    try f.line(.{ .x = 16, .y = 4 }, .{ .x = 16, .y = 6 });
    try f.path(&.{ .{ .x = 16, .y = 6 }, defaultPinCell(a, c, .output, 0) });
    const b = try f.checkOnly();
    try testing.expectEqual(@as(usize, 4), b.passed());
}

test "a board with a missing pin is ignored" {
    var f: Fixture = .{};
    defer f.deinit();
    const a: Cell = .{ .x = 0, .y = 0 };
    try f.board(a, 4);
    _ = f.tiles.swapRemove(.top(defaultPinCell(a, get(4).?, .input, 1)));
    var boards: std.ArrayList(Board) = .empty;
    defer boards.deinit(testing.allocator);
    try findBoards(testing.allocator, &f.tiles, &f.frames, &boards);
    try testing.expectEqual(@as(usize, 0), boards.items.len);
}

test "truth tables of the bigger challenges" {
    const mux = get(6).?;
    try testing.expectEqualStrings("MUX", mux.name);
    // A=1 B=0: S=0 -> 1, S=1 -> 0.
    try testing.expectEqual(@as(u16, 1), mux.table[0b100]);
    try testing.expectEqual(@as(u16, 0), mux.table[0b101]);
    const demux = get(7).?;
    try testing.expectEqual(@as(u16, 0b01), demux.table[0b10]);
    try testing.expectEqual(@as(u16, 0b10), demux.table[0b11]);
    try testing.expectEqual(@as(u16, 0), demux.table[0b01]);
    const dec2 = get(8).?;
    try testing.expectEqual(@as(u16, 0b0100), dec2.table[0b10]);
    const mux4 = get(9).?;
    // D2 on only; select 2 -> 1, select 1 -> 0.
    try testing.expectEqual(@as(u16, 1), mux4.table[0b0010_10]);
    try testing.expectEqual(@as(u16, 0), mux4.table[0b0010_01]);
    // D0 on only; select 0 -> 1.
    try testing.expectEqual(@as(u16, 1), mux4.table[0b1000_00]);
    const dec4 = get(10).?;
    try testing.expectEqual(@as(u16, 1 << 13), dec4.table[13]);
    try testing.expectEqualStrings("D", outputName(dec4, 13));
    try testing.expectEqualStrings("S1", inputName(dec4, 2));
}

test "custom boards count their pins up to the first gap" {
    var f: Fixture = .{};
    defer f.deinit();
    const id = protocol.custom_challenge;
    try f.frames.put(testing.allocator, 1, .{ .uid = 1, .kind = .board, .challenge = id, .anchor = .{ .x = 0, .y = 0 }, .size = .{ .x = 8, .y = 6 }, .name = protocol.makeName("HA").? });
    var boards: std.ArrayList(Board) = .empty;
    defer boards.deinit(testing.allocator);
    try findBoards(testing.allocator, &f.tiles, &f.frames, &boards);
    try testing.expectEqual(@as(usize, 1), boards.items.len); // no pins yet
    try testing.expectEqual(@as(usize, 0), boards.items[0].inputCount());
    try f.put(.{ .x = 0, .y = 1 }, pinTile(id, .input, 0));
    try f.put(.{ .x = 0, .y = 3 }, pinTile(id, .input, 1));
    try f.put(.{ .x = 7, .y = 2 }, pinTile(id, .output, 0));
    try f.put(.{ .x = 7, .y = 4 }, pinTile(id, .output, 2)); // past a gap
    try f.put(.{ .x = 3, .y = 3 }, pinTile(id, .input, 2)); // not on the border
    try findBoards(testing.allocator, &f.tiles, &f.frames, &boards);
    const b = boards.items[0];
    try testing.expect(b.isCustom() and !b.solved());
    try testing.expectEqual(@as(usize, 2), b.inputCount());
    try testing.expectEqual(@as(usize, 1), b.outputCount());
    const fr = b.frame();
    try testing.expectEqualStrings("HA", fr.nameText());
    try testing.expectEqualStrings("B", pinName(id, .input, 1));
    try testing.expectEqualStrings("Z", pinName(id, .output, 1));
}

test "default pins of every challenge are on distinct cells" {
    for (list, 0..) |_, id| {
        var seen: std.AutoArrayHashMapUnmanaged(Cell, void) = .empty;
        defer seen.deinit(testing.allocator);
        var it = defaultPins(.{ .x = 0, .y = 0 }, @intCast(id));
        while (it.next()) |p| {
            const gop = try seen.getOrPut(testing.allocator, p.cell);
            try testing.expect(!gop.found_existing);
        }
    }
}

/// The NOT solution from the test above, on a board at the origin.
fn notCircuit(f: *Fixture) !void {
    const a: Cell = .{ .x = 0, .y = 0 };
    try f.board(a, 0);
    const c = get(0).?;
    const g: Cell = .{ .x = 5, .y = 5 };
    try f.nand(g);
    try f.line(defaultPinCell(a, c, .input, 0), .{ .x = 4, .y = 6 });
    try f.path(&.{ .{ .x = 4, .y = 6 }, .{ .x = 4, .y = 5 }, gate.pinCell(g, .in1, 0) });
    try f.path(&.{ .{ .x = 4, .y = 6 }, .{ .x = 4, .y = 7 }, gate.pinCell(g, .in2, 0) });
    try f.line(gate.pinCell(g, .out, 0), defaultPinCell(a, c, .output, 0));
}

test "evalCombo gives one row's outputs and the powered set to draw it" {
    var f: Fixture = .{};
    defer f.deinit();
    try notCircuit(&f);
    // A live toggle elsewhere must not leak into the evaluation.
    try f.put(.{ .x = 2, .y = 2 }, .{ .kind = .toggle, .on = 1 });
    var boards: std.ArrayList(Board) = .empty;
    defer boards.deinit(testing.allocator);
    try findBoards(testing.allocator, &f.tiles, &f.frames, &boards);
    const b = &boards.items[0];
    var gates: circuit.GateStates = .empty;
    defer gates.deinit(testing.allocator);
    var powered: circuit.Powered = .empty;
    defer powered.deinit(testing.allocator);

    // A = 0: the input wire is dead, the gate outputs 1, Y is lit.
    var scratch: circuit.Scratch = .{};
    defer scratch.deinit(testing.allocator);
    try testing.expectEqual(@as(u16, 1), try evalCombo(testing.allocator, &f.tiles, &f.links, b, 0, &gates, &powered, &scratch, null));
    try testing.expect(!powered.contains(.top(.{ .x = 2, .y = 6 })));
    try testing.expect(powered.contains(.top(.{ .x = 12, .y = 6 })));
    try testing.expectEqual(true, gates.get(.{ .x = 5, .y = 5 }).?);
    // A = 1: the input wire is live, the gate outputs 0, Y is dark.
    try testing.expectEqual(@as(u16, 0), try evalCombo(testing.allocator, &f.tiles, &f.links, b, 1, &gates, &powered, &scratch, null));
    try testing.expect(powered.contains(.top(.{ .x = 2, .y = 6 })));
    try testing.expect(!powered.contains(.top(.{ .x = 12, .y = 6 })));
    try testing.expectEqual(false, gates.get(.{ .x = 5, .y = 5 }).?);
    try testing.expect(!powered.contains(.top(.{ .x = 2, .y = 2 })));
    // Tiles are left as they were: the input pin off, the toggle on.
    try testing.expectEqual(@as(u8, 0), f.tiles.get(.top(.{ .x = 0, .y = 6 })).?.on);
    try testing.expectEqual(@as(u8, 1), f.tiles.get(.top(.{ .x = 2, .y = 2 })).?.on);
    // Same answers as the full check.
    var full = b.*;
    try check(testing.allocator, &f.tiles, &f.links, &full);
    try testing.expectEqualSlices(u16, &.{ 1, 0 }, full.got[0..2]);
    // What a row shows on the pins.
    try testing.expect(sourceOnDuring(b, 1, pinTile(0, .input, 0)));
    try testing.expect(!sourceOnDuring(b, 0, pinTile(0, .input, 0)));
    try testing.expect(!sourceOnDuring(b, 1, .{ .kind = .toggle, .on = 1 }));
}

test "fingerprint changes with the board's circuit, not with unrelated edits" {
    var f: Fixture = .{};
    defer f.deinit();
    try notCircuit(&f);
    var boards: std.ArrayList(Board) = .empty;
    defer boards.deinit(testing.allocator);
    try findBoards(testing.allocator, &f.tiles, &f.frames, &boards);
    const b = &boards.items[0];
    const gpa = testing.allocator;
    const base = try fingerprint(gpa, &f.tiles, &f.links, b);

    // Flipping the input pin, or a wire somewhere else, doesn't count.
    f.tiles.getPtr(.top(.{ .x = 0, .y = 6 })).?.on = 1;
    try f.line(.{ .x = 30, .y = 30 }, .{ .x = 34, .y = 30 });
    try testing.expectEqual(base, try fingerprint(gpa, &f.tiles, &f.links, b));

    // A wire hung off the circuit (behind the gate) does.
    try f.path(&.{ .{ .x = 9, .y = 6 }, .{ .x = 9, .y = 7 } });
    const longer = try fingerprint(gpa, &f.tiles, &f.links, b);
    try testing.expect(longer != base);

    // Removing it again restores the original.
    _ = f.links.swapRemove(protocol.Link.between(.top(.{ .x = 9, .y = 6 }), .top(.{ .x = 9, .y = 7 })).?);
    _ = f.tiles.swapRemove(.top(.{ .x = 9, .y = 7 }));
    try testing.expectEqual(base, try fingerprint(gpa, &f.tiles, &f.links, b));

    // Unlinking a wire, or rotating the gate's tiles, does.
    const l = protocol.Link.between(.top(.{ .x = 2, .y = 6 }), .top(.{ .x = 3, .y = 6 })).?;
    _ = f.links.swapRemove(l);
    try testing.expect(base != try fingerprint(gpa, &f.tiles, &f.links, b));
    try f.links.put(gpa, l, {});
    try testing.expectEqual(base, try fingerprint(gpa, &f.tiles, &f.links, b));
    f.tiles.getPtr(.top(.{ .x = 6, .y = 6 })).?.rot = 1; // gate center
    try testing.expect(base != try fingerprint(gpa, &f.tiles, &f.links, b));
    f.tiles.getPtr(.top(.{ .x = 6, .y = 6 })).?.rot = 0;

    // So does resizing the board.
    var moved = b.*;
    moved.size.x += 1;
    try testing.expect(base != try fingerprint(gpa, &f.tiles, &f.links, &moved));
}
