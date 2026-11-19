//! Circuit evaluation: which nodes are powered, and what each gate outputs.
//!
//! Rules (edit `conducts` / `isSource` / `receives` to change them):
//! - An "on" toggle is a power source; so is the output pin of a NAND gate
//!   whose output is true.
//! - Power flows along explicit links only (never just because cells are
//!   adjacent) and travels through wires.
//! - Layers are separate nodes: a wire passing under another (shift-drag)
//!   carries its own signal and doesn't touch the wire on top.
//! - Toggles don't conduct: each toggle drives its own network, and an off
//!   toggle powers nothing.
//! - Gate input pins receive power (it stops there); gates don't conduct.
//! - Ports (the connection points of pasted components) conduct like wires.
//! - Challenge input pins act like toggles; challenge output pins receive
//!   power like gate inputs.
//!
//! Gates settle one at a time: flood, find the first gate (in a fixed order)
//! whose output disagrees with its inputs, flip it, repeat. Gate outputs are
//! kept between evaluations, so feedback circuits (e.g. NAND latches) hold
//! their state, and updating one gate per step avoids the oscillation that
//! simultaneous updates cause in such loops. A circuit that never settles
//! (a ring oscillator) stops after `max_steps`.
//!
//! This runs on every client from the shared tiles and links, so everyone
//! computes the same result without extra network traffic. It only runs when
//! tiles or links change.
const std = @import("std");
const protocol = @import("shared").protocol;
const gate = @import("gate.zig");

const Cell = protocol.Cell;
const Node = protocol.Node;
const Tile = protocol.Tile;
const Link = protocol.Link;

pub const Tiles = std.AutoArrayHashMapUnmanaged(Node, Tile);
pub const Links = std.AutoArrayHashMapUnmanaged(Link, void);
pub const Powered = std.AutoArrayHashMapUnmanaged(Node, void);
/// Gate output per gate anchor cell (persisted between evaluations).
pub const GateStates = std.AutoArrayHashMapUnmanaged(Cell, bool);

pub const max_steps = 1000;

fn isSource(t: Tile, gates: *const GateStates, n: Node) bool {
    return switch (t.kind) {
        .toggle, .input => t.on != 0,
        .nand => gate.pinOf(t.part) == .out and (gates.get(gate.anchorOf(n.cell, t.part, gate.rotOf(t))) orelse true),
        else => false,
    };
}

/// Does this tile take power from its links without passing it on?
fn receives(t: Tile) bool {
    if (t.kind == .output) return true;
    if (t.kind != .nand) return false;
    const pin = gate.pinOf(t.part) orelse return false;
    return pin != .out;
}

/// Can power pass *through* this tile to its other links?
fn conducts(t: Tile) bool {
    return t.kind == .wire or t.kind == .port;
}

pub const Neighbours = struct {
    buf: [8]Node = undefined,
    len: usize = 0,

    pub fn slice(n: *const Neighbours) []const Node {
        return n.buf[0..n.len];
    }
};

/// The nodes linked to `n` (up to 4 sides x 2 layers).
pub fn linkedNeighbours(n: Node, links: *const Links) Neighbours {
    var out: Neighbours = .{};
    for (Link.aroundNode(n)) |l| {
        if (!links.contains(l)) continue;
        const e = l.ends();
        out.buf[out.len] = if (std.meta.eql(e[0], n)) e[1] else e[0];
        out.len += 1;
    }
    return out;
}

/// One flood fill from every current source.
fn flood(gpa: std.mem.Allocator, tiles: *const Tiles, links: *const Links, gates: *const GateStates, out: *Powered, queue: *std.ArrayList(Node)) !void {
    out.clearRetainingCapacity();
    queue.clearRetainingCapacity();

    for (tiles.keys(), tiles.values()) |n, t| {
        if (!isSource(t, gates, n)) continue;
        try out.put(gpa, n, {});
        try queue.append(gpa, n);
    }

    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const ns = linkedNeighbours(queue.items[head], links);
        for (ns.slice()) |n| {
            const t = tiles.get(n) orelse continue;
            const pass = conducts(t);
            if (!pass and !receives(t)) continue;
            const gop = try out.getOrPut(gpa, n);
            if (gop.found_existing) continue;
            if (pass) try queue.append(gpa, n);
        }
    }
}

/// Rotation of the gate anchored at `a`, or null if there's no gate there
/// (found via its part 0, which sits at a rotation-dependent corner).
fn gateRot(tiles: *const Tiles, a: Cell) ?gate.Rot {
    for (0..4) |r| {
        const rot: gate.Rot = @intCast(r);
        const t = tiles.get(.top(gate.partCell(a, 0, rot))) orelse continue;
        if (t.kind == .nand and t.part == 0 and gate.rotOf(t) == rot) return rot;
    }
    return null;
}

fn anchorLess(_: void, a: Cell, b: Cell) bool {
    return if (a.y != b.y) a.y < b.y else a.x < b.x;
}

/// Recompute `out` = every powered node (sources included), settling gate
/// outputs in `gates` along the way.
pub fn computePowered(gpa: std.mem.Allocator, tiles: *const Tiles, links: *const Links, gates: *GateStates, out: *Powered) !void {
    // Gates present, in a fixed order every client agrees on.
    var anchors: std.ArrayList(Cell) = .empty;
    defer anchors.deinit(gpa);
    for (tiles.keys(), tiles.values()) |n, t| {
        if (t.kind == .nand and t.part == 0 and n.layer == .top) try anchors.append(gpa, gate.anchorOf(n.cell, 0, gate.rotOf(t)));
    }
    std.mem.sort(Cell, anchors.items, {}, anchorLess);

    // Forget removed gates; new gates start with output on (NAND of nothing).
    var i: usize = gates.count();
    while (i > 0) {
        i -= 1;
        if (gateRot(tiles, gates.keys()[i]) == null) gates.swapRemoveAt(i);
    }
    for (anchors.items) |a| {
        const gop = try gates.getOrPut(gpa, a);
        if (!gop.found_existing) gop.value_ptr.* = true;
    }

    var queue: std.ArrayList(Node) = .empty;
    defer queue.deinit(gpa);
    var step: usize = 0;
    while (true) : (step += 1) {
        try flood(gpa, tiles, links, gates, out, &queue);
        if (step >= max_steps) return;
        const flipped = for (anchors.items) |a| {
            const rot = gateRot(tiles, a).?;
            const in1 = out.contains(.top(gate.pinCell(a, .in1, rot)));
            const in2 = out.contains(.top(gate.pinCell(a, .in2, rot)));
            const want = gate.eval(in1, in2);
            const state = gates.getPtr(a).?;
            if (state.* != want) {
                state.* = want;
                break true;
            }
        } else false;
        if (!flipped) return;
    }
}

// ---------------------------------------------------------------- tests

const Fixture = struct {
    tiles: Tiles = .empty,
    links: Links = .empty,
    powered: Powered = .empty,
    gates: GateStates = .empty,

    fn deinit(f: *Fixture) void {
        f.tiles.deinit(std.testing.allocator);
        f.links.deinit(std.testing.allocator);
        f.powered.deinit(std.testing.allocator);
        f.gates.deinit(std.testing.allocator);
    }

    /// Place a NAND gate (facing east) with its top-left at (x, y).
    fn putGate(f: *Fixture, x: i32, y: i32) !void {
        try f.putGateRot(x, y, 0);
    }

    fn putGateRot(f: *Fixture, x: i32, y: i32, rot: gate.Rot) !void {
        for (0..gate.parts) |p| {
            const part: u8 = @intCast(p);
            try f.tiles.put(std.testing.allocator, .top(gate.partCell(.{ .x = x, .y = y }, part, rot)), .{ .kind = .nand, .part = part, .rot = rot });
        }
    }

    fn gateOut(f: *Fixture, x: i32, y: i32) bool {
        return f.gates.get(.{ .x = x, .y = y }).?;
    }

    fn put(f: *Fixture, x: i32, y: i32, t: Tile) !void {
        try f.tiles.put(std.testing.allocator, .top(.{ .x = x, .y = y }), t);
    }

    fn putUnder(f: *Fixture, x: i32, y: i32) !void {
        try f.tiles.put(std.testing.allocator, .under(.{ .x = x, .y = y }), wire);
    }

    fn link(f: *Fixture, ax: i32, ay: i32, bx: i32, by: i32) !void {
        try f.linkNodes(.top(.{ .x = ax, .y = ay }), .top(.{ .x = bx, .y = by }));
    }

    fn linkNodes(f: *Fixture, a: Node, b: Node) !void {
        try f.links.put(std.testing.allocator, Link.between(a, b).?, {});
    }

    fn run(f: *Fixture) !void {
        try computePowered(std.testing.allocator, &f.tiles, &f.links, &f.gates, &f.powered);
    }

    fn on(f: *Fixture, x: i32, y: i32) bool {
        return f.powered.contains(.top(.{ .x = x, .y = y }));
    }
};

const wire: Tile = .{ .kind = .wire };
const toggle_on: Tile = .{ .kind = .toggle, .on = 1 };
const toggle_off: Tile = .{ .kind = .toggle, .on = 0 };

test "on toggle powers its linked network, including branches" {
    var f: Fixture = .{};
    defer f.deinit();
    try f.put(0, 0, toggle_on);
    try f.put(1, 0, wire);
    try f.put(2, 0, wire);
    try f.put(2, 1, wire); // branch south
    try f.link(0, 0, 1, 0);
    try f.link(1, 0, 2, 0);
    try f.link(2, 0, 2, 1);
    try f.run();
    try std.testing.expect(f.on(0, 0) and f.on(1, 0) and f.on(2, 0) and f.on(2, 1));
}

test "adjacent but unlinked wires stay unpowered" {
    var f: Fixture = .{};
    defer f.deinit();
    try f.put(0, 0, toggle_on);
    try f.put(1, 0, wire);
    try f.put(1, 1, wire); // adjacent to (1,0) but not linked
    try f.link(0, 0, 1, 0);
    try f.run();
    try std.testing.expect(f.on(1, 0));
    try std.testing.expect(!f.on(1, 1));
}

test "off toggle powers nothing" {
    var f: Fixture = .{};
    defer f.deinit();
    try f.put(0, 0, toggle_off);
    try f.put(1, 0, wire);
    try f.link(0, 0, 1, 0);
    try f.run();
    try std.testing.expectEqual(@as(usize, 0), f.powered.count());
}

test "power does not pass through another toggle" {
    var f: Fixture = .{};
    defer f.deinit();
    try f.put(0, 0, toggle_on);
    try f.put(1, 0, wire);
    try f.put(2, 0, toggle_off);
    try f.put(3, 0, wire);
    try f.link(0, 0, 1, 0);
    try f.link(1, 0, 2, 0);
    try f.link(2, 0, 3, 0);
    try f.run();
    try std.testing.expect(f.on(1, 0));
    try std.testing.expect(!f.on(2, 0) and !f.on(3, 0));
}

test "a wire passing under carries its own signal" {
    // Horizontal powered line through (1,0); a vertical line passes under it
    // at (1,0) from (1,-1) to (1,1) and must stay unpowered.
    var f: Fixture = .{};
    defer f.deinit();
    try f.put(0, 0, toggle_on);
    try f.put(1, 0, wire);
    try f.put(2, 0, wire);
    try f.link(0, 0, 1, 0);
    try f.link(1, 0, 2, 0);
    try f.put(1, -1, wire);
    try f.putUnder(1, 0);
    try f.put(1, 1, wire);
    try f.linkNodes(.top(.{ .x = 1, .y = -1 }), .under(.{ .x = 1, .y = 0 }));
    try f.linkNodes(.under(.{ .x = 1, .y = 0 }), .top(.{ .x = 1, .y = 1 }));
    try f.run();
    try std.testing.expect(f.on(1, 0) and f.on(2, 0));
    try std.testing.expect(!f.powered.contains(.under(.{ .x = 1, .y = 0 })));
    try std.testing.expect(!f.on(1, -1) and !f.on(1, 1));

    // Power the under-line instead: it crosses without leaking upward.
    try f.put(1, -2, toggle_on);
    try f.link(1, -2, 1, -1);
    try f.tiles.put(std.testing.allocator, .top(.{ .x = 0, .y = 0 }), toggle_off);
    try f.run();
    try std.testing.expect(f.on(1, -1) and f.on(1, 1));
    try std.testing.expect(f.powered.contains(.under(.{ .x = 1, .y = 0 })));
    try std.testing.expect(!f.on(1, 0) and !f.on(2, 0));
}

/// Gate at (10, 0): in1 = (10, 0), in2 = (10, 2), out = (12, 1).
/// Toggles at (8, 0) and (8, 2) feed the inputs through wires at (9, *);
/// the output drives a wire at (13, 1).
fn nandFixture(f: *Fixture, a_on: bool, b_on: bool) !void {
    try f.put(8, 0, .{ .kind = .toggle, .on = @intFromBool(a_on) });
    try f.put(9, 0, wire);
    try f.put(8, 2, .{ .kind = .toggle, .on = @intFromBool(b_on) });
    try f.put(9, 2, wire);
    try f.putGate(10, 0);
    try f.put(13, 1, wire);
    try f.link(8, 0, 9, 0);
    try f.link(9, 0, 10, 0);
    try f.link(8, 2, 9, 2);
    try f.link(9, 2, 10, 2);
    try f.link(12, 1, 13, 1);
}

test "nand gate truth table drives its output wire" {
    const cases = [_][3]bool{
        .{ false, false, true },
        .{ true, false, true },
        .{ false, true, true },
        .{ true, true, false },
    };
    for (cases) |c| {
        var f: Fixture = .{};
        defer f.deinit();
        try nandFixture(&f, c[0], c[1]);
        try f.run();
        try std.testing.expectEqual(c[2], f.gateOut(10, 0));
        try std.testing.expectEqual(c[2], f.on(13, 1));
        try std.testing.expectEqual(c[0], f.on(10, 0)); // input pin shows power
    }
}

test "chained nands: NOT(NAND) = AND" {
    // Second gate at (14, 0) takes the first gate's output on both inputs.
    var f: Fixture = .{};
    defer f.deinit();
    try nandFixture(&f, true, true);
    try f.putGate(14, 0);
    try f.put(13, 0, wire);
    try f.put(13, 2, wire);
    try f.link(13, 1, 13, 0);
    try f.link(13, 0, 14, 0);
    try f.link(13, 1, 13, 2);
    try f.link(13, 2, 14, 2);
    try f.run();
    try std.testing.expect(!f.gateOut(10, 0));
    try std.testing.expect(f.gateOut(14, 0)); // NOT false
    // Flip one input: first gate goes high, second goes low.
    try f.put(8, 0, toggle_off);
    try f.run();
    try std.testing.expect(f.gateOut(10, 0));
    try std.testing.expect(!f.gateOut(14, 0));
}

test "nand latch holds its state" {
    // Cross-coupled SR latch (active-low inputs S and R):
    //   gate A at (10, 0): in1 = S line (toggle at (8,0)), in2 = B's output
    //   gate B at (10, 4): in1 = A's output, in2 = R line (toggle at (8,6))
    var f: Fixture = .{};
    defer f.deinit();
    try f.putGate(10, 0);
    try f.putGate(10, 4);
    try f.put(8, 0, toggle_on); // S high = idle
    try f.put(9, 0, wire);
    try f.link(8, 0, 9, 0);
    try f.link(9, 0, 10, 0);
    try f.put(8, 6, toggle_on); // R high = idle
    try f.put(9, 6, wire);
    try f.link(8, 6, 9, 6);
    try f.link(9, 6, 10, 6);
    // A.out (12,1) -> (13,1) -> (13,2) -> (13,3) -> (9,3)...: route east then
    // around to B.in1 (10,4) from the west via (9,4).
    const a_to_b = [_][2]i32{ .{ 13, 1 }, .{ 13, 2 }, .{ 13, 3 }, .{ 12, 3 }, .{ 11, 3 }, .{ 10, 3 }, .{ 9, 3 }, .{ 9, 4 } };
    // B.out (12,5) -> (14,5) -> up to row -1 -> left to (9,-1) -> down to (9,2) -> A.in2 (10,2).
    const b_to_a = [_][2]i32{ .{ 13, 5 }, .{ 14, 5 }, .{ 14, 4 }, .{ 14, 3 }, .{ 14, 2 }, .{ 14, 1 }, .{ 14, 0 }, .{ 14, -1 }, .{ 13, -1 }, .{ 12, -1 }, .{ 11, -1 }, .{ 10, -1 }, .{ 9, -1 }, .{ 8, -1 }, .{ 7, -1 }, .{ 7, 0 }, .{ 7, 1 }, .{ 7, 2 }, .{ 8, 2 }, .{ 9, 2 } };
    for (a_to_b) |c| try f.put(c[0], c[1], wire);
    for (b_to_a) |c| try f.put(c[0], c[1], wire);
    try f.link(12, 1, 13, 1);
    for (a_to_b[0 .. a_to_b.len - 1], a_to_b[1..]) |p, q| try f.link(p[0], p[1], q[0], q[1]);
    try f.link(9, 4, 10, 4);
    try f.link(12, 5, 13, 5);
    for (b_to_a[0 .. b_to_a.len - 1], b_to_a[1..]) |p, q| try f.link(p[0], p[1], q[0], q[1]);
    try f.link(9, 2, 10, 2);

    // Pulse S low: A (Q) goes high, B goes low.
    try f.put(8, 0, toggle_off);
    try f.run();
    try std.testing.expect(f.gateOut(10, 0) and !f.gateOut(10, 4));
    // Release S: the latch remembers.
    try f.put(8, 0, toggle_on);
    try f.run();
    try std.testing.expect(f.gateOut(10, 0) and !f.gateOut(10, 4));
    // Pulse R low: flips; release: holds.
    try f.put(8, 6, toggle_off);
    try f.run();
    try std.testing.expect(!f.gateOut(10, 0) and f.gateOut(10, 4));
    try f.put(8, 6, toggle_on);
    try f.run();
    try std.testing.expect(!f.gateOut(10, 0) and f.gateOut(10, 4));
}

test "rotated gate (facing south) reads inputs from the top edge" {
    // Gate square at (0,0)-(2,2) facing south: in1 = (2,0), in2 = (0,0) take
    // links from the north; out = (1,2) drives a wire at (1,3).
    var f: Fixture = .{};
    defer f.deinit();
    try f.putGateRot(0, 0, 1);
    try f.put(2, -1, toggle_on);
    try f.put(0, -1, toggle_on);
    try f.put(1, 3, wire);
    try f.link(2, -1, 2, 0);
    try f.link(0, -1, 0, 0);
    try f.link(1, 2, 1, 3);
    try f.run();
    try std.testing.expect(!f.gateOut(0, 0));
    try std.testing.expect(!f.on(1, 3));
    try f.put(0, -1, toggle_off);
    try f.run();
    try std.testing.expect(f.gateOut(0, 0));
    try std.testing.expect(f.on(1, 3));
}
