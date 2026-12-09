//! The Tickoni C unit tests: one table, two builds. unit.zig builds every
//! entry with Zig against the Firedancer libraries (`test-unit-tk`);
//! c_asan.zig builds the same entries with clang ASan+UBSan against the
//! Firedancer clang-asan-ubsan libraries (`test-unit-tk-c-asan`). Add a C
//! unit test here, not in either consumer.

/// A Firedancer static library, linked as `lib{tag}.a` from the lib dir.
pub const FdLib = enum { fd_tango, fd_util, fd_disco, fd_ballet };

pub const CUnitTest = struct {
    name: []const u8,
    sources: []const []const u8,
    fd_libs: []const FdLib,
};

/// Include directories every C unit test compiles with, beyond the shim
/// library defaults (src, src/util/shmem, src/util/wksp).
pub const include_dirs = [_][]const u8{
    "src/tickoni/c_abi/shim",
    "build/fd-tickoni-fd/src",
    "build/fd-tickoni-fd/firedancer",
};

const tile_libs = [_]FdLib{ .fd_tango, .fd_util, .fd_disco, .fd_ballet };

pub const tests = [_]CUnitTest{
    // tkpoly DURING_FRAG (P5.2 staging, SEC-21 drop verdicts): compiles the
    // real tile source and drives tkpoly_during_frag / tkpoly_after_frag:
    // chunk bounds, staging, and every refused fragment counted once in
    // transport_dropped with no other state change. Reuses the tkmodl stub
    // for the topology and liveness symbols the tile references.
    .{
        .name = "test-tkpoly-during-frag",
        .sources = &.{
            "src/tickoni/test/unit/test_tkpoly_during_frag.c",
            "src/tickoni/test/unit/test_tkmodl_during_frag_stub.c",
        },
        .fd_libs = &tile_libs,
    },
    // tknorm DURING_FRAG (SEC-21): drives the real tknorm_during_frag /
    // tknorm_after_frag: every refused fragment is counted once in
    // transport_dropped, never published, never counted invalid.
    .{
        .name = "test-tknorm-during-frag",
        .sources = &.{
            "src/tickoni/test/unit/test_tknorm_during_frag.c",
            "src/tickoni/test/unit/test_tkmodl_during_frag_stub.c",
        },
        .fd_libs = &tile_libs,
    },
    // tkdedu DURING_FRAG (SEC-21): drives the real tkdedu_during_frag /
    // tkdedu_after_frag: every refused fragment is counted once in
    // transport_dropped, never remembered or published.
    .{
        .name = "test-tkdedu-during-frag",
        .sources = &.{
            "src/tickoni/test/unit/test_tkdedu_during_frag.c",
            "src/tickoni/test/unit/test_tkmodl_during_frag_stub.c",
        },
        .fd_libs = &tile_libs,
    },
    // tkmodl DURING_FRAG: compiles the real tile source into the test and
    // drives the real tkmodl_during_frag / tkmodl_after_frag: staging, bounds,
    // wire-shape rejection, and the abandoned-fragment (stale stage_valid)
    // case.
    .{
        .name = "test-tkmodl-during-frag",
        .sources = &.{
            "src/tickoni/test/unit/test_tkmodl_during_frag.c",
            "src/tickoni/test/unit/test_tkmodl_during_frag_stub.c",
        },
        .fd_libs = &tile_libs,
    },
    // tkaudt DURING_FRAG: drives the real tk_audit_during_frag /
    // tk_audit_after_frag across two inputs with disjoint chunk ranges: the
    // range check must use the fragment's own input. Reuses the tkmodl stub
    // for tk_topo_find_tile_obj (never called).
    .{
        .name = "test-tkaudt-during-frag",
        .sources = &.{
            "src/tickoni/test/unit/test_tkaudt_during_frag.c",
            "src/tickoni/test/unit/test_tkmodl_during_frag_stub.c",
        },
        .fd_libs = &tile_libs,
    },
    // tkcase AFTER_FRAG: drives the real tkcase_during_frag /
    // tkcase_after_frag over real mcaches: case opening, case id stamping,
    // forwarding to tkpoly and tkdisp, the capsule, and the creation and
    // completion records to tkaudt. Reuses the tkmodl stub for the topology
    // and liveness symbols the tile references but the test never runs.
    .{
        .name = "test-tkcase-after-frag",
        .sources = &.{
            "src/tickoni/test/unit/test_tkcase_after_frag.c",
            "src/tickoni/test/unit/test_tkmodl_during_frag_stub.c",
        },
        .fd_libs = &tile_libs,
    },
    // tkrepl AFTER_FRAG: drives the real tkrepl_during_frag /
    // tkrepl_after_frag over a real mcache and CNC: the capsule fold, the one
    // verdict request, the RECORD_REPLAY_RESULT record to tkaudt and the CNC
    // result slots. A recording stub stands in for the Zig verdict (tested in
    // test-replay-decision).
    .{
        .name = "test-tkrepl-after-frag",
        .sources = &.{
            "src/tickoni/test/unit/test_tkrepl_after_frag.c",
            "src/tickoni/test/unit/test_tkmodl_during_frag_stub.c",
        },
        .fd_libs = &tile_libs,
    },
    // tkagnt admission / correlation: drives the real before_frag /
    // after_frag with multipart streams: admission, routing verdicts,
    // correlation of results to the one pending dispatch, hash verification,
    // and fail-closed handling of bad directives and streams.
    .{
        .name = "test-tkagnt-correlation",
        .sources = &.{
            "src/tickoni/test/unit/test_tkagnt_correlation.c",
            "src/tickoni/test/unit/test_tkmodl_during_frag_stub.c",
        },
        .fd_libs = &tile_libs,
    },
    // multipart model-content framing: pure protocol test of tk_multipart.h
    // (bounded reassembly + sender): exact round trip across the framing
    // boundaries and above the 16-bit fd fragment size, and fail-closed
    // handling of every malformed stream.
    .{
        .name = "test-multipart",
        .sources = &.{"src/tickoni/test/unit/test_multipart.c"},
        .fd_libs = &.{ .fd_ballet, .fd_util },
    },
    // tk_wake park/wake primitive (plan doc/execution/plans/stem-idle-park-wake.md,
    // Task 2): two threads on one shared mapping with the shared flags. A wake-up
    // reaches a parked waiter; a seq that already changed returns at once; the
    // timeout returns; on Windows a signal sent before the wait is not lost.
    // Includes the per-OS implementation directly (the repo's unit-test
    // convention) and links no Firedancer libraries. Do not name this exe
    // "*dispatch*" or "*patch*": Windows' installer-detection heuristic refuses
    // to spawn manifest-less exes containing those words without elevation.
    .{
        .name = "test-wake",
        .sources = &.{"src/tickoni/test/unit/test_wake.c"},
        .fd_libs = &.{},
    },
    // fd_stem park/wake path compiled with none of the optional stem callbacks
    // (plan doc/execution/plans/stem-idle-park-wake.md, Task 5): every tile opts
    // in through stem_helpers.h and defines DURING_HOUSEKEEPING and
    // SHOULD_SHUTDOWN, so the park macro's fallbacks for undefined callbacks are
    // compiled by no tile. This TU (stub wake macros) compiles them; main()
    // returns 0 — the value is the compile. Do not name this exe "*dispatch*" or
    // "*patch*": Windows' installer-detection heuristic refuses to spawn
    // manifest-less exes containing those words without elevation.
    .{
        .name = "test-stem-park",
        .sources = &.{"src/tickoni/test/unit/test_stem_park.c"},
        .fd_libs = &tile_libs,
    },
    // P6.1 dispatcher identity: TK_POLICY_RUN resolves to a real policy tile
    // descriptor (name == TILE_ID_TKPOLY, privileged_init != NULL,
    // run != NULL). Links only tk_policy_stem.c (no topob.c or other shim
    // deps). Do not name this exe "*dispatch*": Windows' installer-detection
    // heuristic treats manifest-less exes containing "patch" as installers
    // and refuses to spawn them without elevation.
    .{
        .name = "test-tkdisp",
        .sources = &.{
            "src/tickoni/test/unit/test_tile_dispatcher.c",
            "src/tickoni/test/unit/test_tile_dispatcher_stub.c",
            "src/tickoni/c_abi/shim/tk_policy_stem.c",
        },
        // fd_ballet: tkpoly hashes capability envelopes (fd_siphash13).
        .fd_libs = &.{ .fd_tango, .fd_util, .fd_disco, .fd_ballet },
    },
};
