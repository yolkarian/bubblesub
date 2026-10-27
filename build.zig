const std = @import("std");
const Translator = @import("translate_c").Translator;

/// System C libraries, each translated into its own Zig module.
const CLib = struct {
    name: []const u8,
    header: []const u8,
    libs: []const []const u8,
};

const c_libs = [_]CLib{
    .{ .name = "c_gtk", .header = "src/c/gtk.h", .libs = &.{ "gtk4", "epoxy" } },
    .{ .name = "c_mpv", .header = "src/c/mpv.h", .libs = &.{"mpv"} },
    .{ .name = "c_ffms", .header = "src/c/ffms.h", .libs = &.{"ffms2"} },
    .{ .name = "c_enchant", .header = "src/c/enchant.h", .libs = &.{"enchant-2"} },
    .{ .name = "c_ass", .header = "src/c/ass.h", .libs = &.{"libass"} },
};

/// Zig modules mirror the packages of the original Python program. Each one
/// is a separate compilation root with explicit dependencies (listed in
/// dependency order) and its own `test-<name>` step.
const Mod = struct {
    name: []const u8,
    root: []const u8,
    deps: []const []const u8,
};

const mods = [_]Mod{
    .{ .name = "util", .root = "src/util/root.zig", .deps = &.{} },
    .{ .name = "ass_tags", .root = "src/ass_tags/root.zig", .deps = &.{"util"} },
    .{ .name = "fmt", .root = "src/fmt/root.zig", .deps = &.{"util"} },
    .{ .name = "cfg", .root = "src/cfg/root.zig", .deps = &.{"util"} },
    .{ .name = "media", .root = "src/media/root.zig", .deps = &.{ "util", "fmt", "c_ffms", "c_ass" } },
    .{ .name = "spell", .root = "src/spell/root.zig", .deps = &.{ "util", "ass_tags", "c_enchant" } },
    .{ .name = "api", .root = "src/api/root.zig", .deps = &.{ "util", "fmt", "ass_tags", "cfg", "media", "spell" } },
    .{ .name = "cmd", .root = "src/cmd/root.zig", .deps = &.{ "util", "fmt", "ass_tags", "cfg", "media", "spell", "api" } },
    .{ .name = "ui", .root = "src/ui/root.zig", .deps = &.{ "util", "fmt", "ass_tags", "cfg", "media", "spell", "api", "cmd", "c_gtk", "c_mpv" } },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_filter = b.option([]const u8, "test-filter", "Only run tests whose name contains this string");

    var registry: std.StringHashMapUnmanaged(*std.Build.Module) = .empty;

    const tc_dep = b.dependency("translate_c", .{});
    for (c_libs) |lib| {
        var sys: std.ArrayList(Translator.LinkSystemLib) = .empty;
        for (lib.libs) |name| sys.append(b.allocator, .{ .name = name }) catch @panic("OOM");
        const t: Translator = .init(tc_dep, .{
            .name = lib.name,
            .c_source_file = b.path(lib.header),
            .target = target,
            .optimize = optimize,
            .link_system_libs = sys.items,
        });
        registry.put(b.allocator, lib.name, t.mod) catch @panic("OOM");
    }

    const test_all = b.step("test", "Run all unit tests");
    for (mods) |spec| {
        const mod = b.createModule(.{
            .root_source_file = b.path(spec.root),
            .target = target,
            .optimize = optimize,
        });
        for (spec.deps) |dep| mod.addImport(dep, registry.get(dep) orelse
            std.debug.panic("module {s}: unknown dependency {s}", .{ spec.name, dep }));
        registry.put(b.allocator, spec.name, mod) catch @panic("OOM");

        const tests = b.addTest(.{
            .name = b.fmt("test-{s}", .{spec.name}),
            .root_module = mod,
            .filters = if (test_filter) |f| b.dupeStrings(&.{f}) else &.{},
        });
        const run = b.addRunArtifact(tests);
        const step = b.step(b.fmt("test-{s}", .{spec.name}), b.fmt("Run unit tests of the {s} module", .{spec.name}));
        step.dependOn(&run.step);
        test_all.dependOn(&run.step);
    }

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    for (mods) |spec| exe_mod.addImport(spec.name, registry.get(spec.name).?);
    const exe = b.addExecutable(.{ .name = "bubblesub", .root_module = exe_mod });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run bubblesub").dependOn(&run_cmd.step);
}
