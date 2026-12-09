const std = @import("std");
const Translator = @import("translate_c").Translator;
const zon = @import("build.zig.zon");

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
    .{ .name = "c_glib", .header = "src/c/glib.h", .libs = &.{"glib-2.0"} },
    .{ .name = "c_pcre2", .header = "src/c/pcre2.h", .libs = &.{"libpcre2-8"} },
    .{ .name = "c_yaml", .header = "src/c/yaml.h", .libs = &.{"yaml-0.1"} },
    .{ .name = "c_sndfile", .header = "src/c/sndfile.h", .libs = &.{"sndfile"} },
    .{ .name = "c_swscale", .header = "src/c/swscale.h", .libs = &.{ "libswscale", "libavutil" } },
};

/// Zig packages from `build.zig.zon`, registered under the module name the
/// sources import.
const ZigPackage = struct {
    name: []const u8,
    dependency: []const u8,
    module: []const u8,
};

const zig_packages = [_]ZigPackage{
    .{ .name = "zigimg", .dependency = "zigimg", .module = "zigimg" },
    .{ .name = "z2d", .dependency = "z2d", .module = "z2d" },
    .{ .name = "num", .dependency = "num", .module = "num" },
    .{ .name = "msgpack", .dependency = "zig_msgpack", .module = "msgpack" },
    .{ .name = "clap", .dependency = "clap", .module = "clap" },
};

/// Zig modules mirror the packages of the original Python program. Each one
/// is a separate compilation root with explicit dependencies (listed in
/// dependency order) and its own `test-<name>` step.
const Mod = struct {
    name: []const u8,
    root: []const u8,
    deps: []const []const u8,
    /// Whether to create the generic `test-<name>` step. The plugin module has
    /// a hand-written step instead: its tests need the example and C plugins
    /// compiled and their paths passed in as build options.
    test_step: bool = true,
};

const mods = [_]Mod{
    .{ .name = "util", .root = "src/util/root.zig", .deps = &.{ "c_glib", "c_pcre2" } },
    // The CLI's wire contract; pure Zig, shared with the static client.
    .{ .name = "protocol", .root = "src/protocol/root.zig", .deps = &.{} },
    .{ .name = "ass_tags", .root = "src/ass_tags/root.zig", .deps = &.{"util"} },
    .{ .name = "fmt", .root = "src/fmt/root.zig", .deps = &.{ "util", "c_sndfile" } },
    .{ .name = "cfg", .root = "src/cfg/root.zig", .deps = &.{ "util", "c_yaml" } },
    .{ .name = "media", .root = "src/media/root.zig", .deps = &.{ "util", "fmt", "c_ffms", "c_ass", "c_swscale", "zigimg", "z2d", "num" } },
    .{ .name = "spell", .root = "src/spell/root.zig", .deps = &.{ "util", "ass_tags", "c_enchant" } },
    .{ .name = "api", .root = "src/api/root.zig", .deps = &.{ "util", "fmt", "ass_tags", "cfg", "media", "spell", "z2d" } },
    .{ .name = "cmd", .root = "src/cmd/root.zig", .deps = &.{ "util", "fmt", "ass_tags", "cfg", "media", "spell", "api" } },
    .{ .name = "plugin", .root = "src/plugin/root.zig", .deps = &.{ "util", "fmt", "cfg", "api", "cmd" }, .test_step = false },
    .{ .name = "control", .root = "src/control/root.zig", .deps = &.{ "util", "fmt", "ass_tags", "cfg", "media", "spell", "api", "cmd", "protocol", "c_glib" } },
    .{ .name = "ui", .root = "src/ui/root.zig", .deps = &.{ "util", "fmt", "ass_tags", "cfg", "media", "spell", "api", "cmd", "plugin", "c_gtk", "c_mpv", "msgpack" } },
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
    for (zig_packages) |pkg| {
        const dep = b.dependency(pkg.dependency, .{ .target = target, .optimize = optimize });
        registry.put(b.allocator, pkg.name, dep.module(pkg.module)) catch @panic("OOM");
    }

    // `build_info.version`: reported by `bubblesub-cli version` and the
    // session records.
    const build_info = b.addOptions();
    build_info.addOption([]const u8, "version", zon.version);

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
        // The macOS glue (`src/ui/macos.zig`) talks to AppKit through
        // CoreFoundation and the Objective-C runtime.
        if (std.mem.eql(u8, spec.name, "ui") and target.result.os.tag == .macos) {
            mod.linkFramework("CoreFoundation", .{});
            mod.linkSystemLibrary("objc", .{ .use_pkg_config = .no });
        }

        if (!spec.test_step) continue;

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

    // Plugins: the module's tests load real shared libraries, so the example
    // plugin (`examples/plugin`) and the C test plugins are built here and
    // their paths are handed to the test through build options. The test
    // module is separate from the `plugin` module the executable uses, so the
    // generated options file does not leak into the application build.
    {
        const test_mod = b.createModule(.{
            .root_source_file = b.path("src/plugin/root.zig"),
            .target = target,
            .optimize = optimize,
        });
        for ([_][]const u8{ "util", "fmt", "cfg", "api", "cmd" }) |dep| {
            test_mod.addImport(dep, registry.get(dep).?);
        }

        const plugin_tests = b.addTest(.{
            .name = "test-plugin",
            .root_module = test_mod,
            .filters = if (test_filter) |f| b.dupeStrings(&.{f}) else &.{},
        });

        const abi_mod = b.createModule(.{
            .root_source_file = b.path("src/plugin/abi.zig"),
            .target = target,
            .optimize = optimize,
        });
        const example_mod = b.createModule(.{
            .root_source_file = b.path("examples/plugin/src/plugin.zig"),
            .target = target,
            .optimize = optimize,
        });
        example_mod.addImport("bubblesub_plugin", abi_mod);
        const example = b.addLibrary(.{
            .name = "sub_swap",
            .root_module = example_mod,
            .linkage = .dynamic,
        });

        const CPlugin = struct { name: []const u8, source: []const u8 };
        const c_plugins = [_]CPlugin{
            .{ .name = "c_plugin", .source = "src/plugin/testdata/c_plugin.c" },
            .{ .name = "bad_version", .source = "src/plugin/testdata/bad_version.c" },
            .{ .name = "bad_init", .source = "src/plugin/testdata/bad_init.c" },
            .{ .name = "bad_command", .source = "src/plugin/testdata/bad_command.c" },
            .{ .name = "no_init", .source = "src/plugin/testdata/no_init.c" },
        };

        const options = b.addOptions();
        options.addOptionPath("example_plugin", example.getEmittedBin());
        inline for (c_plugins) |spec| {
            const c_mod = b.createModule(.{
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            });
            c_mod.addCSourceFile(.{ .file = b.path(spec.source), .flags = &.{} });
            c_mod.addIncludePath(b.path("src/plugin"));
            const artifact = b.addLibrary(.{
                .name = spec.name,
                .root_module = c_mod,
                .linkage = .dynamic,
            });
            options.addOptionPath(spec.name, artifact.getEmittedBin());
        }

        plugin_tests.root_module.addOptions("plugin_test_options", options);

        const run = b.addRunArtifact(plugin_tests);
        const step = b.step("test-plugin", "Run the plugin host tests (loads the example and C plugins)");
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
    exe_mod.addImport("clap", registry.get("clap").?);
    exe_mod.addOptions("build_info", build_info);
    const exe = b.addExecutable(.{ .name = "bubblesub", .root_module = exe_mod });
    b.installArtifact(exe);

    // `src/main.zig`'s own tests (command-line parsing).
    const main_tests = b.addTest(.{
        .name = "test-main",
        .root_module = exe_mod,
        .filters = if (test_filter) |f| b.dupeStrings(&.{f}) else &.{},
    });
    const run_main_tests = b.addRunArtifact(main_tests);
    b.step("test-main", "Run the tests of the program entry point").dependOn(&run_main_tests.step);
    test_all.dependOn(&run_main_tests.step);

    // `bubblesub-cli`: a static client without libc. Its offline help comes
    // from a manifest of the built-in commands generated at build time,
    // together with the agent skill.
    const gen_mod = b.createModule(.{
        .root_source_file = b.path("src/cli/gen.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    for (mods) |spec| gen_mod.addImport(spec.name, registry.get(spec.name).?);
    gen_mod.addOptions("build_info", build_info);
    const gen_exe = b.addExecutable(.{ .name = "gen_cli", .root_module = gen_mod });
    const gen_run = b.addRunArtifact(gen_exe);
    const manifest_json = gen_run.addOutputFileArg("manifest.json");
    const skill_md = gen_run.addOutputFileArg("SKILL.md");
    const cli_data_files = b.addWriteFiles();
    _ = cli_data_files.addCopyFile(manifest_json, "manifest.json");
    _ = cli_data_files.addCopyFile(skill_md, "SKILL.md");
    const cli_data_root = cli_data_files.add("cli_data.zig",
        \\pub const manifest = @embedFile("manifest.json");
        \\pub const skill = @embedFile("SKILL.md");
        \\
    );
    const cli_mod = b.createModule(.{
        .root_source_file = b.path("src/cli/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    cli_mod.addImport("protocol", registry.get("protocol").?);
    cli_mod.addImport("cli_data", b.createModule(.{ .root_source_file = cli_data_root }));
    cli_mod.addOptions("build_info", build_info);
    const cli_exe = b.addExecutable(.{ .name = "bubblesub-cli", .root_module = cli_mod });
    b.installArtifact(cli_exe);

    const cli_tests = b.addTest(.{
        .name = "test-cli",
        .root_module = cli_mod,
        .filters = if (test_filter) |f| b.dupeStrings(&.{f}) else &.{},
    });
    const run_cli_tests = b.addRunArtifact(cli_tests);
    b.step("test-cli", "Run the tests of bubblesub-cli").dependOn(&run_cli_tests.step);
    test_all.dependOn(&run_cli_tests.step);

    // The committed skill: `zig build skill` regenerates it, `zig build test`
    // fails while it is stale.
    const skill_path = "docs/skill/bubblesub-cli/SKILL.md";
    const skill_install = b.addUpdateSourceFiles();
    skill_install.addCopyFileToSource(skill_md, skill_path);
    b.step("skill", "Regenerate " ++ skill_path ++ " from the commands").dependOn(&skill_install.step);
    const skill_check = b.addRunArtifact(gen_exe);
    skill_check.addArg("--check");
    skill_check.addFileArg(b.path(skill_path));
    test_all.dependOn(&skill_check.step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run bubblesub").dependOn(&run_cmd.step);

    // Documentation: `src/doc_main.zig` renders `docs/doc.md` from the
    // built-in hotkeys and `cmd.all` (port of `scripts/generate_documentation`).
    // The generator writes a build-cache file which is then copied back into
    // the source tree, so `zig build docs` updates the committed file in place
    // and leaves it untouched when it is already current.
    const docs_mod = b.createModule(.{
        .root_source_file = b.path("src/doc_main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    for (mods) |spec| docs_mod.addImport(spec.name, registry.get(spec.name).?);
    const docs_exe = b.addExecutable(.{ .name = "gen_docs", .root_module = docs_mod });
    const docs_run = b.addRunArtifact(docs_exe);
    const docs_out = docs_run.addOutputFileArg("doc.md");
    const docs_install = b.addUpdateSourceFiles();
    docs_install.addCopyFileToSource(docs_out, "docs/doc.md");
    b.step("docs", "Regenerate docs/doc.md from the hotkeys and commands")
        .dependOn(&docs_install.step);
}
