//! Code shared between the server and the WASM client.
pub const protocol = @import("protocol.zig");

test {
    _ = protocol;
}
