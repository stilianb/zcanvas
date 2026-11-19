//! Cell-grid helpers: world <-> cell mapping, walking cells along a stroke,
//! and how a wire is drawn from its explicit links.
const std = @import("std");
const protocol = @import("shared").protocol;

pub const Cell = protocol.Cell;
pub const size = protocol.cell_size;

pub fn cellAt(wx: f32, wy: f32) Cell {
    return .{ .x = toCoord(wx), .y = toCoord(wy) };
}

fn toCoord(w: f32) i32 {
    return @intFromFloat(std.math.clamp(@floor(w / size), -1e9, 1e9));
}

/// World position of the cell's top-left corner.
pub fn origin(c: Cell) [2]f32 {
    return .{ @as(f32, @floatFromInt(c.x)) * size, @as(f32, @floatFromInt(c.y)) * size };
}

pub fn eql(a: Cell, b: Cell) bool {
    return a.x == b.x and a.y == b.y;
}

/// Visit every cell from `from` (exclusive) to `to` (inclusive) with only
/// orthogonal steps, so a dragged stroke never leaves diagonal gaps (wires
/// only connect N/E/S/W).
pub fn walk(from: Cell, to: Cell, ctx: anytype, comptime visit: fn (@TypeOf(ctx), Cell) void) void {
    const nx: i64 = @intCast(@abs(@as(i64, to.x) - from.x));
    const ny: i64 = @intCast(@abs(@as(i64, to.y) - from.y));
    const sx: i32 = if (to.x > from.x) 1 else -1;
    const sy: i32 = if (to.y > from.y) 1 else -1;
    var c = from;
    var ix: i64 = 0;
    var iy: i64 = 0;
    while (ix < nx or iy < ny) {
        // Step along whichever axis keeps us closest to the ideal line.
        if ((1 + 2 * ix) * ny < (1 + 2 * iy) * nx) {
            c.x += sx;
            ix += 1;
        } else {
            c.y += sy;
            iy += 1;
        }
        visit(ctx, c);
    }
}

/// Direction bits used for wire arms (matches the sprite shader).
pub const north: u4 = 1;
pub const east: u4 = 2;
pub const south: u4 = 4;
pub const west: u4 = 8;

pub const Link = protocol.Link;
pub const Node = protocol.Node;
pub const Layer = protocol.Layer;

/// How a wire is drawn. `linked` arms run from the center to the cell edge
/// (and meet the neighbour's arm there); `stubs` stop short of the edge, so
/// an unconnected wire never looks joined to the cell next to it.
pub const Shape = struct {
    linked: u4,
    stubs: u4,

    /// Packed for the shader: linked arms in bits 0-3, stubs in bits 4-7.
    pub fn bits(s: Shape) u8 {
        return @as(u8, s.linked) | (@as(u8, s.stubs) << 4);
    }
};

/// - no links:   a dot (the shader draws one when there are no arms/stubs)
/// - one link:   an arm to that edge, continuing straight as a stub
/// - two or more: an arm to each linked edge (corners, T and + junctions)
pub fn shape(linked: u4) Shape {
    return switch (@popCount(linked)) {
        0 => .{ .linked = 0, .stubs = 0 },
        1 => .{ .linked = linked, .stubs = opposite(linked) },
        else => .{ .linked = linked, .stubs = 0 },
    };
}

/// Shape of a wire on the `under` layer. Same as `shape`, except a lone
/// under-wire is a short line (a dot would hide under the top tile).
pub fn underShape(linked: u4) Shape {
    if (linked == 0) return .{ .linked = 0, .stubs = east | west };
    return shape(linked);
}

fn opposite(dir: u4) u4 {
    return switch (dir) {
        north => south,
        south => north,
        east => west,
        west => east,
        else => 0,
    };
}

/// Which sides of node `n` have a link (to either layer of the neighbour),
/// according to `has(ctx, link)`.
pub fn linkedSides(n: Node, ctx: anytype, comptime has: fn (@TypeOf(ctx), Link) bool) u4 {
    const bits = [4]u4{ north, east, south, west };
    var m: u4 = 0;
    for (0..4) |i| {
        const side: protocol.Side = @fromBackingInt(@intCast(i));
        if (has(ctx, Link.across(n, side, .top)) or has(ctx, Link.across(n, side, .under))) m |= bits[i];
    }
    return m;
}

test "cellAt floors negative coordinates" {
    try std.testing.expectEqual(Cell{ .x = 0, .y = 0 }, cellAt(0, 19.9));
    try std.testing.expectEqual(Cell{ .x = -1, .y = -1 }, cellAt(-0.1, -20));
    try std.testing.expectEqual(Cell{ .x = 2, .y = -2 }, cellAt(40, -20.5));
}

test "walk takes only orthogonal steps and ends at target" {
    const Ctx = struct {
        last: Cell,
        steps: usize = 0,
        fn visit(ctx: *@This(), c: Cell) void {
            const d = @abs(c.x - ctx.last.x) + @abs(c.y - ctx.last.y);
            std.debug.assert(d == 1);
            ctx.last = c;
            ctx.steps += 1;
        }
    };
    const from: Cell = .{ .x = 0, .y = 0 };
    const to: Cell = .{ .x = 5, .y = -3 };
    var ctx: Ctx = .{ .last = from };
    walk(from, to, &ctx, Ctx.visit);
    try std.testing.expectEqual(to, ctx.last);
    try std.testing.expectEqual(@as(usize, 8), ctx.steps);
}

test "wire shapes" {
    try std.testing.expectEqual(Shape{ .linked = 0, .stubs = 0 }, shape(0)); // lone dot
    try std.testing.expectEqual(Shape{ .linked = north, .stubs = south }, shape(north));
    try std.testing.expectEqual(Shape{ .linked = north | east, .stubs = 0 }, shape(north | east)); // corner
    try std.testing.expectEqual(Shape{ .linked = north | east | south, .stubs = 0 }, shape(north | east | south)); // T split
    try std.testing.expectEqual(@as(u8, 0b0100_0001), shape(north).bits());
}

test "linkedSides is per layer" {
    const Set = struct {
        links: []const Link,
        fn has(set: @This(), l: Link) bool {
            for (set.links) |x| if (std.meta.eql(x, l)) return true;
            return false;
        }
    };
    const c: Cell = .{ .x = 0, .y = 0 };
    const set: Set = .{
        .links = &.{
            Link.between(.top(c), .top(.{ .x = -1, .y = 0 })).?, // top: west
            Link.between(.under(c), .top(.{ .x = 0, .y = -1 })).?, // under: north
            Link.between(.under(c), .top(.{ .x = 0, .y = 1 })).?, // under: south
        },
    };
    try std.testing.expectEqual(west, linkedSides(.top(c), set, Set.has));
    try std.testing.expectEqual(north | south, linkedSides(.under(c), set, Set.has));
}
