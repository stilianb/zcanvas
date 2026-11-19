//! A PLAY run of a challenge board's truth table, one row at a time.
//!
//! Boards aren't checked live: the player presses PLAY and watches each
//! input combination applied in turn, with the board showing that
//! combination (pins, wires and gates as the circuit computes them) while
//! its table row is highlighted and marked pass or fail. At the end the
//! board shows PASS or how many rows passed.
//!
//! This file is the run's state machine only; it knows nothing about tiles
//! or drawing. The editor evaluates each row (challenge.evalCombo) when
//! `tick` says one is on show, and records the outputs with `record`.
//!
//! Results belong to one board (`board_uid`) and one version of its circuit
//! (`fingerprint`, see challenge.fingerprint). `sync` drops them, stopping a
//! run in progress, as soon as either changes: any edit to the circuit sends
//! the board back to "not run". `passed` (all rows of a completed run pass)
//! is what gates saving.
//!
//! Pace: `step_ms` per row, at most `max_step_ms`, and short enough that the
//! whole table plays in about `target_ms` (MUX4's 64 rows go by at ~94 ms
//! each instead of 400). `finish` skips to the end at once.
const std = @import("std");

/// Most rows a table can have (see protocol.max_challenge_inputs).
pub const max_rows = 64;
/// Time on each row of a small table.
pub const max_step_ms: f64 = 400;
/// A big table plays faster so the whole run takes about this long.
pub const target_ms: f64 = 6000;
/// Never faster than this per row.
pub const min_step_ms: f64 = 60;

pub const State = enum {
    /// No results: never run, stopped, or the circuit changed since.
    not_run,
    /// Playing: row `row` is on show; rows before it are evaluated.
    running,
    /// Every row evaluated, for the circuit as it still is.
    done,
};

/// How long each row stays on show in a table of `rows` rows.
pub fn stepMs(rows: usize) f64 {
    const even = target_ms / @as(f64, @floatFromInt(@max(rows, 1)));
    return std.math.clamp(even, min_step_ms, max_step_ms);
}

/// What the editor must do after `tick`.
pub const Tick = enum {
    /// Nothing changed.
    none,
    /// Row `row` just came on show: evaluate it (then `record`) and redraw.
    show_row,
    /// The run just completed: back to the live view.
    finished,
};

pub const Run = struct {
    state: State = .not_run,
    /// The board (frame uid) and circuit version the results are for.
    board_uid: u32 = 0,
    fingerprint: u64 = 0,
    /// Expected outputs per row (the challenge's table).
    table: []const u16 = &.{},
    /// running: the row on show. done: table.len.
    row: usize = 0,
    /// Rows with a recorded result (`got`).
    evaluated: usize = 0,
    /// running: whether `row` has been handed out by `tick` yet.
    shown: bool = false,
    /// When the next row comes on (ms, same clock as `tick`).
    next_at: f64 = 0,
    step_ms: f64 = max_step_ms,
    got: [max_rows]u16 = @splat(0),

    /// Start (or restart) a run of `table` for this board and circuit.
    pub fn start(r: *Run, board_uid: u32, fingerprint: u64, table: []const u16) void {
        std.debug.assert(table.len >= 1 and table.len <= max_rows);
        r.* = .{
            .state = .running,
            .board_uid = board_uid,
            .fingerprint = fingerprint,
            .table = table,
            .step_ms = stepMs(table.len),
        };
    }

    /// Forget the results (and stop a run in progress).
    pub fn clear(r: *Run) void {
        r.* = .{};
    }

    pub fn running(r: *const Run) bool {
        return r.state == .running;
    }

    /// Advance the run to time `now`. A new row comes on show right after
    /// `start` and then every `step_ms`; the run completes `step_ms` after
    /// the last row came on.
    pub fn tick(r: *Run, now: f64) Tick {
        if (r.state != .running) return .none;
        if (!r.shown) {
            r.shown = true;
            r.next_at = now + r.step_ms;
            return .show_row;
        }
        if (now < r.next_at) return .none;
        // Keep the pace steady, but never queue up rows after a stall.
        r.next_at = @max(r.next_at + r.step_ms, now);
        if (r.row + 1 >= r.table.len) {
            r.state = .done;
            r.row = r.table.len;
            return .finished;
        }
        r.row += 1;
        return .show_row;
    }

    /// The outputs the circuit produced for the row on show.
    pub fn record(r: *Run, bits: u16) void {
        if (r.state != .running or r.row >= r.table.len) return;
        r.got[r.row] = bits;
        r.evaluated = @max(r.evaluated, r.row + 1);
    }

    /// Complete the run now. `bits_for` supplies each remaining row's
    /// outputs (`fn (ctx, row) u16`).
    pub fn finish(r: *Run, ctx: anytype, comptime bits_for: fn (@TypeOf(ctx), usize) u16) void {
        if (r.state != .running) return;
        for (r.evaluated..r.table.len) |k| r.got[k] = bits_for(ctx, k);
        r.evaluated = r.table.len;
        r.row = r.table.len;
        r.state = .done;
    }

    /// Drop the results if they aren't for this board (null = no board) and
    /// circuit any more. Returns true if anything was dropped.
    pub fn sync(r: *Run, board_uid: ?u32, fingerprint: u64) bool {
        if (r.state == .not_run) return false;
        if (board_uid == r.board_uid and fingerprint == r.fingerprint) return false;
        r.clear();
        return true;
    }

    /// Whether the results are for this board and circuit.
    pub fn isFor(r: *const Run, board_uid: u32, fingerprint: u64) bool {
        return r.state != .not_run and r.board_uid == board_uid and r.fingerprint == fingerprint;
    }

    /// The row on show during a run.
    pub fn current(r: *const Run) ?usize {
        return if (r.state == .running and r.shown and r.row < r.evaluated) r.row else null;
    }

    pub fn rowEvaluated(r: *const Run, k: usize) bool {
        return r.state != .not_run and k < r.evaluated;
    }

    /// Whether an evaluated row matched the table.
    pub fn rowOk(r: *const Run, k: usize) bool {
        return r.rowEvaluated(k) and r.got[k] == r.table[k];
    }

    /// Evaluated rows that matched.
    pub fn passedRows(r: *const Run) usize {
        var n: usize = 0;
        for (0..r.evaluated) |k| n += @intFromBool(r.rowOk(k));
        return n;
    }

    /// A completed run in which every row passed.
    pub fn passed(r: *const Run) bool {
        return r.state == .done and r.passedRows() == r.table.len;
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;
const and_table = [_]u16{ 0, 0, 0, 1 };

/// Drive a run to completion with `outputs[k]` as row k's result,
/// checking it shows every row in order.
fn playAll(r: *Run, outputs: []const u16) !f64 {
    var t: f64 = 1000;
    var shown: usize = 0;
    while (true) : (t += 16.7) {
        switch (r.tick(t)) {
            .none => {},
            .show_row => {
                try testing.expectEqual(shown, r.row);
                r.record(outputs[r.row]);
                try testing.expectEqual(@as(?usize, shown), r.current());
                shown += 1;
            },
            .finished => break,
        }
    }
    try testing.expectEqual(outputs.len, shown);
    return t;
}

test "a run shows every row in order, then completes" {
    var r: Run = .{};
    try testing.expectEqual(State.not_run, r.state);
    try testing.expectEqual(Tick.none, r.tick(0));
    r.start(7, 0xabc, &and_table);
    const end = try playAll(&r, &.{ 0, 0, 0, 1 });
    try testing.expectEqual(State.done, r.state);
    try testing.expect(r.passed());
    try testing.expectEqual(@as(?usize, null), r.current());
    // Four rows at 400 ms each.
    try testing.expectApproxEqAbs(@as(f64, 1000 + 4 * 400), end, 17);
}

test "a failing run reports how many rows passed" {
    var r: Run = .{};
    r.start(7, 1, &and_table);
    _ = try playAll(&r, &.{ 0, 1, 0, 0 });
    try testing.expect(!r.passed());
    try testing.expectEqual(@as(usize, 2), r.passedRows());
    try testing.expect(r.rowOk(0));
    try testing.expect(!r.rowOk(1));
    try testing.expect(!r.rowOk(3));
}

test "rows past the one on show aren't marked" {
    var r: Run = .{};
    r.start(7, 1, &and_table);
    try testing.expectEqual(Tick.show_row, r.tick(0));
    r.record(0);
    try testing.expectEqual(Tick.none, r.tick(399));
    try testing.expect(r.rowEvaluated(0));
    try testing.expect(!r.rowEvaluated(1));
    try testing.expect(!r.passed());
    try testing.expectEqual(Tick.show_row, r.tick(400));
    try testing.expectEqual(@as(usize, 1), r.row);
}

test "an edit, or another board, drops the results and stops a run" {
    var r: Run = .{};
    r.start(7, 1, &and_table);
    _ = try playAll(&r, &.{ 0, 0, 0, 1 });
    try testing.expect(!r.sync(7, 1));
    try testing.expect(r.passed());
    try testing.expect(r.sync(7, 2)); // circuit changed
    try testing.expectEqual(State.not_run, r.state);
    try testing.expect(!r.passed());
    try testing.expect(!r.sync(7, 3)); // nothing left to drop

    r.start(7, 1, &and_table);
    _ = r.tick(0);
    r.record(0);
    try testing.expect(r.sync(null, 1)); // board removed mid-run
    try testing.expectEqual(Tick.none, r.tick(5000));
    try testing.expect(!r.running());

    r.start(7, 1, &and_table);
    try testing.expect(r.sync(8, 1)); // a different board
}

test "finish evaluates the remaining rows at once" {
    var r: Run = .{};
    r.start(7, 1, &and_table);
    _ = r.tick(0);
    r.record(0);
    const Ctx = struct {
        fn bits(_: void, k: usize) u16 {
            return and_table[k];
        }
    };
    r.finish({}, Ctx.bits);
    try testing.expectEqual(State.done, r.state);
    try testing.expect(r.passed());
    try testing.expect(r.isFor(7, 1));
    try testing.expect(!r.isFor(7, 2));
}

test "big tables play faster" {
    try testing.expectEqual(max_step_ms, stepMs(2));
    try testing.expectEqual(max_step_ms, stepMs(8));
    try testing.expectApproxEqAbs(@as(f64, 375), stepMs(16), 0.01);
    try testing.expectApproxEqAbs(@as(f64, 93.75), stepMs(64), 0.01);
}
