//! Build script of the example bubblesub plugin.
//!
//! A bubblesub plugin is an ordinary shared library exporting
//! `bubblesub_plugin_init`; the only thing a plugin build needs is the ABI
//! description (`bubblesub_plugin.h` for C/C++, `abi.zig` for Zig).
//!
//! From this directory:
//!
//!     zig build                       # -> zig-out/lib/libsub_swap.so (.dylib on macOS)
//!     zig build -Dabi-root=../..      # when the bubblesub sources are here
//!
//! `-Dabi-root` points at the directory containing `src/plugin/abi.zig`
//! (the bubblesub source tree); it defaults to `../..`, which is right for a
//! plugin living inside the bubblesub checkout. Then install the library into
//! `$XDG_CONFIG_HOME/bubblesub/scripts/` (see README.md) and run either
//! `reload-cmds` or restart the editor.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const abi_root = b.option(
        []const u8,
        "abi-root",
        "bubblesub source tree containing src/plugin/abi.zig",
    ) orelse "../..";

    // The ABI module is a single dependency-free file, so it is imported
    // straight from the bubblesub tree as a private module. Only the plugin
    // needs it; the ABI's own tests run in the bubblesub build (`test-plugin`).
    const abi_mod = b.createModule(.{
        .root_source_file = b.path(b.pathJoin(&.{ abi_root, "src/plugin/abi.zig" })),
        .target = target,
        .optimize = optimize,
    });

    const lib_mod = b.createModule(.{
        .root_source_file = b.path("src/plugin.zig"),
        .target = target,
        .optimize = optimize,
    });
    lib_mod.addImport("bubblesub_plugin", abi_mod);

    const lib = b.addLibrary(.{
        .name = "sub_swap",
        .root_module = lib_mod,
        .linkage = .dynamic,
    });
    b.installArtifact(lib);
    b.installFile("README.md", "README.md");
}
