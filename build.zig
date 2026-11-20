const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Code shared by server and client (wire protocol).
    const shared_src = b.path("src/shared/root.zig");

    // ---- client: Zig -> WASM, embedded into the server binary ----
    const wasm_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
    const client = b.addExecutable(.{
        .name = "client",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/client/main.zig"),
            .target = wasm_target,
            .optimize = clientOptimize(b, optimize),
            .strip = true,
            .imports = &.{.{ .name = "shared", .module = b.createModule(.{
                .root_source_file = shared_src,
                .target = wasm_target,
            }) }},
        }),
    });
    client.entry = .disabled;
    client.rdynamic = true;

    // ---- server ----
    const server_mod = b.createModule(.{
        .root_source_file = b.path("src/server/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "shared", .module = b.createModule(.{
            .root_source_file = shared_src,
            .target = target,
        }) }},
    });
    server_mod.addAnonymousImport("client.wasm", .{ .root_source_file = client.getEmittedBin() });
    server_mod.addAnonymousImport("index.html", .{ .root_source_file = b.path("web/index.html") });
    server_mod.addAnonymousImport("main.js", .{ .root_source_file = b.path("web/main.js") });

    const server = b.addExecutable(.{ .name = "canvas-server", .root_module = server_mod });
    b.installArtifact(server);

    const run_cmd = b.addRunArtifact(server);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run the canvas server").dependOn(&run_cmd.step);

    // ---- tests (native) ----
    const test_step = b.step("test", "Run tests");
    for ([_][]const u8{ "src/shared/root.zig", "src/client/Camera.zig", "src/client/grid.zig", "src/client/gpu.zig", "src/client/circuit.zig", "src/client/gate.zig", "src/client/challenge.zig", "src/client/selection.zig", "src/client/blueprint.zig", "src/client/frame.zig", "src/client/clipboard.zig", "src/client/playback.zig", "src/client/custom.zig", "src/client/history.zig", "src/client/bindings.zig", "src/client/presence.zig", "src/client/pinwire.zig" }) |path| {
        const t = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "shared", .module = b.createModule(.{
                .root_source_file = shared_src,
                .target = target,
            }) }},
        }) });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }
    // Server tests (persistence, room validation).
    const server_tests = b.addTest(.{ .root_module = server_mod });
    test_step.dependOn(&b.addRunArtifact(server_tests).step);
}

/// Debug builds keep the wasm client in .debug so local iteration is not an
/// optimizing pipeline. Anything else ships .fast for frame time. .safe is
/// only when -Dwasm-safe is set.
fn clientOptimize(b: *std.Build, optimize: std.builtin.OptimizeMode) std.builtin.OptimizeMode {
    const wasm_safe = b.option(bool, "wasm-safe", "Build the wasm client in .safe (safety checks, optimized)") orelse false;
    if (wasm_safe) return .safe;
    if (optimize == .debug) return .debug;
    return .fast;
}
