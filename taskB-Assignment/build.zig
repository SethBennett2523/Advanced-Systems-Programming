//! zig build                    build everything into zig-out/bin
//! zig build test               run all unit tests
//! zig build run -- --once      run the uptime monitor
//! zig build task2_data         build + run one example
//!
//! Options:
//!   -Dcontext=source|system    assemble ct_lib/context.s (default) or link
//!                              /opt/asp/lib/libcontext.a (csctcloud)
//!   -Dsdbus=true               systemd checks over D-Bus (links libsystemd)
//!   -Dnet-tests=true           also run tests that need the internet

const std = @import("std");

const ContextLib = enum { source, system };

const examples = [_][]const u8{
    "task1_getset",
    "task1_stacks",
    "task2_fiber_class",
    "task2_getcontext_loop",
    "task2_fibers",
    "task2_data",
    "task3_yield",
    "task3_prodcons",
};

pub fn build(b: *std.Build) void {
    // The context library is x86-64 System V only.
    const target = b.standardTargetOptions(.{ .default_target = .{ .cpu_arch = .x86_64, .os_tag = .linux } });
    const optimize = b.standardOptimizeOption(.{});

    const context_lib = b.option(ContextLib, "context", "Where the context switch comes from (default: source)") orelse .source;
    const context_lib_path = b.option([]const u8, "context-lib-path", "Path to libcontext.a for -Dcontext=system") orelse "/opt/asp/lib/libcontext.a";
    const sdbus = b.option(bool, "sdbus", "Use libsystemd sd-bus for systemd checks (default: systemctl)") orelse false;
    const net_tests = b.option(bool, "net-tests", "Also run monitor tests that use the real network (default: false)") orelse false;

    // ---- fiber library -----------------------------------------------------
    const fiber_mod = b.addModule("fiber", .{
        .root_source_file = b.path("src/fiber/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    switch (context_lib) {
        .source => fiber_mod.addAssemblyFile(b.path("ct_lib/context.s")),
        .system => fiber_mod.addObjectFile(.{ .cwd_relative = context_lib_path }),
    }

    const test_step = b.step("test", "Run all unit tests");
    const examples_step = b.step("examples", "Build all Task 1-3 examples");

    const fiber_tests = b.addTest(.{ .root_module = fiber_mod });
    test_step.dependOn(&b.addRunArtifact(fiber_tests).step);

    // ---- examples (Tasks 1-3) ----------------------------------------------
    for (examples) |name| {
        const exe = b.addExecutable(.{
            .name = name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("examples/{s}.zig", .{name})),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "fiber", .module = fiber_mod }},
            }),
        });
        const install = b.addInstallArtifact(exe, .{});
        examples_step.dependOn(&install.step);
        b.getInstallStep().dependOn(&install.step);

        const run = b.addRunArtifact(exe);
        b.step(name, b.fmt("Run examples/{s}.zig", .{name})).dependOn(&run.step);
    }

    // ---- uptime monitor ----------------------------------------------------
    const opts = b.addOptions();
    opts.addOption(bool, "sdbus", sdbus);
    opts.addOption(bool, "net_tests", net_tests);

    const monitor_mod = b.createModule(.{
        .root_source_file = b.path("src/monitor/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "fiber", .module = fiber_mod }},
    });
    monitor_mod.addOptions("build_options", opts);
    if (sdbus) {
        monitor_mod.link_libc = true;
        monitor_mod.linkSystemLibrary("systemd", .{});
    }

    const uptime = b.addExecutable(.{ .name = "uptime", .root_module = monitor_mod });
    b.installArtifact(uptime);

    const run_uptime = b.addRunArtifact(uptime);
    run_uptime.setCwd(b.path("."));
    run_uptime.addPassthruArgs(); // zig build run -- --once
    b.step("run", "Run the uptime monitor").dependOn(&run_uptime.step);

    const monitor_tests = b.addTest(.{ .root_module = monitor_mod });
    test_step.dependOn(&b.addRunArtifact(monitor_tests).step);
}
