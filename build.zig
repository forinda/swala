const std = @import("std");
/// The package manifest: its version is swala's (`swala --version`).
const zon = @import("build.zig.zon");

/// The user's docs under `docs/` (#276), checked with the README by
/// `src/readme.zig`; a new one goes here and there.
pub const docs = [_][]const u8{ "install", "using", "editing", "source-control", "language-servers", "running", "terminal", "composer", "media", "keys", "commands", "configuring", "plugins", "themes", "building", "troubleshooting" };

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
    // What `swala --info` says of the build (#317): when, from which
    // commit, and on what.
    options.addOption([]const u8, "build_date", buildDate(b));
    options.addOption([]const u8, "commit", commitOf(b));
    options.addOption([]const u8, "zui_version", refOf(zon.dependencies.z_ui.url, "v"));
    options.addOption([]const u8, "ghostty_version", refOf(zon.dependencies.ghostty.url, ""));
    options.addOption([]const u8, "tree_sitter_version", treeSitterVersion(b));

    const swala = b.addExecutable(.{
        .name = "swala",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zui", .module = zui }},
        }),
    });
    // #615: a window program on Windows: no console opened behind it from
    // Explorer. ponytail: flags print into a pipe only, not an interactive
    // console (AttachConsole is the upgrade).
    if (target.result.os.tag == .windows) swala.subsystem = .windows;
    // A grammar as a plugin ships it (#215): JSON's, renamed, as a shared
    // library, for the test that loads one.
    const test_grammar = b.addLibrary(.{ .name = "test-grammar", .linkage = .dynamic, .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }) });
    test_grammar.root_module.addCSourceFile(.{ .file = b.path("vendor/tree-sitter-json/src/parser.c"), .flags = &.{"-std=c11"} });
    test_grammar.root_module.addIncludePath(b.path("vendor/tree-sitter-json/src"));
    test_grammar.root_module.addCMacro("tree_sitter_json", "tree_sitter_testgrammar");
    options.addOptionPath("test_grammar", test_grammar.getEmittedBin());
    // The grammar probe's tests (#362): grammar functions that fault, hang
    // or are too old, and the probe's child side as a program of its own.
    const faults = b.addLibrary(.{ .name = "test-grammar-faults", .linkage = .dynamic, .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }) });
    faults.root_module.addCSourceFile(.{ .file = b.path("src/testdata/grammar/faults.c"), .flags = &.{"-std=c11"} });
    options.addOptionPath("test_grammar_faults", faults.getEmittedBin());
    const probe_host = b.addExecutable(.{ .name = "grammar-probe", .root_module = b.createModule(.{ .root_source_file = b.path("src/probe_host.zig"), .target = target, .optimize = optimize }) });
    addTreeSitter(b, probe_host.root_module, target, optimize);
    options.addOptionPath("probe_host", probe_host.getEmittedBin());
    // A fake `ssh` for the git transport's tests on every system (#464):
    // runs the remote's git service here (a shell script doesn't run on
    // Windows).
    const fake_ssh = b.addExecutable(.{ .name = "fake-ssh", .root_module = b.createModule(.{ .root_source_file = b.path("src/git/testdata/fake_ssh.zig"), .target = target, .optimize = optimize }) });
    options.addOptionPath("fake_ssh", fake_ssh.getEmittedBin());
    // A fake formatter for format.zig's tests on every system (#669).
    const fake_tool = b.addExecutable(.{ .name = "fake-tool", .root_module = b.createModule(.{ .root_source_file = b.path("src/testdata/fake_tool.zig"), .target = target, .optimize = optimize }) });
    options.addOptionPath("fake_tool", fake_tool.getEmittedBin());
    setUp(b, swala.root_module, options, target, optimize);
    // What the tests know of the build (#427): the built swala, for git
    // to run as its editor. The app's own module has none (it would
    // depend on itself).
    const no_exe = b.addOptions();
    no_exe.addOption([]const u8, "swala_exe", "");
    swala.root_module.addOptions("test_options", no_exe);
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
        .{ "vendor/nvim-treesitter/LICENSE", "nvim-treesitter.txt" },
        .{ "licenses/unicode.txt", "unicode.txt" },
        .{ "licenses/x11-keysyms.txt", "x11-keysyms.txt" },
        .{ "licenses/vscode-themes.txt", "vscode-themes.txt" },
    }) |l| b.installFile(l[0], b.fmt("share/licenses/swala/{s}", .{l[1]}));
    // The terminal's VT engine (#92) and the Unicode library it uses.
    const ghostty_dep = b.dependency("ghostty", .{ .target = target, .optimize = optimize, .simd = false, .@"vt-features" = "-kitty-graphics" });
    b.getInstallStep().dependOn(&b.addInstallFile(ghostty_dep.path("LICENSE"), "share/licenses/swala/ghostty.txt").step);
    b.getInstallStep().dependOn(&b.addInstallFile(ghostty_dep.builder.dependency("uucode", .{}).path("LICENSE.md"), "share/licenses/swala/uucode.txt").step);
    for ([_][]const u8{ "Inter-OFL.txt", "JetBrainsMono-OFL.txt" }) |f| {
        b.getInstallStep().dependOn(&b.addInstallFile(zui_dep.path(b.fmt("src/ui/font/bundled/{s}", .{f})), b.fmt("share/licenses/swala/{s}", .{f})).step);
    }

    // In the launcher and the task bar: the desktop entry and the logo
    // as the app's icon, named by its app id (main.zig's `app_id`).
    // Linux's desktops only (#615).
    if (target.result.os.tag == .linux) {
        b.installFile("assets/io.github.forinda.swala.desktop", "share/applications/io.github.forinda.swala.desktop");
        b.installFile("assets/logo.svg", "share/icons/hicolor/scalable/apps/io.github.forinda.swala.svg");
    }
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
    addVt(b, bench.root_module, target, .ReleaseFast);
    bench.root_module.addAnonymousImport("logo", .{ .root_source_file = b.path("assets/logo.svg") });
    bench.root_module.addAnonymousImport("changelog", .{ .root_source_file = b.path("CHANGELOG.md") });
    const run_bench = b.addRunArtifact(bench);
    run_bench.setCwd(b.path("."));
    run_bench.addPassthruArgs();
    b.step("bench", "Run swala's benchmarks (release build); JSON lines on stdout").dependOn(&run_bench.step);

    const test_step = b.step("test", "Run tests");
    // `-Dtest-filter=<text>`: only the tests whose names hold it.
    const test_filters = b.option([]const []const u8, "test-filter", "Run only the tests whose names hold this text") orelse &.{};
    // The tests' module: the app's, with the built swala (#427) on Linux,
    // where swala builds.
    const test_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zui", .module = zui }},
    });
    setUp(b, test_module, options, target, optimize);
    const test_options = b.addOptions();
    if (target.result.os.tag == .linux or target.result.os.tag == .windows) test_options.addOptionPath("swala_exe", swala.getEmittedBin()) else test_options.addOption([]const u8, "swala_exe", "");
    test_module.addOptions("test_options", test_options);
    const tests = b.addTest(.{ .root_module = test_module, .filters = test_filters });
    // The tests compiled, not run: for a target this machine can't run
    // (CI checks macOS this way, as its runners are scarce).
    const check = b.step("check", "Compile the tests and swala without running them");
    check.dependOn(&tests.step);
    // #615: swala itself too, for the target (the tests alone left a
    // Linux-only call in main.zig unseen on Windows).
    // zui has no window on macOS yet: there the tests alone.
    if (target.result.os.tag != .macos) check.dependOn(&swala.step);
    const run_tests = b.addRunArtifact(tests);
    // Tests make their files under .zig-cache/tmp, relative to the repo root.
    run_tests.setCwd(b.path("."));
    test_step.dependOn(&run_tests.step);
    // `swala --version` prints the version in build.zig.zon, run where it's
    // built (CI's Windows job runs the zip's swala.exe itself, #615).
    if (target.result.os.tag == .windows) {
        // #615: swala.exe built and run on Windows (CI's windows-latest).
        const version_run = b.addRunArtifact(swala);
        version_run.addArg("--version");
        version_run.expectStdOutEqual("swala " ++ zon.version ++ "\n");
        test_step.dependOn(&version_run.step);
        const unknown_run = b.addRunArtifact(swala);
        unknown_run.addArg("--nope");
        unknown_run.expectExitCode(2);
        // Its message expected, so a passing run prints nothing (#62).
        unknown_run.expectStdErrMatch("swala: unknown option --nope; swala --help lists them");
        test_step.dependOn(&unknown_run.step);
    }
    if (target.result.os.tag == .linux) {
        const version_run = b.addRunArtifact(swala);
        version_run.addArg("--version");
        version_run.expectStdOutEqual("swala " ++ zon.version ++ "\n");
        test_step.dependOn(&version_run.step);
        // `swala --help` and `-h` (#388): the usage on stdout; an unknown
        // option: what to do, on stderr, exit 2.
        for ([_][]const u8{ "--help", "-h" }) |flag| {
            const help_run = b.addRunArtifact(swala);
            help_run.clearEnvironment();
            help_run.addArg(flag);
            help_run.expectExitCode(0);
            help_run.expectStdOutMatch("usage: swala [options] [file | folder]...");
            test_step.dependOn(&help_run.step);
        }
        const unknown_run = b.addRunArtifact(swala);
        unknown_run.clearEnvironment();
        unknown_run.addArg("--nope");
        unknown_run.expectExitCode(2);
        unknown_run.expectStdErrMatch("swala: unknown option --nope; swala --help lists them");
        test_step.dependOn(&unknown_run.step);
        // After `--`, a name starting with `-` is a file, read as one
        // (there's none: exit 1, saying so).
        const dashed_run = b.addRunArtifact(swala);
        dashed_run.clearEnvironment();
        dashed_run.addArgs(&.{ "--", "-notes.md" });
        dashed_run.expectExitCode(1);
        dashed_run.expectStdErrMatch("swala: cannot read -notes.md");
        test_step.dependOn(&dashed_run.step);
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
        // `swala --wait` (#427): files only, ones that can be read; with
        // no swala running and no display, as far as its own window.
        for ([_]struct { []const []const u8, u8, []const u8 }{
            .{ &.{"--wait"}, 2, "usage: swala --wait <file>..." },
            .{ &.{ "--wait", "missing.txt" }, 1, "swala: cannot read missing.txt" },
            .{ &.{ "--wait", "src" }, 2, "swala: --wait opens files, and src is a folder" },
            .{ &.{ "--wait", "--", "build.zig" }, 1, "swala: XDG_RUNTIME_DIR is not set" },
            // #552: `--new-window` is an option, as far as its window.
            .{ &.{"--new-window"}, 1, "swala: XDG_RUNTIME_DIR is not set" },
            .{ &.{ "-n", "--", "src" }, 1, "swala: XDG_RUNTIME_DIR is not set" },
        }) |c| {
            const wait_run = b.addRunArtifact(swala);
            wait_run.setCwd(b.path("."));
            wait_run.clearEnvironment();
            wait_run.addArgs(c[0]);
            wait_run.expectExitCode(c[1]);
            wait_run.expectStdErrMatch(c[2]);
            test_step.dependOn(&wait_run.step);
        }
    }
    // `swala --plugin probe` (#362): swala itself as the grammar probe's
    // child: a grammar that works, one too old (refused); on Windows too
    // (#672), where swala is a windowed program writing to pipes.
    if (target.result.os.tag == .linux or target.result.os.tag == .windows) {
        const probe_ok = b.addRunArtifact(swala);
        probe_ok.addArgs(&.{ "--plugin", "probe" });
        probe_ok.addFileArg(test_grammar.getEmittedBin());
        probe_ok.addArg("tree_sitter_testgrammar");
        probe_ok.setStdIn(.{ .bytes = "(string) @string\x00" });
        // A static musl build loads no grammar (std's loader runs no
        // relocations: `languages.Library.loads_grammars`): refused, never
        // loaded (it crashed CI's musl run).
        if (target.result.abi.isMusl()) {
            probe_ok.expectExitCode(2);
            probe_ok.expectStdErrMatch("no grammar plugins in this build");
        } else probe_ok.expectExitCode(0);
        test_step.dependOn(&probe_ok.step);
        const probe_old = b.addRunArtifact(swala);
        probe_old.addArgs(&.{ "--plugin", "probe" });
        probe_old.addFileArg(faults.getEmittedBin());
        probe_old.addArg("tree_sitter_old");
        probe_old.setStdIn(.{ .bytes = "" });
        probe_old.expectExitCode(2);
        probe_old.expectStdErrMatch(if (target.result.abi.isMusl()) "no grammar plugins in this build" else "ABI 1");
        test_step.dependOn(&probe_old.step);
    }
    // The changelog generator's own tests (tools/release.sh runs it).
    const changelog = b.createModule(.{ .root_source_file = b.path("tools/changelog.zig"), .target = target, .optimize = optimize });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = changelog })).step);
}

/// The app's module set up: its build options, the files its tests read,
/// tree-sitter and the VT engine. The tests' module is set up alike.
fn setUp(b: *std.Build, m: *std.Build.Module, options: *std.Build.Step.Options, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) void {
    m.addOptions("build_options", options);
    // The desktop entry, for main.zig's test of it.
    m.addAnonymousImport("desktop_entry", .{ .root_source_file = b.path("assets/io.github.forinda.swala.desktop") });
    // The shipped settings, for config.zig's test that they're the defaults.
    m.addAnonymousImport("shipped_config", .{ .root_source_file = b.path("assets/config.json") });
    // The README and the docs, for readme.zig's test that they name
    // every command, setting and key binding.
    m.addAnonymousImport("readme", .{ .root_source_file = b.path("README.md") });
    inline for (docs) |name| m.addAnonymousImport("docs/" ++ name, .{ .root_source_file = b.path("docs/" ++ name ++ ".md") });
    addTreeSitter(b, m, target, optimize);
    addVt(b, m, target, optimize);
    // swala's logo, drawn on the Welcome tab.
    m.addAnonymousImport("logo", .{ .root_source_file = b.path("assets/logo.svg") });
    // The release notes (#586): What's New after an update.
    m.addAnonymousImport("changelog", .{ .root_source_file = b.path("CHANGELOG.md") });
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
/// The terminal's VT engine (#92): libghostty-vt as a Zig module, without
/// its SIMD paths (vendored C++) or Kitty graphics (image decoding), so
/// it is Zig alone over libc. `src/terminal/vt.zig` is the only file
/// that imports it.
fn addVt(b: *std.Build, m: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize) void {
    const dep = b.dependency("ghostty", .{ .target = target, .optimize = optimize, .simd = false, .@"vt-features" = "-kitty-graphics" });
    m.addImport("ghostty-vt", dep.module("ghostty-vt"));
}

fn addTreeSitter(b: *std.Build, m: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize) void {
    m.link_libc = true;
    // -fno-sanitize=function (#615): the runtime calls swala's Zig functions
    // (its allocator, the text's reader) through pointers, and clang's
    // check reads a type hash before each function that Zig never writes:
    // on Windows the bytes there tripped it (an illegal instruction in a
    // safe build). The other UB checks stay.
    const flags: []const []const u8 = &.{ "-std=c11", "-fvisibility=hidden", "-fno-sanitize=function" };
    m.addIncludePath(b.path("vendor/tree-sitter/lib/include"));
    m.addIncludePath(b.path("vendor/tree-sitter/lib/src"));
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
    }) |q| m.addAnonymousImport(q[0], .{ .root_source_file = b.path(q[1]) });
}

/// The build's date, `YYYY-MM-DD`: `SOURCE_DATE_EPOCH`'s when set (a
/// reproducible build's), else today's (UTC).
fn buildDate(b: *std.Build) []const u8 {
    const secs: u64 = if (b.graph.environ_map.get("SOURCE_DATE_EPOCH")) |e|
        std.fmt.parseInt(u64, e, 10) catch 0
    else
        @intCast(@max(0, std.Io.Clock.real.now(b.graph.io).toSeconds()));
    const day = (std.time.epoch.EpochSeconds{ .secs = secs }).getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    return b.fmt("{d:0>4}-{d:0>2}-{d:0>2}", .{ yd.year, md.month.numeric(), md.day_index + 1 });
}

/// The commit built, short; empty outside a git checkout.
fn commitOf(b: *std.Build) []const u8 {
    var code: u8 = 0;
    const out = b.runAllowFail(&.{ "git", "-C", b.root.root_dir.path orelse ".", "rev-parse", "--short", "HEAD" }, &code, .ignore) catch return "";
    return std.mem.trim(u8, out, " \n");
}

/// A dependency's `?ref=` in its URL, `prefix` taken off: its release.
fn refOf(comptime url: []const u8, comptime prefix: []const u8) []const u8 {
    const at = comptime std.mem.indexOf(u8, url, "?ref=") orelse return "";
    const rest = url[at + 5 ..];
    const end = comptime std.mem.indexOfAny(u8, rest, "#&") orelse rest.len;
    const ref = rest[0..end];
    return if (comptime std.mem.startsWith(u8, ref, prefix)) ref[prefix.len..] else ref;
}

/// The vendored tree-sitter runtime's version, from vendor/README.md's
/// row for it; empty when it can't be read.
fn treeSitterVersion(b: *std.Build) []const u8 {
    const text = b.root.root_dir.handle.readFileAlloc(b.graph.io, "vendor/README.md", b.allocator, .limited(1 << 20)) catch return "";
    const row = std.mem.indexOf(u8, text, "| `tree-sitter/` |") orelse return "";
    var cells = std.mem.splitScalar(u8, text[row..][0 .. std.mem.indexOfScalar(u8, text[row..], '\n') orelse text.len - row], '|');
    var i: usize = 0;
    while (cells.next()) |cell| : (i += 1) if (i == 4) {
        const v = std.mem.trim(u8, cell, " ");
        const end = std.mem.indexOfScalar(u8, v, ' ') orelse v.len;
        return std.mem.trimStart(u8, v[0..end], "v");
    };
    return "";
}
