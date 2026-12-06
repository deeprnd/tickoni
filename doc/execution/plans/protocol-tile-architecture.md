# Plan: Protocol Tile Architecture — tkgate as Multi-Input Bridge

**Story:** v2.NN-sXX
**Status:** PLANNED
**Created:** 2026-12-01

## Overview

Re-architect the ingress path so that protocol tiles (`tkcli`, `tkterm`, `tkmcp`, `tkacp`) own their transport layer and feed `tkgate` over Firedancer shared-memory links. `tkgate` becomes a pure protocol-agnostic bridge: wire validation, trace ID generation, forwarding to `tkings`. HTTP/WebSocket lives in the MCP and ACP tiles themselves.

### Target architecture

```
external_src --HTTP/WSS--> tkmcp --(TkEvent)--> tkgate --(TkEvent)--> tkings -- tknorm -- tkdedu -- ...
external_src --HTTP/WSS--> tkacp --(TkEvent)--> tkgate --(TkEvent)--> tkings
external_src --stdin------> tkcli  --(TkEvent)--> tkgate --(TkEvent)--> tkings
external_src --Qt/QML-----> tkterm --(TkEvent)--> tkgate --(TkEvent)--> tkings
```

Each protocol tile is a Firedancer tile in its own process. It owns transport, parses the protocol, builds `TkEvent` fragments, and publishes to its output link. `tkgate` validates wire shape, supplies trace IDs, and forwards to `tkings`. Responses go back to clients through the protocol tile's own transport (not through `tkgate`).

### What stays the same

- `tkgate`'s core logic: wire validation, trace ID generation, forwarding, counters, diagnostics
- The event spine: `tkings → tknorm → tkdedu → tkpoly → tkaudt`
- `tkgate`'s output link and wire shape
- All existing spine tiles

---

## Gap analysis

### 1. `tkgate` hardcodes `in_cnt=1`

`tk_gate_stem.c` line 155:
```c
if( FD_UNLIKELY( tile->in_cnt!=1UL ) )
    FD_LOG_ERR(( "tkgate: expected exactly one input link, found %lu", tile->in_cnt ));
```

The context has a single `stk_link_in_t in` — not an array. To accept multiple protocol tiles:
- `in_cnt` must be variable (not a const 1)
- An array of `stk_link_in_t` (one per protocol tile)
- Per-input counters (`published` and `wire_invalid` per source)
- Per-input link init in `unprivileged_init`

### 2. No protocol tile tile IDs

`tile_ids.zig` has 17 IDs. None for:
- `tkcli` (CLI protocol tile)
- `tkterm` (Terminal/Qt tile)
- `tkmcp` (MCP protocol tile)
- `tkacp` (ACP protocol tile)

### 3. No protocol tile registry entries

`tile_registry.zig` has entries for 17 tiles. Need entries for 4 new tiles with correct cardinality rules.

### 4. No protocol tile C shims

None of these tiles exist. Each needs a stem tile implementation.

### 5. Topologies wire `external_src → tkgate`, not `external_src → protocol_tile → tkgate`

All product topologies use `apiInput()` which creates `external_src → tkgate`. With protocol tiles, each topology needs `external_src → protocol_tile → tkgate`.

### 6. Test harness feeds `external_src` directly

`ingest_harness.zig` publishes into the external link. With protocol tiles, the harness needs to feed the protocol tile's external input instead.

---

## Design decisions

### 1. `tkgate` accepts a variable number of inputs

`tkgate`'s `in_cnt` = number of protocol tile outputs wired to it. If no protocol tiles exist (backward compat), `in_cnt` = 1 with `external_src` feeding it. The C code uses an indexed loop over `in_cnt` inputs instead of hardcoded index 0.

### 2. Protocol tiles own transport

- `tkmcp` and `tkacp` embed `fd_http_server` for HTTP/WebSocket
- `tkcli` reads from stdin or a command pipe
- `tkterm` bridges Qt/QML to Firedancer via shared memory
- All publish `TkEvent` fragments to their output link (to `tkgate`)
- All handle response routing independently (not through `tkgate`)

### 3. Protocol tiles are always-listening (`event_gated=false`)

Protocol tiles don't stop at `event_count`. They stay alive for incoming requests. Only spine tiles and `tkgate` are event-gated.

### 4. `TkEvent` source = `TK_EVENT_SOURCE_TKGATE` for all protocol tiles

Protocol tiles set `ev->source = TK_EVENT_SOURCE_TKGATE` before publishing. `tkgate` validates this field. This means `tkgate` (and downstream tiles) don't know which protocol a request came from. That's acceptable — protocol identity is local to each tile. If audit/replay needs protocol identity in the event stream, add a protocol field or extend the source enum later (deferred).

### 5. External link feeds the protocol tile, not `tkgate`

The external input link (`external_src`) feeds the protocol tile's input. The protocol tile produces its output to `tkgate`. This means `ingressTile()` should return the first protocol tile (not `tkgate`) when one exists, so `validate()` allows the external link to enter the protocol tile.

### 6. One protocol tile per topology (initially)

The initial implementation wires one protocol tile per topology (e.g., `tkcli` for minimal tests, `tkmcp` for production). Multi-protocol support (multiple protocol tiles in one topology) is a future extension. This keeps the cardinality math simple: `tkgate`'s `in_cnt` = 1 in the first implementation.

---

## Implementation phases

### Phase 1: Scaffold — tile IDs, registry entries, topology helpers (3 tasks)

#### Task 1.1: Add protocol tile IDs to tile_ids.zig

**Files:** `src/tickoni/runtime/tile_ids.zig`

Add 4 tile ID constants:
```zig
pub const tkcli:  tile.TileId = .{ .bytes = "tkcli"  .* };  // CLI protocol tile
pub const tkterm: tile.TileId = .{ .bytes = "tkterm" .* };  // Terminal/Qt tile
pub const tkmcp:  tile.TileId = .{ .bytes = "tkmcp"  .* };  // MCP protocol tile
pub const tkacp:  tile.TileId = .{ .bytes = "tkacp"  .* };  // ACP protocol tile
```

Add to the `all` array. Update `lookup()` test.

**Verify:** `lookup("tkcli")` returns the correct ID, same for all 4. `all` has 21 entries (17 + 4).

#### Task 1.2: Add protocol tile registry entries

**Files:** `src/app/tickoni/tile_registry.zig`

Add 4 entries. Each has:
- `in_cnt = 1` (from external_src)
- `out_cnt = 1` (to tkgate)
- `event_gated = false` (always-listening)
- `diag = .producer` (diagnostic link to tkdiag)
- One CNC counter field for consumed/forwarded count

Also update `tkgate`'s entry:
- `in_cnt = 1` (current: one protocol tile output)
- `cardinality = .protocol_fan` (new cardinality type: in_cnt = number of protocol tile outputs wired to it)
- Keep `out_cnt = 1`

Add `expectedInCnt` case for `.protocol_fan` cardinality.

**Verify:** Registry compiles. `findById(tile_ids.tkmcp)` returns a valid entry with correct fields. `expectedInCnt` for `tkgate` returns 1 when one protocol tile is present.

#### Task 1.3: Update `ingressTile()` and external link validation

**Files:** `src/app/tickoni/tile_registry.zig`

Update `ingressTile()` to return the first protocol tile (in priority order: `tkmcp > tkacp > tkcli > tkterm`) when present, otherwise `tkgate`, otherwise `tkings`. The external link validation (`validate()`) will then route `external_src` to the protocol tile instead of directly to `tkgate`.

**Verify:** `ingressTile()` returns `tkmcp` when present, `tkgate` when no protocol tiles but `tkgate` exists, `tkings` when neither exists. `validate()` allows `external_src` into the protocol tile's input.

---

### Phase 2: tkgate multi-input support (3 tasks)

#### Task 2.1: Redesign `tkgate_ctx_t` for variable inputs

**Files:** `src/tickoni/c_abi/shim/tk_gate_stem.c`

Replace single-input context with multi-input:
```c
typedef struct {
    fd_rng_t       rng[1];
    uint64_t       published;
    uint64_t       wire_invalid;
    uint64_t       event_count;
    int            input_exhausted;
    stk_diag_out_t diag;
    void *         cnc;
    stk_link_in_t  in[];       /* flexible array: one per input link */
    int            stage_valid;
    int            stage_ok;
    TkEvent        stage;
} tkgate_ctx_t;
```

Update `tkgate_ctx_align` to use `alignof(tkgate_ctx_t)`. Update `tkgate_ctx_footprint` to include `fd_ulong_align_up(in_cnt * sizeof(stk_link_in_t), alignof(stk_link_in_t))`.

**Verify:** Footprint includes space for `in_cnt` link descriptors. Alignment preserved.

#### Task 2.2: Update init functions for variable inputs

**Files:** `src/tickoni/c_abi/shim/tk_gate_stem.c`

Change `in_cnt` check from `!= 1` to `== 0` (allow any positive number):
```c
if( FD_UNLIKELY( tile->in_cnt == 0 ) )
    FD_LOG_ERR(( "tkgate: expected at least one input link, found %lu", tile->in_cnt ));
```

Update `unprivileged_init` to loop over `in_cnt` inputs and init each link:
```c
for( ulong i = 0UL; i < tile->in_cnt; i++ )
    stk_link_in_init( &ctx->in[i], topo, tile, i, (ulong)TK_EVENT_SIZE );
```

**Verify:** `tkgate` initializes correctly with 1, 2, or more inputs. `in_cnt == 0` fails closed.

#### Task 2.3: Update DURING_FRAG/AFTER_FRAG for indexed inputs

**Files:** `src/tickoni/c_abi/shim/tk_gate_stem.c`

The `DURING_FRAG` callback receives `in_idx` as its first parameter. Update the function to use `in_idx` instead of hardcoded 0:
```c
if( FD_UNLIKELY( !stk_link_in_contains( &ctx->in[in_idx], chunk ) ) ) return;
// ...
memcpy( &ctx->stage, stk_link_in_laddr( &ctx->in[in_idx], chunk ), TK_EVENT_SIZE );
```

`AFTER_FRAG` also receives `in_idx` — no change needed (it processes `ctx->stage` which was already indexed in DURING_FRAG).

**Verify:** With 2 protocol tiles, events from both inputs are validated and forwarded. No cross-contamination.

---

### Phase 3: Protocol tile implementations (4 tasks)

#### Task 3.1: tkcli — CLI protocol tile

**Files:**
- `src/tickoni/c_abi/shim/tk_cli_stem.c` — stem tile implementation
- `src/tickoni/c_abi/topo_run/tk_cli_stem.h` — header with `TK_CLI_RUN`

tkcli reads commands from stdin (or a command pipe), parses them into `TkEvent` wire format, and publishes to its output link.

Stem tile pattern:
- `DURING_HOUSEKEEPING`: CNC liveness, check stdin for new commands
- `DURING_FRAG`: read one command, parse, build `TkEvent`, set `stage_valid = 1`, publish to output link
- `SHOULD_SHUTDOWN`: stdin EOF or CNC HALT

The `TkEvent` it publishes has:
- `ev->source = TK_EVENT_SOURCE_TKGATE` (tkgate validates this)
- `ev->version = TK_EVENT_WIRE_VERSION`
- `ev->kind = TK_EVENT_KIND_AGENT_REQUEST` (or appropriate kind)
- `ev->idempotency_key = nonzero`
- `ev->trace_id = nonzero` (tkcli supplies its own; tkgate would fill if zero)

**Verify:** tkcli compiles. Stem tile registers in `tk_tiles.c`. Topology with `tkcli → tkgate → tkings` builds. Stdin command produces event that flows through the spine.

#### Task 3.2: tkterm — Terminal/Qt tile

**Files:**
- `src/tickoni/c_abi/shim/tk_term_stem.c` — stem tile implementation
- `src/tickoni/c_abi/topo_run/tk_term_stem.h` — header with `TK_TERM_RUN`
- Update `src/tickoni/terminal/` — integrate with Firedancer runtime

tkterm bridges the Qt/QML terminal app to the Firedancer runtime. It reads user input from the Qt UI, converts to `TkEvent` wire format, and publishes to its output link.

This is the most complex tile because the existing `src/tickoni/terminal/` is a standalone Qt app with no Firedancer integration. Options:
- **Option A:** Embed `fd_http_server` in tkterm and make it a proper protocol tile (similar to tkmcp but with Qt UI as the client)
- **Option B:** Keep Qt app separate, have it communicate with tkterm tile via shared memory or a pipe

For initial implementation, go with Option A: tkterm is a Firedancer tile that also hosts the Qt UI. It owns both the GUI and the shared-memory publishing.

**Verify:** tkterm compiles. Qt UI displays. User input produces `TkEvent` on the tile output link. Event flows through tkgate to tkings.

#### Task 3.3: tkmcp — MCP protocol tile

**Files:**
- `src/tickoni/c_abi/shim/tk_mcp_stem.c` — stem tile implementation
- `src/tickoni/c_abi/topo_run/tk_mcp_stem.h` — header with `TK_MCP_RUN`

tkmcp embeds `fd_http_server`, handles HTTP/WebSocket connections, parses MCP protocol messages, builds `TkEvent` wire format, and publishes to its output link.

Stem tile pattern:
- `DURING_HOUSEKEEPING`: CNC liveness, `fd_http_server_poll()` to drive connections
- `DURING_FRAG`: not used for MCP (no input link from tiles); instead, MCP handles requests via HTTP callbacks
- Output: publishes `TkEvent` fragments to its output link to `tkgate`

The HTTP handler:
1. Receives MCP request (HTTP POST or WebSocket frame)
2. Validates and parses the MCP message
3. Builds `TkEvent` (sets source, kind, idempotency_key, trace_id)
4. Publishes to output link
5. Sends HTTP response back to client (via `fd_http_server_ws_send` or HTTP response)

`tkgate` sees a normal `TkEvent` on its input — it validates, generates trace ID if needed, forwards to `tkings`.

**Verify:** tkmcp compiles with `fd_http_server` dependency. HTTP POST / WebSocket frame → `TkEvent` → tkgate → tkings. Response goes back via MCP tile's own connection (not through `tkgate`).

#### Task 3.4: tkacp — ACP protocol tile

**Files:**
- `src/tickoni/c_abi/shim/tk_acp_stem.c` — stem tile implementation
- `src/tickoni/c_abi/topo_run/tk_acp_stem.h` — header with `TK_ACP_RUN`

tkacp is structurally identical to tkmcp but uses the ACP protocol format instead of MCP. Share as much code as possible (HTTP server setup, TkEvent building, link publishing) — the difference is only in the message parsing/serialization layer.

Consider: the HTTP server setup, TkEvent construction, and link publishing are identical between tkmcp and tkacp. Extract shared code into a helper module (`tk_protocol_bridge.h/c`) that both tiles include.

**Verify:** tkacp compiles. ACP protocol message → `TkEvent` → tkgate → tkings. Response via ACP tile's own connection.

---

### Phase 4: Build wiring and tile table (3 tasks)

#### Task 4.1: Register protocol tiles in tk_tiles.c

**Files:** `src/tickoni/c_abi/shim/tk_tiles.c`

Add includes for the new headers and entries to `TK_TILES[]`:
```c
#include "../topo_run/tk_cli_stem.h"
#include "../topo_run/tk_term_stem.h"
#include "../topo_run/tk_mcp_stem.h"
#include "../topo_run/tk_acp_stem.h"

// ... in TK_TILES[]:
{ &TK_CLI_RUN,  tk_tile_configure_tickoni },
{ &TK_TERM_RUN, tk_tile_configure_tickoni },
{ &TK_MCP_RUN,  tk_tile_configure_tickoni },
{ &TK_ACP_RUN,  tk_tile_configure_tickoni },
```

**Verify:** `tk_tile_find("tkcli")` returns the correct entry. `tk_tile_cnt()` returns 21.

#### Task 4.2: Add shim sources to build

**Files:** `build-lib/lib/shims.zig` (or equivalent)

Add the 4 new `.c` files to the shim library build list:
```zig
addTickoniSupervisorShimLibrary(b, "tk_cli_stem.c");
addTickoniSupervisorShimLibrary(b, "tk_term_stem.c");
addTickoniSupervisorShimLibrary(b, "tk_mcp_stem.c");
addTickoniSupervisorShimLibrary(b, "tk_acp_stem.c");
```

**Verify:** `zig build` compiles all 4 new C files. No undefined symbols.

#### Task 4.3: Add protocol tile configuration to tile_main.c (if needed)

**Files:** `src/tickoni/c_abi/shim/tile_main.c` (or equivalent)

If protocol tiles need tile-specific configuration (e.g., port numbers for MCP/ACP), add configuration structs and callback functions. Otherwise, the default `tk_tile_configure_tickoni` is sufficient.

**Verify:** Protocol tiles receive run configuration (event_count, case_seed, environment).

---

### Phase 5: Topology updates (4 tasks)

#### Task 5.1: Update paymentPipelineProcess topology

**Files:** `src/app/tickoni/topologies.zig`

Change from:
```
external_src -> tkgate -> tkings -> tknorm -> tkdedu -> tkpoly -> tkaudt
```
To:
```
external_src -> tkmcp -> tkgate -> tkings -> tknorm -> tkdedu -> tkpoly -> tkaudt
```

Add `tkmcp` tile descriptor. Wire:
- Channel: `external_src -> tkmcp` (protocol tile input)
- Channel: `tkmcp -> tkgate` (protocol tile output to gate)
- Remove: `apiInput(api_idx, workspace)` — no longer needed
- Keep: `apiOutput(api_idx, ings_idx, workspace)` — tkgate output to tkings

Update `in_cnt`/`out_cnt` expectations in validation.

**Verify:** `paymentPipelineProcess().validate()` passes. Channel count correct.

#### Task 5.2: Update investmentWorkflow topology

**Files:** `src/app/tickoni/topologies.zig`

Same pattern: add `tkmcp` tile, wire `external_src -> tkmcp -> tkgate`, remove `apiInput`.

**Verify:** `investmentWorkflow().validate()` passes.

#### Task 5.3: Update agentProcess(n) topology

**Files:** `src/app/tickoni/topologies.zig`

Same pattern. Update `AgentGraph` to include a protocol tile entry and adjust channel indices.

**Verify:** `agentProcess(1).validate()` passes for multiple values of n.

#### Task 5.4: Update minimal topologies for backward compatibility

**Files:** `src/app/tickoni/topologies.zig`

Minimal topologies that currently use `external_src -> tkgate` should:
- Option A: Add a minimal `tkcli` tile (stub implementation)
- Option B: Keep `external_src -> tkgate` for backward compat (tkgate's `in_cnt` = 1, external_src feeds it)

Go with Option A for consistency. Add a minimal `tkcli` tile descriptor to all minimal topologies that need `tkgate`. The minimal tkcli can be a no-op that just acknowledges external input.

**Verify:** Minimal topologies validate. Integration tests that use minimal topologies still pass.

---

### Phase 6: Test harness and integration tests (2 tasks)

#### Task 6.1: Update ingest_harness.zig

**Files:** `src/tickoni/test/integration/ingest_harness.zig`

Currently the harness publishes into the external link. With protocol tiles, the harness should:
- Feed the protocol tile's external input (where the tile exists)
- OR stand in for the protocol tile entirely (publish to the tile's input link)

For minimal topologies without protocol tiles, keep the current behavior (external_src → tkings).

**Verify:** Integration tests that use `ingest_harness` compile and pass. Events flow through protocol tile → tkgate → spine.

#### Task 6.2: Update tkgate integration tests

**Files:** `src/tickoni/test/integration/test_tile_tkgate.zig`

The tkgate test publishes events directly into the external link. With protocol tiles:
- Test with protocol tile present: harness feeds protocol tile, which feeds tkgate
- Test tkgate in isolation: feed tkgate's input directly (bypass protocol tile)

**Verify:** `test_tile_tkgate.zig` passes with both configurations.

---

## Risk assessment

| Risk | Impact | Mitigation |
|------|--------|------------|
| tkgate multi-input breaks existing spine logic | High — core tile behavior | Implement Phase 2 first; verify with 1 input (same as current) before testing 2+ |
| Protocol tile implementations are large and interdependent | Medium — schedule risk | Implement tkcli first (simplest: stdin → TkEvent), then tkmcp (HTTP + parsing), then tkacp (reuse tkmcp code), then tkterm (most complex: Qt integration) |
| HTTP server in protocol tiles conflicts with Firedancer sandbox/seccomp | Medium | Follow `tk_metric_tile.c` pattern: `populate_allowed_seccomp` and `populate_allowed_fds` for socket FDs. `keep_host_networking` may need to be true for MCP/ACP tiles |
| Test harness changes break many integration tests | Medium | Update harness first, then run all integration tests, fix failures |
| `ingressTile()` change breaks existing topology validation | Medium | Add tests for `ingressTile()` with each combination of tiles present |
| `TkEvent` source field doesn't distinguish protocol tiles | Low — deferred | Protocol identity stays local. Add protocol field to event stream if needed later |

---

## Implementation order

```
Phase 1 → Phase 2 → Phase 4 → Phase 5 → Phase 3 → Phase 6
```

Rationale:
- **Phase 1** (scaffold) has no dependencies — add IDs, registry entries, fix `ingressTile()`
- **Phase 2** (tkgate multi-input) depends on Phase 1 for topology validation changes, but the C code is self-contained
- **Phase 4** (build wiring) depends on Phase 1 for tile IDs, must happen before Phase 3 can compile
- **Phase 5** (topology updates) depends on Phase 1 for `ingressTile()` and Phase 2 for `tkgate` cardinality changes
- **Phase 3** (protocol tiles) depends on Phase 2 (tkgate can accept their output) and Phase 4 (build wiring must compile them)
- **Phase 6** (tests) depends on everything above

Each phase must compile before the next. Phase 3 (protocol tile implementations) is the longest — implement tkcli first as a quick win, then the HTTP tiles.

---

## Files to modify

| File | Change |
|------|--------|
| `src/tickoni/runtime/tile_ids.zig` | Add 4 tile ID constants, update `all` array |
| `src/app/tickoni/tile_registry.zig` | Add 4 registry entries, update tkgate entry, add `.protocol_fan` cardinality, update `ingressTile()` |
| `src/tickoni/c_abi/shim/tk_gate_stem.c` | Multi-input context, variable `in_cnt`, indexed link access |
| `src/tickoni/c_abi/topo_run/tk_gate_stem.h` | Update scratch footprint/align for flexible array |
| `src/tickoni/c_abi/shim/tk_cli_stem.c` | **New** — CLI protocol tile stem |
| `src/tickoni/c_abi/topo_run/tk_cli_stem.h` | **New** — CLI header |
| `src/tickoni/c_abi/shim/tk_term_stem.c` | **New** — Terminal/Qt tile stem |
| `src/tickoni/c_abi/topo_run/tk_term_stem.h` | **New** — Terminal header |
| `src/tickoni/c_abi/shim/tk_mcp_stem.c` | **New** — MCP protocol tile stem |
| `src/tickoni/c_abi/topo_run/tk_mcp_stem.h` | **New** — MCP header |
| `src/tickoni/c_abi/shim/tk_acp_stem.c` | **New** — ACP protocol tile stem |
| `src/tickoni/c_abi/topo_run/tk_acp_stem.h` | **New** — ACP header |
| `src/tickoni/c_abi/shim/tk_tiles.c` | Add 4 tile entries to `TK_TILES[]` |
| `build-lib/lib/shims.zig` | Add 4 new C files to shim build list |
| `src/app/tickoni/topologies.zig` | Update all topologies to wire protocol tiles |
| `src/tickoni/test/integration/ingest_harness.zig` | Update to feed protocol tile inputs |
| `src/tickoni/test/integration/test_tile_tkgate.zig` | Update for multi-input testing |
| `src/tickoni/terminal/` | Integrate Qt app with Firedancer runtime (Phase 3) |

---

## Verification criteria

### Compile
- [ ] `zig build` succeeds with no errors
- [ ] All 4 new C files compile cleanly
- [ ] `tk_gate_stem.c` compiles with both `in_cnt = 1` (backward compat) and `in_cnt = 2` (multi-input)

### Topology
- [ ] `paymentPipelineProcess().validate()` passes
- [ ] `investmentWorkflow().validate()` passes
- [ ] `agentProcess(n).validate()` passes for n = 1, 2, 3, 5, 11
- [ ] `minimalWithApiProcess().validate()` passes
- [ ] `ingressTile()` returns correct tile for each topology

### Runtime
- [ ] `tkgate` accepts events from 1, 2, 3, or 4 protocol tile inputs
- [ ] Wire validation works for events from any protocol tile
- [ ] Trace ID generation works (all-zero trace_id filled in)
- [ ] Protocol tile HTTP handlers (MCP/ACP) accept connections and forward requests
- [ ] Protocol tile stdin handler (CLI) reads commands and forwards
- [ ] Responses go back through protocol tile's own transport, not through `tkgate`

### Tests
- [ ] All integration tests pass (`zig build test`)
- [ ] `test_tile_tkgate.zig` passes with protocol tile present and absent
- [ ] `ingest_harness.zig` works with protocol tile input

---

## Notes

- This plan implements the architecture where protocol tiles are interchangeable front-ends to `tkgate`. The specific protocol details (MCP wire format, ACP wire format, CLI command syntax, Qt integration) are implementation details within each tile — the plan focuses on the structural changes.
- `tkgate` is the protocol-agnostic bridge. It knows nothing about HTTP, MCP, ACP, CLI commands, or Qt. It only sees `TkEvent` fragments.
- HTTP/WebSocket lives exclusively in `tkmcp` and `tkacp`. `tkcli` and `tkterm` use their own transport mechanisms.
- The `TkEvent` source field (`TK_EVENT_SOURCE_TKGATE`) is set by protocol tiles. This means the spine doesn't know which protocol a request came from. This is acceptable for V1 — if audit/replay needs protocol identity in the event stream, add a protocol field or extend the source enum later.
- Protocol tiles are `event_gated = false` — they don't stop at `event_count` because they're always-listening servers. Only spine tiles and `tkgate` are event-gated.
