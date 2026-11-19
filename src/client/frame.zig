//! Frames: rectangles of cells around a challenge board or a pasted
//! component (see `protocol.Frame`). Frames are synced separately from
//! tiles; the tiles inside them are ordinary tiles.
const std = @import("std");
const protocol = @import("shared").protocol;

const Cell = protocol.Cell;
pub const Frame = protocol.Frame;
pub const Frames = std.AutoArrayHashMapUnmanaged(u32, Frame);

pub fn contains(f: Frame, c: Cell) bool {
    return c.x >= f.anchor.x and c.x < f.anchor.x + f.size.x and c.y >= f.anchor.y and c.y < f.anchor.y + f.size.y;
}

/// Whether `c` is one of the cells along the frame's border.
pub fn onBorder(f: Frame, c: Cell) bool {
    if (!contains(f, c)) return false;
    return c.x == f.anchor.x or c.y == f.anchor.y or c.x == f.anchor.x + f.size.x - 1 or c.y == f.anchor.y + f.size.y - 1;
}

/// Whether `inner` lies entirely within `outer`.
pub fn within(inner: Frame, outer: Frame) bool {
    return inner.anchor.x >= outer.anchor.x and inner.anchor.y >= outer.anchor.y and
        inner.anchor.x + inner.size.x <= outer.anchor.x + outer.size.x and
        inner.anchor.y + inner.size.y <= outer.anchor.y + outer.size.y;
}

/// The outermost module frame containing `c`.
pub fn moduleAt(frames: *const Frames, c: Cell) ?Frame {
    var best: ?Frame = null;
    for (frames.values()) |f| {
        if (f.kind != .module or !contains(f, c)) continue;
        if (best == null or within(best.?, f)) best = f;
    }
    return best;
}

/// The board frame containing `c`.
pub fn boardAt(frames: *const Frames, c: Cell) ?Frame {
    for (frames.values()) |f| if (f.kind == .board and contains(f, c)) return f;
    return null;
}

test "border and nesting" {
    const f: Frame = .{ .uid = 1, .kind = .module, .challenge = 0, .anchor = .{ .x = 0, .y = 0 }, .size = .{ .x = 4, .y = 3 } };
    try std.testing.expect(onBorder(f, .{ .x = 3, .y = 1 }));
    try std.testing.expect(!onBorder(f, .{ .x = 1, .y = 1 }));
    try std.testing.expect(!onBorder(f, .{ .x = 4, .y = 1 }));
    var inner = f;
    inner.anchor = .{ .x = 1, .y = 1 };
    inner.size = .{ .x = 2, .y = 2 };
    try std.testing.expect(within(inner, f) and !within(f, inner));
    var frames: Frames = .empty;
    defer frames.deinit(std.testing.allocator);
    try frames.put(std.testing.allocator, 1, f);
    inner.uid = 2;
    try frames.put(std.testing.allocator, 2, inner);
    try std.testing.expectEqual(@as(u32, 1), moduleAt(&frames, .{ .x = 1, .y = 1 }).?.uid);
}
