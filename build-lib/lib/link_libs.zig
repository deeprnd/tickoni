//! Library-link helpers for Tickoni build steps: the Firedancer archives and
//! system libraries an executable or test links, per OS, and the static shim
//! libraries built from src/tickoni/c_abi/shim.
const std = @import("std");
const shims = @import("shims.zig");

pub fn buildPath(b: *std.Build, path: []const u8) std.Build.LazyPath {
    return if (std.fs.path.isAbsolute(path)) b.graph.cwdRelativePath(path) else b.path(path);
}

fn containsLibrary(libs: []const []const u8, name: []const u8) bool {
    for (libs) |lib| {
        if (std.mem.eql(u8, lib, name)) return true;
    }
    return false;
}

/// Link the Firedancer system libraries (crypto, stdc++, and the
/// given FD archive list). Windows and ARM64 Linux use explicit archive paths to
/// preserve link order and avoid pkg-config.BAT probing.
pub fn addTickoniSystemLibraries(b: *std.Build, step: *std.Build.Step.Compile, fd_lib_dir: []const u8, libs: []const []const u8) void {
    // b.path() rejects absolute paths. Use cwdRelativePath()
    // when the path is absolute so it resolves correctly.
    const fd_lib = buildPath(b, fd_lib_dir);
    step.root_module.addLibraryPath(fd_lib);
    const os_tag = step.root_module.resolved_target.?.result.os.tag;
    const cpu_arch = step.root_module.resolved_target.?.result.cpu.arch;

    // Windows setup builds OpenSSL into build/opt/lib as a COFF archive. Link
    // that concrete archive rather than asking Zig to discover a system
    // `crypto` library through pkg-config.BAT or fd_lib_dir.
    if (os_tag == .windows) {
        step.root_module.addObjectFile(.{ .cwd_relative = "build/opt/lib/libcrypto.a" });
    } else {
        // OpenSSL: link libcrypto; include path is handled by system defaults.
        step.root_module.linkSystemLibrary("crypto", .{});
    }

    if (os_tag == .windows) {
        // Windows: use explicit archive paths. Avoids pkg-config.BAT probing
        // and preserves link order.
        for (libs) |lib| {
            step.root_module.addObjectFile(.{ .cwd_relative = b.fmt("{s}/lib{s}.a", .{ fd_lib_dir, lib }) });
        }
        if (containsLibrary(libs, "fd_waltz")) {
            step.root_module.linkSystemLibrary("ws2_32", .{ .use_pkg_config = .no });
        }
        linkTickoniWindowsUuid(b, step, fd_lib_dir);
        step.root_module.link_libcpp = true;
    } else if (os_tag == .linux and cpu_arch == .aarch64) {
        // ARM64 Linux: use explicit archive paths to preserve link order with
        // ld.lld — fd_sandbox_* symbols from libfd_util.a must resolve after
        // the shim wrappers in sandbox.c reference them.
        for (libs) |lib| {
            step.root_module.addObjectFile(.{ .cwd_relative = b.fmt("{s}/lib{s}.a", .{ fd_lib_dir, lib }) });
        }
        step.root_module.link_libcpp = true;
    } else {
        // x86_64 Linux: link explicit .a archives because only static libraries
        // are built in build/fd-tickoni-fd/lib/; linkSystemLibrary would search
        // for .so files which don't exist.
        for (libs) |lib| {
            step.root_module.addObjectFile(.{ .cwd_relative = b.fmt("{s}/lib{s}.a", .{ fd_lib_dir, lib }) });
        }
        step.root_module.link_libcpp = true;
    }
}

/// Windows FD archives carry a libuuid.a default-library reference, and
/// nothing calls a libuuid symbol. The FD build writes an empty libuuid.a
/// (contrib/build/strategies/windows.py, create_empty_libuuid); add it
/// explicitly for every Windows link, and add the lib dir to the search path
/// so lld can resolve the bare `libuuid.a` default-lib reference.
pub fn linkTickoniWindowsUuid(b: *std.Build, step: *std.Build.Step.Compile, fd_lib_dir: []const u8) void {
    if (step.root_module.resolved_target.?.result.os.tag != .windows) return;
    step.root_module.addLibraryPath(buildPath(b, fd_lib_dir));
    step.root_module.addObjectFile(.{ .cwd_relative = b.fmt("{s}/libuuid.a", .{fd_lib_dir}) });
}

/// Create a static shim library from the given C source files.
pub fn addTickoniShimLibrary(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    name: []const u8,
    files: []const []const u8,
) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addIncludePath(b.path("src"));
    // Windows workspace shims include Firedancer headers by basename
    // (fd_shmem.h and fd_wksp.h). Keep those headers resolvable for the
    // supervisor shim module just as the relative Linux includes are.
    mod.addIncludePath(b.path("src/util/shmem"));
    mod.addIncludePath(b.path("src/util/wksp"));
    mod.addCSourceFiles(.{
        .files = files,
        .flags = shims.shimCFlagsFor(target.result),
    });
    if (target.result.os.tag == .windows) {
        mod.addCSourceFiles(.{
            .files = &.{"src/tickoni/c_abi/shim/windows_crt.c"},
            .flags = shims.shimCFlagsFor(target.result),
        });
        mod.linkSystemLibrary("ws2_32", .{ .use_pkg_config = .no });
    }
    return b.addLibrary(.{
        .name = name,
        .linkage = .static,
        .root_module = mod,
    });
}

/// Supervisor shim library: all shim files needed by the Tickoni supervisor executable.
pub fn addTickoniSupervisorShimLibrary(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Step.Compile {
    return addTickoniShimLibrary(b, target, optimize, "tickoni-supervisor-shims", &.{
        shims.ballet_c,
        "src/tickoni/c_abi/shim/tango.c",
        "src/tickoni/c_abi/shim/util.c",
        "src/tickoni/c_abi/shim/wksp.c",
        "src/tickoni/c_abi/shim/sandbox.c",
        "src/tickoni/c_abi/shim/os.c",
        "src/tickoni/c_abi/shim/topo_run.c",
        "src/tickoni/c_abi/shim/topo_run_platform_windows.c",
        "src/tickoni/c_abi/shim/tk_os_stats_windows.c",
        "src/tickoni/c_abi/shim/tk_wake_windows.c",
        "src/tickoni/c_abi/shim/topob.c",
        "src/tickoni/c_abi/shim/tk_tiles.c",
        "src/tickoni/c_abi/shim/tile_run.c",
        "src/tickoni/c_abi/shim/tk_metric_tile.c",
        "src/tickoni/c_abi/shim/tk_audit_stem.c",
        "src/tickoni/c_abi/shim/tk_gate_stem.c",
        "src/tickoni/c_abi/shim/tk_term_stem.c",
        "src/tickoni/c_abi/shim/tk_ingest_stem.c",
        "src/tickoni/c_abi/shim/tk_normalize_stem.c",
        "src/tickoni/c_abi/shim/tk_dedu_stem.c",
        "src/tickoni/c_abi/shim/tk_policy_stem.c",
        "src/tickoni/c_abi/shim/tk_model_stem.c",
        "src/tickoni/c_abi/shim/tk_agent_stem.c",
        "src/tickoni/c_abi/shim/tk_disp_stem.c",
        "src/tickoni/c_abi/shim/tk_case_stem.c",
        "src/tickoni/c_abi/shim/tk_repl_stem.c",
        "src/tickoni/c_abi/shim/tk_pass_stem.c",
        "src/tickoni/c_abi/shim/tk_port_stem.c",
        "src/tickoni/c_abi/shim/tk_diag_stem.c",
    });
}

/// Codec shim library: ballet.c only.
pub fn addTickoniCodecShimLibrary(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    name: []const u8,
) *std.Build.Step.Compile {
    return addTickoniShimLibrary(b, target, optimize, name, &.{
        shims.ballet_c,
    });
}

/// Apply Windows FD manifest fixups by reading the manifest file and adding
/// each listed archive as an object file.
pub fn addWindowsFdManifestFixups(b: *std.Build, step: *std.Build.Step.Compile, manifest_path: []const u8) void {
    if (step.root_module.resolved_target.?.result.os.tag != .windows) return;

    var threaded = std.Io.Threaded.init_single_threaded;
    const manifest = std.Io.Dir.cwd().readFileAlloc(
        threaded.io(),
        manifest_path,
        b.allocator,
        .limited(1024 * 1024),
    ) catch {
        std.debug.print("error: missing Windows FD Zig link manifest; run just build-fd first\n", .{});
        return;
    };
    defer b.allocator.free(manifest);

    var lines = std.mem.splitScalar(u8, manifest, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        step.root_module.addObjectFile(.{ .cwd_relative = trimmed });
    }
}

/// Add ballet.c shim C source to the given compile step.
fn addTickoniCodecShim(b: *std.Build, step: *std.Build.Step.Compile) void {
    step.root_module.link_libc = true;
    step.root_module.addIncludePath(b.path("src"));
    const target_info = step.root_module.resolved_target.?.result;
    step.root_module.addCSourceFiles(.{
        .files = &.{
            shims.ballet_c,
        },
        .flags = shims.shimCFlagsFor(target_info),
    });
}

/// Link the Tickoni codec shim (ballet.c) and Firedancer ballet/util libraries.
pub fn linkTickoniCodec(b: *std.Build, step: *std.Build.Step.Compile, fd_lib_dir: []const u8) void {
    addTickoniCodecShim(b, step);
    if (step.root_module.resolved_target.?.result.os.tag == .windows) {
        const fd_lib_win = buildPath(b, fd_lib_dir);
        step.root_module.addLibraryPath(fd_lib_win);
        step.root_module.addObjectFile(.{ .cwd_relative = b.fmt("{s}/libfd_ballet.a", .{fd_lib_dir}) });
        step.root_module.addObjectFile(.{ .cwd_relative = b.fmt("{s}/libfd_util.a", .{fd_lib_dir}) });
        linkTickoniWindowsUuid(b, step, fd_lib_dir);
        step.root_module.link_libcpp = true;
        return;
    }
    addTickoniSystemLibraries(b, step, fd_lib_dir, &.{ "fd_ballet", "fd_util" });
}
