//! Local undo / redo (Ctrl/Cmd+Z; Ctrl/Cmd+Shift+Z or Ctrl/Cmd+Y).
//!
//! Every op this client sends (Editor.setTile / setLink / setFrame) records
//! its before and after state here; remote ops are never recorded, so you
//! only ever undo your own work.
//!
//! Grouping: ops recorded while a group is open form one undo step. The
//! editor opens a group around each input event (pointerDown / pointerMove /
//! pointerUp / keyDown), and a press that the canvas or a side panel takes
//! keeps it open until its pointerUp. So one key press is one step, and one
//! press-drag-release (a wire stroke, a move, a resize, a click that places
//! a gate or a paste, flipping a toggle) is one step. Ops outside any group
//! (none today) aren't recorded. PLAY runs, camera moves and selection
//! changes send no ops, so they never make steps.
//!
//! Undo replays a step backwards through the same set functions, so
//! everyone sees it; whatever that replay changes is recorded the same way
//! and becomes the redo step (redo replays that one backwards in turn). A
//! new step clears the redo stack.
//!
//! Multi-user safety: each part of a step is reverted only if its current
//! value still equals what we set; otherwise someone else changed it since
//! and that part is skipped. Links are restored only when both ends exist.
const std = @import("std");
const protocol = @import("shared").protocol;

const Node = protocol.Node;
const Tile = protocol.Tile;
const Link = protocol.Link;
const Frame = protocol.Frame;

const History = @This();

/// Most undo steps kept; older ones are dropped.
pub const max_steps = 200;
/// Most entries kept across both stacks (bounds memory for huge pastes);
/// the oldest steps go first, but the newest step is always kept.
pub const max_entries = 50_000;

/// One op as performed (null = absent).
pub const Entry = union(enum) {
    tile: struct { node: Node, before: ?Tile, after: ?Tile },
    /// `before` = whether the link existed; afterwards it's the opposite.
    link: struct { link: Link, before: bool },
    frame: struct { uid: u32, before: ?Frame, after: ?Frame },
};

pub const Step = std.ArrayList(Entry);

undo_steps: std.ArrayList(Step) = .empty,
redo_steps: std.ArrayList(Step) = .empty,
/// The step being built by the open group.
cur: Step = .empty,
/// Open groups (nested begin/end).
depth: u32 = 0,
/// Set while undo/redo replays a step: ops land here instead of `cur`.
replay: ?*Step = null,
/// Entries in `undo_steps` and `redo_steps`.
entries: usize = 0,

pub fn deinit(h: *History, gpa: std.mem.Allocator) void {
    h.clear(gpa);
    h.undo_steps.deinit(gpa);
    h.redo_steps.deinit(gpa);
}

/// Forget everything (e.g. a new server snapshot). Open groups stay open.
pub fn clear(h: *History, gpa: std.mem.Allocator) void {
    for (h.undo_steps.items) |*s| s.deinit(gpa);
    for (h.redo_steps.items) |*s| s.deinit(gpa);
    h.undo_steps.clearRetainingCapacity();
    h.redo_steps.clearRetainingCapacity();
    h.cur.clearRetainingCapacity();
    h.entries = 0;
}

pub fn begin(h: *History) void {
    h.depth += 1;
}

/// Close a group; closing the outermost one commits its step.
pub fn end(h: *History, gpa: std.mem.Allocator) void {
    if (h.depth == 0) return;
    h.depth -= 1;
    if (h.depth == 0) h.commit(gpa);
}

pub fn canUndo(h: *const History) bool {
    return h.undo_steps.items.len > 0 or h.cur.items.len > 0;
}

pub fn canRedo(h: *const History) bool {
    return h.redo_steps.items.len > 0;
}

pub fn recordTile(h: *History, gpa: std.mem.Allocator, node: Node, before: ?Tile, after: ?Tile) void {
    h.record(gpa, .{ .tile = .{ .node = node, .before = before, .after = after } });
}

pub fn recordLink(h: *History, gpa: std.mem.Allocator, link: Link, before: bool) void {
    h.record(gpa, .{ .link = .{ .link = link, .before = before } });
}

pub fn recordFrame(h: *History, gpa: std.mem.Allocator, uid: u32, before: ?Frame, after: ?Frame) void {
    h.record(gpa, .{ .frame = .{ .uid = uid, .before = before, .after = after } });
}

fn record(h: *History, gpa: std.mem.Allocator, e: Entry) void {
    const step = h.replay orelse if (h.depth > 0) &h.cur else return;
    step.append(gpa, e) catch {};
}

/// Turn the open group's ops into an undo step (a new action: clears redo).
fn commit(h: *History, gpa: std.mem.Allocator) void {
    if (h.cur.items.len == 0) return;
    for (h.redo_steps.items) |*s| {
        h.entries -= s.items.len;
        s.deinit(gpa);
    }
    h.redo_steps.clearRetainingCapacity();
    h.push(gpa, &h.undo_steps, h.cur);
    h.cur = .empty;
}

fn push(h: *History, gpa: std.mem.Allocator, stack: *std.ArrayList(Step), step: Step) void {
    var s = step;
    stack.append(gpa, s) catch {
        s.deinit(gpa);
        return;
    };
    h.entries += s.items.len;
    h.trim(gpa);
}

fn trim(h: *History, gpa: std.mem.Allocator) void {
    while (h.undo_steps.items.len > max_steps) h.dropOldest(gpa, &h.undo_steps);
    while (h.entries > max_entries and h.undo_steps.items.len + h.redo_steps.items.len > 1) {
        h.dropOldest(gpa, if (h.undo_steps.items.len > 0) &h.undo_steps else &h.redo_steps);
    }
}

fn dropOldest(h: *History, gpa: std.mem.Allocator, stack: *std.ArrayList(Step)) void {
    var s = stack.orderedRemove(0);
    h.entries -= s.items.len;
    s.deinit(gpa);
}

/// Undo your last step. `ctx` reads and writes the shared state (see
/// `replayStep`). Steps left with nothing to revert are dropped. Returns
/// whether anything changed.
pub fn undo(h: *History, gpa: std.mem.Allocator, ctx: anytype) bool {
    h.commit(gpa); // a step still being built counts as the last one
    return h.replayFrom(gpa, ctx, &h.undo_steps, &h.redo_steps);
}

/// Redo the last undone step. Returns whether anything changed.
pub fn redo(h: *History, gpa: std.mem.Allocator, ctx: anytype) bool {
    h.commit(gpa);
    return h.replayFrom(gpa, ctx, &h.redo_steps, &h.undo_steps);
}

fn replayFrom(h: *History, gpa: std.mem.Allocator, ctx: anytype, from: *std.ArrayList(Step), to: *std.ArrayList(Step)) bool {
    while (from.pop()) |popped| {
        var step = popped;
        defer step.deinit(gpa);
        h.entries -= step.items.len;
        var out: Step = .empty;
        h.replay = &out;
        replayStep(step.items, ctx);
        h.replay = null;
        if (out.items.len == 0) {
            out.deinit(gpa);
            continue;
        }
        h.push(gpa, to, out);
        return true;
    }
    return false;
}

/// Revert `entries` in reverse order. `ctx` provides:
/// `tileOf(Node) ?Tile`, `linkOn(Link) bool`, `frameOf(u32) ?Frame`,
/// `putTile(Node, ?Tile)`, `putLink(Link, bool)`, `putFrame(Frame, bool)`.
/// The put functions are the recording set functions, so what changes is
/// recorded into `replay`.
fn replayStep(entries: []const Entry, ctx: anytype) void {
    var i = entries.len;
    while (i > 0) {
        i -= 1;
        switch (entries[i]) {
            .tile => |e| {
                if (!eqlOpt(Tile, ctx.tileOf(e.node), e.after)) continue;
                // Removing a tile would also drop links someone else
                // attached to it since: keep the tile then.
                if (e.before == null and hasForeignLink(entries, ctx, e.node)) continue;
                ctx.putTile(e.node, e.before);
            },
            .link => |e| {
                if (ctx.linkOn(e.link) == e.before) continue; // changed since
                if (e.before) {
                    const ends = e.link.ends();
                    if (ctx.tileOf(ends[0]) == null or ctx.tileOf(ends[1]) == null) continue;
                }
                ctx.putLink(e.link, e.before);
            },
            .frame => |e| {
                if (!eqlOpt(Frame, ctx.frameOf(e.uid), e.after)) continue;
                if (e.before) |f| ctx.putFrame(f, true) else ctx.putFrame(e.after.?, false);
            },
        }
    }
}

/// Whether a link on `n` is present that the step didn't create (so it
/// isn't going away with the step's own links).
fn hasForeignLink(entries: []const Entry, ctx: anytype, n: Node) bool {
    for (Link.aroundNode(n)) |l| {
        if (!ctx.linkOn(l)) continue;
        if (!createdBy(entries, l)) return true;
    }
    return false;
}

/// Whether the step turned `l` on (its entry has `before` = false).
fn createdBy(entries: []const Entry, l: Link) bool {
    for (entries) |e| switch (e) {
        .link => |le| if (le.before == false and std.meta.eql(le.link, l)) return true,
        else => {},
    };
    return false;
}

fn eqlOpt(comptime T: type, a: ?T, b: ?T) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.meta.eql(a.?, b.?);
}

// ---- tests ----

const testing = std.testing;

/// A stand-in for the editor: local state, recording set functions (like
/// Editor's), and `remote*` ops that another user makes (not recorded).
const World = struct {
    gpa: std.mem.Allocator,
    h: History = .{},
    tiles: std.AutoArrayHashMapUnmanaged(Node, Tile) = .empty,
    links: std.AutoArrayHashMapUnmanaged(Link, void) = .empty,
    frames: std.AutoArrayHashMapUnmanaged(u32, Frame) = .empty,

    fn deinit(w: *World) void {
        w.h.deinit(w.gpa);
        w.tiles.deinit(w.gpa);
        w.links.deinit(w.gpa);
        w.frames.deinit(w.gpa);
    }

    fn setTile(w: *World, n: Node, t: ?Tile) void {
        const cur = w.tiles.get(n);
        if (t) |tile| {
            if (cur) |c| if (std.meta.eql(c, tile)) return;
            w.tiles.put(w.gpa, n, tile) catch return;
        } else {
            if (cur == null) return;
            for (Link.aroundNode(n)) |l| if (w.links.swapRemove(l)) w.h.recordLink(w.gpa, l, true);
            _ = w.tiles.swapRemove(n);
        }
        w.h.recordTile(w.gpa, n, cur, t);
    }

    fn setLink(w: *World, l: Link, on: bool) void {
        if (on == w.links.contains(l)) return;
        if (on) {
            const e = l.ends();
            if (!w.tiles.contains(e[0]) or !w.tiles.contains(e[1])) return;
            w.links.put(w.gpa, l, {}) catch return;
        } else _ = w.links.swapRemove(l);
        w.h.recordLink(w.gpa, l, !on);
    }

    fn setFrame(w: *World, f: Frame, on: bool) void {
        const cur = w.frames.get(f.uid);
        if (on) w.frames.put(w.gpa, f.uid, f) catch return else if (!w.frames.swapRemove(f.uid)) return;
        w.h.recordFrame(w.gpa, f.uid, cur, if (on) f else null);
    }

    fn remoteTile(w: *World, n: Node, t: ?Tile) void {
        if (t) |tile| w.tiles.put(w.gpa, n, tile) catch {} else {
            for (Link.aroundNode(n)) |l| _ = w.links.swapRemove(l);
            _ = w.tiles.swapRemove(n);
        }
    }

    // ctx interface
    fn tileOf(w: *World, n: Node) ?Tile {
        return w.tiles.get(n);
    }
    fn linkOn(w: *World, l: Link) bool {
        return w.links.contains(l);
    }
    fn frameOf(w: *World, uid: u32) ?Frame {
        return w.frames.get(uid);
    }
    fn putTile(w: *World, n: Node, t: ?Tile) void {
        w.setTile(n, t);
    }
    fn putLink(w: *World, l: Link, on: bool) void {
        w.setLink(l, on);
    }
    fn putFrame(w: *World, f: Frame, on: bool) void {
        w.setFrame(f, on);
    }

    fn undo(w: *World) bool {
        return w.h.undo(w.gpa, w);
    }
    fn redo(w: *World) bool {
        return w.h.redo(w.gpa, w);
    }
};

fn at(x: i32) Node {
    return .top(.{ .x = x, .y = 0 });
}
const wire: Tile = .{ .kind = .wire };

/// A wire stroke from x = 0 to x = n - 1 in one group.
fn stroke(w: *World, n: i32) void {
    w.h.begin();
    defer w.h.end(w.gpa);
    var x: i32 = 0;
    while (x < n) : (x += 1) {
        w.setTile(at(x), wire);
        if (x > 0) w.setLink(Link.between(at(x - 1), at(x)).?, true);
    }
}

test "a group is one step; undo and redo restore it" {
    var w: World = .{ .gpa = testing.allocator };
    defer w.deinit();
    stroke(&w, 3);
    try testing.expectEqual(@as(usize, 1), w.h.undo_steps.items.len);
    try testing.expect(w.undo());
    try testing.expectEqual(@as(usize, 0), w.tiles.count());
    try testing.expectEqual(@as(usize, 0), w.links.count());
    try testing.expect(w.redo());
    try testing.expectEqual(@as(usize, 3), w.tiles.count());
    try testing.expectEqual(@as(usize, 2), w.links.count());
    try testing.expect(w.undo());
    try testing.expect(!w.undo());
}

test "nested groups commit once; ops outside groups aren't recorded" {
    var w: World = .{ .gpa = testing.allocator };
    defer w.deinit();
    w.setTile(at(9), wire); // no group
    w.h.begin();
    w.setTile(at(0), wire);
    w.h.begin();
    w.setTile(at(1), wire);
    w.h.end(w.gpa);
    try testing.expectEqual(@as(usize, 0), w.h.undo_steps.items.len);
    w.h.end(w.gpa);
    try testing.expectEqual(@as(usize, 1), w.h.undo_steps.items.len);
    try testing.expect(w.undo());
    try testing.expect(w.tiles.contains(at(9)));
    try testing.expectEqual(@as(usize, 1), w.tiles.count());
    try testing.expect(!w.undo());
}

test "deleting brings tiles and links back" {
    var w: World = .{ .gpa = testing.allocator };
    defer w.deinit();
    stroke(&w, 3);
    w.h.begin();
    w.setTile(at(1), null); // drops both links
    w.h.end(w.gpa);
    try testing.expectEqual(@as(usize, 0), w.links.count());
    try testing.expect(w.undo());
    try testing.expectEqual(@as(usize, 3), w.tiles.count());
    try testing.expectEqual(@as(usize, 2), w.links.count());
    try testing.expect(w.redo());
    try testing.expectEqual(@as(usize, 0), w.links.count());
}

test "a new action clears redo" {
    var w: World = .{ .gpa = testing.allocator };
    defer w.deinit();
    stroke(&w, 2);
    try testing.expect(w.undo());
    try testing.expect(w.h.canRedo());
    w.h.begin();
    w.setTile(at(5), wire);
    w.h.end(w.gpa);
    try testing.expect(!w.h.canRedo());
    try testing.expect(!w.redo());
}

test "parts someone else changed are skipped" {
    var w: World = .{ .gpa = testing.allocator };
    defer w.deinit();
    stroke(&w, 3);
    // Another user recolors x = 2 (keeping its link) and removes x = 0.
    w.remoteTile(at(2), .{ .kind = .wire, .color = 3 });
    w.remoteTile(at(0), null);
    try testing.expect(w.undo());
    // x = 1 and its links are ours to remove; x = 2 is theirs now.
    try testing.expectEqual(@as(usize, 1), w.tiles.count());
    try testing.expectEqual(@as(u8, 3), w.tiles.get(at(2)).?.color);
    // Redo restores x = 1 but not the link to the missing x = 0.
    try testing.expect(w.redo());
    try testing.expect(w.tiles.contains(at(1)));
    try testing.expect(!w.tiles.contains(at(0)));
    try testing.expectEqual(@as(usize, 1), w.links.count());
}

test "undo keeps a tile another user linked into" {
    var w: World = .{ .gpa = testing.allocator };
    defer w.deinit();
    w.h.begin();
    w.setTile(at(0), wire);
    w.h.end(w.gpa);
    // Another user puts a tile at x = 1 and links it to ours.
    w.remoteTile(at(1), wire);
    try w.links.put(testing.allocator, Link.between(at(0), at(1)).?, {});
    // Nothing is left to revert: our tile stays, and so does the link.
    try testing.expect(!w.undo());
    try testing.expect(w.tiles.contains(at(0)));
    try testing.expect(w.tiles.contains(at(1)));
    try testing.expectEqual(@as(usize, 1), w.links.count());
}

test "undo of a stroke removes its own links but keeps a tile with a foreign link" {
    var w: World = .{ .gpa = testing.allocator };
    defer w.deinit();
    stroke(&w, 2); // x = 0, x = 1 and the link between them
    // Another user adds x = 2 and links it to x = 1.
    w.remoteTile(at(2), wire);
    try w.links.put(testing.allocator, Link.between(at(1), at(2)).?, {});
    try testing.expect(w.undo());
    try testing.expect(!w.tiles.contains(at(0)));
    try testing.expect(w.tiles.contains(at(1)));
    try testing.expect(w.tiles.contains(at(2)));
    try testing.expectEqual(@as(usize, 1), w.links.count());
    try testing.expect(w.links.contains(Link.between(at(1), at(2)).?));
}

test "a step with nothing left to undo is dropped" {
    var w: World = .{ .gpa = testing.allocator };
    defer w.deinit();
    stroke(&w, 1);
    w.h.begin();
    w.setTile(at(5), wire);
    w.h.end(w.gpa);
    w.remoteTile(at(5), null);
    try testing.expect(w.undo()); // skips the dead step, undoes the stroke
    try testing.expectEqual(@as(usize, 0), w.tiles.count());
    try testing.expect(!w.undo());
}

test "frames: create, change and remove" {
    var w: World = .{ .gpa = testing.allocator };
    defer w.deinit();
    const f: Frame = .{ .uid = 7, .kind = .module, .challenge = 0, .anchor = .{ .x = 0, .y = 0 }, .size = .{ .x = 3, .y = 3 } };
    var moved = f;
    moved.anchor.x = 4;
    for ([_]?Frame{ f, moved, null }) |next| {
        w.h.begin();
        if (next) |n| w.setFrame(n, true) else w.setFrame(moved, false);
        w.h.end(w.gpa);
    }
    try testing.expect(w.frames.get(7) == null);
    try testing.expect(w.undo());
    try testing.expectEqual(@as(i32, 4), w.frames.get(7).?.anchor.x);
    try testing.expect(w.undo());
    try testing.expectEqual(@as(i32, 0), w.frames.get(7).?.anchor.x);
    // Someone else moves it: our create isn't undone.
    w.frames.put(w.gpa, 7, moved) catch unreachable;
    try testing.expect(!w.undo());
    try testing.expect(w.frames.contains(7));
}

test "the stack is capped" {
    var w: World = .{ .gpa = testing.allocator };
    defer w.deinit();
    var x: i32 = 0;
    while (x < max_steps + 50) : (x += 1) {
        w.h.begin();
        w.setTile(at(x), wire);
        w.h.end(w.gpa);
    }
    try testing.expectEqual(@as(usize, max_steps), w.h.undo_steps.items.len);
    try testing.expectEqual(@as(usize, max_steps), w.h.entries);
    var n: usize = 0;
    while (w.undo()) n += 1;
    try testing.expectEqual(@as(usize, max_steps), n);
    try testing.expectEqual(@as(usize, 50), w.tiles.count()); // the oldest stay
}

test "entries are capped across steps" {
    var w: World = .{ .gpa = testing.allocator };
    defer w.deinit();
    w.h.begin();
    var x: i32 = 0;
    while (x < max_entries - 10) : (x += 1) w.setTile(at(x), wire);
    w.h.end(w.gpa);
    w.h.begin();
    while (x < max_entries + 10) : (x += 1) w.setTile(at(x), wire);
    w.h.end(w.gpa);
    try testing.expectEqual(@as(usize, 1), w.h.undo_steps.items.len);
    try testing.expectEqual(@as(usize, 20), w.h.entries);
}
