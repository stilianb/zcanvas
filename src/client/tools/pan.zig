//! Drag to move the camera, with momentum on release. Also used for
//! middle-drag and space-drag (see bindings.zig).
const Tool = @import("../Tool.zig");
const Editor = @import("../Editor.zig");
const input = @import("../input.zig");
const bindings = @import("../bindings.zig");

pub const tool: Tool = .{
    .name = "pan",
    .help = "DRAG: PAN",
    .css_cursor = "grab",
    .pointerDown = pointerDown,
    .pointerMove = pointerMove,
    .pointerUp = pointerUp,
    .deactivate = deactivate,
};

const Sample = struct { x: f32, y: f32, t: f64 };

var dragging = false;
var last: Sample = undefined;
/// Recent pointer samples for estimating release velocity.
var samples: [8]Sample = undefined;
var sample_count: usize = 0;
var sample_head: usize = 0;

fn push(s: Sample) void {
    samples[sample_head] = s;
    sample_head = (sample_head + 1) % samples.len;
    sample_count = @min(sample_count + 1, samples.len);
}

fn pointerDown(ed: *Editor, p: input.Pointer) void {
    ed.camera.stop(); // grabbing the canvas catches it mid-glide
    dragging = true;
    last = .{ .x = p.sx, .y = p.sy, .t = p.time };
    sample_count = 0;
    sample_head = 0;
    push(last);
    ed.setCursor("grabbing");
}

fn pointerMove(ed: *Editor, p: input.Pointer) void {
    if (!dragging) return;
    ed.camera.panBy(p.sx - last.x, p.sy - last.y);
    last = .{ .x = p.sx, .y = p.sy, .t = p.time };
    push(last);
    ed.redraw();
}

fn pointerUp(ed: *Editor, p: input.Pointer) void {
    if (!dragging) return;
    dragging = false;
    if (bindings.camera.friction == 0) return;
    // If the pointer rested before release, don't fling.
    if (p.time - last.t > bindings.camera.fling_max_rest_ms) return;
    // Velocity over the samples within the fling window.
    var oldest = last;
    var i: usize = 0;
    while (i < sample_count) : (i += 1) {
        const s = samples[(sample_head + samples.len - 1 - i) % samples.len];
        if (last.t - s.t > bindings.camera.fling_window_ms) break;
        oldest = s;
    }
    const dt: f32 = @floatCast((last.t - oldest.t) / 1000);
    if (dt <= 0.004) return;
    ed.camera.fling(.{ (last.x - oldest.x) / dt, (last.y - oldest.y) / dt });
}

fn deactivate(_: *Editor) void {
    dragging = false;
}
