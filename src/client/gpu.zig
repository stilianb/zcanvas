//! Everything the GPU sees: shader sources, the per-frame uniform block, the
//! instance layout, and a batch builder.
//!
//! Rendering is a full-screen grid triangle plus instanced quads ("sprites"):
//! cursor arrows, rounded rects, glyphs, and tight wire and gate quads.
//! Shapes are evaluated per pixel in the fragment shader (SDFs / bitmasks),
//! so there are no textures. The batch is four ranges (world, overlay,
//! cursors, chrome) so a cursor update does not rewrite the world.
//!
//! World-anchored sprites carry two positions and two timestamps; the vertex
//! shader interpolates between them using the frame time. Remote cursors
//! therefore animate on the GPU, and the instance buffer only changes when
//! new data arrives from the network.
//!
//! The JS shim is layout-agnostic: it uploads `Frame` as raw bytes into a
//! std140 uniform buffer and configures vertex attributes from `attribs`.
const std = @import("std");
const font = @import("font.zig");

// ============================================================
// Uniforms
// ============================================================

/// std140 uniform block `Frame`. Only vec4 members, so the extern layout
/// matches std140 exactly.
pub const Frame = extern struct {
    /// viewport width, height (device px), camera x, y (world)
    view: [4]f32,
    /// pixels per world unit, time (ms since `epoch`), dpr, grid base step
    params: [4]f32,
    bg: [4]f32,
    dot: [4]f32,
    origin: [4]f32,
    outline: [4]f32,
    /// Foreground for details drawn on top of sprites (toggle knobs).
    fg: [4]f32,
    /// Color of wire-like details on components (gate pins).
    wire: [4]f32,
};

comptime {
    std.debug.assert(@sizeOf(Frame) % 16 == 0);
}

// ============================================================
// Instances
// ============================================================

pub const Kind = enum(u8) {
    /// Cursor arrow. `size` must be `cursorSize(dpr)`, offset `cursorOffset(dpr)`.
    cursor = 0,
    /// Rounded rect; `param` = corner radius in device px.
    rect = 1,
    /// One 3x5 glyph; `param` = glyph bitmask.
    glyph = 2,
    /// Wire. `param` bits 0-3: arms from the center to the edge midpoints
    /// (1 = N, 2 = E, 4 = S, 8 = W); bits 4-7: stubs in those directions that
    /// stop short of the edge. 3+ arms get a junction dot; no arms or stubs
    /// draws a lone dot. Bit 8 (`wire_powered`): fully opaque; otherwise
    /// drawn at `unpowered_opacity`.
    wire = 3,
    /// Toggle switch body: a pill with a knob; `param` bit 0 = on.
    toggle = 4,
    /// NAND gate symbol filling the quad (inputs west, output east, then
    /// turned clockwise by the rotation in bits 3-4; see `gateRotation`).
    /// `param` bits: 0 = in1 powered, 1 = in2 powered, 2 = output on.
    /// `color` = outline color. Bit 5 (`gate_body`): the quad is the body
    /// only; pin stubs are separate `stroke` instances.
    gate = 5,
    /// One wire arm, a junction dot, or a gate pin stub. The vertex shader
    /// builds a tight world quad from the cell (or the gate) and `param`:
    /// bits 0-1 direction (N E S W), bit 2 linked to the edge (else a stub),
    /// bit 4 a junction or lone dot, bit 8 powered, bit 9 under-layer,
    /// bit 10 a gate pin (bits 0-1 = pin, bits 3-4 = rotation),
    /// bit 11 color from `u_wire` instead of the instance color.
    stroke = 6,
};

/// `Kind.gate` param: rasterize the body, not the whole 3×3 square.
pub const gate_body: u32 = 1 << 5;
/// `Kind.stroke` param: this instance is a gate pin stub.
pub const stroke_pin: u32 = 1 << 10;
/// `Kind.stroke` param: fragment color is the wire uniform.
pub const stroke_uniform: u32 = 1 << 11;
/// `Kind.stroke` param: a junction or lone dot, not an arm.
pub const stroke_dot: u32 = 1 << 4;
/// `Kind.stroke` param: the arm reaches the cell edge.
pub const stroke_linked: u32 = 1 << 2;

pub const Space = enum(u8) {
    /// Anchor interpolated from p0 -> p1 in world space over t[0] -> t[1].
    world = 0,
    /// Anchor is p0, in device pixels.
    screen = 1,
    /// Quad covers world rect [p0, p0 + size]; scales with zoom.
    world_rect = 2,
};

/// `Kind.gate` param bits for a rotation of `rot` quarter turns clockwise.
pub fn gateRotation(rot: u2) u32 {
    return @as(u32, rot) << 3;
}

/// `Kind.wire` param flag: the wire carries power.
pub const wire_powered: u32 = 1 << 8;
/// `Kind.wire` param flag: the wire passes under the cell's top tile (drawn
/// with a gap in the middle and no junction dot).
pub const wire_under: u32 = 1 << 9;

/// Opacity of wires that carry no power (powered wires are fully opaque).
pub const unpowered_opacity = "0.35";

pub const Instance = extern struct {
    p0: [2]f32,
    p1: [2]f32,
    t: [2]f32,
    /// Device-pixel offset of the quad's top-left from the anchor.
    offset: [2]f32,
    /// Device-pixel size of the quad.
    size: [2]f32,
    /// RGBA8
    color: [4]u8,
    kind: Kind,
    space: Space,
    _pad: u16 = 0,
    param: u32 = 0,
};

/// Vertex attribute description consumed by the JS shim.
pub const Attrib = extern struct {
    location: u32,
    components: u32,
    /// 0 = f32, 1 = normalized u8, 2 = integer u8, 3 = integer u32
    format: u32,
    offset: u32,
};

pub const attribs = [_]Attrib{
    .{ .location = 0, .components = 2, .format = 0, .offset = @offsetOf(Instance, "p0") },
    .{ .location = 1, .components = 2, .format = 0, .offset = @offsetOf(Instance, "p1") },
    .{ .location = 2, .components = 2, .format = 0, .offset = @offsetOf(Instance, "t") },
    .{ .location = 3, .components = 2, .format = 0, .offset = @offsetOf(Instance, "offset") },
    .{ .location = 4, .components = 2, .format = 0, .offset = @offsetOf(Instance, "size") },
    .{ .location = 5, .components = 4, .format = 1, .offset = @offsetOf(Instance, "color") },
    .{ .location = 6, .components = 1, .format = 2, .offset = @offsetOf(Instance, "kind") },
    .{ .location = 7, .components = 1, .format = 2, .offset = @offsetOf(Instance, "space") },
    .{ .location = 8, .components = 1, .format = 3, .offset = @offsetOf(Instance, "param") },
};

// ============================================================
// Colors
// ============================================================

/// 0xAARRGGBB -> RGBA8
pub fn rgba8(argb: u32) [4]u8 {
    return .{ @truncate(argb >> 16), @truncate(argb >> 8), @truncate(argb), @truncate(argb >> 24) };
}

/// 0xAARRGGBB -> vec4 in 0..1
pub fn vec4(argb: u32) [4]f32 {
    const c = rgba8(argb);
    return .{
        @as(f32, @floatFromInt(c[0])) / 255,
        @as(f32, @floatFromInt(c[1])) / 255,
        @as(f32, @floatFromInt(c[2])) / 255,
        @as(f32, @floatFromInt(c[3])) / 255,
    };
}

// ============================================================
// Batch builder
// ============================================================

pub const Anchor = union(enum) {
    screen: [2]f32,
    /// Interpolated world position (times relative to the frame epoch).
    world: struct { from: [2]f32, to: [2]f32, t0: f32, t1: f32 },
};

pub fn cursorPad(dpr: f32) f32 {
    return 4 * dpr;
}

pub const Batch = struct {
    gpa: std.mem.Allocator,
    /// 0 world, 1 overlay, 2 cursors, 3 chrome.
    ranges: [4]std.ArrayList(Instance) = .{ .empty, .empty, .empty, .empty },
    active: u2 = 0,

    pub fn clear(b: *Batch) void {
        b.ranges[b.active].clearRetainingCapacity();
    }

    fn push(b: *Batch, i: Instance) void {
        b.ranges[b.active].append(b.gpa, i) catch {};
    }

    fn base(anchor: Anchor) Instance {
        var i: Instance = undefined;
        switch (anchor) {
            .screen => |p| {
                i.p0 = p;
                i.p1 = p;
                i.t = .{ 0, 0 };
                i.space = .screen;
            },
            .world => |w| {
                i.p0 = w.from;
                i.p1 = w.to;
                i.t = .{ w.t0, w.t1 };
                i.space = .world;
            },
        }
        i._pad = 0;
        i.param = 0;
        return i;
    }

    pub fn cursor(b: *Batch, anchor: Anchor, argb: u32, dpr: f32) void {
        var i = base(anchor);
        const pad = cursorPad(dpr);
        i.kind = .cursor;
        i.offset = .{ -pad, -pad };
        i.size = .{ 12 * dpr + 2 * pad, 17 * dpr + 2 * pad };
        i.color = rgba8(argb);
        b.push(i);
    }

    pub fn rect(b: *Batch, anchor: Anchor, offset: [2]f32, size: [2]f32, radius: f32, argb: u32) void {
        var i = base(anchor);
        i.kind = .rect;
        i.offset = .{ @round(offset[0]), @round(offset[1]) };
        i.size = .{ @round(size[0]), @round(size[1]) };
        i.param = @intFromFloat(@max(0, @round(radius)));
        i.color = rgba8(argb);
        b.push(i);
    }

    fn strokeAt(b: *Batch, pos: [2]f32, side: f32, param: u32, color: [4]u8) void {
        b.push(.{
            .p0 = pos,
            .p1 = pos,
            .t = .{ 0, 0 },
            .offset = .{ 0, 0 },
            .size = .{ side, side },
            .color = color,
            .kind = .stroke,
            .space = .world_rect,
            .param = param,
        });
    }

    /// A wire in the world cell at `pos`. One tight quad per arm, plus a
    /// junction dot when the old shader drew one.
    pub fn wire(b: *Batch, pos: [2]f32, side: f32, param: u32, argb: u32) void {
        const linked: u4 = @truncate(param);
        const stubs: u4 = @truncate(param >> 4);
        const flags = param & (wire_powered | wire_under);
        const color = rgba8(argb);
        var arms: u32 = 0;
        inline for (0..4) |dir| {
            const bit: u4 = @as(u4, 1) << @intCast(dir);
            const is_linked = linked & bit != 0;
            const is_stub = stubs & bit != 0;
            if (is_linked or is_stub) {
                b.strokeAt(pos, side, @as(u32, @intCast(dir)) | (if (is_linked) stroke_linked else 0) | flags, color);
                if (is_linked) arms += 1;
            }
        }
        const under = flags & wire_under != 0;
        const lone = param & 0xff == 0;
        if (!under and (arms >= 3 or lone)) b.strokeAt(pos, side, flags | stroke_dot, color);
    }

    /// A toggle switch body occupying the world rect at `pos`.
    pub fn toggle(b: *Batch, pos: [2]f32, side: f32, on: bool, argb: u32) void {
        b.push(.{
            .p0 = pos,
            .p1 = pos,
            .t = .{ 0, 0 },
            .offset = .{ 0, 0 },
            .size = .{ side, side },
            .color = rgba8(argb),
            .kind = .toggle,
            .space = .world_rect,
            .param = @intFromBool(on),
        });
    }

    /// A NAND gate in the world square at `pos`. The body quad is the
    /// silhouette; each pin stub is its own stroke so the empty cells are
    /// not shaded.
    pub fn gate(b: *Batch, pos: [2]f32, side: f32, bits: u32, argb: u32) void {
        const rot = (bits >> 3) & 3;
        inline for (0..3) |pin| {
            const on = bits & (@as(u32, 1) << @intCast(pin)) != 0;
            b.strokeAt(pos, side, @as(u32, @intCast(pin)) | (rot << 3) | (if (on) wire_powered else 0) | stroke_pin | stroke_uniform, .{ 255, 255, 255, 255 });
        }
        b.push(.{
            .p0 = pos,
            .p1 = pos,
            .t = .{ 0, 0 },
            .offset = .{ 0, 0 },
            .size = .{ side, side },
            .color = rgba8(argb),
            .kind = .gate,
            .space = .world_rect,
            .param = bits | gate_body,
        });
    }

    /// A NAND gate drawn in screen space (toolbar icons).
    pub fn gateIcon(b: *Batch, anchor: Anchor, offset: [2]f32, side: f32, bits: u32, argb: u32) void {
        var i = base(anchor);
        i.kind = .gate;
        i.offset = .{ @round(offset[0]), @round(offset[1]) };
        i.size = .{ @round(side), @round(side) };
        i.param = bits;
        i.color = rgba8(argb);
        b.push(i);
    }

    /// A toggle drawn in screen space (toolbar icons).
    pub fn toggleIcon(b: *Batch, anchor: Anchor, offset: [2]f32, side: f32, on: bool, argb: u32) void {
        var i = base(anchor);
        i.kind = .toggle;
        i.offset = .{ @round(offset[0]), @round(offset[1]) };
        i.size = .{ @round(side), @round(side) };
        i.param = @intFromBool(on);
        i.color = rgba8(argb);
        b.push(i);
    }

    /// A wire drawn in screen space (toolbar icons).
    pub fn wireIcon(b: *Batch, anchor: Anchor, offset: [2]f32, side: f32, param: u32, argb: u32) void {
        var i = base(anchor);
        i.kind = .wire;
        i.offset = .{ @round(offset[0]), @round(offset[1]) };
        i.size = .{ @round(side), @round(side) };
        i.param = param;
        i.color = rgba8(argb);
        b.push(i);
    }

    /// A rounded rect covering the world rect [pos, pos + size] (scales with
    /// zoom). `radius` is in device pixels.
    pub fn rectWorld(b: *Batch, pos: [2]f32, size: [2]f32, radius: f32, argb: u32) void {
        b.push(.{
            .p0 = pos,
            .p1 = pos,
            .t = .{ 0, 0 },
            .offset = .{ 0, 0 },
            .size = size,
            .color = rgba8(argb),
            .kind = .rect,
            .space = .world_rect,
            .param = @intFromFloat(@max(0, @round(radius))),
        });
    }

    /// Text in world space, scaling with zoom. `cell` = world units per font
    /// cell; `pos` = top-left of the first glyph.
    pub fn textWorld(b: *Batch, pos: [2]f32, cell: f32, str: []const u8, argb: u32) void {
        var x = pos[0];
        for (str) |ch| {
            const g = font.glyph(ch);
            if (g != 0) b.push(.{
                .p0 = .{ x, pos[1] },
                .p1 = .{ x, pos[1] },
                .t = .{ 0, 0 },
                .offset = .{ 0, 0 },
                .size = .{ font.cols * cell, font.rows * cell },
                .color = rgba8(argb),
                .kind = .glyph,
                .space = .world_rect,
                .param = g,
            });
            x += font.advance * cell;
        }
    }

    /// `cell` = device pixels per font cell (keep it an integer for crisp text).
    pub fn text(b: *Batch, anchor: Anchor, offset: [2]f32, cell: f32, str: []const u8, argb: u32) void {
        var x = @round(offset[0]);
        for (str) |ch| {
            const g = font.glyph(ch);
            if (g != 0) {
                var i = base(anchor);
                i.kind = .glyph;
                i.offset = .{ x, @round(offset[1]) };
                i.size = .{ font.cols * cell, font.rows * cell };
                i.param = g;
                i.color = rgba8(argb);
                b.push(i);
            }
            x += font.advance * cell;
        }
    }
};

// ============================================================
// Shaders (GLSL ES 3.00)
// ============================================================

const frame_block =
    \\layout(std140) uniform Frame {
    \\  vec4 u_view;    // w, h, cam.x, cam.y
    \\  vec4 u_params;  // px per world unit, time ms, dpr, grid base
    \\  vec4 u_bg;
    \\  vec4 u_dot;
    \\  vec4 u_origin;
    \\  vec4 u_outline;
    \\  vec4 u_fg;
    \\  vec4 u_wire;
    \\};
    \\
;

pub const grid_vs =
    \\#version 300 es
    \\// Full-screen triangle, no vertex buffer.
    \\void main() {
    \\  vec2 p = vec2((gl_VertexID << 1) & 2, gl_VertexID & 2);
    \\  gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0);
    \\}
    \\
;

pub const grid_fs =
    \\#version 300 es
    \\precision highp float;
    \\
++ frame_block ++
    \\out vec4 o_color;
    \\
    \\// Coverage of anti-aliased dots of radius r (px) on a world grid.
    \\float dots(vec2 world, float step, float scale, float r) {
    \\  vec2 d = (fract(world / step + 0.5) - 0.5) * step * scale;
    \\  return clamp(r + 0.5 - length(d), 0.0, 1.0);
    \\}
    \\
    \\void main() {
    \\  float scale = u_params.x;
    \\  float dpr = u_params.z;
    \\  float base = u_params.w;
    \\  vec2 frag = vec2(gl_FragCoord.x, u_view.y - gl_FragCoord.y);
    \\  vec2 world = u_view.zw + frag / scale;
    \\
    \\  // Pick the finest grid level whose spacing is >= min_px, and fade it
    \\  // in as it grows so level changes never pop.
    \\  float min_px = 8.0 * dpr;
    \\  float level = max(0.0, ceil(log(min_px / (base * scale)) / log(5.0)));
    \\  float fine = base * pow(5.0, level);
    \\  float fine_alpha = smoothstep(min_px, 2.0 * min_px, fine * scale);
    \\  float r = 0.75 * dpr;
    \\  // Both grids only while a level is crossfading. At the ends one
    \\  // length() is enough: fine_alpha 0 is the coarse grid, and once the
    \\  // fine grid is fully in its dots cover the coarse ones.
    \\  float a;
    \\  if (fine_alpha <= 0.0) a = dots(world, fine * 5.0, scale, r);
    \\  else if (fine_alpha >= 1.0) a = dots(world, fine, scale, r);
    \\  else a = max(dots(world, fine * 5.0, scale, r), dots(world, fine, scale, r) * fine_alpha);
    \\  vec3 col = mix(u_bg.rgb, u_dot.rgb, a);
    \\
    \\  // Origin crosshair.
    \\  vec2 d = abs(frag - (-u_view.zw * scale));
    \\  float arm = 10.0 * dpr;
    \\  float hw = 0.5 * dpr;
    \\  float h = clamp(hw + 0.5 - d.y, 0.0, 1.0) * step(d.x, arm);
    \\  float v = clamp(hw + 0.5 - d.x, 0.0, 1.0) * step(d.y, arm);
    \\  col = mix(col, u_origin.rgb, max(h, v));
    \\
    \\  o_color = vec4(col, 1.0);
    \\}
    \\
;

pub const sprite_vs =
    \\#version 300 es
    \\precision highp float;
    \\
++ frame_block ++
    \\layout(location = 0) in vec2 a_p0;
    \\layout(location = 1) in vec2 a_p1;
    \\layout(location = 2) in vec2 a_t;
    \\layout(location = 3) in vec2 a_offset;
    \\layout(location = 4) in vec2 a_size;
    \\layout(location = 5) in vec4 a_color;
    \\layout(location = 6) in uint a_kind;
    \\layout(location = 7) in uint a_space;
    \\layout(location = 8) in uint a_param;
    \\
    \\out vec2 v_local;
    \\out vec2 v_size;
    \\out vec4 v_color;
    \\flat out uint v_kind;
    \\flat out uint v_param;
    \\flat out float v_rad;
    \\out vec2 v_sa;
    \\out vec2 v_sb;
    \\
    \\vec2 gateLocal(vec2 u, uint rot) {
    \\  if (rot == 1u) return vec2(1.0 - u.y, u.x);
    \\  if (rot == 2u) return vec2(1.0 - u.x, 1.0 - u.y);
    \\  if (rot == 3u) return vec2(u.y, 1.0 - u.x);
    \\  return u;
    \\}
    \\
    \\void main() {
    \\  vec2 corner = vec2(gl_VertexID & 1, gl_VertexID >> 1);
    \\  v_sa = vec2(0.0);
    \\  v_sb = vec2(0.0);
    \\  v_rad = 0.0;
    \\  if (a_space == 2u && a_kind == 6u) {
    \\    float scale = u_params.x;
    \\    float dpr = u_params.z;
    \\    bool pin = (a_param & 1024u) != 0u;
    \\    float cell = pin ? a_size.x / 3.0 : a_size.x;
    \\    float wpx = max(cell * scale * 0.16, 1.5 * dpr);
    \\    bool dot = !pin && (a_param & 16u) != 0u;
    \\    float rad = dot ? 1.1 * wpx : 0.5 * wpx;
    \\    float pad = (rad + 0.5) / scale;
    \\    vec2 lo;
    \\    vec2 hi;
    \\    vec2 s0;
    \\    vec2 s1;
    \\    if (dot) {
    \\      vec2 c = a_p0 + vec2(cell * 0.5);
    \\      lo = c - vec2(pad);
    \\      hi = c + vec2(pad);
    \\      s0 = c;
    \\      s1 = c;
    \\    } else if (pin) {
    \\      float S = a_size.x * scale;
    \\      float pxu = 1.0 / max(S, 1e-3);
    \\      float outline_w = max(0.022, 1.2 * dpr * pxu);
    \\      float margin = 0.5 * outline_w + 0.5 * pxu;
    \\      float b0 = 0.10 - margin;
    \\      float b1 = 0.925 + margin;
    \\      uint pin_id = a_param & 3u;
    \\      uint rot = (a_param >> 3u) & 3u;
    \\      vec2 u0;
    \\      vec2 u1;
    \\      if (pin_id == 0u) { u0 = vec2(0.0, 1.0 / 6.0); u1 = vec2(0.2, 1.0 / 6.0); }
    \\      else if (pin_id == 1u) { u0 = vec2(0.0, 5.0 / 6.0); u1 = vec2(0.2, 5.0 / 6.0); }
    \\      else { u0 = vec2(1.0, 0.5); u1 = vec2(0.92, 0.5); }
    \\      float edge = pin_id == 2u ? b1 : b0;
    \\      vec2 inner = u1;
    \\      if (pin_id == 2u) inner.x = max(edge, u1.x);
    \\      else inner.x = min(edge, u1.x);
    \\      float span = pin_id == 2u ? u0.x - inner.x : inner.x - u0.x;
    \\      if (span <= 0.0) {
    \\        gl_Position = vec4(0.0);
    \\        v_local = vec2(0.0);
    \\        v_size = vec2(0.0);
    \\        v_color = a_color;
    \\        v_kind = a_kind;
    \\        v_param = a_param;
    \\        return;
    \\      }
    \\      vec2 w_outer = a_p0 + gateLocal(u0, rot) * a_size.x;
    \\      vec2 w_inner = a_p0 + gateLocal(inner, rot) * a_size.x;
    \\      vec2 d = w_outer - w_inner;
    \\      vec2 t = d / max(length(d), 1e-6);
    \\      vec2 n = vec2(-t.y, t.x);
    \\      vec2 cap = w_outer + t * pad;
    \\      lo = min(w_inner, cap) - abs(n) * pad;
    \\      hi = max(w_inner, cap) + abs(n) * pad;
    \\      s0 = w_outer;
    \\      s1 = w_inner - t * pad;
    \\    } else {
    \\      bool under = (a_param & 512u) != 0u;
    \\      float hcell = cell * 0.5;
    \\      float gap = under ? min(1.6 * wpx, 0.5 * hcell * scale) / scale : 0.0;
    \\      bool linked = (a_param & 4u) != 0u;
    \\      float reach = linked ? hcell : hcell * (under ? 0.85 : 0.55);
    \\      vec2 dir = vec2(0.0);
    \\      uint di = a_param & 3u;
    \\      if (di == 0u) dir = vec2(0.0, -1.0);
    \\      else if (di == 1u) dir = vec2(1.0, 0.0);
    \\      else if (di == 2u) dir = vec2(0.0, 1.0);
    \\      else dir = vec2(-1.0, 0.0);
    \\      vec2 c = a_p0 + vec2(hcell);
    \\      vec2 start = c + dir * gap;
    \\      vec2 endp = c + dir * reach;
    \\      vec2 n = vec2(-dir.y, dir.x);
    \\      vec2 cap0 = start - dir * pad;
    \\      vec2 cap1 = endp + dir * pad;
    \\      lo = min(cap0, cap1) - abs(n) * pad;
    \\      hi = max(cap0, cap1) + abs(n) * pad;
    \\      s0 = start;
    \\      s1 = endp;
    \\    }
    \\    vec2 world = lo + corner * (hi - lo);
    \\    vec2 px = (world - u_view.zw) * scale;
    \\    gl_Position = vec4(px.x / u_view.x * 2.0 - 1.0, 1.0 - px.y / u_view.y * 2.0, 0.0, 1.0);
    \\    vec2 qsize = (hi - lo) * scale;
    \\    v_local = corner * qsize;
    \\    v_size = qsize;
    \\    v_sa = (s0 - lo) * scale;
    \\    v_sb = (s1 - lo) * scale;
    \\    v_rad = rad;
    \\    v_color = a_color;
    \\    v_kind = a_kind;
    \\    v_param = a_param;
    \\    return;
    \\  }
    \\  if (a_space == 2u && a_kind == 5u && (a_param & 32u) != 0u) {
    \\    float side = a_size.x;
    \\    float scale = u_params.x;
    \\    float dpr = u_params.z;
    \\    float S = side * scale;
    \\    float pxu = 1.0 / max(S, 1e-3);
    \\    float outline_w = max(0.022, 1.2 * dpr * pxu);
    \\    float margin = 0.5 * outline_w + 0.5 * pxu;
    \\    vec2 bmin = vec2(0.10, 0.14) - margin;
    \\    vec2 bmax = vec2(0.925, 0.86) + margin;
    \\    uint rot = (a_param >> 3u) & 3u;
    \\    vec2 c0 = gateLocal(bmin, rot);
    \\    vec2 c1 = gateLocal(vec2(bmax.x, bmin.y), rot);
    \\    vec2 c2 = gateLocal(bmax, rot);
    \\    vec2 c3 = gateLocal(vec2(bmin.x, bmax.y), rot);
    \\    vec2 mn = min(min(c0, c1), min(c2, c3));
    \\    vec2 mx = max(max(c0, c1), max(c2, c3));
    \\    vec2 lc = mix(mn, mx, corner);
    \\    vec2 world = a_p0 + lc * side;
    \\    vec2 pxpos = (world - u_view.zw) * scale;
    \\    gl_Position = vec4(pxpos.x / u_view.x * 2.0 - 1.0, 1.0 - pxpos.y / u_view.y * 2.0, 0.0, 1.0);
    \\    v_local = lc * side * scale;
    \\    v_size = vec2(side * scale);
    \\    v_color = a_color;
    \\    v_kind = a_kind;
    \\    v_param = a_param;
    \\    return;
    \\  }
    \\  if (a_space == 2u) {
    \\    // World-sized quad. Corners are computed from world coordinates so
    \\    // neighbouring cells share bit-identical edges (no seams).
    \\    vec2 px = (a_p0 + corner * a_size - u_view.zw) * u_params.x;
    \\    gl_Position = vec4(px.x / u_view.x * 2.0 - 1.0, 1.0 - px.y / u_view.y * 2.0, 0.0, 1.0);
    \\    v_local = corner * a_size * u_params.x;
    \\    v_size = a_size * u_params.x;
    \\    v_color = a_color;
    \\    v_kind = a_kind;
    \\    v_param = a_param;
    \\    return;
    \\  }
    \\  vec2 anchor;
    \\  if (a_space == 0u) {
    \\    // GPU-side interpolation of world-anchored sprites (remote cursors).
    \\    float k = clamp((u_params.y - a_t.x) / max(a_t.y - a_t.x, 1e-3), 0.0, 1.0);
    \\    anchor = (mix(a_p0, a_p1, k) - u_view.zw) * u_params.x;
    \\  } else {
    \\    anchor = a_p0;
    \\  }
    \\  // Snap text and boxes to whole pixels; arrows stay sub-pixel smooth.
    \\  if (a_kind != 0u) anchor = floor(anchor + 0.5);
    \\  vec2 px = anchor + a_offset + corner * a_size;
    \\  gl_Position = vec4(px.x / u_view.x * 2.0 - 1.0, 1.0 - px.y / u_view.y * 2.0, 0.0, 1.0);
    \\  v_local = corner * a_size;
    \\  v_size = a_size;
    \\  v_color = a_color;
    \\  v_kind = a_kind;
    \\  v_param = a_param;
    \\}
    \\
;

pub const sprite_fs =
    \\#version 300 es
    \\precision highp float;
    \\
++ frame_block ++
    \\in vec2 v_local;
    \\in vec2 v_size;
    \\in vec4 v_color;
    \\flat in uint v_kind;
    \\flat in uint v_param;
    \\flat in float v_rad;
    \\in vec2 v_sa;
    \\in vec2 v_sb;
    \\out vec4 o_color; // premultiplied alpha
    \\
++ "const float unpowered_opacity = " ++ unpowered_opacity ++ ";\n" ++
    \\
    \\// Signed distance to a triangle (Inigo Quilez).
    \\float sdTriangle(vec2 p, vec2 p0, vec2 p1, vec2 p2) {
    \\  vec2 e0 = p1 - p0, e1 = p2 - p1, e2 = p0 - p2;
    \\  vec2 v0 = p - p0, v1 = p - p1, v2 = p - p2;
    \\  vec2 pq0 = v0 - e0 * clamp(dot(v0, e0) / dot(e0, e0), 0.0, 1.0);
    \\  vec2 pq1 = v1 - e1 * clamp(dot(v1, e1) / dot(e1, e1), 0.0, 1.0);
    \\  vec2 pq2 = v2 - e2 * clamp(dot(v2, e2) / dot(e2, e2), 0.0, 1.0);
    \\  float s = sign(e0.x * e2.y - e0.y * e2.x);
    \\  vec2 d = min(min(vec2(dot(pq0, pq0), s * (v0.x * e0.y - v0.y * e0.x)),
    \\                   vec2(dot(pq1, pq1), s * (v1.x * e1.y - v1.y * e1.x))),
    \\                   vec2(dot(pq2, pq2), s * (v2.x * e2.y - v2.y * e2.x)));
    \\  return -sqrt(d.x) * sign(d.y);
    \\}
    \\
    \\float sdBox(vec2 p, vec2 b) {
    \\  vec2 d = abs(p) - b;
    \\  return length(max(d, 0.0)) + min(max(d.x, d.y), 0.0);
    \\}
    \\
    \\// Premultiplied "src over dst".
    \\vec4 over(vec4 src, vec4 dst) {
    \\  return src + dst * (1.0 - src.a);
    \\}
    \\
    \\float sdSegment(vec2 p, vec2 a, vec2 b) {
    \\  vec2 pa = p - a, ba = b - a;
    \\  float h = dot(ba, ba);
    \\  if (h <= 1e-6) return length(pa);
    \\  return length(pa - ba * clamp(dot(pa, ba) / h, 0.0, 1.0));
    \\}
    \\
    \\void main() {
    \\  float dpr = u_params.z;
    \\  if (v_kind == 0u) {
    \\    // Cursor arrow with outline.
    \\    vec2 p = v_local - 4.0 * dpr;
    \\    float d = sdTriangle(p, vec2(0.0), vec2(0.0, 17.0 * dpr), vec2(12.0 * dpr, 12.0 * dpr));
    \\    float outer = clamp(0.5 - (d - 1.5 * dpr), 0.0, 1.0);
    \\    float inner = clamp(0.5 - d, 0.0, 1.0);
    \\    o_color = vec4(mix(u_outline.rgb, v_color.rgb, inner), 1.0) * outer;
    \\  } else if (v_kind == 1u) {
    \\    // Rounded rect.
    \\    float r = float(v_param);
    \\    vec2 h = v_size * 0.5;
    \\    vec2 q = abs(v_local - h) - (h - r);
    \\    float d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
    \\    o_color = vec4(v_color.rgb, 1.0) * v_color.a * clamp(0.5 - d, 0.0, 1.0);
    \\  } else if (v_kind == 3u) {
    \\    // Wire: linked arms reach the edge (bits 0-3); stubs stop short of
    \\    // it (bits 4-7) so unconnected neighbours never appear joined.
    \\    vec2 c = v_size * 0.5;
    \\    float w = max(min(v_size.x, v_size.y) * 0.16, 1.5 * dpr);
    \\    const vec2 dirs[4] = vec2[4](vec2(0.0, -1.0), vec2(1.0, 0.0), vec2(0.0, 1.0), vec2(-1.0, 0.0));
    \\    // Under-wires leave a gap around the center, where the top wire runs.
    \\    bool under = (v_param & 512u) != 0u;
    \\    float gap = under ? min(1.6 * w, 0.5 * c.x) : 0.0;
    \\    float stub = under ? 0.85 : 0.55;
    \\    float d = 1e9;
    \\    int arms = 0;
    \\    for (int i = 0; i < 4; i++) {
    \\      vec2 start = c + dirs[i] * gap;
    \\      if ((v_param & (1u << uint(i))) != 0u) {
    \\        d = min(d, sdSegment(v_local, start, c + dirs[i] * c));
    \\        arms++;
    \\      } else if ((v_param & (16u << uint(i))) != 0u) {
    \\        d = min(d, sdSegment(v_local, start, c + dirs[i] * c * stub));
    \\      }
    \\    }
    \\    // Distance to the wire's outline (lines, plus a dot for junctions
    \\    // with 3+ arms and for a lone, unconnected wire).
    \\    float edge = d - 0.5 * w;
    \\    if (!under && (arms >= 3 || (v_param & 255u) == 0u)) edge = min(edge, length(v_local - c) - 1.1 * w);
    \\    float a = clamp(0.5 - edge, 0.0, 1.0);
    \\    // Powered: fully opaque. Unpowered: same color, lower opacity.
    \\    float opacity = (v_param & 256u) != 0u ? 1.0 : unpowered_opacity;
    \\    o_color = vec4(v_color.rgb, 1.0) * v_color.a * opacity * a;
    \\  } else if (v_kind == 6u) {
    \\    float d = sdSegment(v_local, v_sa, v_sb);
    \\    float cov = clamp(0.5 - (d - v_rad), 0.0, 1.0);
    \\    if (cov == 0.0) discard;
    \\    vec3 rgb = (v_param & 2048u) != 0u ? u_wire.rgb : v_color.rgb;
    \\    float opacity = (v_param & 256u) != 0u ? 1.0 : unpowered_opacity;
    \\    o_color = vec4(rgb, 1.0) * v_color.a * opacity * cov;
    \\  } else if (v_kind == 4u) {
    \\    // Toggle: pill-shaped body in v_color, knob left (off) / right (on).
    \\    vec2 c = v_size * 0.5;
    \\    float s = min(v_size.x, v_size.y);
    \\    vec2 hb = vec2(0.38, 0.22) * s;
    \\    float r = hb.y;
    \\    vec2 q = abs(v_local - c) - (hb - r);
    \\    float body = clamp(0.5 - (length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r), 0.0, 1.0);
    \\    float on = float(v_param & 1u);
    \\    vec2 kc = c + vec2((on * 2.0 - 1.0) * (hb.x - r), 0.0);
    \\    float knob = clamp(0.5 - (length(v_local - kc) - 0.7 * r), 0.0, 1.0);
    \\    vec3 rgb = mix(v_color.rgb, u_fg.rgb, knob);
    \\    o_color = vec4(rgb, 1.0) * v_color.a * body;
    \\  } else if (v_kind == 5u) {
    \\    // NAND gate. Work in units of the quad (0..1 = 3 cells).
    \\    float S = v_size.x;
    \\    float px = 1.0 / S;
    \\    vec2 p = v_local / S;
    \\    // Map into the gate's own (facing east) frame.
    \\    uint rot = (v_param >> 3u) & 3u;
    \\    if (rot == 1u) p = vec2(p.y, 1.0 - p.x);
    \\    else if (rot == 2u) p = vec2(1.0 - p.x, 1.0 - p.y);
    \\    else if (rot == 3u) p = vec2(1.0 - p.y, p.x);
    \\    // Body: flat back + semicircle front, then the inversion bubble.
    \\    float body = min(sdBox(p - vec2(0.32, 0.5), vec2(0.14, 0.36)), length(p - vec2(0.46, 0.5)) - 0.36);
    \\    float shape = min(body, length(p - vec2(0.875, 0.5)) - 0.05);
    \\    float outline_w = max(0.022, 1.2 * dpr * px);
    \\    float fill_a = clamp(0.5 - shape / px, 0.0, 1.0);
    \\    float line_a = clamp(0.5 - (abs(shape) - 0.5 * outline_w) / px, 0.0, 1.0);
    \\    // Pins match wire thickness (a cell is 1/3 of the quad).
    \\    float pin_w = max(0.16 / 3.0, 1.5 * dpr * px);
    \\    float d1 = sdSegment(p, vec2(0.0, 1.0 / 6.0), vec2(0.2, 1.0 / 6.0));
    \\    float d2 = sdSegment(p, vec2(0.0, 5.0 / 6.0), vec2(0.2, 5.0 / 6.0));
    \\    float d3 = sdSegment(p, vec2(0.92, 0.5), vec2(1.0, 0.5));
    \\    float o1 = (v_param & 1u) != 0u ? 1.0 : unpowered_opacity;
    \\    float o2 = (v_param & 2u) != 0u ? 1.0 : unpowered_opacity;
    \\    float o3 = (v_param & 4u) != 0u ? 1.0 : unpowered_opacity;
    \\    vec4 c = vec4(mix(u_bg.rgb, v_color.rgb, 0.12), 1.0) * fill_a;
    \\    c = over(vec4(u_wire.rgb, 1.0) * o1 * clamp(0.5 - (d1 - 0.5 * pin_w) / px, 0.0, 1.0), c);
    \\    c = over(vec4(u_wire.rgb, 1.0) * o2 * clamp(0.5 - (d2 - 0.5 * pin_w) / px, 0.0, 1.0), c);
    \\    c = over(vec4(u_wire.rgb, 1.0) * o3 * clamp(0.5 - (d3 - 0.5 * pin_w) / px, 0.0, 1.0), c);
    \\    c = over(vec4(v_color.rgb, 1.0) * line_a, c);
    \\    o_color = c * v_color.a;
    \\  } else {
    \\    // 3x5 bitmap glyph packed in v_param.
    \\    ivec2 cell = clamp(ivec2(v_local / v_size * vec2(3.0, 5.0)), ivec2(0), ivec2(2, 4));
    \\    uint bit = uint(14 - (cell.y * 3 + cell.x));
    \\    if (((v_param >> bit) & 1u) == 0u) discard;
    \\    o_color = vec4(v_color.rgb, 1.0) * v_color.a;
    \\  }
    \\}
    \\
;

pub const shaders = [_][]const u8{ grid_vs, grid_fs, sprite_vs, sprite_fs };
