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
    // the help texts and the functions for zsh, compressed
    const host = b.graph.host.result;
    const here = if (host.os.tag == .linux) b.resolveTargetQuery(.{ .cpu_arch = host.cpu.arch, .os_tag = .linux, .abi = .musl }) else b.graph.host;
    const packer = b.addExecutable(.{
        .name = "pack",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/texts/pack.zig"), .target = here }),
    });
    packedDir(b, exe, packer, "texts", &.{});
    packedDir(b, exe, packer, "zfunc", &.{"-c"});

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run cmdbox");
    run_step.dependOn(&run_cmd.step);
}

/// The files of src/NAME as one compressed file, which the program embeds as NAME.
fn packedDir(b: *std.Build, exe: *std.Build.Step.Compile, packer: *std.Build.Step.Compile, name: []const u8, options: []const []const u8) void {
    const pack = b.addRunArtifact(packer);
    pack.addArgs(options);
    exe.root_module.addAnonymousImport(name, .{ .root_source_file = pack.addOutputFileArg(name) });
    const path = b.pathJoin(&.{ "src", name });
    var dir = b.build_root.handle.openDir(b.graph.io, path, .{ .iterate = true }) catch @panic("no such directory in src");
    var it = dir.iterate();
    var names: std.ArrayList([]const u8) = .empty;
    while (it.next(b.graph.io) catch @panic("cannot read a directory in src")) |f| {
        if (!std.mem.eql(u8, f.name, "pack.zig")) names.append(b.allocator, b.dupe(f.name)) catch @panic("oom");
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    for (names.items) |f| pack.addFileArg(b.path(b.pathJoin(&.{ path, f })));
}
