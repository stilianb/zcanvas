//! Maps between world space (shared by all users; 1 unit = 1 CSS pixel at
//! 100% zoom) and screen space (device pixels on this client), and animates
//! camera motion: eased zoom, smoothed wheel panning, and pan momentum.
//!
//! Direct manipulation (dragging) is applied 1:1 and never smoothed, so the
//! canvas stays glued to the pointer; only discrete inputs are eased.
const std = @import("std");

const Camera = @This();

/// World coordinate at the screen's top-left corner.
x: f32 = 0,
y: f32 = 0,
zoom: f32 = 1,
/// Device pixels per CSS pixel.
dpr: f32 = 1,

/// Momentum, device px / second.
velocity: [2]f32 = .{ 0, 0 },
/// A direct pan or zoom (a drag, a trackpad wheel) happened outside
/// `update`. The scene cache is already-rasterized pixels, so this has to
/// be reported once or the picture stays put while the camera moves.
changed: bool = false,
/// Wheel pan not yet applied, device px.
pan_pending: [2]f32 = .{ 0, 0 },
/// Eased zoom target and the screen point it zooms around.
zoom_goal: ?f32 = null,
zoom_anchor: [2]f32 = .{ 0, 0 },

pub const min_zoom: f32 = 0.02;
pub const max_zoom: f32 = 64;

pub const Motion = struct {
    /// Higher = snappier. Units: 1/second (exponential approach rate).
    zoom_rate: f32 = 20,
    pan_rate: f32 = 22,
    /// Momentum decay, 1/second. 0 disables momentum.
    friction: f32 = 5,
    /// Momentum stops below this speed (device px/s, scaled by dpr).
    min_speed: f32 = 20,
};

/// Device pixels per world unit.
pub fn scale(cam: Camera) f32 {
    return cam.zoom * cam.dpr;
}

pub fn toWorld(cam: Camera, sx: f32, sy: f32) [2]f32 {
    const s = cam.scale();
    return .{ sx / s + cam.x, sy / s + cam.y };
}

pub fn toScreen(cam: Camera, wx: f32, wy: f32) [2]f32 {
    const s = cam.scale();
    return .{ (wx - cam.x) * s, (wy - cam.y) * s };
}

/// Pan immediately by a screen-space delta.
pub fn panBy(cam: *Camera, dsx: f32, dsy: f32) void {
    const s = cam.scale();
    cam.x -= dsx / s;
    cam.y -= dsy / s;
    cam.changed = true;
}

/// Pan by a screen-space delta, eased over the next few frames.
pub fn panSmooth(cam: *Camera, dsx: f32, dsy: f32) void {
    cam.pan_pending[0] += dsx;
    cam.pan_pending[1] += dsy;
}

/// Multiply zoom by `factor` immediately, keeping (sx, sy) fixed.
pub fn zoomAt(cam: *Camera, sx: f32, sy: f32, factor: f32) void {
    const before = cam.toWorld(sx, sy);
    cam.zoom = std.math.clamp(cam.zoom * factor, min_zoom, max_zoom);
    const after = cam.toWorld(sx, sy);
    cam.x += before[0] - after[0];
    cam.y += before[1] - after[1];
    cam.changed = true;
}

/// Ease the zoom by `factor` (relative to any zoom already in flight).
pub fn zoomSmooth(cam: *Camera, sx: f32, sy: f32, factor: f32) void {
    cam.zoomTo(sx, sy, (cam.zoom_goal orelse cam.zoom) * factor);
}

/// Ease toward an absolute zoom level.
pub fn zoomTo(cam: *Camera, sx: f32, sy: f32, goal: f32) void {
    cam.zoom_goal = std.math.clamp(goal, min_zoom, max_zoom);
    cam.zoom_anchor = .{ sx, sy };
}

/// Start gliding with this velocity (device px/s).
pub fn fling(cam: *Camera, v: [2]f32) void {
    cam.velocity = v;
}

/// Cancel all motion (e.g. the user grabbed the canvas).
pub fn stop(cam: *Camera) void {
    cam.velocity = .{ 0, 0 };
    cam.pan_pending = .{ 0, 0 };
    cam.zoom_goal = null;
}

pub fn isMoving(cam: Camera) bool {
    return cam.zoom_goal != null or cam.velocity[0] != 0 or cam.velocity[1] != 0 or
        cam.pan_pending[0] != 0 or cam.pan_pending[1] != 0;
}

/// Fraction of the remaining distance to cover this frame for an
/// exponential approach at `rate` — frame-rate independent.
fn approach(rate: f32, dt: f32) f32 {
    return 1 - @exp(-rate * dt);
}

/// Advance animations by `dt` seconds. Returns true if the camera moved.
pub fn update(cam: *Camera, dt: f32, m: Motion) bool {
    if (!cam.isMoving()) {
        const direct = cam.changed;
        cam.changed = false;
        return direct;
    }

    if (cam.zoom_goal) |goal| {
        const ratio = goal / cam.zoom;
        if (@abs(ratio - 1) < 1e-4) {
            cam.zoomAt(cam.zoom_anchor[0], cam.zoom_anchor[1], ratio);
            cam.zoom_goal = null;
        } else {
            // Interpolate in log space so zooming in and out feel symmetric.
            cam.zoomAt(cam.zoom_anchor[0], cam.zoom_anchor[1], std.math.pow(f32, ratio, approach(m.zoom_rate, dt)));
        }
    }

    if (cam.pan_pending[0] != 0 or cam.pan_pending[1] != 0) {
        const k = approach(m.pan_rate, dt);
        var step: [2]f32 = .{ cam.pan_pending[0] * k, cam.pan_pending[1] * k };
        if (@abs(cam.pan_pending[0]) + @abs(cam.pan_pending[1]) < 0.5) step = cam.pan_pending;
        cam.panBy(step[0], step[1]);
        cam.pan_pending[0] -= step[0];
        cam.pan_pending[1] -= step[1];
    }

    if (cam.velocity[0] != 0 or cam.velocity[1] != 0) {
        cam.panBy(cam.velocity[0] * dt, cam.velocity[1] * dt);
        const decay = @exp(-m.friction * dt);
        cam.velocity[0] *= decay;
        cam.velocity[1] *= decay;
        if (@abs(cam.velocity[0]) + @abs(cam.velocity[1]) < m.min_speed * cam.dpr) cam.velocity = .{ 0, 0 };
    }
    // panBy/zoomAt above set this; the motion itself is the result.
    cam.changed = false;
    return true;
}

test "zoom keeps anchor fixed" {
    var cam: Camera = .{ .dpr = 2 };
    const anchor = cam.toWorld(100, 50);
    cam.zoomAt(100, 50, 2.5);
    const after = cam.toWorld(100, 50);
    try std.testing.expectApproxEqAbs(anchor[0], after[0], 1e-4);
    try std.testing.expectApproxEqAbs(anchor[1], after[1], 1e-4);
}

test "eased zoom converges to goal around anchor" {
    var cam: Camera = .{};
    const anchor = cam.toWorld(300, 200);
    cam.zoomSmooth(300, 200, 4);
    var frames: usize = 0;
    while (cam.update(1.0 / 60.0, .{})) frames += 1;
    try std.testing.expectApproxEqAbs(@as(f32, 4), cam.zoom, 1e-3);
    const after = cam.toWorld(300, 200);
    try std.testing.expectApproxEqAbs(anchor[0], after[0], 1e-2);
    try std.testing.expect(frames > 5 and frames < 120);
}

test "a drag pan is visible to the next update only" {
    var cam: Camera = .{ .zoom = 1, .dpr = 1 };
    cam.panBy(10, 0);
    try std.testing.expect(cam.changed);
    try std.testing.expectApproxEqAbs(@as(f32, -10), cam.x, 1e-4);
    try std.testing.expect(cam.update(1.0 / 60.0, .{}));
    try std.testing.expect(!cam.changed);
    try std.testing.expect(!cam.update(1.0 / 60.0, .{}));
}

test "momentum decays to rest" {
    var cam: Camera = .{};
    cam.fling(.{ 1000, 0 });
    var frames: usize = 0;
    while (cam.update(1.0 / 60.0, .{})) frames += 1;
    try std.testing.expect(cam.x < 0); // moved left in world (content followed the fling right)
    try std.testing.expect(frames < 120);
}
