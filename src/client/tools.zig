//! Tool registry.
const std = @import("std");
const Tool = @import("Tool.zig");

pub const Id = enum {
    pointer,
    wire,
    toggle,
    nand,
    pan,
};

const registry = std.enums.EnumArray(Id, *const Tool).init(.{
    .pointer = &@import("tools/pointer.zig").tool,
    .wire = &@import("tools/wire.zig").tool,
    .toggle = &@import("tools/toggle.zig").tool,
    .nand = &@import("tools/nand.zig").tool,
    .pan = &@import("tools/pan.zig").tool,
});

pub fn get(id: Id) *const Tool {
    return registry.get(id);
}
