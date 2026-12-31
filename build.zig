// build.zig - cmdbox
//   zig build                       (host, ReleaseSmall by default)
//   zig build -Dtarget=arm-linux-musleabihf -Dcpu=cortex_a7
//   zig build -Dtarget=arm-linux-musleabihf -Dcpu=cortex_a7 -Dstrip=false
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{ .default_target = .{ .abi = .musl } });
    // default to ReleaseSmall: this project's whole point is binary size
    const optimize = b.option(
        std.builtin.OptimizeMode,
        "optimize",
        "Prioritize performance, safety, or binary size (default: ReleaseSmall)",
    ) orelse .ReleaseSmall;
    const strip = b.option(bool, "strip", "Strip symbols (default: true)") orelse true;

    // no traces to print in a release build, so no tables for them (300 KB)
    const small = optimize == .ReleaseSmall;

    const exe = b.addExecutable(.{
        .name = "cmdbox",
        .linkage = .static,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .single_threaded = true,
            .link_libc = true,
            .strip = strip,
            .unwind_tables = if (small) .none else null,
            .omit_frame_pointer = if (small) true else null,
        }),
    });
    if (small) {
        exe.lto = .full;
        exe.link_function_sections = true;
        exe.link_data_sections = true;
        exe.link_gc_sections = true;
    }
    // the help texts, compressed
    const host = b.graph.host.result;
    const here = if (host.os.tag == .linux) b.resolveTargetQuery(.{ .cpu_arch = host.cpu.arch, .os_tag = .linux, .abi = .musl }) else b.graph.host;
    const pack = b.addRunArtifact(b.addExecutable(.{
        .name = "pack",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/texts/pack.zig"), .target = here }),
    }));
    exe.root_module.addAnonymousImport("texts", .{ .root_source_file = pack.addOutputFileArg("texts") });
    var dir = b.build_root.handle.openDir(b.graph.io, "src/texts", .{ .iterate = true }) catch @panic("src/texts");
    var it = dir.iterate();
    var names: std.ArrayList([]const u8) = .empty;
    while (it.next(b.graph.io) catch @panic("src/texts")) |f| {
        if (!std.mem.eql(u8, f.name, "pack.zig")) names.append(b.allocator, b.dupe(f.name)) catch @panic("oom");
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    for (names.items) |name| pack.addFileArg(b.path(b.pathJoin(&.{ "src/texts", name })));

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run cmdbox");
    run_step.dependOn(&run_cmd.step);
}
