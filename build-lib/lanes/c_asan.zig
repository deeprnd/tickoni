//! `test-unit-tk-c-asan`: the Tickoni C unit tests (c_unit_tests.zig) built
//! with clang AddressSanitizer + UndefinedBehaviorSanitizer and run.
//!
//! Zig compiles C with its bundled clang but ships no ASan runtime, so this
//! lane invokes the system clang (clang 18 with compiler-rt,
//! `libclang-rt-18-dev`, installed by the toolchain setup). It links the
//! Firedancer libraries built with the same sanitizers by
//! `security-sanitize-check-fd` (`build/clang-asan-ubsan/lib`), passed as
//! `-Dfd-asan-lib-dir`. Linux x86_64 and aarch64 only; anywhere else, or
//! without the lib dir, the step fails instead of passing vacuously.
//! Run through `just security-sanitize-check-tk`.
const std = @import("std");
const shims = @import("../lib/shims.zig");
const c_unit_tests = @import("c_unit_tests.zig");

const step_name = "test-unit-tk-c-asan";

/// Sanitizer compile and link flags. FD_HAS_ASAN / FD_HAS_UBSAN match what
/// config/extra/with-asan.mk and with-ubsan.mk set for the Firedancer
/// libraries, so headers that poison or annotate memory agree on both sides.
const sanitizer_flags = [_][]const u8{
    "-fsanitize=address,undefined",
    "-fno-sanitize-recover=all",
    "-fno-omit-frame-pointer",
    "-g",
    "-O1",
    "-DFD_HAS_ASAN=1",
    "-DFD_HAS_UBSAN=1",
    // A vector-ABI mismatch with the Firedancer libraries is a build error.
    "-Werror=psabi",
};

/// Every finding fails the test binary; leaks are findings too.
const asan_options = "halt_on_error=1:detect_leaks=1:detect_stack_use_after_return=1:strict_string_checks=1:check_initialization_order=1";
const ubsan_options = "halt_on_error=1:print_stacktrace=1";

pub fn register(b: *std.Build, target: std.Build.ResolvedTarget) void {
    const step = b.step(step_name, "Build the Tickoni C unit tests with clang ASan+UBSan and run them (Linux)");
    const fd_asan_lib_dir = b.option(
        []const u8,
        "fd-asan-lib-dir",
        "Firedancer libraries built with clang ASan+UBSan (build/clang-asan-ubsan/lib), for " ++ step_name,
    );

    if (target.result.os.tag != .linux) {
        step.dependOn(&b.addFail(step_name ++ " runs on Linux only").step);
        return;
    }
    const lib_dir = fd_asan_lib_dir orelse {
        step.dependOn(&b.addFail(step_name ++ " requires -Dfd-asan-lib-dir=<Firedancer clang-asan-ubsan lib dir>").step);
        return;
    };

    // The CPU baseline the Firedancer libraries and the Zig build use
    // (build.zig pins x86_64 to haswell, matching config/machine's
    // -march=haswell). Without it FD_HAS_AVX code passes 256-bit vectors with a
    // different ABI than the libraries (-Wpsabi).
    const model = target.result.cpu.model.llvm_name orelse {
        step.dependOn(&b.addFail(step_name ++ " needs a named CPU model for the target").step);
        return;
    };
    const cpu_flag = switch (target.result.cpu.arch) {
        .x86_64 => b.fmt("-march={s}", .{model}),
        .aarch64 => b.fmt("-mcpu={s}", .{model}),
        else => {
            step.dependOn(&b.addFail(step_name ++ " supports x86_64 and aarch64 only").step);
            return;
        },
    };

    var prev: ?*std.Build.Step = null;
    for (c_unit_tests.tests) |t| {
        const cc = b.addSystemCommand(&.{"clang"});
        cc.setName(b.fmt("clang asan {s}", .{t.name}));
        cc.addArgs(&sanitizer_flags);
        cc.addArg(cpu_flag);
        cc.addArgs(shims.shimCFlagsFor(target.result));
        // The shim library defaults (link_libs.addTickoniShimLibrary) plus the
        // table's include dirs.
        for ([_][]const u8{ "src", "src/util/shmem", "src/util/wksp" } ++ c_unit_tests.include_dirs) |dir| {
            cc.addPrefixedDirectoryArg("-I", b.path(dir));
        }
        for (t.sources) |src| cc.addFileArg(b.path(src));
        cc.addArg("-Wl,--start-group");
        for (t.fd_libs) |lib| cc.addFileArg(b.path(b.fmt("{s}/lib{t}.a", .{ lib_dir, lib })));
        cc.addArg("-Wl,--end-group");
        cc.addArgs(&.{ "-lcrypto", "-lpthread", "-lm", "-ldl", "-lrt" });
        cc.addArg("-o");
        const exe = cc.addOutputFileArg(t.name);

        const run = std.Build.Step.Run.create(b, b.fmt("run {s} (asan)", .{t.name}));
        run.addFileArg(exe);
        run.setEnvironmentVariable("ASAN_OPTIONS", asan_options);
        run.setEnvironmentVariable("UBSAN_OPTIONS", ubsan_options);
        run.stdio = .inherit;
        if (prev) |p| run.step.dependOn(p);
        prev = &run.step;
    }
    step.dependOn(prev.?);
}
