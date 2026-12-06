/* tk_audit_stem.c — Stem fd_stem tile for tkaudt.

   Appends records in global tkings ingress-ordinal order. Inputs from
   tknorm and tkdedu carry rejected events directly to the audit chain.
   Run-end controls close each event input after its last event.

   Stem tile behavior, per the fd_stem callback contract in stem_helpers.h:
   - DURING_FRAG: validate framing and build the AuditEvent into the next,
     still-uncommitted ring slot, leaving seq/prev_hash/record_hash unset.
     Commits nothing: audit_count and prev_hash are untouched, so a fragment
     fd_stem later abandons as an overrun leaves only an unobserved slot that
     the next fragment overwrites.
   - AFTER_FRAG: stamp seq and prev_hash, compute record_hash via SipHash1-3,
     advance the hash chain and audit_count, bump counters, publish progress,
     apply the event gate.  tkaudt is a sink (no pipeline output), so its only
     publish is the optional diagnostic fragment to tkdiag (stem_diag.h), sent
     last, over an unreliable link.
   - AFTER_CREDIT: not defined — tkaudt has no fragment-independent work.
   - SHOULD_SHUTDOWN: exit on the supervisor's CNC HALT signal

   Case order (a tkcase input, the workflow topologies): the run's case
   creation record is the first record of the chain, and its completion record
   the last of the case.  Every other input is held upstream (BEFORE_FRAG -1)
   until the creation record is committed; the completion record is held here
   until the policy record and, in ordered mode, the agent record of every event
   the case holds are committed.  The event gate also waits for it.

   Replay result (a tkrepl input, which only a topology with tkcase has): the
   verdict of replaying the closed case's capsule, one RECORD_REPLAY_RESULT
   record.  Its input is held upstream until the completion record is
   committed, so it is the chain's last record, and the event gate waits for it
   too.
*/

#define _GNU_SOURCE

#include "firedancer.h"
#include "audit_schema.h"
#include "tk_capability_envelope.h"
#include "tickoni/c_abi/shim/stem_helpers.h"
#include "tickoni/c_abi/shim/stem_diag.h"

#include "../../../disco/topo/fd_topo.h"
#include "../../../ballet/siphash13/fd_siphash13.h"
#include "../../../util/wksp/fd_wksp.h"

#include <string.h>
#include <stddef.h>
#include <stdlib.h>

/* Fixed header values — not carried in TkEvent but needed for the audit
   record and its hash chain. */
#define AUDIT_RUN_ID        1ULL
#define AUDIT_LOGICAL_ACTOR 0ULL
#define AUDIT_POLICY_VER    "v1"

/* The host platform every record names in header.platform_tier: provenance
   only (doc/knowledge/platform-tiers.md, "Audit"), so the record hash does not
   cover it and the same inputs chain identically on every OS. */
#if FD_HAS_LINUX
#define TK_AUDIT_HOST_OS "linux"
#elif FD_HAS_MACOS
#define TK_AUDIT_HOST_OS "macos"
#elif FD_HAS_WINDOWS
#define TK_AUDIT_HOST_OS "windows"
#else
#define TK_AUDIT_HOST_OS "unknown"
#endif
#if defined(__x86_64__) || defined(_M_X64)
#define TK_AUDIT_HOST_ARCH "x86_64"
#elif defined(__aarch64__) || defined(_M_ARM64)
#define TK_AUDIT_HOST_ARCH "arm64"
#else
#define TK_AUDIT_HOST_ARCH "unknown"
#endif
#define TK_AUDIT_HOST_PLATFORM TK_AUDIT_HOST_OS "-" TK_AUDIT_HOST_ARCH

/* We need access to the topo helper function.
   tk_topo_run_tile.c declares tk_topo_find_tile_obj as an extern. */
extern ulong tk_topo_find_tile_obj( fd_topo_t const * topo, ulong tile_id, char const * obj_type );
extern ulong tk_topo_audit_watermark_obj( fd_topo_t const * topo );

/* ─── Context ───

   tk_audit_ctx_t MUST be defined BEFORE the STEM_CALLBACK_CONTEXT_TYPE
   macro expansion in fd_stem.c. fd_stem.c uses this type to declare
   'ctx' in its stem_run function, so it must be a complete type at
   the point of the #include. */
/* Most inputs one tkaudt may have: Firedancer's per-tile input limit
   (FD_TOPO_MAX_TILE_IN_LINKS), also Tickoni's LaunchSpec input capacity. */
#define TKAUDT_MAX_INPUTS 128UL

/* Records held for ordering: model records waiting for their agent record,
   and agent records waiting for their model record.  The approved bound for
   the audit reorder buffer. */
#define TKAUDT_HOLD 64UL

/* TOOL and ADAPTER inputs come from the tktool and tkadpt placeholders of the full
   workflow.  No tool or adapter audit record exists yet, so these links are bound
   (the topology declares them) and carry nothing: a fragment that arrives on one
   is not audited. */
enum { TKAUDT_ROLE_EVENT = 0, TKAUDT_ROLE_MODEL = 1, TKAUDT_ROLE_AGENT = 2, TKAUDT_ROLE_IDLE = 3, TKAUDT_ROLE_CASE = 4, TKAUDT_ROLE_REPLAY = 5 };

typedef struct {
    /* Audit state */
    uint64_t audited;           /* Total fragments processed */

    /* CNC reference for shutdown detection and progress reporting */
    void     *cnc;

    /* Scratch-allocated audit records ring buffer */
    uint64_t audit_count;
    uint64_t prev_hash;

    /* Tile pointer for allow_shutdown */
    fd_topo_tile_t const *tile;

    /* Scratch-allocated audit record ring buffer pointer.
       Points into scratch space (computed in privileged_init). */
    AuditEvent *audit_records;

    /* Event count gating (Phase 3.4).
       Set from TKAUDT_EVENT_COUNT env var. Tile exits when
       audited >= event_count, regardless of idle ticks. */
    uint64_t event_count;
    int32_t  input_exhausted;

    /* Staging flag: set by DURING_FRAG once the record is built into the
       uncommitted ring slot, cleared by AFTER_FRAG once it is committed. */
    int32_t  stage_valid;
    /* Set by DURING_FRAG when it refuses a fragment (unknown input, chunk out
       of range, wrong sig, size, wire version or field value); AFTER_FRAG,
       reached only for an intact fragment, counts it in `rejected`. */
    int32_t  stage_reject;

    /* Per-input fragment bounds.  tkaudt is a fan-in sink (the spine event link
       plus one model-audit link per tkmodl instance), and each input has its
       own dcache, so each has its own chunk range: a chunk that is valid for
       one input can lie outside another's, and each input's chunks resolve
       against its own workspace join. */
    ulong         in_cnt;
    stk_link_in_t in[TKAUDT_MAX_INPUTS];

    /* What each input carries, bound by producer identity at init (not by sig
       alone): a spine event link, a tkmodl model-audit link, or the
       tkagnt agent-audit link. */
    uint8_t  in_role[TKAUDT_MAX_INPUTS];

    /* Ordered mode (the topology has an agent input).  Model records are held
       until the agent record with the same agent_seq arrives, and records are
       committed per admission ordinal: the model record (if any), then the
       agent record.  The committed sequence then does not depend on the order
       in which model completions reach tkaudt.  Without an agent input every
       record commits on arrival, as before. */
    int      ordered;
    uint64_t next_agent_seq;      /* admission ordinal to commit next; starts at 1 */
    uint64_t agent_committed;     /* agent records committed */
    /* Event order (ordered mode with a spine event input).  The chain is one
       sequence in event order: for event n, its policy record, then (if the run
       has one) its model record, then its agent record.  Policy records arrive
       in event order and agent runs are admitted in event order, so the n-th of
       each belong together.  A policy record is taken only once the agent record
       of the previous event is committed (BEFORE_FRAG), and an agent record is
       committed only once the policy record of its own event is. */
    int      has_event_input;   /* a spine event link feeds an ordered tkaudt */
    uint64_t event_committed;   /* policy records committed (ordered mode) */
    uint64_t dispatched_committed; /* event records that require an agent record */
    uint64_t source_next[TK_EVENT_SOURCE_CNT];
    uint64_t end_source_next[TK_EVENT_SOURCE_CNT];
    uint64_t end_ordinal;
    uint8_t  event_input_end[TKAUDT_MAX_INPUTS];
    uint8_t  event_input_held[TKAUDT_MAX_INPUTS];
    uint64_t event_input_held_ordinal[TKAUDT_MAX_INPUTS];
    ulong    event_input_cnt;
    ulong    event_end_cnt;
    int      end_target_set;
    int      event_end_complete;
    uint64_t rejected;            /* records refused: malformed, late, duplicate, out of order, or no room */

    /* Committed-order watermark (fseq, single writer).  Holds the admission
       ordinal of the last agent record committed; ULONG_MAX before the first.
       NULL when the topology has no watermark. */
    ulong *  watermark;

    /* Case order (a tkcase input): see the file comment.  One case per run. */
    int      has_case_input;
    int      case_opened;         /* the creation record is committed */
    int      case_open_held;
    AuditEvent case_open_ev;
    uint64_t case_seen;
    int      case_closed;         /* the completion record is committed */
    uint64_t case_id;             /* the creation record's */
    int      case_close_held;     /* a completion record waits for the case's last records */
    uint64_t case_close_events;   /* ... the number of events it closes over */
    AuditEvent case_close_ev;

    /* Replay result (a tkrepl input): see the file comment. */
    int      has_replay_input;
    int      replay_committed;    /* the replay result record is committed */

    /* The record DURING_FRAG built, awaiting AFTER_FRAG. */
    uint8_t  stage_role;
    uint64_t stage_seq;           /* model: request_id; agent: agent_seq; case: event_count */
    uint8_t  stage_has_model;     /* agent: a model record precedes it */
    uint8_t  stage_is_end;
    uint8_t  stage_source;
    uint8_t  stage_dispatched;
    uint64_t stage_ordinal;
    uint64_t stage_source_offset;
    TkEventRunEnd stage_end;
    AuditEvent stage;

    ulong    model_held_cnt;
    ulong    agent_held_cnt;
    ulong    agent_held_head;
    struct { int valid; uint64_t seq; AuditEvent ev; }                      model_held[TKAUDT_HOLD];
    struct { uint64_t seq; uint8_t has_model; AuditEvent ev; }              agent_held[TKAUDT_HOLD];

    /* Optional diagnostic link to tkdiag (stem_diag.h).  tkaudt is a sink: it
       has no pipeline output, so this is its only output link. */
    stk_diag_out_t diag;

    /* The run's identity (doc/knowledge/version-identity.md, section 3), from
       the tile's configuration: every record's header carries it, and the
       record hash covers it. */
    uint8_t release_version[64];
    uint8_t release_commit[64];
    uint8_t manifest_id[64];
} tk_audit_ctx_t;

#define TKAUDT_CTX_ALIGN alignof(tk_audit_ctx_t)
#define TKAUDT_AUDIT_CAPACITY 16384

/* The exact fragment size a role's input carries.  One definition for
   DURING_FRAG's size check and unprivileged_init's MTU check.  An IDLE input
   carries no record, so it only needs a dcache. */
static inline ulong
tk_audit_role_frag_sz( uint8_t role ) {
    switch( role ) {
    case TKAUDT_ROLE_CASE:   return sizeof(TkCaseAuditMsg);
    case TKAUDT_ROLE_REPLAY: return sizeof(TkReplAuditMsg);
    case TKAUDT_ROLE_MODEL:  return sizeof(ModelAuditMsg);
    case TKAUDT_ROLE_AGENT:  return sizeof(TkAgentAuditMsg);
    case TKAUDT_ROLE_IDLE:   return 1UL;
    default:                 return (ulong)TK_EVENT_SIZE;
    }
}

/* Forward declarations for Firedancer callback typedefs (2 params each).
   All callback functions MUST be static — they are used by the
   STEM_CALLBACK_* macros which fd_stem.c expands into calls within
   stem_run. If they were non-static, fd_stem.c's implicit declaration
   would conflict with these static definitions.

   DURING_FRAG needs a forward declaration because fd_stem.c calls it
   before the static definition below. privileged_init/unprivileged_init do
   not need forward declarations for the template; Firedancer infrastructure
   calls them directly. */
static void tk_audit_privileged_init( fd_topo_t const * topo, fd_topo_tile_t const * tile );
static void tk_audit_unprivileged_init( fd_topo_t const * topo, fd_topo_tile_t const * tile );
static int  tk_audit_before_frag( tk_audit_ctx_t * ctx, ulong in_idx, ulong seq, ulong sig );
static int  tk_audit_returnable_frag( tk_audit_ctx_t * ctx, ulong in_idx, ulong seq, ulong sig,
                                      ulong chunk, ulong sz, ulong ctl, ulong tsorig, ulong tspub,
                                      fd_stem_context_t * stem );
static void tk_audit_during_frag( tk_audit_ctx_t * ctx, ulong in_idx, ulong seq, ulong sig,
                                   ulong chunk, ulong sz, ulong ctl );
static void tk_audit_after_frag( tk_audit_ctx_t * ctx, ulong in_idx, ulong seq, ulong sig,
                                  ulong sz, ulong tsorig, ulong tspub, fd_stem_context_t * stem );
static void tk_audit_run( fd_topo_t * topo, fd_topo_tile_t * tile );

/* Generate an audit-specific static stem specialization. */
#define STEM_NAME         tkaudt
#define STEM_BURST        (1UL)
#define STEM_LAZY         ((long)10e6)
#define STEM_CALLBACK_CONTEXT_TYPE  tk_audit_ctx_t
#define STEM_CALLBACK_CONTEXT_ALIGN TKAUDT_CTX_ALIGN
#define STEM_CALLBACK_DURING_HOUSEKEEPING(ctx) stk_cnc_liveness( (ctx)->cnc )
#define STEM_CALLBACK_BEFORE_FRAG   tk_audit_before_frag
#define STEM_CALLBACK_DURING_FRAG   tk_audit_during_frag
#define STEM_CALLBACK_RETURNABLE_FRAG tk_audit_returnable_frag
#define STEM_CALLBACK_AFTER_FRAG    tk_audit_after_frag
#define STEM_CALLBACK_SHOULD_SHUTDOWN(ctx) \
  ( (ctx)->input_exhausted || \
    ( (ctx)->cnc && fd_cnc_signal_query( (fd_cnc_t *)(ctx)->cnc ) == FD_CNC_SIGNAL_HALT ) )

#include "../../../disco/metrics/fd_metrics.h"
#include "../../../disco/stem/fd_stem.c"

#undef STEM_NAME
#undef STEM_CALLBACK_CONTEXT_TYPE
#undef STEM_CALLBACK_CONTEXT_ALIGN
#undef STEM_CALLBACK_DURING_HOUSEKEEPING
#undef STEM_CALLBACK_BEFORE_FRAG
#undef STEM_CALLBACK_DURING_FRAG
#undef STEM_CALLBACK_RETURNABLE_FRAG
#undef STEM_CALLBACK_AFTER_FRAG
#undef STEM_CALLBACK_SHOULD_SHUTDOWN

/* ─── Scratch footprint and alignment ─── */

/* Alignment of the whole tile scratch object: the context and the audit-record
   ring both live in this one block, which tk_audit_scratch_footprint_tile()
   lays out from offset 0, so the object's base must satisfy the strictest of
   them.  Derived from the context struct rather than restated as a literal —
   this is the single definition of tkaudt's scratch alignment, and topob.c
   reads it back through tk_audit_scratch_align(). */
static ulong
tk_audit_scratch_align_tile( void ) {
    return TKAUDT_CTX_ALIGN;
}

static ulong
tk_audit_scratch_footprint_tile( fd_topo_tile_t const * tile ) {
    (void)tile;
    ulong footprint = fd_ulong_align_up( sizeof(tk_audit_ctx_t), TKAUDT_CTX_ALIGN );
    /* audit_records follows the aligned context in the same scratch object. */
    footprint = fd_ulong_align_up( footprint, alignof(AuditEvent) );
    footprint += sizeof(AuditEvent) * TKAUDT_AUDIT_CAPACITY;
    return footprint;
}

/* ─── Callbacks ───

   privileged_init / unprivileged_init match the Firedancer typedef
   (fd_topo_run_tile_t.privileged_init and .unprivileged_init).
   They take 2 params: (fd_topo_t const *, fd_topo_tile_t const *).

   ctx is retrieved from scratch via fd_topo_obj_laddr(topo, tile->tile_obj_id).
   This matches the tk_metric_tile.c pattern exactly.
*/

/* The record array sits directly after the context in the tile's scratch
   object.  This is the single definition of that offset: privileged_init uses
   it to set ctx->audit_records, and the test accessors below use it to find
   the array from a scratch base.  They cannot share ctx->audit_records —
   that pointer is an address in the tile process, and the supervisor maps the
   same workspace at a different base, so a cross-process read must recompute
   the offset from its own scratch pointer. */
static inline AuditEvent *
tk_audit_records_of( tk_audit_ctx_t * ctx ) {
    return (AuditEvent *)fd_ulong_align_up( (ulong)ctx + sizeof(tk_audit_ctx_t),
                                            alignof(AuditEvent) );
}

static void
tk_audit_privileged_init( fd_topo_t const * topo, fd_topo_tile_t const * tile ) {
    (void)topo;
    (void)tile;

    void * scratch = fd_topo_obj_laddr( (fd_topo_t *)topo, tile->tile_obj_id );
    tk_audit_ctx_t * ctx = STK_GET_CTX(tk_audit_ctx_t, scratch, TKAUDT_CTX_ALIGN);

    /* Scratch is already zeroed by Firedancer. Initialize explicitly. */
    ctx->audited = 0;
    ctx->cnc = NULL;
    ctx->audit_count = 0;
    ctx->prev_hash = AUDIT_INITIAL_HASH;
    ctx->tile = tile;
    ctx->event_count = 0;
    ctx->input_exhausted = 0;
    ctx->stage_valid = 0;
    ctx->next_agent_seq = 1UL;

    /* Event count for shutdown gating (Phase 3.4), from the tile's own
       configuration (tk_tile_configure, from TopologySpec), never the
       environment, which can differ between the supervisor and a child. */
    ctx->event_count = tile->tickoni.event_count;

    /* The run's identity, copied once: the tile configuration is set before
       the topology is finished and never changes. */
    memcpy( ctx->release_version, tile->tickoni.release_version, sizeof(ctx->release_version) );
    memcpy( ctx->release_commit,  tile->tickoni.release_commit,  sizeof(ctx->release_commit)  );
    memcpy( ctx->manifest_id,     tile->tickoni.manifest_id,     sizeof(ctx->manifest_id)     );

    /* Point audit_records at the scratch block that follows the context.
       This is the same memory region reserved by scratch_footprint_tile. */
    ctx->audit_records = tk_audit_records_of( ctx );

    FD_LOG_NOTICE(( "tkaudt: privileged init ctx=%p records=%p count=%lu",
                    ctx, ctx->audit_records, (unsigned long)TKAUDT_AUDIT_CAPACITY ));
}

/* Binds input `i` to its producer's identity.  Deny by default: a spine event
   link comes from a spine tile, or from outside the tile graph (no producer: a
   link fed by a test harness); any other producer is a topology this tile does
   not audit. */
static uint8_t
tk_audit_input_role( fd_topo_t const * topo, fd_topo_tile_t const * tile, ulong i ) {
    char const * producer = NULL;
    for( ulong t=0UL; t<topo->tile_cnt && !producer; t++ ) {
        fd_topo_tile_t const * other = &topo->tiles[t];
        for( ulong o=0UL; o<other->out_cnt; o++ )
            if( other->out_link_id[o]==tile->in_link_id[i] ) { producer = other->name; break; }
    }
    if( !producer ) return TKAUDT_ROLE_EVENT;
    if( strcmp( producer, TILE_ID_TKMODL )==0 ) return TKAUDT_ROLE_MODEL;
    if( strcmp( producer, TILE_ID_TKAGNT )==0 ) return TKAUDT_ROLE_AGENT;
    if( strcmp( producer, TILE_ID_TKTOOL )==0 ||
        strcmp( producer, TILE_ID_TKADPT )==0 ) return TKAUDT_ROLE_IDLE;
    if( strcmp( producer, TILE_ID_TKCASE )==0 ) return TKAUDT_ROLE_CASE;
    if( strcmp( producer, TILE_ID_TKREPL )==0 ) return TKAUDT_ROLE_REPLAY;
    if( strcmp( producer, TILE_ID_TKINGS )==0 || strcmp( producer, TILE_ID_TKNORM )==0 ||
        strcmp( producer, TILE_ID_TKDEDU )==0 || strcmp( producer, TILE_ID_TKPOLY )==0 )
        return TKAUDT_ROLE_EVENT;
    FD_LOG_ERR(( "tkaudt: input link %lu is produced by %s, which has no audit record", i, producer ));
}

static void
tk_audit_unprivileged_init( fd_topo_t const * topo, fd_topo_tile_t const * tile ) {
    /* ctx lives in scratch. MUST match stem_run's alignment. */
    void * scratch = fd_topo_obj_laddr( (fd_topo_t *)topo, tile->tile_obj_id );
    tk_audit_ctx_t * ctx = STK_GET_CTX(tk_audit_ctx_t, scratch, TKAUDT_CTX_ALIGN);

    /* Find the CNC for this tile and set ctx->cnc for shutdown detection. */
    STK_UNPRIV_INIT(topo, tile, ctx);

    /* A sink: no pipeline output, only the optional diagnostic link. */
    stk_diag_out_init( &ctx->diag, topo, tile, 0UL );

    if( FD_UNLIKELY( tile->in_cnt<1UL || tile->in_cnt>TKAUDT_MAX_INPUTS ) )
        FD_LOG_ERR(( "tkaudt: expected 1..%lu input links, found %lu", TKAUDT_MAX_INPUTS, tile->in_cnt ));
    ctx->in_cnt = tile->in_cnt;

    for( ulong i=0UL; i<tile->in_cnt; i++ ) {
        ctx->in_role[i] = tk_audit_input_role( topo, tile, i );
        if( ctx->in_role[i]==TKAUDT_ROLE_AGENT ) ctx->ordered = 1;
        /* Per-input fragment bounds, sized for the record this input carries:
           a short MTU would let a full-size fragment near the watermark read
           past the dcache.  Fail closed: an unjoined workspace or a missing
           dcache has no range to check against. */
        stk_link_in_init( &ctx->in[i], topo, tile, i, tk_audit_role_frag_sz( ctx->in_role[i] ) );
    }
    for( ulong i=0UL; i<tile->in_cnt; i++ ) {
        if( ctx->in_role[i]==TKAUDT_ROLE_EVENT ) { ctx->has_event_input = 1; ctx->event_input_cnt++; }
        if( ctx->in_role[i]==TKAUDT_ROLE_CASE ) {
            if( FD_UNLIKELY( ctx->has_case_input ) )
                FD_LOG_ERR(( "tkaudt: more than one case-audit input" ));
            ctx->has_case_input = 1;
        }
        if( ctx->in_role[i]==TKAUDT_ROLE_REPLAY ) {
            if( FD_UNLIKELY( ctx->has_replay_input ) )
                FD_LOG_ERR(( "tkaudt: more than one replay-result input" ));
            ctx->has_replay_input = 1;
        }
    }
    /* A replay result is the verdict on a closed case: without the case it
       could never be placed in the chain. */
    if( FD_UNLIKELY( ctx->has_replay_input && !ctx->has_case_input ) )
        FD_LOG_ERR(( "tkaudt: a replay-result input requires a case-audit input" ));

    /* Publish the committed-order watermark when the topology declares one. */
    ulong wm_obj = tk_topo_audit_watermark_obj( topo );
    if( wm_obj!=ULONG_MAX ) {
        ctx->watermark = fd_fseq_join( fd_topo_obj_laddr( (fd_topo_t *)topo, wm_obj ) );
        if( FD_UNLIKELY( !ctx->watermark ) )
            FD_LOG_ERR(( "tkaudt: cannot join the audit watermark" ));
        fd_fseq_update( ctx->watermark, TK_AUDIT_WATERMARK_NONE );   /* nothing committed yet */
    }
    if( FD_UNLIKELY( ctx->ordered && !ctx->watermark ) )
        FD_LOG_ERR(( "tkaudt: an agent audit input requires the audit watermark object" ));

    FD_LOG_NOTICE(( "tkaudt: stem tile unprivileged init, tile_id=%lu cnc=%p",
                    tile->id, ctx->cnc ));
}

/* ─── Record hash ───

   Computes the record_hash for an AuditEvent using SipHash1-3 over the
   same field sequence as Zig's computeWireRecordHash.  The hash does NOT
   include timestamp_ns — it is deliberately excluded so that replay
   substitution (which zero-fills timestamp_ns) does not break the chain.

   Field order (must match hash.zig exactly; header fields in layout order):
     schema_version, trace_id, run_id, seq, source_offset, tile_id,
     logical_actor_id, policy_version, case_id, capability_envelope_id (u64),
     prev_hash, version, release_digest, manifest_id, record_type, payload
     fields.  platform_tier and isolation_tier are provenance and not hashed.
*/
static void
tk_audit_hash_header( fd_siphash13_t * sip, AuditEvent * event ) {
    /* Header fields — these map 1:1 to wire.Header fields (the C
       AuditHeader is the wire header). capability_envelope_id is a u64 in
       that header and codec/audit/hash.zig hashes its 8 bytes, so C does the
       same.  An earlier version hashed a 16-byte zero-extended layout that no
       longer exists on the wire, which made every C record hash differ from
       the Zig codec's (owner-approved correction; see the tkmodl migration
       plan). */
    fd_siphash13_append( sip, (uchar *)&event->header.schema_version, sizeof(event->header.schema_version) );
    fd_siphash13_append( sip, (uchar *)&event->header.trace_id,        sizeof(event->header.trace_id) );
    fd_siphash13_append( sip, (uchar *)&event->header.run_id,          sizeof(event->header.run_id) );
    fd_siphash13_append( sip, (uchar *)&event->header.seq,             sizeof(event->header.seq) );
    fd_siphash13_append( sip, (uchar *)&event->header.source_offset,   sizeof(event->header.source_offset) );
    fd_siphash13_append( sip, event->header.tile_id,                   sizeof(event->header.tile_id) );
    fd_siphash13_append( sip, (uchar *)&event->header.logical_actor_id,sizeof(event->header.logical_actor_id) );
    fd_siphash13_append( sip, event->header.policy_version,            sizeof(event->header.policy_version) );
    fd_siphash13_append( sip, (uchar *)&event->header.case_id,         sizeof(event->header.case_id) );
    fd_siphash13_append( sip, (uchar *)&event->header.capability_envelope_id,
                         sizeof(event->header.capability_envelope_id) );
    fd_siphash13_append( sip, (uchar *)&event->header.prev_hash,       sizeof(event->header.prev_hash) );
    fd_siphash13_append( sip, event->header.version,                   sizeof(event->header.version) );
    /* platform_tier and isolation_tier are provenance, not covered: the same
       inputs chain identically on every OS (platform-tiers.md). */
    fd_siphash13_append( sip, event->header.release_digest,            sizeof(event->header.release_digest) );
    fd_siphash13_append( sip, event->header.manifest_id,               sizeof(event->header.manifest_id) );
}

static void
tk_audit_hash_policy_decision( fd_siphash13_t * sip, PolicyDecisionPayload * p ) {
    /* Payload for policy_decision (record_type == 2).
       Matches wire.PolicyDecisionPayload field order:
         outcome(u8), rule_id(u32), failed_scope_dim(32),
         source_event_hash(u64), catalog_schema_version(u32),
         taxonomy_id(32), taxonomy_version(u32),
         classification_code(32), account_value_cents(i64),
         ticker_exposure_cents(i64), sector_exposure_cents(i64).  Hash
       outcome as u8 (backing size of PolicyOutcome enum) to match
       wire.PolicyDecisionPayload. */
    uint8_t outcome_u8 = (uint8_t)p->outcome;

    fd_siphash13_append( sip, &outcome_u8, sizeof(outcome_u8) );
    fd_siphash13_append( sip, (uchar *)&p->rule_id,
                         sizeof(p->rule_id) );
    fd_siphash13_append( sip, p->failed_scope_dim,
                         sizeof(p->failed_scope_dim) );
    fd_siphash13_append( sip, (uchar *)&p->source_event_hash,
                         sizeof(p->source_event_hash) );
    fd_siphash13_append( sip, (uchar *)&p->catalog_schema_version,
                         sizeof(p->catalog_schema_version) );
    fd_siphash13_append( sip, p->taxonomy_id,
                         sizeof(p->taxonomy_id) );
    fd_siphash13_append( sip, (uchar *)&p->taxonomy_version,
                         sizeof(p->taxonomy_version) );
    fd_siphash13_append( sip, p->classification_code,
                         sizeof(p->classification_code) );
    fd_siphash13_append( sip, (uchar *)&p->account_value_cents,
                         sizeof(p->account_value_cents) );
    fd_siphash13_append( sip, (uchar *)&p->ticker_exposure_cents,
                         sizeof(p->ticker_exposure_cents) );
    fd_siphash13_append( sip, (uchar *)&p->sector_exposure_cents,
                         sizeof(p->sector_exposure_cents) );
}

static uint64_t
tk_audit_compute_record_hash( AuditEvent * event ) {
    fd_siphash13_t  sip[1];

    fd_siphash13_init( sip, AUDIT_HASH_K0, AUDIT_HASH_K1 );
    tk_audit_hash_header( sip, event );

    /* Discriminant — matches wire.Event.record_type (u8). */
    fd_siphash13_append( sip, (uchar *)&event->record_type, sizeof(event->record_type) );

    switch( event->record_type ) {
    case RECORD_MODEL_CALL: {
        /* Matches hash.zig case 3 (wire.ModelCallPayload field order). */
        WireModelCallPayload const * p = &event->model_call;
        fd_siphash13_append( sip, p->model_id,                  sizeof(p->model_id) );
        fd_siphash13_append( sip, (uchar *)&p->prompt_hash,     sizeof(p->prompt_hash) );
        fd_siphash13_append( sip, (uchar *)&p->response_hash,   sizeof(p->response_hash) );
        fd_siphash13_append( sip, (uchar *)&p->token_estimate,  sizeof(p->token_estimate) );
        fd_siphash13_append( sip, (uchar *)&p->retry_count,     sizeof(p->retry_count) );
        fd_siphash13_append( sip, p->actor_role,                sizeof(p->actor_role) );
        fd_siphash13_append( sip, p->workflow,                  sizeof(p->workflow) );
        fd_siphash13_append( sip, (uchar *)&p->policy_decision_id,    sizeof(p->policy_decision_id) );
        fd_siphash13_append( sip, (uchar *)&p->replay_substitution_id, sizeof(p->replay_substitution_id) );
        break;
    }
    case RECORD_PROPOSAL: {
        /* Matches hash.zig case 5 (wire.ProposalPayload field order). */
        WireProposalPayload const * p = &event->proposal;
        fd_siphash13_append( sip, p->proposal_type,                sizeof(p->proposal_type) );
        fd_siphash13_append( sip, (uchar *)&p->proposal_hash,      sizeof(p->proposal_hash) );
        fd_siphash13_append( sip, (uchar *)&p->approval_state,     sizeof(p->approval_state) );
        break;
    }
    case RECORD_DENIAL: {
        /* Matches hash.zig case 9 (wire.DenialPayload field order). */
        WireDenialPayload const * p = &event->denial;
        fd_siphash13_append( sip, p->action_class,                 sizeof(p->action_class) );
        fd_siphash13_append( sip, (uchar *)&p->reason_code,        sizeof(p->reason_code) );
        fd_siphash13_append( sip, p->failed_scope_dim,             sizeof(p->failed_scope_dim) );
        fd_siphash13_append( sip, (uchar *)&p->catalog_schema_version, sizeof(p->catalog_schema_version) );
        fd_siphash13_append( sip, p->taxonomy_id,                  sizeof(p->taxonomy_id) );
        fd_siphash13_append( sip, (uchar *)&p->taxonomy_version,   sizeof(p->taxonomy_version) );
        fd_siphash13_append( sip, p->classification_code,          sizeof(p->classification_code) );
        break;
    }
    case RECORD_REPLAY_RESULT: {
        /* Matches hash.zig case 11 (wire.ReplayResultPayload field order). */
        WireReplayResultPayload const * p = &event->replay_result;
        fd_siphash13_append( sip, (uchar *)&p->capsule_id,          sizeof(p->capsule_id) );
        fd_siphash13_append( sip, (uchar *)&p->divergences,         sizeof(p->divergences) );
        fd_siphash13_append( sip, (uchar *)&p->first_divergent_seq, sizeof(p->first_divergent_seq) );
        break;
    }
    case RECORD_CASE_CREATION:
    case RECORD_CASE_COMPLETION: {
        /* Matches hash.zig cases 13 and 14 (wire.CaseCreationPayload field order). */
        WireCaseCreationPayload const * p = &event->case_creation;
        fd_siphash13_append( sip, (uchar *)&p->basket_id,             sizeof(p->basket_id) );
        fd_siphash13_append( sip, (uchar *)&p->instrument_count,      sizeof(p->instrument_count) );
        fd_siphash13_append( sip, (uchar *)&p->rejected_count,        sizeof(p->rejected_count) );
        fd_siphash13_append( sip, (uchar *)&p->total_allocated_cents, sizeof(p->total_allocated_cents) );
        break;
    }
    case RECORD_AGENT_TIER_CHANGE: {
        /* Matches hash.zig case 15 (wire.AgentTierChangePayload field order). */
        WireAgentTierChangePayload const * p = &event->agent_tier_change;
        fd_siphash13_append( sip, (uchar *)&p->previous_tier, sizeof(p->previous_tier) );
        fd_siphash13_append( sip, (uchar *)&p->tier,          sizeof(p->tier) );
        break;
    }
    default: {
        tk_audit_hash_policy_decision( sip, &event->policy_decision );
        break;
    }
    }

    return fd_siphash13_fini( sip );
}

/* Event order: the policy record of event n is left queued upstream (return -1:
   lossless backpressure, nothing is dropped) until the agent record of event n-1
   is committed, so the chain reads policy, model, agent for one event before
   the next event's policy record.  Every other input, and every topology
   without both a spine event chain and agent runs, is taken as it arrives.

   Case order comes first: with a case input, every other input is left queued
   upstream until the case's creation record is committed, and the replay
   result until its completion record is. */
static int
tk_audit_before_frag( tk_audit_ctx_t * ctx,
                      ulong            in_idx,
                      ulong            seq,
                      ulong            sig ) {
    (void)seq; (void)sig;
    if( FD_UNLIKELY( in_idx>=ctx->in_cnt ) ) return 0;
    uint8_t role = ctx->in_role[in_idx];
    if( role==TKAUDT_ROLE_REPLAY ) return ctx->case_closed ? 0 : -1;
    return 0;
}

/* Every event input is reliable.  Hold only a future ordinal (or the event
   after a dispatched run) on its own link; the other event inputs remain
   pollable, so the missing ordinal can reach the chain. */
static int
tk_audit_returnable_frag( tk_audit_ctx_t * ctx, ulong in_idx, ulong seq, ulong sig,
                          ulong chunk, ulong sz, ulong ctl, ulong tsorig, ulong tspub,
                          fd_stem_context_t * stem ) {
    (void)seq; (void)sig; (void)chunk; (void)sz; (void)ctl;
    (void)tsorig; (void)tspub; (void)stem;
    if( !ctx->stage_valid || ctx->stage_role!=TKAUDT_ROLE_EVENT || ctx->stage_is_end ) return 0;
    if( FD_UNLIKELY( ctx->event_input_end[in_idx] || ctx->stage_ordinal<ctx->event_committed ) )
        FD_LOG_ERR(( "tkaudt: repeated event ordinal %lu", (ulong)ctx->stage_ordinal ));
    if( ctx->stage_ordinal>ctx->event_committed ) {
        ctx->event_input_held[in_idx] = 1;
        ctx->event_input_held_ordinal[in_idx] = ctx->stage_ordinal;
        ulong known = 0UL;
        int have_next = 0;
        for( ulong i=0UL; i<ctx->in_cnt; i++ ) {
            if( ctx->in_role[i]!=TKAUDT_ROLE_EVENT ) continue;
            if( ctx->event_input_end[i] || ctx->event_input_held[i] ) known++;
            if( ctx->event_input_held[i] && ctx->event_input_held_ordinal[i]==ctx->event_committed ) have_next = 1;
        }
        if( FD_UNLIKELY( known==ctx->event_input_cnt && !have_next ) )
            FD_LOG_ERR(( "tkaudt: missing event ordinal %lu", (ulong)ctx->event_committed ));
        return 1;
    }
    if( ctx->dispatched_committed>ctx->agent_committed ) return 1;
    if( ctx->stage.header.case_id && ctx->has_case_input && !ctx->case_opened && !ctx->case_open_held ) return 1;
    ctx->event_input_held[in_idx] = 0;
    return 0;
}

/* What a link carries is fixed by who produces it; the fragment's sig must
   agree, and anything else is a record this tile does not audit. */
static int
tk_audit_sig_ok( uint8_t role, ulong sig ) {
    switch( role ) {
    case TKAUDT_ROLE_CASE:   return sig==TK_LINK_SIG_CASE_AUDIT;
    case TKAUDT_ROLE_REPLAY: return sig==TK_LINK_SIG_REPLAY_AUDIT;
    case TKAUDT_ROLE_MODEL:  return sig==TK_LINK_SIG_MODEL_CALL || sig==TK_LINK_SIG_MODEL_DENIAL;
    case TKAUDT_ROLE_AGENT:  return sig==TK_LINK_SIG_AGENT_AUDIT;
    default:                 return sig==TK_LINK_SIG_EVENT;
    }
}

/* The record builders below run in DURING_FRAG.  Each validates the fragment
   from one copy and builds the staged record from it, returning 1 when the
   record is staged and 0 when the fragment is refused. */

static int
tk_audit_build_case( tk_audit_ctx_t * ctx, AuditEvent * event, void const * frag ) {
    TkCaseAuditMsg c;
    memcpy( &c, frag, sizeof(c) );   /* one copy: validate and build from it */
    if( c.version!=TK_CASE_WIRE_VERSION ) return 0;
    if( c.record_type!=RECORD_CASE_CREATION && c.record_type!=RECORD_CASE_COMPLETION ) return 0;
    if( c.case_id==0UL || c.event_count==0UL ) return 0;

    memcpy( event->header.trace_id, c.trace_id, sizeof(event->header.trace_id) );
    event->header.case_id         = c.case_id;
    event->header.source_offset   = c.source_offset;
    memcpy( event->header.tile_id, TILE_ID_TKCASE, sizeof(event->header.tile_id) );
    memcpy( event->header.policy_version, AUDIT_POLICY_VER, sizeof(AUDIT_POLICY_VER) );
    event->record_type   = c.record_type;
    event->case_creation = c.payload;
    ctx->stage_seq = c.event_count;
    return 1;
}

static int
tk_audit_build_replay( AuditEvent * event, void const * frag ) {
    TkReplAuditMsg r;
    memcpy( &r, frag, sizeof(r) );   /* one copy: validate and build from it */
    if( r.version!=TK_REPL_WIRE_VERSION ) return 0;
    if( r.record_type!=RECORD_REPLAY_RESULT ) return 0;
    if( r.case_id==0UL ) return 0;

    memcpy( event->header.trace_id, r.trace_id, sizeof(event->header.trace_id) );
    event->header.case_id         = r.case_id;
    event->header.source_offset   = r.source_offset;
    memcpy( event->header.tile_id, TILE_ID_TKREPL, sizeof(event->header.tile_id) );
    memcpy( event->header.policy_version, AUDIT_POLICY_VER, sizeof(AUDIT_POLICY_VER) );
    event->record_type   = r.record_type;
    event->replay_result = r.payload;
    return 1;
}

static int
tk_audit_build_model( tk_audit_ctx_t * ctx, AuditEvent * event, void const * frag, ulong sig ) {
    ModelAuditMsg m;
    memcpy( &m, frag, sizeof(m) );   /* one copy: validate and build from it */
    if( m.version!=TKMODL_WIRE_VERSION ||
        (ulong)m.record_type!=sig )
        return 0;

    memcpy( event->header.trace_id, m.trace_id, sizeof(event->header.trace_id) );
    event->header.run_id          = m.run_id;
    event->header.case_id         = m.case_id;
    event->header.source_offset   = m.request_id;
    memcpy( event->header.tile_id, TILE_ID_TKMODL, sizeof(event->header.tile_id) );
    memcpy( event->header.policy_version, m.policy_version,
            sizeof(event->header.policy_version) );
    event->header.capability_envelope_id = m.capability_envelope_hash;
    event->record_type = m.record_type;
    if( m.record_type==RECORD_MODEL_CALL )
        event->model_call = m.payload.model_call;
    else
        event->denial = m.payload.denial;
    ctx->stage_seq = m.request_id;
    return 1;
}

static int
tk_audit_build_agent( tk_audit_ctx_t * ctx, AuditEvent * event, void const * frag ) {
    TkAgentAuditMsg a;
    memcpy( &a, frag, sizeof(a) );
    if( a.version!=TK_AGENT_WIRE_VERSION ) return 0;
    if( a.record_type!=RECORD_PROPOSAL && a.record_type!=RECORD_DENIAL &&
        a.record_type!=RECORD_AGENT_TIER_CHANGE ) return 0;
    if( a.agent_seq==0UL ) return 0;

    memcpy( event->header.trace_id, a.trace_id, sizeof(event->header.trace_id) );
    event->header.run_id          = a.run_id;
    event->header.case_id         = a.case_id;
    event->header.source_offset   = a.agent_seq;
    memcpy( event->header.tile_id, TILE_ID_TKAGNT, sizeof(event->header.tile_id) );
    memcpy( event->header.policy_version, a.policy_version,
            sizeof(event->header.policy_version) );
    event->header.capability_envelope_id = a.capability_envelope_hash;
    event->record_type = a.record_type;
    if( a.record_type==RECORD_PROPOSAL )               event->proposal          = a.payload.proposal;
    else if( a.record_type==RECORD_AGENT_TIER_CHANGE ) event->agent_tier_change = a.payload.agent_tier_change;
    else                                               event->denial            = a.payload.denial;
    ctx->stage_seq       = a.agent_seq;
    ctx->stage_has_model = a.has_model_record ? 1 : 0;
    return 1;
}

/* A policy update records what tkpoly decided: the policy version after the
   event (rule_id), the operation (classification_code) and, for a denial,
   the dimension that failed.  A malformed update carries no result.  The
   new limit is not in the record; the source event hash identifies the
   request that carries it. */
static void
tk_audit_build_policy_update( AuditEvent * event, TkEventPolicyUpdate const * u ) {
    uint8_t const result = u->result;
    uint8_t const op     = u->op;
    event->policy_decision.rule_id = u->applied_version;
    tk_order_policy_version( event->header.policy_version, u->applied_version );
    char const * dim = NULL;
    if( result==TK_POLICY_RESULT_DENIED_ROLE )        dim = "actor_role";
    else if( result==TK_POLICY_RESULT_DENIED_EXISTS ) dim = "policy_exists";
    else if( result==TK_POLICY_RESULT_DENIED_ABSENT ) dim = "policy_absent";
    else if( result==TK_POLICY_RESULT_DENIED_OP )     dim = "policy_op";
    else if( result==TK_POLICY_RESULT_DENIED_CURRENCY ) dim = "policy_currency";
    if( dim ) memcpy( event->policy_decision.failed_scope_dim, dim, strlen( dim ) );
    char const * cls = op==TK_POLICY_OP_CREATE ? "policy_update.create" :
                       op==TK_POLICY_OP_UPDATE ? "policy_update.update" :
                       op==TK_POLICY_OP_DELETE ? "policy_update.delete" : "policy_update";
    memcpy( event->policy_decision.classification_code, cls, strlen( cls ) );
}

/* An agent tier update records the capability it asked for
   (classification_code) and, when tkpoly denied it, the dimension that failed:
   the actor's role, the only one tkpoly checks.  The tier is not in the
   record; the source event hash identifies the request that carries it, and
   tkagnt's agent_tier_change record (or its denial) says what it did. */
static void
tk_audit_build_agent_tier_update( AuditEvent * event, uint8_t decision ) {
    static char const cls[] = TK_CAPABILITY_AGENT_TIER_UPDATE;
    memcpy( event->policy_decision.classification_code, cls, sizeof(cls)-1UL );
    if( decision==(uint8_t)POLICY_DENY ) {
        static char const dim[] = "actor_role";
        memcpy( event->policy_decision.failed_scope_dim, dim, sizeof(dim)-1UL );
    }
}

/* The failed_scope_dim name of a TK_ORDER_SCOPE_* code; NULL for none. */
static char const *
tk_audit_order_scope_name( uint8_t scope ) {
    switch( scope ) {
    case TK_ORDER_SCOPE_POLICY:               return "policy";
    case TK_ORDER_SCOPE_NOTIONAL_PER_ORDER:   return "notional_per_order";
    case TK_ORDER_SCOPE_PORTFOLIO_EXPOSURE:   return "portfolio_exposure";
    case TK_ORDER_SCOPE_TICKER_CONCENTRATION: return "ticker_concentration";
    case TK_ORDER_SCOPE_SECTOR_CONCENTRATION: return "sector_concentration";
    default:                                  return NULL;
    }
}

static void
tk_audit_build_order_intent( AuditEvent * event, TkEventOrderIntent const * o ) {
    uint32_t const v = o->policy_version;
    event->policy_decision.rule_id = v;
    tk_order_policy_version( event->header.policy_version, v );
    char const * dim = tk_audit_order_scope_name( o->failed_scope );
    if( dim ) memcpy( event->policy_decision.failed_scope_dim, dim, strlen( dim ) );
    char const * sector = tk_gics_sector_id( o->sector );
    if( sector[0] ) {
        static char const taxonomy[] = TK_GICS_SECTOR_TAXONOMY_ID;
        memcpy( event->policy_decision.taxonomy_id, taxonomy, sizeof(taxonomy)-1UL );
        event->policy_decision.taxonomy_version = TK_GICS_TAXONOMY_VERSION;
        memcpy( event->policy_decision.classification_code, sector, strlen( sector ) );
    }
    event->policy_decision.account_value_cents   = o->account_value_cents;
    event->policy_decision.ticker_exposure_cents = o->ticker_exposure_cents;
    event->policy_decision.sector_exposure_cents = o->sector_exposure_cents;
}

/* A spine event: a run-end control, or a policy_decision record. */
static int
tk_audit_build_event( tk_audit_ctx_t * ctx, AuditEvent * event, TkEvent const * msg ) {
    if( msg->kind==TK_EVENT_KIND_RUN_END ) {
        if( !tk_event_run_end_ok( msg ) ) return 0;
        ctx->stage_end = msg->body.run_end;
        ctx->stage_is_end = 1;
        return 1;
    }

    /* Same rule as every other role: the wire version, and a decision that is
       a PolicyOutcome.  Read once: the value checked is the value chained. */
    uint8_t decision = msg->decision;
    if( msg->version!=TK_EVENT_WIRE_VERSION ) return 0;
    if( decision>POLICY_REQUIRE_MORE_EVIDENCE ) return 0;
    if( msg->source==0U || msg->source>=TK_EVENT_SOURCE_CNT ) return 0;
    if( msg->kind!=TK_EVENT_KIND_ORDER_INTENT && msg->kind!=TK_EVENT_KIND_AGENT_REQUEST &&
        msg->kind!=TK_EVENT_KIND_POLICY_UPDATE && msg->kind!=TK_EVENT_KIND_AGENT_TIER_UPDATE ) return 0;
    if( (msg->flags & TK_EVENT_FLAG_DISPATCHED) &&
        (decision!=(uint8_t)POLICY_ALLOW ||
         (msg->kind!=TK_EVENT_KIND_ORDER_INTENT && msg->kind!=TK_EVENT_KIND_AGENT_REQUEST &&
          msg->kind!=TK_EVENT_KIND_AGENT_TIER_UPDATE) ||
         memcmp( msg->decided_by, TILE_ID_TKPOLY, sizeof(msg->decided_by) )) ) return 0;
    ctx->stage_source = msg->source;
    ctx->stage_ordinal = msg->global_ordinal;
    ctx->stage_source_offset = msg->source_offset;
    ctx->stage_dispatched = !!(msg->flags & TK_EVENT_FLAG_DISPATCHED);

    /* Populate header from available sources.
       TkEvent provides: trace_id, case_id, source_offset, event_hash,
       decision, decided_by.
       Fixed constants provide: run_id, logical_actor, policy_version. */
    memcpy( event->header.trace_id, msg->trace_id, sizeof(event->header.trace_id) );
    event->header.case_id         = msg->case_id;
    event->header.source_offset   = msg->source_offset;
    memcpy( event->header.tile_id, msg->decided_by, sizeof(msg->decided_by) );
    memcpy( event->header.policy_version, AUDIT_POLICY_VER,
            sizeof(AUDIT_POLICY_VER) );
    /* The request envelope tkpoly decided, or 0 for a record that records no
       capability decision: a tknorm or tkdedu drop, a preserved upstream
       verdict (architecture.md, Capability Envelope). */
    event->header.capability_envelope_id = msg->capability_envelope_id;

    /* Populate payload — this is a policy_decision record. */
    event->record_type       = RECORD_POLICY_DECISION;
    event->policy_decision.outcome         = (PolicyOutcome)decision;
    event->policy_decision.source_event_hash = msg->event_hash;

    /* An order intent records the trading order policy version tkpoly decided
       it under (0: none set yet), as its rule and as the header's policy
       version; the dimension that denied it; its sector under gics_sector; and
       the concentration inputs tkpoly stamped.  An order tkpoly did not decide
       (a malformed event tknorm dropped) carries 0 from tkings. */
    if( msg->kind==TK_EVENT_KIND_ORDER_INTENT )
        tk_audit_build_order_intent( event, &msg->body.order_intent );
    /* failed_scope_dim, taxonomy_id, etc. are zeroed by memset above. */

    if( msg->kind==TK_EVENT_KIND_POLICY_UPDATE )
        tk_audit_build_policy_update( event, &msg->body.policy_update );
    if( msg->kind==TK_EVENT_KIND_AGENT_TIER_UPDATE )
        tk_audit_build_agent_tier_update( event, decision );
    return 1;
}

static void
tk_audit_during_frag( tk_audit_ctx_t * ctx,
                      ulong            in_idx,
                      ulong            seq,
                      ulong            sig,
                      ulong            chunk,
                      ulong            sz,
                      ulong            ctl ) {
    (void)seq; (void)ctl;

    /* Clear first: fd_stem may skip AFTER_FRAG for this fragment (reading
       overrun), and a stale stage_valid would let the next AFTER_FRAG commit
       a record built from an abandoned fragment.  Every return below that
       does not stage a record is a refusal, counted by AFTER_FRAG. */
    ctx->stage_valid  = 0;
    ctx->stage_reject = 1;

    /* The chunk is only meaningful against the input it arrived on: reject an
       unknown input, and a chunk outside that input's own dcache range,
       before dereferencing it. */
    if( FD_UNLIKELY( in_idx>=ctx->in_cnt ) )
        return;
    stk_link_in_t const * in = &ctx->in[in_idx];
    if( FD_UNLIKELY( !stk_link_in_contains( in, chunk ) ) )
        return;

    uint8_t role = ctx->in_role[in_idx];
    if( FD_UNLIKELY( role==TKAUDT_ROLE_IDLE ) ) return;    /* no record type is defined for it yet */
    if( FD_UNLIKELY( !tk_audit_sig_ok( role, sig ) ) ) return;

    if( !stk_validate_frag( sz, tk_audit_role_frag_sz( role ), in->wksp ) )
        return;

    /* Build into the single staging event: nothing observes it until
       AFTER_FRAG commits or holds it. */
    AuditEvent * event = &ctx->stage;
    memset( event, 0, sizeof(*event) );

    event->header.schema_version  = AUDIT_SCHEMA_VERSION;
    event->header.run_id          = AUDIT_RUN_ID;
    event->header.logical_actor_id = AUDIT_LOGICAL_ACTOR;
    event->header.timestamp_ns    = 0;
    memcpy( event->header.platform_tier, TK_AUDIT_HOST_PLATFORM, sizeof(TK_AUDIT_HOST_PLATFORM)-1UL );
    /* The run's release, source commit and manifest id, on every record.
       isolation_tier (there are no isolation tiers) stays zero from the
       memset above. */
    memcpy( event->header.version,        ctx->release_version, sizeof(event->header.version)        );
    memcpy( event->header.release_digest, ctx->release_commit,  sizeof(event->header.release_digest) );
    memcpy( event->header.manifest_id,    ctx->manifest_id,     sizeof(event->header.manifest_id)    );

    ctx->stage_role      = role;
    ctx->stage_seq       = 0UL;
    ctx->stage_has_model = 0;
    ctx->stage_is_end    = 0;

    void const * frag = stk_link_in_laddr( in, chunk );
    switch( role ) {
    case TKAUDT_ROLE_CASE:   ctx->stage_valid = tk_audit_build_case( ctx, event, frag );        break;
    case TKAUDT_ROLE_REPLAY: ctx->stage_valid = tk_audit_build_replay( event, frag );           break;
    case TKAUDT_ROLE_MODEL:  ctx->stage_valid = tk_audit_build_model( ctx, event, frag, sig );  break;
    case TKAUDT_ROLE_AGENT:  ctx->stage_valid = tk_audit_build_agent( ctx, event, frag );       break;
    default:                 ctx->stage_valid = tk_audit_build_event( ctx, event, (TkEvent const *)frag ); break;
    }
}

/* Appends one event to the hash chain.  The slot becomes observable only once
   audit_count advances.

   Fails closed when the chain is full: a record that cannot be appended is
   never dropped, because every caller then treats the event as audited (the
   event gate, the case gate, and the watermark tkagnt releases results on).
   The tile stops instead, which the supervisor observes as a crash and which
   back-pressures every producer on its reliable links. */
static void
tk_audit_commit( tk_audit_ctx_t * ctx, AuditEvent const * src ) {
    if( FD_UNLIKELY( ctx->audit_count >= TKAUDT_AUDIT_CAPACITY ) )
        FD_LOG_ERR(( "tkaudt: audit chain full at %lu records; refusing to drop a record",
                     (ulong)ctx->audit_count ));
    AuditEvent * event = &ctx->audit_records[ctx->audit_count];
    *event = *src;

    /* Chain position and chain link, read and advanced together. */
    event->header.seq       = ctx->audit_count;
    event->header.prev_hash = ctx->prev_hash;

    event->header.record_hash = tk_audit_compute_record_hash( event );
    ctx->prev_hash            = event->header.record_hash;

    ctx->audit_count += 1;
    ctx->audited += 1;
}

/* Commits, in admission order, every agent record whose model record (if it
   has one) is present.  Stops at the first one still waiting. */
static void
tk_audit_drain( tk_audit_ctx_t * ctx ) {
    while( ctx->agent_held_cnt ) {
        ulong head = ctx->agent_held_head;
        uint64_t seq = ctx->agent_held[head].seq;

        /* Event order: this event's policy record comes first. */
        if( ctx->has_event_input && ctx->dispatched_committed<seq ) return;

        if( ctx->agent_held[head].has_model ) {
            ulong m = TKAUDT_HOLD;
            for( ulong i=0UL; i<TKAUDT_HOLD; i++ )
                if( ctx->model_held[i].valid && ctx->model_held[i].seq==seq ) { m = i; break; }
            if( m==TKAUDT_HOLD ) return;            /* wait for the model record */
            tk_audit_commit( ctx, &ctx->model_held[m].ev );
            ctx->model_held[m].valid = 0;
            ctx->model_held_cnt -= 1UL;
        }
        tk_audit_commit( ctx, &ctx->agent_held[head].ev );
        ctx->agent_committed += 1UL;
        ctx->next_agent_seq   = seq+1UL;
        /* Publish only after the record is appended and chained: the watermark
           means "every record up to this admission ordinal is committed". */
        fd_fseq_update( ctx->watermark, seq );

        ctx->agent_held_head = (head+1UL) % TKAUDT_HOLD;
        ctx->agent_held_cnt -= 1UL;
    }
}

/* Case order: commits the held completion record once every event it closes
   over has its records in: the policy record (when a spine event chain feeds
   this tile) and, in ordered mode, the agent record. */
static void
tk_audit_case_drain( tk_audit_ctx_t * ctx ) {
    if( !ctx->case_close_held ) return;
    uint64_t n = ctx->case_close_events;
    if( !ctx->event_end_complete ) return;
    if( FD_UNLIKELY( ctx->case_seen!=n ) )
        FD_LOG_ERR(( "tkaudt: case has %lu events, expected %lu", (ulong)ctx->case_seen, (ulong)n ));
    if( ctx->ordered && ctx->agent_committed<ctx->dispatched_committed ) return;
    tk_audit_commit( ctx, &ctx->case_close_ev );
    ctx->case_closed = 1;
    ctx->case_close_held = 0;
}

/* Case order: the creation record commits on arrival (BEFORE_FRAG has held
   everything else back); the completion record is held for tk_audit_case_drain.
   One case per run: a second creation, a completion for another case or before
   the creation, and a second completion are refused. */
static void
tk_audit_case_stage( tk_audit_ctx_t * ctx ) {
    if( ctx->stage.record_type==RECORD_CASE_CREATION ) {
        if( ctx->case_opened || ctx->case_open_held ) { ctx->rejected += 1UL; return; }
        ctx->case_open_ev = ctx->stage;
        ctx->case_open_held = 1;
        ctx->case_id     = ctx->stage.header.case_id;
        return;
    }
    if( (!ctx->case_opened && !ctx->case_open_held) || ctx->case_closed || ctx->case_close_held ||
        ctx->stage.header.case_id!=ctx->case_id ) {
        ctx->rejected += 1UL;
        return;
    }
    ctx->case_close_held   = 1;
    ctx->case_close_events = ctx->stage_seq;
    ctx->case_close_ev     = ctx->stage;
}

/* Replay result: committed once, after the case it replays is closed (BEFORE_FRAG
   has held it until then), and only for that case. */
static void
tk_audit_replay_stage( tk_audit_ctx_t * ctx ) {
    if( !ctx->case_closed || ctx->replay_committed || ctx->stage.header.case_id!=ctx->case_id ) {
        ctx->rejected += 1UL;
        return;
    }
    tk_audit_commit( ctx, &ctx->stage );
    ctx->replay_committed = 1;
}

/* A run-end control on event input `in_idx`: every event input must agree on
   the run's counts, and once all have ended the chain must have no ordinal or
   source-offset gap. */
static void
tk_audit_event_end( tk_audit_ctx_t * ctx, ulong in_idx ) {
    if( FD_UNLIKELY( ctx->event_input_end[in_idx] ) )
        FD_LOG_ERR(( "tkaudt: repeated run-end on event input %lu", in_idx ));
    ctx->event_input_end[in_idx] = 1;
    ctx->event_end_cnt++;
    if( !ctx->end_target_set ) {
        memcpy( ctx->end_source_next, ctx->stage_end.next_offset, sizeof(ctx->end_source_next) );
        ctx->end_ordinal = ctx->stage_end.next_ordinal;
        ctx->end_target_set = 1;
    } else if( FD_UNLIKELY( ctx->end_ordinal!=ctx->stage_end.next_ordinal ||
                memcmp( ctx->end_source_next, ctx->stage_end.next_offset, sizeof(ctx->end_source_next) ) ) )
        FD_LOG_ERR(( "tkaudt: event inputs disagree on run-end counts" ));
    if( ctx->event_end_cnt==ctx->event_input_cnt ) {
        if( FD_UNLIKELY( ctx->event_committed!=ctx->end_ordinal ||
            memcmp( ctx->source_next, ctx->end_source_next, sizeof(ctx->source_next) ) ) )
            FD_LOG_ERR(( "tkaudt: run ended with an event ordinal or source-offset gap" ));
        ctx->event_end_complete = 1;
    }
}

/* A policy record, committed in event order.  The case's creation record
   commits first, just before the event that opens the case. */
static void
tk_audit_event_commit( tk_audit_ctx_t * ctx ) {
    if( FD_UNLIKELY( ctx->stage_ordinal!=ctx->event_committed ||
                     ctx->stage_source_offset!=ctx->source_next[ctx->stage_source] ) )
        FD_LOG_ERR(( "tkaudt: out-of-order event ordinal %lu, source %u offset %lu",
                     (ulong)ctx->stage_ordinal, (uint)ctx->stage_source, (ulong)ctx->stage_source_offset ));
    if( ctx->stage.header.case_id && ctx->has_case_input ) {
        if( !ctx->case_opened ) {
            if( FD_UNLIKELY( !ctx->case_open_held ||
                             ctx->case_open_ev.header.case_id!=ctx->stage.header.case_id ||
                             ctx->case_open_ev.header.source_offset!=ctx->stage_source_offset ||
                             memcmp( ctx->case_open_ev.header.trace_id, ctx->stage.header.trace_id,
                                     sizeof(ctx->stage.header.trace_id) ) ) )
                FD_LOG_ERR(( "tkaudt: case creation does not match its opening event" ));
            tk_audit_commit( ctx, &ctx->case_open_ev );
            ctx->case_opened = 1;
            ctx->case_open_held = 0;
        } else if( FD_UNLIKELY( ctx->case_id!=ctx->stage.header.case_id ) )
            FD_LOG_ERR(( "tkaudt: event case id changed" ));
        ctx->case_seen++;
    }
    tk_audit_commit( ctx, &ctx->stage );
    ctx->event_committed++;
    ctx->source_next[ctx->stage_source]++;
    if( ctx->stage_dispatched ) {
        if( FD_UNLIKELY( !ctx->ordered ) ) FD_LOG_ERR(( "tkaudt: dispatched event has no agent audit input" ));
        ctx->dispatched_committed++;
    }
}

/* Ordered mode: a model record waits for its agent record.  A record for an
   ordinal already committed (or an absent one) is late: its agent record said
   no model record would come, or it is a replay. */
static void
tk_audit_model_hold( tk_audit_ctx_t * ctx ) {
    ulong free_slot = TKAUDT_HOLD;
    int dup = 0;
    for( ulong i=0UL; i<TKAUDT_HOLD; i++ ) {
        if( !ctx->model_held[i].valid ) { if( free_slot==TKAUDT_HOLD ) free_slot = i; }
        else if( ctx->model_held[i].seq==ctx->stage_seq ) dup = 1;
    }
    if( ctx->stage_seq<ctx->next_agent_seq || dup || free_slot==TKAUDT_HOLD ) {
        ctx->rejected += 1UL;
        return;
    }
    ctx->model_held[free_slot].valid = 1;
    ctx->model_held[free_slot].seq   = ctx->stage_seq;
    ctx->model_held[free_slot].ev    = ctx->stage;
    ctx->model_held_cnt += 1UL;
}

/* Ordered mode: agent records are produced in admission order with contiguous
   ordinals; anything else is a protocol violation, refused rather than
   reordered by arrival. */
static void
tk_audit_agent_hold( tk_audit_ctx_t * ctx ) {
    ulong expect = ctx->next_agent_seq + ctx->agent_held_cnt;
    if( ctx->stage_seq!=expect || ctx->agent_held_cnt>=TKAUDT_HOLD ) {
        ctx->rejected += 1UL;
        return;
    }
    ulong tail = (ctx->agent_held_head + ctx->agent_held_cnt) % TKAUDT_HOLD;
    ctx->agent_held[tail].seq       = ctx->stage_seq;
    ctx->agent_held[tail].has_model = ctx->stage_has_model;
    ctx->agent_held[tail].ev        = ctx->stage;
    ctx->agent_held_cnt += 1UL;
}

/* The event gate: once every event input has ended, the tile stops when every
   agent, case and replay record the run owes is committed. */
static void
tk_audit_event_gate( tk_audit_ctx_t * ctx ) {
    if( !ctx->event_end_complete ) return;
    if( FD_UNLIKELY( ctx->case_open_held ) )
        FD_LOG_ERR(( "tkaudt: case creation has no opening event" ));
    if( FD_UNLIKELY( ctx->ordered && ctx->agent_committed>ctx->dispatched_committed ) )
        FD_LOG_ERR(( "tkaudt: more agent records than dispatched events" ));
    if( (!ctx->ordered || ctx->agent_committed==ctx->dispatched_committed) &&
        (!ctx->has_case_input || !ctx->case_opened || ctx->case_closed) &&
        (!ctx->has_replay_input || !ctx->case_opened || ctx->replay_committed) )
        ctx->input_exhausted = 1;
}

/* AFTER_FRAG is the commit point: the first callback fd_stem reaches after
   its post-DURING_FRAG overrun re-check, so the only place the staged record
   is known to have been built from an intact fragment.  Appending and
   advancing prev_hash here is what keeps the chain over authenticated events
   only — an append-only hash chain cannot withdraw a record built from a torn
   read.  tkaudt is a sink, so there is no publish. */
static void
tk_audit_after_frag( tk_audit_ctx_t *    ctx,
                     ulong               in_idx,
                     ulong               seq,
                     ulong               sig,
                     ulong               sz,
                     ulong               tsorig,
                     ulong               tspub,
                     fd_stem_context_t * stem ) {
    (void)sig; (void)sz; (void)tsorig; (void)tspub;

    if( !ctx->stage_valid ) {
        /* An intact fragment DURING_FRAG refused: a counted drop, never a
           silent one, and reported to tkdiag like any other refusal. */
        if( ctx->stage_reject ) {
            ctx->rejected += 1UL;
            stk_diag_publish( &ctx->diag, stem, in_idx, seq, ctx->audited, ctx->rejected, ctx->audit_count );
        }
        ctx->stage_reject = 0;
        return;
    }
    ctx->stage_valid  = 0;
    ctx->stage_reject = 0;
    int const control_end = ctx->stage_role==TKAUDT_ROLE_EVENT && ctx->stage_is_end;

    if( ctx->stage_role==TKAUDT_ROLE_CASE )        tk_audit_case_stage( ctx );
    else if( ctx->stage_role==TKAUDT_ROLE_REPLAY ) tk_audit_replay_stage( ctx );
    else if( control_end )                         tk_audit_event_end( ctx, in_idx );
    else if( ctx->stage_role==TKAUDT_ROLE_EVENT )  tk_audit_event_commit( ctx );
    else if( !ctx->ordered )                       tk_audit_commit( ctx, &ctx->stage );
    else if( ctx->stage_role==TKAUDT_ROLE_MODEL )  tk_audit_model_hold( ctx );
    else                                           tk_audit_agent_hold( ctx );
    if( ctx->ordered ) tk_audit_drain( ctx );
    if( ctx->has_case_input ) tk_audit_case_drain( ctx );
    tk_audit_event_gate( ctx );

    /* Publish progress to CNC app[0] for supervisor snapshots. */
    stk_publish_counter(ctx->cnc, TK_CNC_TKAUDT_AUDITED, ctx->audited);

    /* Diagnostic fragment: the cumulative counters just committed.  tkaudt's
       only publish, to an unreliable link, so it draws no credit. */
    if( !control_end )
        stk_diag_publish( &ctx->diag, stem, in_idx, seq, ctx->audited, ctx->rejected, ctx->audit_count );
}

/* ─── Run entry point ─── */

static void
tk_audit_run( fd_topo_t *      topo,
              fd_topo_tile_t * tile ) {
    void * scratch = fd_topo_obj_laddr( topo, tile->tile_obj_id );
    tk_audit_ctx_t * ctx = STK_GET_CTX(tk_audit_ctx_t, scratch, TKAUDT_CTX_ALIGN);

    FD_LOG_DEBUG(( "tkaudt: run entry ctx=%p tile=%s:%lu", (void*)ctx, tile->name, tile->id ));

    /* The stem shutdown callback reads the tile CNC. */
    ulong cnc_obj_id = tk_topo_find_tile_obj( topo, tile->id, "cnc" );
    if( FD_UNLIKELY( cnc_obj_id==ULONG_MAX ) )
        FD_LOG_ERR(( "tkaudt: CNC object not found for tile %lu", tile->id ));
    ctx->cnc = fd_topo_obj_laddr( topo, cnc_obj_id );

    /* Run the stem loop.  Stem exits when SHOULD_SHUTDOWN returns true. */
    tkaudt_run( topo, tile );

    /* Signal to Firedancer dispatch (fd_topo_run_tile / tk_topo_run_tile)
       that the tile exited cleanly. The dispatch resets allow_shutdown=0
       before calling run(), then checks it after — crash if still 0. */
    tile->allow_shutdown = 1;

    FD_LOG_DEBUG(( "tkaudt: run exit ctx=%p audited=%lu rejected=%lu audit_count=%lu",
                   (void*)ctx, ctx->audited, ctx->rejected, ctx->audit_count ));
}

/* ─── fd_topo_run_tile_t ─── */

fd_topo_run_tile_t TK_AUDIT_RUN = {
    .name                     = TILE_ID_TKAUDT,
    .keep_host_networking     = 0,
    .allow_connect            = 0,
    .allow_renameat           = 0,
    .rlimit_file_cnt          = 0,
    .rlimit_address_space     = 0,
    .rlimit_data              = 0,
    .rlimit_nproc             = 0,
    .for_tpool                = 0,
    .max_event_sz             = NULL,
    .populate_allowed_seccomp = NULL,
    .populate_allowed_fds     = NULL,
    .scratch_align            = tk_audit_scratch_align_tile,
    .scratch_footprint        = tk_audit_scratch_footprint_tile,
    .loose_footprint          = NULL,
    .privileged_init          = tk_audit_privileged_init,
    .unprivileged_init        = tk_audit_unprivileged_init,
    .run                      = tk_audit_run,
    .rlimit_file_cnt_fn       = NULL,
};

STK_DEFINE_RUN_TILE_ACCESSORS(
    tk_get_audit,
    TK_AUDIT_RUN,
    tk_audit_scratch_align,
    tk_audit_scratch_footprint
)

/* ─── Audit record accessors for tests ───

   These keep the Zig side free of any tk_audit_ctx_t or AuditEvent layout
   knowledge: this file owns its scratch layout and exposes individual
   fields, so no Zig struct mirrors a C struct.  Same approach as
   tk_dedu_stem.c and tk_normalize_stem.c.

   The accessors abort on an out-of-range index instead of returning a
   sentinel, because 0 is a legitimate value for seq and prev_hash and a
   silent sentinel would turn a harness bug into a passing assertion. */

/* Committed record count.  Records beyond this index exist in scratch but
   are uncommitted staging slots — see the DURING_FRAG/AFTER_FRAG split. */
ulong
tk_audit_record_count( void * scratch ) {
    tk_audit_ctx_t * ctx = STK_GET_CTX(tk_audit_ctx_t, scratch, TKAUDT_CTX_ALIGN);
    return ctx->audit_count;
}

static AuditEvent const *
tk_audit_record_at( void * scratch, ulong idx ) {
    tk_audit_ctx_t * ctx = STK_GET_CTX(tk_audit_ctx_t, scratch, TKAUDT_CTX_ALIGN);
    if( FD_UNLIKELY( idx>=ctx->audit_count ) )
        FD_LOG_ERR(( "tkaudt: audit record index %lu out of range (committed %lu)",
                     idx, ctx->audit_count ));
    /* Recompute from the caller's scratch base, not ctx->audit_records: the
       supervisor reads this from a different process, where the tile's stored
       pointer does not resolve. */
    return &tk_audit_records_of( ctx )[idx];
}

ulong
tk_audit_record_seq( void * scratch, ulong idx ) {
    return tk_audit_record_at( scratch, idx )->header.seq;
}

ulong
tk_audit_record_prev_hash( void * scratch, ulong idx ) {
    return tk_audit_record_at( scratch, idx )->header.prev_hash;
}

ulong
tk_audit_record_hash( void * scratch, ulong idx ) {
    return tk_audit_record_at( scratch, idx )->header.record_hash;
}

uint
tk_audit_record_schema_version( void * scratch, ulong idx ) {
    return (uint)tk_audit_record_at( scratch, idx )->header.schema_version;
}

/* ─── Policy-decision field accessors ───

   These expose individual fields of a committed policy-decision record
   to the Zig test harness (and any supervisor-side inspection).  The C
   side owns tk_audit_ctx_t / AuditEvent layout; nothing on this side
   mirrors either struct.  Accessors recompute the record array offset
   from their scratch pointer, so they work cross-process.

   Matching Zig wrappers live in c_abi/audit.zig. */

ulong
tk_audit_record_source_offset( void * scratch, ulong idx ) {
    return tk_audit_record_at( scratch, idx )->header.source_offset;
}

void
tk_audit_record_trace_id( void * scratch, ulong idx, uint8_t out[ TK_TRACE_ID_SZ ] ) {
    memcpy( out, tk_audit_record_at( scratch, idx )->header.trace_id, TK_TRACE_ID_SZ );
}

ulong
tk_audit_record_case_id( void * scratch, ulong idx ) {
    return tk_audit_record_at( scratch, idx )->header.case_id;
}

uint
tk_audit_record_outcome( void * scratch, ulong idx ) {
    return (uint)tk_audit_record_at( scratch, idx )->policy_decision.outcome;
}

void
tk_audit_record_decided_by( void * scratch, ulong idx, uint8_t * dst ) {
    memcpy( dst, tk_audit_record_at( scratch, idx )->header.tile_id, 6 );
}

ulong
tk_audit_record_source_event_hash( void * scratch, ulong idx ) {
    return tk_audit_record_at( scratch, idx )->policy_decision.source_event_hash;
}

/* A policy-decision record's rule id (a policy update: the policy version
   after the event), failed scope dimension and classification code.  Each
   string is copied out NUL-terminated into a 33-byte destination. */
uint
tk_audit_record_rule_id( void * scratch, ulong idx ) {
    return (uint)tk_audit_record_at( scratch, idx )->policy_decision.rule_id;
}

void
tk_audit_record_failed_scope_dim( void * scratch, ulong idx, uint8_t * dst33 ) {
    memcpy( dst33, tk_audit_record_at( scratch, idx )->policy_decision.failed_scope_dim, 32 );
    dst33[32] = 0;
}

void
tk_audit_record_classification_code( void * scratch, ulong idx, uint8_t * dst33 ) {
    memcpy( dst33, tk_audit_record_at( scratch, idx )->policy_decision.classification_code, 32 );
    dst33[32] = 0;
}

/* ─── Model-call / denial record accessors ───

   Same contract as the policy-decision accessors above: copy out of a
   committed record, recompute the array offset from the caller's scratch
   base, never return a child-process pointer.  Reading a variant that the
   record does not hold is a harness bug, so each accessor aborts on a
   record-type mismatch rather than reinterpreting union bytes. */

uint
tk_audit_record_type( void * scratch, ulong idx ) {
    return (uint)tk_audit_record_at( scratch, idx )->record_type;
}

ulong
tk_audit_record_capability_envelope( void * scratch, ulong idx ) {
    return tk_audit_record_at( scratch, idx )->header.capability_envelope_id;
}

static WireModelCallPayload const *
tk_audit_model_call_at( void * scratch, ulong idx ) {
    AuditEvent const * e = tk_audit_record_at( scratch, idx );
    if( FD_UNLIKELY( e->record_type!=RECORD_MODEL_CALL ) )
        FD_LOG_ERR(( "tkaudt: record %lu is type %u, not model_call", idx, (uint)e->record_type ));
    return &e->model_call;
}

static WireDenialPayload const *
tk_audit_denial_at( void * scratch, ulong idx ) {
    AuditEvent const * e = tk_audit_record_at( scratch, idx );
    if( FD_UNLIKELY( e->record_type!=RECORD_DENIAL ) )
        FD_LOG_ERR(( "tkaudt: record %lu is type %u, not denial", idx, (uint)e->record_type ));
    return &e->denial;
}

void
tk_audit_record_model_id( void * scratch, ulong idx, uint8_t * dst ) {
    memcpy( dst, tk_audit_model_call_at( scratch, idx )->model_id, TKMODL_MODEL_ID_LEN );
}

ulong
tk_audit_record_model_prompt_hash( void * scratch, ulong idx ) {
    return tk_audit_model_call_at( scratch, idx )->prompt_hash;
}

ulong
tk_audit_record_model_response_hash( void * scratch, ulong idx ) {
    return tk_audit_model_call_at( scratch, idx )->response_hash;
}

uint
tk_audit_record_model_token_estimate( void * scratch, ulong idx ) {
    return (uint)tk_audit_model_call_at( scratch, idx )->token_estimate;
}

ulong
tk_audit_record_model_policy_decision_id( void * scratch, ulong idx ) {
    return tk_audit_model_call_at( scratch, idx )->policy_decision_id;
}

ulong
tk_audit_record_model_replay_substitution_id( void * scratch, ulong idx ) {
    return tk_audit_model_call_at( scratch, idx )->replay_substitution_id;
}

uint
tk_audit_record_denial_reason_code( void * scratch, ulong idx ) {
    return (uint)tk_audit_denial_at( scratch, idx )->reason_code;
}

void
tk_audit_record_denial_failed_scope_dim( void * scratch, ulong idx, uint8_t * dst ) {
    memcpy( dst, tk_audit_denial_at( scratch, idx )->failed_scope_dim, TKMODL_SCOPE_DIM_LEN );
}

/* Ordered-mode state, for tests: agent records committed, records refused
   (late, duplicate, out of order, or no room), and the held-record counts. */
ulong
tk_audit_agent_committed( void * scratch ) {
    return STK_GET_CTX(tk_audit_ctx_t, scratch, TKAUDT_CTX_ALIGN)->agent_committed;
}

/* 1 once the run's case completion record is committed (a tkcase input). */
ulong
tk_audit_case_closed( void * scratch ) {
    return (ulong)STK_GET_CTX(tk_audit_ctx_t, scratch, TKAUDT_CTX_ALIGN)->case_closed;
}

/* 1 once the run's replay result record is committed (a tkrepl input). */
ulong
tk_audit_replay_committed( void * scratch ) {
    return (ulong)STK_GET_CTX(tk_audit_ctx_t, scratch, TKAUDT_CTX_ALIGN)->replay_committed;
}

ulong
tk_audit_rejected_count( void * scratch ) {
    return STK_GET_CTX(tk_audit_ctx_t, scratch, TKAUDT_CTX_ALIGN)->rejected;
}

ulong
tk_audit_held_model_count( void * scratch ) {
    return STK_GET_CTX(tk_audit_ctx_t, scratch, TKAUDT_CTX_ALIGN)->model_held_cnt;
}

ulong
tk_audit_held_agent_count( void * scratch ) {
    return STK_GET_CTX(tk_audit_ctx_t, scratch, TKAUDT_CTX_ALIGN)->agent_held_cnt;
}

static WireProposalPayload const *
tk_audit_proposal_at( void * scratch, ulong idx ) {
    AuditEvent const * e = tk_audit_record_at( scratch, idx );
    if( FD_UNLIKELY( e->record_type!=RECORD_PROPOSAL ) )
        FD_LOG_ERR(( "tkaudt: record %lu is type %u, not proposal", idx, (uint)e->record_type ));
    return &e->proposal;
}

ulong
tk_audit_record_proposal_hash( void * scratch, ulong idx ) {
    return tk_audit_proposal_at( scratch, idx )->proposal_hash;
}

void
tk_audit_record_proposal_type( void * scratch, ulong idx, uint8_t * dst ) {
    memcpy( dst, tk_audit_proposal_at( scratch, idx )->proposal_type, 32 );
}

/* Copy a committed record out whole, for cross-implementation hash checks.
   `dst_sz` must equal sizeof(AuditEvent) — a mismatch means the caller's
   translate-c layout drifted from this file's, so abort rather than copy a
   truncated or over-long record. */
void
tk_audit_record_copy( void * scratch, ulong idx, void * dst, ulong dst_sz ) {
    if( FD_UNLIKELY( dst_sz!=sizeof(AuditEvent) ) )
        FD_LOG_ERR(( "tkaudt: record copy size %lu != AuditEvent size %lu", dst_sz, (ulong)sizeof(AuditEvent) ));
    memcpy( dst, tk_audit_record_at( scratch, idx ), sizeof(AuditEvent) );
}
