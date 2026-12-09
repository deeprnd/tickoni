# Plan: Park/Wake for Idle Stem Tiles

> **Status:** Approved, 2026-12-07. Decisions D1–D5 recorded below by the
> owner. Implementation starts only after the Task 0 verification (decisions
> recorded here) — done.
>
> Task 5 and Task 6 verification — done on linux-x86, 2026-12-09: every stem
> tile parks (about 100 parks and 100 timeouts per second per idle tile);
> `test-integration-tk-infra-process` (heartbeat binary 9 passed, 0 skipped:
> idle park, cross-process wake, lost wake-up stress, HALT),
> `test-integration-tk-infra-tile` (the three metric park tests included),
> `test-integration-tk-domain`, `test-unit-tk` and `test-unit-fd` pass; the
> stress and HALT tests were shown RED with the Zig ring disabled. Native
> `fd_metric_tile.o` carries no Tickoni symbol. Six-target verification still
> pending (CI). See "Implementation notes" below for what the implementation
> settled that the design left open.
>
> Task 4 verification — done on linux-x86, 2026-12-08: the two new `topo_build`
> wake-object tests pass in the `test-unit-tk` chain (topo_build: all 89 tests
> pass); the existing topology and workspace tests are unchanged and pass; the
> `tk_wake` unit test passes. Six-target verification still pending.
>
> Task 2 verification — done on linux-x86, 2026-12-08: the perf baseline is
> recorded in the Task 2 section; the two new park integration tests fail on
> today's code (RED demonstrated with the gates flipped off, one run each) and
> are gated with `shouldSkip` until Tasks 5/6; the
> `test-integration-tk-infra-process` lane passes with them skipped (heartbeat
> binary: 5 passed, 2 skipped, 0 failed). The unit tests (item 2) were
> delivered under Tasks 3/4. Six-target verification still pending.
>
> **Decisions (owner, 2026-12-07):**
> - D1: Approved. Park/wake changes how tiles idle and adds a wake path to
>   every link.
> - D2: (b) Weak-link `os_sync_wait_on_address` and fall back to today's
>   bounded backoff on macOS older than 14.4. No platform minimum changes;
>   CI (macOS 15 and 26) runs the park path.
> - D3: (a) One full producer fence per loop iteration that published, so no
>   wake-up is ever lost, with at most 2 % regression on the saturated
>   payment pipeline. Fall back to (b) only if Task 7 exceeds that budget.
> - D4: Park timeout 10 ms, the same as `STEM_LAZY`.
> - D5: Keep the compile-time switch back to the backoff (native Firedancer
>   builds of metric, macOS older than 14.4 under D2 (b), rollback switch).
>
> Already decided by the owner on
> 2026-12-06: the metric tile is in scope, and `fd_metric_tile.c` may be
> changed to call Tickoni code even though it comes from upstream Firedancer.
>
> **Related:** [tile-orchestration.md](../../knowledge/tile-orchestration.md)
> ("Non-Blocking I/O Discipline", "Deviation: Park/Wake Instead of Pure
> Spin", "Staleness budget"), [tile-delivery-status.md](../tile-delivery-status.md),
> [testing-tickoni.md](../testing-tickoni.md),
> [platform-tiers.md](../../knowledge/platform-tiers.md).

**Goal:** a stem tile with no work sleeps in the kernel until a producer wakes
it, instead of waking on a timer to check. An idle tile then costs close to
nothing. The first event after a quiet spell crosses each tile in microseconds
instead of up to 0.8 ms. A tile with work never sleeps, as today.

---

## Current State

Every Tickoni tile is its own process running the `fd_stem` loop
(`src/disco/stem/fd_stem.c`). Upstream Firedancer spins forever on a pinned
core. Tickoni runs on shared cores, so its copy of the loop sleeps when idle
(`STEM_PRIVATE_IDLE`, `fd_stem.c:225`):

1. Spin for `STEM_IDLE_SPIN_MAX` (4096) idle iterations.
2. After that, end each idle iteration with `fd_log_sleep`. The sleep starts
   at 100 µs (`STEM_IDLE_SLEEP_NS`) and doubles up to 800 µs
   (`STEM_IDLE_SLEEP_MAX_NS`, commit `c861316de`).
3. Any progress resets both the spin count and the sleep.

The tile has no way to know when work will arrive, so it guesses how long to
sleep. That ties idle cost and response time together:

| Sleep | Idle wake-ups | Wait when an event arrives |
|---|---|---|
| Longer | fewer | longer |
| Shorter | more | shorter |

800 µs is the compromise, and the cap cannot simply go higher:

- An idle tile runs one housekeeping event per sleep, so its heartbeat interval
  is about `event_cnt` sleeps. With up to 20 events per tile and the
  supervisor's 100 ms stale threshold, the sleep must stay below about 1 ms
  (tile-orchestration.md, "Staleness budget").
- The cap stays below 1 ms so that `fd_log_sleep` keeps sub-millisecond
  resolution on every platform. On Windows, longer sleeps fall to the system
  timer tick (9 to 15.6 ms).

What this costs today. These are estimates from the constants and from the
measurements recorded in tile-orchestration.md; Task 2 measures them.

- **Latency for sparse traffic.** Once events are more than about 1.5 ms apart
  (the spin budget plus the 100 + 200 + 400 µs ramp), every event finds each
  tile in a 400–800 µs sleep. That is about 0.4 ms on average and 0.8 ms at
  worst per tile the event passes through, or about 1 ms on Windows. Each tile
  sleeps independently, so the waits add up: about 2.4 ms on average and 5–6 ms
  at worst through roughly six tiles in series. A retail workflow with an event
  every 10–100 ms is always in this regime.
- **Idle wake-ups.** One per 800 µs is about 1,250 per second per idle tile, or
  about 17,500 per second for a 14-tile topology doing nothing. On the Intel
  macOS VM runners, where one timer wake costs about 20 µs, that is roughly a
  third of a core (estimate). On laptops, frequent timer wake-ups keep the cores
  out of deep idle and drain the battery.

---

## Target State

An idle tile **parks**: it blocks in the kernel on a word in shared memory,
with a 10 ms timeout. A producer that publishes to a parked tile **wakes** it.
The wake-up carries no data; it only means "go and look". Fragments still
travel only through the tango mcache and dcache, and after every wake-up the
tile polls its inputs exactly as it does today.

| | Backoff (today) | Park/wake (target) |
|---|---|---|
| Idle wake-ups per tile | ~1,250/s | ~100/s (timeout only) |
| Idle wake-ups, ~14 tiles | ~17,500/s | ~1,400/s |
| Wait at one idle tile when an event arrives | avg ~0.4 ms, max 0.8 ms | one wake-up, tens of µs (to be measured) |
| Through ~6 tiles in series | avg ~2.4 ms, max ~5–6 ms | ~0.1–0.3 ms |
| Under load | spins, never sleeps | unchanged |
| Heartbeat age of an idle tile | below ~40 ms (event cycle) | one park timeout plus timer slack |
| HALT seen by an idle tile | within one sleep (≤ 0.8 ms) | at once (the supervisor wakes it) |
| HTTP request to an idle metric tile | answered within one sleep (≤ 0.8 ms) | answered within one park timeout (≤ 10 ms; about 16 ms on Windows) |

The right-hand column is an estimate until Task 7 measures it.

**What does not change:**
- the tango data path, flow control and credits;
- the `fd_stem` callback contract (`stem_helpers.h`);
- crash-only behaviour;
- the CNC heartbeat and the supervisor's staleness model;
- the busy path.

**Every stem tile parks, `metric` included.** Every `tk_*_stem.c` tile opts
in, `tkgate` included: it has no sockets (`tk_gate_stem.c`). `metric` opts in
too (owner decision, 2026-12-06), with one difference described under "The
metric tile" below. While idle, it polls its HTTP socket on every wake-up
rather than waiting on the socket. A Prometheus request to an idle metric tile
therefore waits up to one park timeout, the one place where park/wake is slower
than today.

### Why not something else

- **Raise the backoff cap.** This breaks the heartbeat budget and the Windows
  timer constraint above, and makes every sparse event slower.
- **Zig `std.Io` async.** The tile waits for another process to write shared
  memory, and `std.Io` cannot observe that. Its futex is process-private:
  `.private = true` on Linux and a non-shared `COMPARE_AND_WAIT` on macOS
  (`std/Io/Threaded.zig` in the pinned Zig). `std.Io.Evented` is also `void` on
  Windows, and the loop itself is C. Async adds a user-space scheduler for many
  tasks on one thread. A tile has one thread and one thing to wait for, so it
  needs only the kernel wait that every async runtime uses underneath when it
  is idle.
- **Merge tiles into one process.** This gives up per-tile crash isolation and
  future per-tile sandboxing to save a fixed handful of processes.
- **Idle with no wake-ups at all (no timeout).** The supervisor would have to
  treat a parked tile as alive without a heartbeat, which changes the health
  model. Out of scope.

---

## Design

### The wake object

Each tile owns one `wake` object in the app workspace, created by `topo_build`
next to its `cnc`:

```c
struct tk_wake {          /* one per tile, 128-byte aligned            */
  uint  seq;              /* bumped by whoever wakes the tile          */
  uint  sleeping;         /* 1 while the owner is parked               */
  uchar _pad[ 120 ];
  ulong park_cnt;         /* written by the owner only, own cache line */
  ulong rung_cnt;         /* wake-ups caused by a producer or HALT     */
  ulong timeout_cnt;      /* wake-ups caused by the timeout            */
};
```

- **Why `seq` and `sleeping` share a line.** Under load the owner never writes
  `sleeping` and producers only read it, so the line stays clean in every
  cache.
- **Why the counters sit on their own line.** The owner's increments never
  disturb the producers. Tests and diagnostics read the counters as health
  evidence.
- **Windows** also has a named event per wake object (see below). The handle
  belongs to each process, so it lives in that process's join state, not in
  shared memory.
- **Who uses the object.** Every producer of one of the tile's input links
  uses the tile's wake object writable, because it bumps `seq`.
- **How the owner is found.** A producer uses several wake objects, so
  scanning its `uses_obj_id` (as `tk_topo_find_tile_obj` does for `cnc`) would
  be ambiguous. The owner is recorded instead in topology props, one key per
  tile, the same pattern as the audit watermark key.

### The handshake

```c
/* consumer: the tile is idle after the spin budget */
s = load( w->seq );
store( w->sleeping, 1 );
fence();                                    /* full barrier            */
if( inputs_have_frags() || halt ) { store( w->sleeping, 0 ); return; }
os_wait( &w->seq, s, park_timeout );        /* sleeps only while seq==s */
store( w->sleeping, 0 );

/* producer: once per loop iteration that published */
fence();
for each consumer tile c of the outputs that advanced:
  if( load( c->sleeping ) ) { fetch_add( &c->seq, 1 ); os_wake( &c->seq ); }
```

**Why no wake-up is lost.** Each side writes its own state, fences, then reads
the other side's state. In every interleaving at least one side sees the other:
- either the consumer finds the new fragment before it sleeps,
- or the producer finds the consumer asleep and bumps `seq`.

If that bump lands between the consumer's re-check and its wait, the wait sees
`seq != s` and returns at once. The kernel compares the value and starts
sleeping as one step. On Windows, the auto-reset event remembers the signal
instead (see below).

**Correctness never depends on the wake-up.** A missed signal, a spurious
wake-up, an interrupted wait or a producer that dies mid-signal costs at most
one park timeout, and never a fragment.

### Stem loop changes (`fd_stem.c`)

All of the following sits behind a small set of macros that the including
tile defines (`STEM_IDLE_PARK_NS` plus join, prepare, wait, cancel and ring;
proposed names). `fd_stem.c` itself references no Tickoni symbol:
- `stem_helpers.h` maps the macros to the `tk_wake` helper for every
  `tk_*_stem.c`.
- `fd_metric_tile.c` maps them to function pointers in its context (see "The
  metric tile").

1. **Find consumers.** `STEM_(run)` already walks the topology to find the
   reliable consumers of each output (`fd_stem.c:865-889`). It now also
   collects every consumer tile of each output, reliable or not, without
   duplicates, and joins their wake objects. Two kinds of consumer are
   unreliable: tkdiag on the diagnostic links, and `metric`, which observes
   every channel (`wireLinkObserver` in `topo_build.zig`). It also joins the
   tile's own wake object.
2. **Idle state machine:** spinning → (spin budget used up) → flush → parked.
   - *Flush.* Run every async event once before the first park: credit returns
     to producers, credit receives, producer progress and housekeeping. No
     producer is then left short of credits by a consumer that went to sleep,
     and the heartbeat is fresh.
   - *Parked.* Park with the timeout. On return, run the housekeeping event
     (heartbeat and metrics), then poll the inputs. If the timeout fired and
     there is still no work, park again without spinning again; spinning 4096
     iterations every 10 ms would throw away the saving.
   - Any progress returns the tile to spinning, as today. Backpressure,
     `poll_in = 0` and `charge_busy` are not idle and never park, as today.
3. **Wake consumers after publishing.** At the top of each iteration, check
   whether any output's `out_seq` advanced since the last check. If so: one
   fence, then wake every parked consumer of those outputs. Do the same once
   when the loop exits. Checking at the top of the loop covers every
   `continue` path without touching `fd_stem_publish` or any tile callback.
4. **Keep the backoff.** With the park macro undefined or 0, or the metric
   hooks left NULL, the loop behaves exactly as today. That covers native
   Firedancer builds of the metric tile, gives a one-line rollback, and is the
   fallback on older macOS (decision D2).

### The metric tile

`metric` differs from the other tiles in two ways, and both decide its design.

**It observes every link.** It is a polled, unreliable consumer of every
channel, through the observer-input workspace (`wireLinkObserver`), so its link
metrics count every fragment. Producers therefore wake it like any other
consumer. Without that, a burst arriving while it is parked could overrun its
observer inputs before the timeout.

**It serves HTTP.** It answers Prometheus requests through `fd_http_server`.
Today `BEFORE_CREDIT` polls the server with timeout 0 on every iteration and
sets `charge_busy` while it serves (tile-orchestration.md, "A callback must
not do its own blocking idle wait").

It parks on its wake object like every other tile, and keeps polling HTTP with
timeout 0 on each wake-up:
- An HTTP request to an idle metric tile waits up to one park timeout (10 ms,
  about 16 ms on Windows).
- A request that arrives while metric is busy is served at once.
- Prometheus scrapes every few seconds, so 10 ms does not matter.

It does not wait on the socket and the wake word together. No single portable
wait covers both a socket and a shared-memory word:
- Linux and macOS would need an eventfd or pipe handed to every producer
  process.
- Windows would need `WSAEventSelect` plus an event.

That plumbing is not worth it for a metrics endpoint.

**How it calls Tickoni code.** `fd_metric_ctx_t` (`fd_metric_tile.h`) already
carries one Tickoni hook: `liveness`, a function pointer that
`tk_metric_tile.c` sets and that is NULL in native Firedancer. The park hooks
follow the same pattern:
- `tk_metric_tile.c` sets them to the `tk_wake` helper and joins metric's own
  wake object.
- `fd_metric_tile.c` defines the stem's park macros to call through those
  pointers.
- With the pointers NULL, the loop falls back to the backoff.

The owner allowed a direct call. The pointer is still preferred for one
reason: `fd_metric_tile.o` sits in Firedancer's Make-built `libfd_disco.a`,
which Tickoni links and so do the native `fdctl`, `firedancer` and `fddev`
apps. A direct call would leave an undefined Tickoni symbol in that library
for any native app built from this tree.

### Heartbeat and staleness

A parked tile writes its heartbeat on every wake-up. Its heartbeat age is
therefore at most one park timeout plus timer slack: about 10 ms on Linux and
macOS, and up to about 16 ms on Windows, where `WaitForSingleObject` rounds to
the timer tick. That is inside the supervisor's 100 ms threshold with more
margin than today, and it no longer depends on `event_cnt`.

A tile wedged in a callback still stops writing its heartbeat and is still
classified stale, and so is a tile stopped with SIGSTOP.

### Time-driven work

A parked tile still re-checks its timers at least once per park timeout:
- tkagnt's model and drain deadlines;
- the multipart receive timeouts in tkagnt and tkmodl (`tk_mp_rx_poll`);
- tkdiag's 100 ms OS-stats sample.

Task 5 confirms that no tile needs finer timing than 10 ms while idle. A tile
that does can stay out of park by setting `charge_busy` while its timer is
close, which is today's mechanism.

### HALT and external producers

- The supervisor's `signalHalt` (`src/app/tickoni/supervisor.zig:1094`) sets
  HALT as today, then wakes each tile. An idle topology then shuts down without
  waiting for timeouts.
- `link.Producer` (`src/tickoni/runtime/link/producer.zig`) publishes into a
  link from outside the tile graph (the ingest harness, the tkterm tests).
  After each publish it wakes every consumer of the link the same way: its
  destination tile, and `metric` when the topology has one.

---

## How Each OS Parks and Wakes

This is one small C helper with one file per OS, mirroring
`tk_os_stats_*.c`. Proposed API; Task 3 settles the final names:

```c
/* open this process's state for a wake object (Windows: the event handle) */
int  tk_wake_join( tk_wake_join_t * j, fd_topo_t const * topo, ulong wake_obj_id );
/* consumer: block until seq != seen_seq, a wake-up, or the timeout */
void tk_wake_park( tk_wake_join_t * self,  uint seen_seq, long timeout_ns );
/* producer and supervisor: wake the owner if it is parked */
void tk_wake_ring( tk_wake_join_t * other );
```

### Linux: shared futex

- **Wait:** `syscall( SYS_futex, &w->seq, FUTEX_WAIT, s, &timeout, NULL, 0 )`.
- **Wake:** `syscall( SYS_futex, &w->seq, FUTEX_WAKE, 1, NULL, NULL, 0 )`.
- **What makes it cross-process:** leaving out `FUTEX_PRIVATE_FLAG`. The kernel
  then identifies the wait by the shared page itself, not by the process's
  virtual address. Tiles that map the workspace at different addresses
  therefore wait on the same word.
- **Results:** woken, `ETIMEDOUT`, `EAGAIN` (the value had already changed) or
  `EINTR`. All four mean "poll the inputs".
- **Seccomp:** when per-tile seccomp arrives (postponed; see
  platform-tiers.md), `futex` must be on every tile's allow list.

### macOS: `os_sync_wait_on_address` (public since macOS 14.4)

- **Wait:** `os_sync_wait_on_address_with_timeout( &w->seq, s, 4,
  OS_SYNC_WAIT_ON_ADDRESS_SHARED, OS_CLOCK_MACH_ABSOLUTE_TIME, timeout_ns )`.
- **Wake:** `os_sync_wake_by_address_any( &w->seq, 4,
  OS_SYNC_WAKE_BY_ADDRESS_SHARED )`.
- **What makes it cross-process:** the `SHARED` flag on both calls. The header
  `os/os_sync_wait_on_address.h` describes it as "synchronizing among multiple
  processes by placing the addr in a shared memory region". The header ships
  with Zig, so cross-compiling works.
- **Results:** the wait returns at once if the value differs. Otherwise it
  returns when woken, or with `ETIMEDOUT`, `EINTR` or `EFAULT`. The wake call
  returns `ENOENT` when nobody is waiting, which is harmless.
- **Timer slack:** macOS may coalesce timers and stretch the timeout a little.
  The timeout only refreshes the heartbeat, so that is harmless.
- **Older macOS:** see decision D2.

### Windows: a named auto-reset event per tile

- **Why not `WaitOnAddress`:** it only works between threads of one process.
- **Naming:** each wake object gets an auto-reset event named from the
  workspace name and the tile id, for example `<wksp>.wake.<tile_id>`. It sits
  in the same session namespace that `fd_shmem_windows.c` uses for the
  workspace's named file mapping. The workspace is created exclusively, so the
  event name is unique per run.
- **Join:** the owner and each producer call `CreateEventA( NULL, FALSE, FALSE,
  name )`. It creates the event or opens the existing one, so start-up order
  does not matter. Handles close when the process exits.
- **Wait:** `WaitForSingleObject( h, timeout_ms )`. **Wake:** `SetEvent( h )`.
- **What replaces the compare step:** an auto-reset event stays signalled until
  one wait consumes it. A `SetEvent` that lands just before the wait is
  therefore remembered, and the wait returns at once. A leftover signal causes
  one harmless extra wake-up. `seq` is still bumped, so the protocol and the
  tests are the same on every OS.
- **Timing:** the timeout rounds up to the timer tick (up to about 16 ms). A
  wake-up from `SetEvent` is not tied to the tick.

---

## Files Touched

| File | Change |
|---|---|
| `doc/knowledge/tile-orchestration.md` | Rewrite "Deviation: Bounded Sleep Instead of Pure Spin" and "The same deviation in fd_stem" around park/wake, including how metric parks and polls HTTP on each wake-up. Update "Staleness budget" (heartbeat on every wake-up). Reword the futex anti-pattern as "unbounded": a bounded park that still observes HALT and writes the heartbeat is allowed. Record the measured numbers (Task 7). |
| `doc/execution/tile-delivery-status.md` | State that every link's consumer is woken by its producer, and that the wake counters are part of each tile's health evidence. |
| `doc/knowledge/platform-tiers.md`, `doc/execution/retail-runtime-support.md` | The macOS rule chosen in D2. |
| `doc/execution/testing-tickoni.md` | List the new tests in their lanes. |
| `src/tickoni/c_abi/shim/tk_wake.h` (new) | Wake object layout, join state, API. |
| `src/tickoni/c_abi/shim/tk_wake_linux.c`, `tk_wake_macos.c`, `tk_wake_windows.c` (new) | Per-OS join, park and ring, as described above. |
| `build-lib/lib/topo_run.zig`, `build-lib/lib/link_libs.zig`, `build-lib/lib/helpers.zig` | Compile the right `tk_wake_*.c` for each target, as is done for `tk_os_stats_*.c`. |
| `src/tickoni/c_abi/shim/topob.c` | New `wake` object type (footprint, align, a `new` that zeroes it), registered in the supervisor-side callbacks only, like `cnc`. Per-tile props key and a `tk_topo_wake_obj( topo, tile_id )` lookup. |
| `src/tickoni/c_abi/topob.zig` | Zig wrappers for the new topob functions. |
| `src/tickoni/runtime/topo_build.zig` | `createWakes` next to `createCncs`: one wake object per tile, used writable by its owner and by every producer tile of the owner's input links. For `metric`, that is every producer in the topology, because it observes every channel. Records the props key. |
| `src/disco/stem/fd_stem.c` | Consumer discovery and joins; idle state machine (flush, park, housekeeping on wake-up); waking consumers after publishing; fallback to the backoff. All behind the park macro. |
| `src/tickoni/c_abi/shim/stem_helpers.h` | Include `tk_wake.h` and define the park macros once, so every `tk_*_stem.c` opts in with no per-tile edits. |
| `src/tickoni/c_abi/wake.zig` (new) | Zig externs for join, ring and the counters, used by the supervisor, `link.Producer` and the tests. |
| `src/tickoni/runtime/link/handles.zig`, `factory.zig`, `producer.zig` | The link handle carries the wake objects of every consumer of the link (its destination tile and `metric`), and `Producer` wakes them after publishing. |
| `src/app/tickoni/supervisor.zig` | `signalHalt` wakes every tile after setting HALT. |
| `src/disco/metrics/fd_metric_tile.h` | `fd_metric_ctx_t` gains the park hooks (function pointers and the joined wake state) next to `liveness`, NULL in native Firedancer. |
| `src/disco/metrics/fd_metric_tile.c` | Define the stem's park macros to call through the ctx hooks, falling back to the backoff when they are NULL. `BEFORE_CREDIT` keeps polling HTTP with timeout 0, so it runs on every wake-up. |
| `src/tickoni/c_abi/shim/tk_metric_tile.c` | Join metric's wake object and set the park hooks to the `tk_wake` helper, next to where it sets `ctx->liveness`. Correct the header comment, which says metric has zero links: it observes every channel. |
| Unchanged | Every tile callback other than metric's park wiring; tango; `src/tickoni/runtime/link/wait.zig` (waits for credit stay as they are). |

---

## Tasks

The order follows AGENTS.md: decisions, then docs, then tests, then
implementation.

### Task 0: Owner decisions

| | Decision | Recommendation |
|---|---|---|
| D1 | Approve park/wake. It changes how tiles idle and adds a wake path to every link. | Approve. |
| D2 | macOS older than 14.4: (a) make 14.4 the documented minimum, or (b) weak-link the API and fall back to today's backoff when it is missing. | (b). It changes no platform minimum, and the fallback is today's code. CI (macOS 15 and 26) runs the park path. |
| D3 | Producer fence: (a) one full fence per loop iteration that published, so no wake-up is ever lost; or (b) no fence, so a rare lost wake-up costs one park timeout. Under (a), also set the allowed throughput regression. | (a), with at most 2% regression on the saturated payment pipeline. Fall back to (b) only if Task 7 exceeds that. |
| D4 | Park timeout. | 10 ms, the same as `STEM_LAZY`. Up to about 25 ms still fits the 100 ms threshold. |
| D5 | Keep the compile-time switch back to the backoff. | Keep it. It is the fallback for native Firedancer builds of metric and for macOS older than 14.4 under D2 (b), and it is the rollback switch. |

Verify: the decisions are recorded in this file's status block.

### Task 1: Docs

Update the documents listed in Files Touched to describe the target behaviour.
Verify: owner review.

### Task 2: Baseline and tests first

1. **Baseline.** Add the perf tests below and run them against today's backoff
   on all six targets. Record the numbers in this file.
2. **Unit tests (`test-unit-tk`, all six targets).**
   - `tk_wake`, using two threads on one shared mapping with the shared flags:
     - a wake-up reaches a parked waiter;
     - a `seq` that has already changed returns at once;
     - the timeout returns;
     - on Windows, a signal sent before the wait is not lost.
   - `topo_build`:
     - every tile has exactly one wake object under its props key;
     - every producer of a tile's input links uses that tile's wake object
       writable.
3. **Integration tests (`test-integration-tk-infra-process`).**
   - Extend `stem_liveness.zig`:
     - an idle topology parks: the park and timeout counters advance;
     - every heartbeat stays fresh and no tile is stale;
     - a tile stopped with SIGSTOP is still classified stale.
   - Cross-process wake-up: an external `link.Producer` publishes into a parked
     tile. The tile's `rung_cnt` advances and the fragment is consumed.
   - HALT of a fully parked topology completes promptly. Task 7 sets the bound
     from measurements.
   - Metric (`test-integration-tk-infra-tile`, metric file):
     - an idle metric tile parks: its counters advance and its heartbeat stays
       fresh;
     - an HTTP request to the idle tile is answered within one park timeout
       plus a margin set in Task 7;
     - under sparse traffic, its observer counts match the fragments
       published, with no new overruns.
   - Lost wake-up stress test:
     - Use a test build with a 1 s park timeout and a stale threshold above it.
     - Publish 1,000 single fragments at random gaps of 0–30 ms.
     - Every fragment must reach tkaudt within 100 ms.
     - A lost wake-up shows as a delay of about 1 s, far from any scheduling
       jitter.
4. **Perf tests (`test-perf-tk`).**
   - Idle cost: a payment pipeline idle for 10 s, with per-tile CPU time (from
     `tk_os_stats`) and wake-ups per second (from the counters).
   - First-event latency through the event spine, both after 1 s idle and with
     events at fixed 10 ms gaps.
   - Saturated throughput, for D3's budget.

Verify:
- the new tests that assert park behaviour fail on today's code;
- the perf tests report the baseline.

**Baseline — recorded 2026-12-08, linux-x86** (`test-perf-tk`,
`src/tickoni/test/perf/test_idle_park_baseline.zig`). The perf lane is
Linux-only by design, so these are the linux-x86 numbers; the other five
targets are captured by CI. The plan names a "payment pipeline"; no payment
topology exists, so the full event-spine process topology
(`topologies.eventSpineProcess`, 10 tiles) stands in — it is the only complete
pipeline and is what the existing placement perf test uses.

Idle cost — event spine idle for 10 s, per-tile CPU from `tk_os_stats`, wake
counters from each tile's wake object:

| tile | CPU over 10 s | % of one core |
|---|---|---|
| tkings | 60 ms | 0.60 |
| tknorm | 50 ms | 0.50 |
| tkdedu | 50 ms | 0.50 |
| tkpoly | 50 ms | 0.50 |
| tkaudt | 50 ms | 0.50 |
| tkrepl | 60 ms | 0.60 |
| metric | 290 ms | 2.90 |
| tkdiag | 110 ms | 1.10 |
| tkgate | 60 ms | 0.60 |
| tkport | 50 ms | 0.50 |
| **TOTAL** | **830 ms** | **8.30** |

Per-tile CPU is quantised to the OS process-stats tick (about 10 ms here), so
the small tiles read 50–60 ms. Wake counters (`park_cnt`, `rung_cnt`,
`timeout_cnt`) all read zero: no tile parks until Task 5 wires `fd_stem` to
`tk_wake`, so wake-ups per second is 0 today and becomes meaningful after
Task 5/6. This 8.30% aggregate is the number Task 7 reduces.

First-event latency (publish-to-audited through the spine):
- after a 1 s quiet spell: 6,686 µs
- at fixed 10 ms gaps (20 events): median 4,233 µs, max 7,034 µs

Saturated throughput (D3's budget baseline): 257 events back-to-back in
370 ms = 693.5 events/s.

**Integration tests — recorded 2026-12-08, linux-x86**
(`test-integration-tk-infra-process`).

`stem_liveness.zig` gained the wake-object readers (`wakeOf`,
`expectIdleTopologyParks`, which also runs the existing SIGSTOP-stale check
after the park window); `test_stem_heartbeat.zig` gained two tests: "an idle
topology parks: wake counters advance while every heartbeat stays fresh" and
"an external publish wakes a parked tile and the fragment is consumed". Both
are gated with `shouldSkip = true` until Task 5 (tiles park) and Task 6
(producers ring). The Verify bar below requires them to fail on today's code
and the runner has no expected-failure mechanism, so the gate keeps the lane
green while RED is demonstrated on demand by flipping the gate off.

RED (gates flipped off, one run each):
- the idle-park test fails with `IdleStemTileDidNotPark`; every one of the 10
  stem tiles prints `parked +0, timed out +0 (did not park)` over the 2 s
  window;
- the cross-process test fails with `TileNeverParked`: no tile ever sets
  `sleeping`, so the 5 s park wait expires even after a published fragment.

GREEN (gates on): the lane passes end to end — the heartbeat binary reports
`5 passed; 2 skipped; 0 failed` and the full lane exits 0.

Deferred, per the plan's own task dependencies: the lost-wakeup stress test
needs the 1 s park-timeout test build that arrives with Task 5; the metric
tile's park/HTTP-margin test needs Task 7's margin; the HALT promptness bound
is set from Task 7 measurements.

### Task 3: Per-OS wake helper and build wiring

`tk_wake.h`, the three `tk_wake_*.c` files, and compiling them for each target.
Verify: the Task 2 unit tests pass on all six targets.

### Task 4: Topology wake objects

`topob.c`, `topob.zig` and `topo_build.zig`. Verify: the new topology unit
tests pass, and the existing topology and workspace tests are unchanged.

Verification — done on linux-x86, 2026-12-08 (see status block). The two new
`topo_build` wake-object tests pass; topo_build is all 89 tests; the existing
topology and workspace tests are unchanged and pass; `tk_wake` passes. The
remaining targets are covered by the Task 2/3 six-target run.

### Task 5: Park and wake in `fd_stem` and the metric tile

`fd_stem.c` and `stem_helpers.h`, then `fd_metric_tile.h`,
`fd_metric_tile.c` and `tk_metric_tile.c`. Also:
- audit each tile's time-driven work against the park timeout, and list the
  result in tile-orchestration.md;
- confirm that no Make target still built from this tree breaks because of
  the metric change (the hooks are function pointers, so none should).

Verify:
- `test-integration-tk-infra` (the metric tests included) and
  `test-integration-tk-domain` pass on all six targets;
- the liveness tests pass;
- `test-unit-fd` passes.

### Task 6: External producer and HALT

`handles.zig`, `factory.zig`, `producer.zig`, `wake.zig` and `supervisor.zig`.
Verify: the cross-process wake-up, HALT and stress tests pass.

**Implementation notes (2026-12-09).** Points the design left open, settled
in Tasks 5 and 6:

- *Re-check before the wait.* `fd_stem` re-checks every input and the
  shutdown condition between PREPARE (mark parked, full fence) and WAIT, as
  "The handshake" requires; the macro contract gained that ordering, and
  `STEM_IDLE_PARK_JOIN` gained the stem `ctx` (the metric tile needs it to
  find its hooks).
- *Held fragments.* A fragment held upstream (`BEFORE_FRAG` < 0: tkaudt,
  tkagnt) stays in its input, so the re-check would always find it and the
  tile would spin. That path keeps the bounded backoff, as it behaved before
  park/wake. Recorded in tile-orchestration.md.
- *Kernel wait unavailable.* When `tk_wake_park` reports the wait cannot run
  (macOS older than 14.4 under D2 (b)), the tile logs one warning and idles on
  the bounded backoff for the rest of the run; it keeps ringing its consumers.
- *Windows event name.* `<workspace name>.wake.<gaddr>`, formed in one place
  (`tk_wake_join_gaddr`, `topob.c`) from the shared workspace's own name and
  the wake object's address, so the stem tiles (by tile id), the supervisor and
  external producers (by gaddr from `LinkHandles`) form the same name.
- *Counting.* A wait that finds `seq` already changed counts as a ring on every
  OS (only a ring bumps `seq`); Linux previously did not count it.
- *External producers.* `LinkHandles` carries the wake objects of every
  consumer tile of the link (`wake_gaddrs`, at most 2: the destination and
  metric), resolved by the supervisor from the topology
  (`tk_topo_link_consumer_wakes`); `link.Producer` fences once and rings them
  after every publish. `factory.zig` needed no change: a link made outside a
  topology has no consumers to wake. `Supervisor.linkHandles` now fails
  (instead of returning null) and fails closed when a consumer has no wake
  object.
- *Stress-test build.* The 1 s park timeout is a test-build hook
  (`ProcessConfig.park_timeout_ns` → `LaunchSpec.park_timeout_ns`, v6 →
  `tk_stem_park_timeout_set` in `tango.c`), the same mechanism as the
  liveness faults, rather than a second binary. The HALT test uses 3 s, so a
  missing HALT ring outlasts the supervisor's stop grace.

### Task 7: Measure and record

Run the perf tests on all six targets and compare them with the Task 2
baseline. Record the numbers in tile-orchestration.md, the way the current
backoff numbers are recorded there. Verify:
- idle wake-ups per tile are about one per park timeout (≈100/s at 10 ms);
- throughput stays within D3's budget;
- first-event latency is below the baseline.

**Measured — 2026-12-09, linux-x86 (6 cores), `test-perf-tk`.** The Task 2
baseline above was taken on a different day and its idle CPU does not
reproduce (the backoff measured 29–32 % aggregate today against 8.3 % then),
so the comparison below is same-day: the backoff column is this build with
the D5 rollback switch (`STK_IDLE_PARK_NS 0`: every stem tile on the backoff,
`metric` still parking through its hooks), two runs each.

| | Backoff (rollback) | Park/wake |
|---|---|---|
| Idle CPU, 10-tile spine, aggregate | 29.2 / 30.5 / 32.0 % of one core | 6.6 / 6.7 / 6.8 / 7.0 % |
| Idle CPU per pipeline tile | 2.9–3.1 % | 0.4–0.6 % |
| Idle CPU, tkdiag | 5.0 % | 2.4 % |
| Idle wake-ups per tile | backoff sleeps (not counted) | 99/s (one per 10 ms timeout, 0 rung) |
| First event after 1 s idle | 3,317 / 4,804 / 4,892 µs | 830 / 823 / 909 / 2,541 µs |
| Events at 10 ms gaps, median | 4,298 / 4,815 / 4,841 µs | 734 / 782 / 977 / 978 µs |
| Saturated drain, events/s | 1,231 / 1,273 / 1,335 | 1,104 / 1,159 / 1,162 |

From the integration tests on the same host: HALT of a parked topology 30–73
ms (bound 1 s); an HTTP request to a parked metric tile at worst 26.9 ms (bound
10 ms + 90 ms); 1,000 sparse events with a 1 s park timeout, worst
publish-to-audited 8.1–13.4 ms (no wake-up lost).

Verify results:
- idle wake-ups: **met** (99/s per tile);
- first-event latency: **met** (about 5× lower);
- throughput: **not met.** The drain is 6–13 % slower than the backoff,
  against D3's 2 % budget. D3's fallback (b), no producer fence, does not
  recover it: measured the same way it drains 1,135 / 1,127 events/s. The
  fence is not the cost. Per-tile CPU over the drain points at the observers
  rung on every fragment (the risk table's last row): tkdiag 29.1 % of a core
  against 11.2 % on the backoff, metric 53.1 % against 42.3 %, tkaudt 14.5 %
  against 4.7 %, on a 6-core host running ten tiles and the harness. The
  measured "saturated" drain runs at about 1,200 events/s, so tiles idle
  between events and every hop pays a wake-up. **Open for the owner:** accept,
  or change how unreliable observers are woken (for example, not ringing
  `metric` and tkdiag per fragment and letting them catch up on their
  timeout, at the cost of overrun risk on their inputs). Six-target numbers
  are pending CI.

---

## Risks

| Risk | Mitigation |
|---|---|
| A handshake bug loses wake-ups. | It costs latency only, bounded by the park timeout. The stress test makes a lost wake-up unmistakable. |
| The producer fence costs throughput. | Measured against D3's budget, with the fence-free variant as the fallback. |
| A tile's timers are checked only every 10 ms while it is idle. | Audited in Task 5. A tile that needs finer timing stays busy while its timer is close. |
| The Windows timeout rounds up to about 16 ms. | Still inside the 100 ms threshold. Wake-ups from a producer are not tied to the tick. |
| A future per-tile seccomp policy blocks `futex`. | Listed for the seccomp work. |
| Virtual machines wake threads more slowly. | Still far below 0.8 ms. Measured on the VM runners in Task 7. |
| An HTTP request to an idle metric tile waits up to one park timeout (about 16 ms on Windows). | Prometheus scrapes every few seconds. A request that arrives while metric is busy is served at once. The bound is tested in Task 2. |
| Metric is woken by every publish while it is parked, because it observes every link. | A wake-up happens only while it sleeps; after one, it spins for the spin budget and catches the following hops without further wake-ups. Measured in Task 7. |

## Out of Scope

- Idle with no wake-ups at all (no timeout), which needs a change to the
  supervisor's health model.
- Making metric wait on its socket and its wake word together; see "The
  metric tile".
- Zig `std.Io`, and live model-provider I/O for `tkmodl`, which is a separate
  design question.
