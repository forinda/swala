const std = @import("std");
/// The package manifest: its version is swala's (`swala --version`).
const zon = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // zui, the UI kit swala is built on (forinda/z-ui), as a package:
    // build.zig.zon says where from.
    const zui_dep = b.dependency("z_ui", .{ .target = target, .optimize = optimize });
    const zui = zui_dep.module("zui");

    // Opt-in: swala starts zui's debug server (a Unix socket for tests and
    // agents). Never on by default.
    const options = b.addOptions();
    options.addOption([]const u8, "version", zon.version);
    options.addOption(bool, "debug_server", b.option(bool, "debug-server", "swala listens for debug requests (screenshot, tree, input) on a Unix socket") orelse false);

    const swala = b.addExecutable(.{
        .name = "swala",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zui", .module = zui }},
        }),
    });
    swala.root_module.addOptions("build_options", options);
    // The desktop entry, for main.zig's test of it.
    swala.root_module.addAnonymousImport("desktop_entry", .{ .root_source_file = b.path("assets/io.github.forinda.swala.desktop") });
    // The shipped settings, for config.zig's test that they're the defaults.
    swala.root_module.addAnonymousImport("shipped_config", .{ .root_source_file = b.path("assets/config.json") });
    // The README, for readme.zig's test that it names every command,
    // setting and key binding.
    swala.root_module.addAnonymousImport("readme", .{ .root_source_file = b.path("README.md") });
    addTreeSitter(b, swala.root_module, target, optimize);
    // swala's logo, drawn on the Welcome tab.
    swala.root_module.addAnonymousImport("logo", .{ .root_source_file = b.path("assets/logo.svg") });
    b.installArtifact(swala);
    // The licenses of what's in the binary besides swala's own, beside it
    // in share/licenses/swala/ (the release archives carry the prefix):
    // vendor/'s code and queries, the Unicode and X11 data in zui's and
    // swala's tables (licenses/), and the fonts zui embeds.
    for ([_][2][]const u8{
        .{ "vendor/tree-sitter/LICENSE", "tree-sitter.txt" },
        .{ "vendor/tree-sitter/lib/src/unicode/LICENSE", "tree-sitter-icu.txt" },
        .{ "vendor/tree-sitter-json/LICENSE", "tree-sitter-json.txt" },
        .{ "vendor/tree-sitter-zig/LICENSE", "tree-sitter-zig.txt" },
        .{ "vendor/tree-sitter-markdown/LICENSE", "tree-sitter-markdown.txt" },
        .{ "vendor/tree-sitter-html/LICENSE", "tree-sitter-html.txt" },
        .{ "vendor/tree-sitter-css/LICENSE", "tree-sitter-css.txt" },
        .{ "vendor/tree-sitter-javascript/LICENSE", "tree-sitter-javascript.txt" },
        .{ "vendor/tree-sitter-typescript/LICENSE", "tree-sitter-typescript.txt" },
        .{ "vendor/tree-sitter-python/LICENSE", "tree-sitter-python.txt" },
        .{ "vendor/tree-sitter-bash/LICENSE", "tree-sitter-bash.txt" },
        .{ "vendor/nvim-treesitter/LICENSE", "nvim-treesitter.txt" },
        .{ "licenses/unicode.txt", "unicode.txt" },
        .{ "licenses/x11-keysyms.txt", "x11-keysyms.txt" },
    }) |l| b.installFile(l[0], b.fmt("share/licenses/swala/{s}", .{l[1]}));
    for ([_][]const u8{ "Inter-OFL.txt", "JetBrainsMono-OFL.txt" }) |f| {
        b.getInstallStep().dependOn(&b.addInstallFile(zui_dep.path(b.fmt("src/ui/font/bundled/{s}", .{f})), b.fmt("share/licenses/swala/{s}", .{f})).step);
    }

    // In the launcher and the task bar: the desktop entry and the logo
    // as the app's icon, named by its app id (main.zig's `app_id`).
    b.installFile("assets/io.github.forinda.swala.desktop", "share/applications/io.github.forinda.swala.desktop");
    b.installFile("assets/logo.svg", "share/icons/hicolor/scalable/apps/io.github.forinda.swala.svg");
    // The shipped settings layer (layers.zig): every setting at its default.
    b.installFile("assets/config.json", "share/swala/config.json");

    const run = b.addRunArtifact(swala);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run swala").dependOn(&run.step);

    // bench: swala's benchmarks (src/bench/), always a release build,
    // whatever -Doptimize says (zui too): numbers from debug builds mislead.
    const bench_zui = b.dependency("z_ui", .{ .target = target, .optimize = .ReleaseFast }).module("zui");
    const bench = b.addExecutable(.{
        .name = "bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench_main.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{.{ .name = "zui", .module = bench_zui }},
        }),
    });
    bench.root_module.addOptions("build_options", options);
    addTreeSitter(b, bench.root_module, target, .ReleaseFast);
    bench.root_module.addAnonymousImport("logo", .{ .root_source_file = b.path("assets/logo.svg") });
    const run_bench = b.addRunArtifact(bench);
    run_bench.setCwd(b.path("."));
    run_bench.addPassthruArgs();
    b.step("bench", "Run swala's benchmarks (release build); JSON lines on stdout").dependOn(&run_bench.step);

    const test_step = b.step("test", "Run tests");
    // `-Dtest-filter=<text>`: only the tests whose names hold it.
    const test_filters = b.option([]const []const u8, "test-filter", "Run only the tests whose names hold this text") orelse &.{};
    const tests = b.addTest(.{ .root_module = swala.root_module, .filters = test_filters });
    // The tests compiled, not run: for a target this machine can't run
    // (CI checks macOS this way, as its runners are scarce).
    b.step("check", "Compile the tests without running them").dependOn(&tests.step);
    const run_tests = b.addRunArtifact(tests);
    // Tests make their files under .zig-cache/tmp, relative to the repo root.
    run_tests.setCwd(b.path("."));
    test_step.dependOn(&run_tests.step);
    // `swala --version` prints the version in build.zig.zon. Linux only:
    // swala opens its window through zui, which has a window there only
    // (until zui v1.0), so the app builds for Linux only.
    if (target.result.os.tag == .linux) {
        const version_run = b.addRunArtifact(swala);
        version_run.addArg("--version");
        version_run.expectStdOutEqual("swala " ++ zon.version ++ "\n");
        test_step.dependOn(&version_run.step);
        // Several files (a launcher's `Exec=swala %F`) are taken, the
        // first opened: with no display, swala gets as far as the window
        // (exit 1), not the usage (exit 2)...
        const files_run = b.addRunArtifact(swala);
        files_run.setCwd(b.path("."));
        files_run.clearEnvironment();
        files_run.addArgs(&.{ "build.zig", "build.zig.zon" });
        files_run.expectExitCode(1);
        // ...where it says, on stderr, what's missing.
        files_run.expectStdErrMatch("swala: XDG_RUNTIME_DIR is not set");
        test_step.dependOn(&files_run.step);
        // No file (a launcher with nothing chosen): an untitled
        // document, so it too gets as far as the window.
        const bare_run = b.addRunArtifact(swala);
        bare_run.clearEnvironment();
        bare_run.expectExitCode(1);
        bare_run.expectStdErrMatch("swala: XDG_RUNTIME_DIR is not set");
        test_step.dependOn(&bare_run.step);
    }
    // The changelog generator's own tests (tools/release.sh runs it).
    const changelog = b.createModule(.{ .root_source_file = b.path("tools/changelog.zig"), .target = target, .optimize = optimize });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = changelog })).step);
}

/// tree-sitter (vendor/tree-sitter, MIT): swala's one third-party
/// dependency (forinda/z-ui#251). The runtime is its amalgamation
/// `lib.c`, wasm off; grammars are their generated `parser.c`. Its C API
/// comes in as the `tree_sitter_c` module.
/// With libc, swala is linked against the system's libc (on Linux,
/// glibc, dynamically: no longer a static binary), release builds'
/// `init.gpa` is malloc, and zui, compiled into swala, sees
/// `builtin.link_libc` true. zui calls the kernel directly, so that
/// changes nothing in it.
fn addTreeSitter(b: *std.Build, m: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize) void {
    m.link_libc = true;
    const flags: []const []const u8 = &.{ "-std=c11", "-fvisibility=hidden" };
    m.addIncludePath(b.path("vendor/tree-sitter/lib/include"));
    m.addIncludePath(b.path("vendor/tree-sitter/lib/src"));
    // TypeScript's and TSX's scanners share `common/scanner.h`, which
    // finds `tree_sitter/parser.h` on the include path (the two grammars'
    // copies are the same file). Other grammars find their own first.
    m.addIncludePath(b.path("vendor/tree-sitter-typescript/typescript/src"));
    // As upstream's build.zig: the POSIX and BSD declarations it uses
    // (le16toh, fdopen).
    m.addCMacro("_POSIX_C_SOURCE", "200112L");
    m.addCMacro("_DEFAULT_SOURCE", "");
    m.addCMacro("_BSD_SOURCE", "");
    m.addCMacro("_DARWIN_C_SOURCE", "");
    m.addCSourceFile(.{ .file = b.path("vendor/tree-sitter/lib/src/lib.c"), .flags = flags });
    for ([_][]const u8{
        "vendor/tree-sitter-json/src/parser.c",
        "vendor/tree-sitter-zig/src/parser.c",
        "vendor/tree-sitter-markdown/tree-sitter-markdown/src/parser.c",
        "vendor/tree-sitter-markdown/tree-sitter-markdown/src/scanner.c",
        "vendor/tree-sitter-markdown/tree-sitter-markdown-inline/src/parser.c",
        "vendor/tree-sitter-markdown/tree-sitter-markdown-inline/src/scanner.c",
        "vendor/tree-sitter-html/src/parser.c",
        "vendor/tree-sitter-html/src/scanner.c",
        "vendor/tree-sitter-css/src/parser.c",
        "vendor/tree-sitter-css/src/scanner.c",
        "vendor/tree-sitter-javascript/src/parser.c",
        "vendor/tree-sitter-javascript/src/scanner.c",
        "vendor/tree-sitter-typescript/typescript/src/parser.c",
        "vendor/tree-sitter-typescript/typescript/src/scanner.c",
        "vendor/tree-sitter-typescript/tsx/src/parser.c",
        "vendor/tree-sitter-typescript/tsx/src/scanner.c",
        "vendor/tree-sitter-python/src/parser.c",
        "vendor/tree-sitter-python/src/scanner.c",
        "vendor/tree-sitter-bash/src/parser.c",
        "vendor/tree-sitter-bash/src/scanner.c",
    }) |grammar|
        m.addCSourceFile(.{ .file = b.path(grammar), .flags = flags });
    const api = b.addTranslateC(.{
        .root_source_file = b.path("vendor/tree-sitter/lib/include/tree_sitter/api.h"),
        .target = target,
        .optimize = optimize,
    });
    m.addImport("tree_sitter_c", api.createModule());
    // Queries, by name: "<grammar>_<query>".
    for ([_][2][]const u8{
        .{ "json_highlights", "vendor/tree-sitter-json/queries/highlights.scm" },
        .{ "zig_highlights", "vendor/tree-sitter-zig/queries/highlights.scm" },
        .{ "zig_injections", "vendor/tree-sitter-zig/queries/injections.scm" },
        .{ "markdown_highlights", "vendor/tree-sitter-markdown/tree-sitter-markdown/queries/highlights.scm" },
        .{ "markdown_injections", "vendor/tree-sitter-markdown/tree-sitter-markdown/queries/injections.scm" },
        .{ "markdown_inline_highlights", "vendor/tree-sitter-markdown/tree-sitter-markdown-inline/queries/highlights.scm" },
        .{ "markdown_inline_injections", "vendor/tree-sitter-markdown/tree-sitter-markdown-inline/queries/injections.scm" },
        .{ "html_highlights", "vendor/tree-sitter-html/queries/highlights.scm" },
        .{ "html_injections", "vendor/tree-sitter-html/queries/injections.scm" },
        .{ "css_highlights", "vendor/tree-sitter-css/queries/highlights.scm" },
        .{ "javascript_highlights", "vendor/tree-sitter-javascript/queries/highlights.scm" },
        .{ "javascript_highlights_jsx", "vendor/tree-sitter-javascript/queries/highlights-jsx.scm" },
        .{ "javascript_highlights_params", "vendor/tree-sitter-javascript/queries/highlights-params.scm" },
        .{ "javascript_injections", "vendor/tree-sitter-javascript/queries/injections.scm" },
        .{ "typescript_highlights", "vendor/tree-sitter-typescript/queries/highlights.scm" },
        .{ "python_highlights", "vendor/tree-sitter-python/queries/highlights.scm" },
        .{ "bash_highlights", "vendor/tree-sitter-bash/queries/highlights.scm" },
    }) |q| m.addAnonymousImport(q[0], .{ .root_source_file = b.path(q[1]) });
}
