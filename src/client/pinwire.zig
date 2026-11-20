//! Keeping a challenge pin's wires attached when the pin moves (a pin drag,
//! or a resize that carries edge pins along).
//!
//! The pin's old cell is vacated, so every link it had can attach to a wire
//! placed there instead (same cell, same side). From there a run of new wire
//! cells leads to the pin's new cell: straight when the pin moves along one
//! axis (a resize moving an edge pin), else an L (x then y, or y then x).
//! Every cell of the run must be free. Links to another moving pin are kept
//! if the two pins end up adjacent. Whatever can't be kept is counted in
//! `Plan.dropped`, so the editor can warn before the move.
const std = @import("std");
const protocol = @import("shared").protocol;
const circuit = @import("circuit.zig");

const Cell = protocol.Cell;
const Node = protocol.Node;
const Link = protocol.Link;

pub const Move = struct { from: Cell, to: Cell };

pub const Wire = struct { cell: Cell, color: u8 };

/// What keeping the wires attached takes, as ops applied after the pins are
/// at their destinations: place `wires` (top layer), then add `links`.
pub const Plan = struct {
    wires: std.ArrayList(Wire) = .empty,
    links: std.ArrayList(Link) = .empty,
    /// Links that will be lost.
    dropped: usize = 0,

    pub fn deinit(p: *Plan, gpa: std.mem.Allocator) void {
        p.wires.deinit(gpa);
        p.links.deinit(gpa);
    }
};

fn eql(a: Cell, b: Cell) bool {
    return a.x == b.x and a.y == b.y;
}

/// The move of the pin that starts at `c`, if it moves.
fn movingFrom(moves: []const Move, c: Cell) ?usize {
    for (moves, 0..) |m, i| if (eql(m.from, c) and !eql(m.from, m.to)) return i;
    return null;
}

/// Whether a new wire can't go on `c`: something stays there (a moving pin
/// vacates its cell), a pin lands there, or an earlier run claimed it.
fn taken(tiles: *const circuit.Tiles, moves: []const Move, p: *const Plan, c: Cell) bool {
    for (moves) |m| if (eql(m.to, c)) return true;
    for (p.wires.items) |w| if (eql(w.cell, c)) return true;
    return tiles.contains(.top(c)) and movingFrom(moves, c) == null;
}

fn step(from: Cell, to: Cell, x_first: bool) Cell {
    var c = from;
    const along_x = if (x_first) c.x != to.x else c.y == to.y;
    if (along_x) c.x += std.math.sign(to.x - c.x) else c.y += std.math.sign(to.y - c.y);
    return c;
}

/// Cells from `from` (included) toward `to` (excluded), or null if one is
/// taken. Appended to `out`.
fn route(tiles: *const circuit.Tiles, moves: []const Move, p: *const Plan, from: Cell, to: Cell, x_first: bool, out: *std.ArrayList(Cell), gpa: std.mem.Allocator) !bool {
    out.clearRetainingCapacity();
    var c = from;
    while (!eql(c, to)) : (c = step(c, to, x_first)) {
        if (taken(tiles, moves, p, c)) return false;
        try out.append(gpa, c);
    }
    return true;
}

pub fn plan(gpa: std.mem.Allocator, tiles: *const circuit.Tiles, links: *const circuit.Links, moves: []const Move) !Plan {
    var p: Plan = .{};
    errdefer p.deinit(gpa);
    var path: std.ArrayList(Cell) = .empty;
    defer path.deinit(gpa);
    var others: std.ArrayList(Node) = .empty;
    defer others.deinit(gpa);
    for (moves, 0..) |m, i| {
        if (eql(m.from, m.to)) continue;
        const pin: Node = .top(m.from);
        others.clearRetainingCapacity();
        for (Link.aroundNode(pin)) |l| {
            if (!links.contains(l)) continue;
            const e = l.ends();
            const other = if (std.meta.eql(e[0], pin)) e[1] else e[0];
            if (other.layer == .top) if (movingFrom(moves, other.cell)) |j| {
                // Pin to pin: handled once, from the first of the two.
                if (j < i) continue;
                if (Link.between(.top(m.to), .top(moves[j].to))) |kept| {
                    try p.links.append(gpa, kept);
                } else p.dropped += 1;
                continue;
            };
            try others.append(gpa, other);
        }
        if (others.items.len == 0) continue;
        const found = try route(tiles, moves, &p, m.from, m.to, true, &path, gpa) or
            try route(tiles, moves, &p, m.from, m.to, false, &path, gpa);
        if (!found) {
            p.dropped += others.items.len;
            continue;
        }
        // The new wire takes the color of a wire it continues.
        var color: u8 = 0;
        for (others.items) |o| if (tiles.get(o)) |t| if (t.kind == .wire) {
            color = t.color;
            break;
        };
        for (path.items) |c| try p.wires.append(gpa, .{ .cell = c, .color = color });
        for (others.items) |o| try p.links.append(gpa, Link.between(.top(path.items[0]), o).?);
        for (path.items[0 .. path.items.len - 1], path.items[1..]) |a, b| try p.links.append(gpa, Link.between(.top(a), .top(b)).?);
        try p.links.append(gpa, Link.between(.top(path.items[path.items.len - 1]), .top(m.to)).?);
    }
    return p;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const Fixture = struct {
    tiles: circuit.Tiles = .empty,
    links: circuit.Links = .empty,

    fn deinit(f: *Fixture) void {
        f.tiles.deinit(testing.allocator);
        f.links.deinit(testing.allocator);
    }

    fn put(f: *Fixture, x: i32, y: i32, kind: protocol.TileKind) !void {
        try f.tiles.put(testing.allocator, .top(.{ .x = x, .y = y }), .{ .kind = kind, .color = if (kind == .wire) 3 else 0 });
    }

    fn link(f: *Fixture, ax: i32, ay: i32, bx: i32, by: i32) !void {
        try f.links.put(testing.allocator, Link.between(.top(.{ .x = ax, .y = ay }), .top(.{ .x = bx, .y = by })).?, {});
    }

    fn has(p: *const Plan, ax: i32, ay: i32, bx: i32, by: i32) bool {
        const want = Link.between(.top(.{ .x = ax, .y = ay }), .top(.{ .x = bx, .y = by })).?;
        for (p.links.items) |l| if (std.meta.eql(l, want)) return true;
        return false;
    }
};

test "a pin pushed out along its axis gets a straight run of wire" {
    var f: Fixture = .{};
    defer f.deinit();
    // wire (3,0) -- pin (4,0); the pin moves to (6,0) (board widened by 2).
    try f.put(3, 0, .wire);
    try f.put(4, 0, .output);
    try f.link(3, 0, 4, 0);
    var p = try plan(testing.allocator, &f.tiles, &f.links, &.{.{ .from = .{ .x = 4, .y = 0 }, .to = .{ .x = 6, .y = 0 } }});
    defer p.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), p.dropped);
    try testing.expectEqual(@as(usize, 2), p.wires.items.len);
    try testing.expectEqual(Cell{ .x = 4, .y = 0 }, p.wires.items[0].cell);
    try testing.expectEqual(Cell{ .x = 5, .y = 0 }, p.wires.items[1].cell);
    try testing.expectEqual(@as(u8, 3), p.wires.items[0].color);
    try testing.expect(Fixture.has(&p, 3, 0, 4, 0));
    try testing.expect(Fixture.has(&p, 4, 0, 5, 0));
    try testing.expect(Fixture.has(&p, 5, 0, 6, 0));
    try testing.expectEqual(@as(usize, 3), p.links.items.len);
}

test "a blocked run drops the links; an unlinked pin needs nothing" {
    var f: Fixture = .{};
    defer f.deinit();
    try f.put(3, 0, .wire);
    try f.put(4, 0, .output);
    try f.link(3, 0, 4, 0);
    try f.put(5, 0, .wire); // in the way (x first), and (4,1) blocks y first
    try f.put(4, 1, .wire);
    try f.put(9, 9, .input);
    var p = try plan(testing.allocator, &f.tiles, &f.links, &.{
        .{ .from = .{ .x = 4, .y = 0 }, .to = .{ .x = 6, .y = 2 } },
        .{ .from = .{ .x = 9, .y = 9 }, .to = .{ .x = 9, .y = 12 } },
    });
    defer p.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), p.dropped);
    try testing.expectEqual(@as(usize, 0), p.wires.items.len);
    try testing.expectEqual(@as(usize, 0), p.links.items.len);
}

test "a diagonal move takes an L; pins that stay adjacent keep their link" {
    var f: Fixture = .{};
    defer f.deinit();
    try f.put(3, 0, .wire);
    try f.put(4, 0, .output);
    try f.link(3, 0, 4, 0);
    try f.put(5, 0, .wire); // blocks x first: the run goes down, then right
    var p = try plan(testing.allocator, &f.tiles, &f.links, &.{.{ .from = .{ .x = 4, .y = 0 }, .to = .{ .x = 6, .y = 1 } }});
    defer p.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), p.dropped);
    try testing.expectEqual(@as(usize, 3), p.wires.items.len);
    try testing.expectEqual(Cell{ .x = 4, .y = 1 }, p.wires.items[1].cell);
    try testing.expect(Fixture.has(&p, 5, 1, 6, 1));

    var g: Fixture = .{};
    defer g.deinit();
    try g.put(4, 0, .output);
    try g.put(4, 1, .output);
    try g.link(4, 0, 4, 1);
    var q = try plan(testing.allocator, &g.tiles, &g.links, &.{
        .{ .from = .{ .x = 4, .y = 0 }, .to = .{ .x = 6, .y = 0 } },
        .{ .from = .{ .x = 4, .y = 1 }, .to = .{ .x = 6, .y = 1 } },
    });
    defer q.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), q.dropped);
    try testing.expectEqual(@as(usize, 1), q.links.items.len);
    try testing.expect(Fixture.has(&q, 6, 0, 6, 1));
}
