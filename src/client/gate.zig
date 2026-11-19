//! NAND gate footprint, pins and rotation.
//!
//! A gate covers a `size` x `size` square of cells whose top-left cell is
//! the gate's *anchor*. Each cell's top tile is
//! `{ .kind = .nand, .part = dy * size + dx, .rot = r }`, where (dx, dy) is
//! the cell's position in the gate's own frame. In that frame the gate faces
//! east:
//!
//!     in1 ▸ [0][1][2]
//!           [3][4][5] ▸ out
//!     in2 ▸ [6][7][8]
//!
//! `rot` turns the gate clockwise in quarter turns (0 = east, 1 = south,
//! 2 = west, 3 = north) within the same square. Wires may only link to a pin
//! cell, and only across the pin's outward side.
const std = @import("std");
const protocol = @import("shared").protocol;

const Cell = protocol.Cell;
const Side = protocol.Side;

pub const size: i32 = protocol.nand_size;
pub const parts: u8 = protocol.nand_size * protocol.nand_size;

pub const Rot = u2;

pub const Pin = enum { in1, in2, out };

pub fn pinPart(pin: Pin) u8 {
    return switch (pin) {
        .in1 => 0, // (0, 0)
        .in2 => 6, // (0, 2)
        .out => 5, // (2, 1)
    };
}

pub fn pinOf(part: u8) ?Pin {
    return switch (part) {
        0 => .in1,
        6 => .in2,
        5 => .out,
        else => null,
    };
}

/// Turn a side clockwise by `rot` quarter turns.
fn turn(side: Side, rot: Rot) Side {
    return @fromBackingInt(@intCast(@as(u2, @backingInt(side)) +% rot));
}

/// The side a pin cell accepts a link from.
pub fn pinSide(pin: Pin, rot: Rot) Side {
    const facing_east: Side = switch (pin) {
        .in1, .in2 => .west,
        .out => .east,
    };
    return turn(facing_east, rot);
}

/// Position of `part` within the gate's square, after rotation.
pub fn offset(part: u8, rot: Rot) [2]i32 {
    const m = size - 1;
    const dx = @mod(@as(i32, part), size);
    const dy = @divTrunc(@as(i32, part), size);
    return switch (rot) {
        0 => .{ dx, dy },
        1 => .{ m - dy, dx },
        2 => .{ m - dx, m - dy },
        3 => .{ dy, m - dx },
    };
}

pub fn partCell(anchor: Cell, part: u8, rot: Rot) Cell {
    const o = offset(part, rot);
    return .{ .x = anchor.x + o[0], .y = anchor.y + o[1] };
}

pub fn anchorOf(cell: Cell, part: u8, rot: Rot) Cell {
    const o = offset(part, rot);
    return .{ .x = cell.x - o[0], .y = cell.y - o[1] };
}

/// Anchor for a gate centered on `center` (the same for every rotation).
pub fn anchorForCenter(center: Cell) Cell {
    return .{ .x = center.x - @divTrunc(size, 2), .y = center.y - @divTrunc(size, 2) };
}

pub fn pinCell(anchor: Cell, pin: Pin, rot: Rot) Cell {
    return partCell(anchor, pinPart(pin), rot);
}

/// Rotation stored in a tile (clamped to 2 bits).
pub fn rotOf(t: protocol.Tile) Rot {
    return @truncate(t.rot);
}

/// NAND.
pub fn eval(in1: bool, in2: bool) bool {
    return !(in1 and in2);
}

test "part offsets and pins, facing east" {
    const a: Cell = .{ .x = 10, .y = -4 };
    try std.testing.expectEqual(Cell{ .x = 10, .y = -4 }, pinCell(a, .in1, 0));
    try std.testing.expectEqual(Cell{ .x = 10, .y = -2 }, pinCell(a, .in2, 0));
    try std.testing.expectEqual(Cell{ .x = 12, .y = -3 }, pinCell(a, .out, 0));
    try std.testing.expectEqual(a, anchorForCenter(.{ .x = 11, .y = -3 }));
}

test "rotation moves pins around the square and turns their sides" {
    const a: Cell = .{ .x = 0, .y = 0 };
    // Facing south: inputs along the top edge, output bottom-middle.
    try std.testing.expectEqual(Cell{ .x = 2, .y = 0 }, pinCell(a, .in1, 1));
    try std.testing.expectEqual(Cell{ .x = 0, .y = 0 }, pinCell(a, .in2, 1));
    try std.testing.expectEqual(Cell{ .x = 1, .y = 2 }, pinCell(a, .out, 1));
    try std.testing.expectEqual(Side.north, pinSide(.in1, 1));
    try std.testing.expectEqual(Side.south, pinSide(.out, 1));
    // Facing west: mirror of east.
    try std.testing.expectEqual(Cell{ .x = 0, .y = 1 }, pinCell(a, .out, 2));
    try std.testing.expectEqual(Side.east, pinSide(.in2, 2));
    try std.testing.expectEqual(Side.west, pinSide(.out, 2));
    // Facing north: output top-middle.
    try std.testing.expectEqual(Cell{ .x = 1, .y = 0 }, pinCell(a, .out, 3));
    try std.testing.expectEqual(Side.north, pinSide(.out, 3));
    try std.testing.expectEqual(Side.south, pinSide(.in1, 3));
}

test "every rotation covers the square exactly once and round-trips" {
    const a: Cell = .{ .x = 5, .y = 7 };
    for (0..4) |r| {
        const rot: Rot = @intCast(r);
        var seen: [parts]bool = @splat(false);
        for (0..parts) |p| {
            const part: u8 = @intCast(p);
            const c = partCell(a, part, rot);
            const i: usize = @intCast((c.y - a.y) * size + (c.x - a.x));
            try std.testing.expect(!seen[i]);
            seen[i] = true;
            try std.testing.expectEqual(a, anchorOf(c, part, rot));
        }
    }
}

test "nand truth table" {
    try std.testing.expect(eval(false, false));
    try std.testing.expect(eval(true, false));
    try std.testing.expect(eval(false, true));
    try std.testing.expect(!eval(true, true));
}
