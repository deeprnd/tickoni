/* tk_event_wire.h — the canonical spine event envelope, TkEvent.

   Every event enters the runtime as one TkEvent fragment on tkings's input
   link and travels the spine unchanged in shape:

     producer -> tkings -> tknorm -> tkdedu -> tkcase -> tkpoly -> tkaudt
                                                tkpoly -> tkdisp -> tkagnt

   One C definition, included at the end of audit_schema.h, so Zig sees it
   through the same translate-c step as audit_mod.TkEvent*; nothing mirrors it
   by hand.

   Who stamps what (plans/v2.NN-tkings-test-build-cleanup.md, revision 2):

     producer  version, kind, source, flags, trace_id, idempotency_key,
               actor_id, actor_role, workflow, body (tkgate for user
               requests, tkrepl for replay; the integration test harness
               stands in for tkgate).  The producer owns trace_id: one inbound
               request keeps one nonzero trace_id until its reply.  An order
               intent, policy update or agent tier update names its actor, a known
               role and a known workflow (TK_ACTOR_ROLE_*, TK_WORKFLOW_*); an agent request
               names its actor only in its scope, and leaves the three
               event-level fields zero, so one event cannot claim two actors.
               In the investment workflow tkterm stamps the event-level
               actor fields from its configured session. Real authentication
               belongs to the later Qt UI.
     tkgate,   refuse an event whose actor attribution breaks the rule above
     tkings    (tk_event_framing.h).
     tkings    validates framing (size, version, kind, source, flags,
               attribution, trace_id not all zero), drops what fails, and
               stamps source_offset: a per-source counter, deterministic in
               arrival order.  It resets every field a later tile owns,
               including capability_envelope_id, so a producer cannot
               pre-decide anything.
     tknorm    validates the kind's fields and stamps event_hash.  The hash
               leaves out actor_id, actor_role and workflow, so a retried
               request still deduplicates.
     tkdedu    stamps duplicate.
     tkcase    stamps case_id: the run's case (tk_case_stem.c).
     tkpoly    stamps decision and decided_by (tknorm stamps them for a
               malformed event); for an order intent also policy_version, the
               trading order policy version it decided under; for a policy
               update also result and applied_version.  For every order intent, agent
               request and policy update it decides, it stamps
               capability_envelope_id, the content hash of the event's
               request envelope (tk_capability_envelope.h); a drop, a
               preserved upstream verdict and an unknown kind keep 0.
               It authorizes a policy update and an agent tier update on
               the event-level actor_role: the policy update body's former
               actor_role byte (wire version 2) is padding.
     every     spine tile increments pipeline_hops.

   An event carries no prompt bytes: an agent request names its prompt by
   reference (TkAgentRequestMsg.prompt_ref, tk_agent_wire.h). */
#ifndef __TK_EVENT_WIRE_H__
#define __TK_EVENT_WIRE_H__

#include "tk_currency.h"
#include "tk_gics.h"

#define TK_EVENT_WIRE_VERSION  4

/* Event kinds with a consumer today.  Kind values are wire and hash values:
   append only, never reuse one.  1 was the synthetic payment event (wire
   versions 1 to 3) and is retired: no kind may take it again, so an old
   artifact can never be read as another kind. */
enum {
    TK_EVENT_KIND_AGENT_REQUEST     = 2,
    TK_EVENT_KIND_POLICY_UPDATE     = 3,
    TK_EVENT_KIND_RUN_END           = 4, /* tkings only; never accepted at ingress */
    TK_EVENT_KIND_ORDER_INTENT      = 5,
    TK_EVENT_KIND_AGENT_TIER_UPDATE = 6
};

/* An order intent's side.  0 is none, so a zeroed field fails closed. */
enum {
    TK_ORDER_SIDE_NONE = 0,
    TK_ORDER_SIDE_BUY  = 1,
    TK_ORDER_SIDE_SELL = 2
};

/* An order intent's ticker: 1 to 8 bytes of A-Z, 0-9, '.' or '-', NUL-padded
   to 8 with nothing after the first NUL. */
#define TK_ORDER_TICKER_SZ 8

/* Policy update operations.  Read is not an operation: the current policy is
   tkpoly's CNC gauges and the audit chain (plans/v2.NN-sXX-tkpoly-policy-crud.md). */
enum {
    TK_POLICY_OP_CREATE = 1,
    TK_POLICY_OP_UPDATE = 2,
    TK_POLICY_OP_DELETE = 3
};

/* The actor roles and workflows an order intent or policy update names
   (TkEvent.actor_role, TkEvent.workflow): only the names the docs define
   (doc/strategy/capabilities.md, Identity And Case Scope).  Codes are wire and
   envelope-hash values: append only, never renumber or reuse one.  0 is none,
   so a zeroed field fails closed.  tkgate and tkings check only that a value
   is known, not that a role fits the event kind: that pairing is policy.
   tkpoly lets only POLICY_ADMIN change the policy.  The payment roles and
   workflow are reserved for the planned payments domain; no event kind uses
   them today. */
enum {
    TK_ACTOR_ROLE_NONE                           = 0,
    TK_ACTOR_ROLE_POLICY_ADMIN                   = 1,
    TK_ACTOR_ROLE_PAYMENT_EXCEPTION_INVESTIGATOR = 2,
    TK_ACTOR_ROLE_RECONCILIATION_INVESTIGATOR    = 3,
    TK_ACTOR_ROLE_TRADING_OPS_REVIEWER           = 4,
    TK_ACTOR_ROLE_CNT                            = 5
};

enum {
    TK_WORKFLOW_NONE                  = 0,
    TK_WORKFLOW_PAYMENT_EXCEPTION     = 1,
    TK_WORKFLOW_RECONCILIATION_BREAK  = 2,
    TK_WORKFLOW_TRADING_CONTROL       = 3,
    TK_WORKFLOW_POLICY_ADMINISTRATION = 4,
    TK_WORKFLOW_CNT                   = 5
};

/* The capability an event of a kind asks for, where the kind fixes it (an
   agent request names its own, scope.capability). */
#define TK_CAPABILITY_TRADING_ORDER_PROPOSE "trading_order.propose"
#define TK_CAPABILITY_POLICY_MODIFY         "policy.modify"
#define TK_CAPABILITY_AGENT_TIER_UPDATE     "agent_tier.update"

/* The capability envelope's encoding constants (tk_capability_envelope.h
   encodes and hashes; these are here so the Zig mirror reads the same values
   through translate-c): the domain-separation tag, the encoding version, and
   the scope kinds.  Hash values: append only. */
#define TK_CAPENV_TAG              "tk.capenv"
#define TK_CAPENV_ENCODING_VERSION 2
enum {
    /* 1 was the payment scope (encoding version 1 with wire version 3); retired. */
    TK_CAPENV_SCOPE_MODEL   = 2,
    TK_CAPENV_SCOPE_POLICY  = 3,
    TK_CAPENV_SCOPE_ORDER   = 4,
    TK_CAPENV_SCOPE_AGENT_TIER = 5  /* added without a new encoding version: no existing encoding changes */
};

/* tkpoly's trading order policy at version N is named
   TK_ORDER_POLICY_VERSION_PREFIX followed by N in decimal ("trading_order.v3"). */
#define TK_ORDER_POLICY_VERSION_PREFIX "trading_order.v"

/* What tkpoly decided for a policy update (TkEventPolicyUpdate.result).  Zero
   until tkpoly stamps it. */
enum {
    TK_POLICY_RESULT_NONE            = 0,
    TK_POLICY_RESULT_APPLIED         = 1,
    TK_POLICY_RESULT_DENIED_ROLE     = 2,
    TK_POLICY_RESULT_DENIED_EXISTS   = 3,
    TK_POLICY_RESULT_DENIED_ABSENT   = 4,
    TK_POLICY_RESULT_DENIED_OP       = 5,
    TK_POLICY_RESULT_DENIED_CURRENCY = 6  /* not a supported currency (SEC-23) */
};

/* Producers.  The integration test harness stands in for tkgate, so there is no
   test value.  source_offset counts per source, so TK_EVENT_SOURCE_CNT bounds
   tkings's counter table. */
enum {
    TK_EVENT_SOURCE_TKGATE  = 1,
    TK_EVENT_SOURCE_TKREPL = 2,
    TK_EVENT_SOURCE_CNT    = 3
};

/* The dispatched bit is internal: tkpoly stamps it on allowed agent work.
   TK_EVENT_FLAGS_KNOWN is deliberately ingress-only and excludes it. */
#define TK_EVENT_FLAG_REPLAY       ((uint8_t)0x01)
#define TK_EVENT_FLAG_DISPATCHED   ((uint8_t)0x02)
#define TK_EVENT_FLAGS_KNOWN       TK_EVENT_FLAG_REPLAY

/* MTU of every spine link: one TkEvent per fragment. */
enum { TK_EVENT_LINK_MTU = 512 };

/* An investment order intent: buy or sell `notional_cents` of one ticker in
   one account.  The producer classifies the instrument (TK_GICS_SECTOR_*,
   TK_GICS_INDUSTRY_*; a broad fund is MULTI_SECTOR for both) and tknorm checks
   every field.  `malformed` is the producer's own framing verdict, which
   tknorm honors.  tkpoly stamps policy_version, the version of the trading
   order policy it decided under (0: no policy yet), which tkaudt records as
   the decision's rule_id and header policy version; tkings zeroes it and
   tknorm leaves it out of the hash. */
typedef struct {
    int64_t   notional_cents;          /* 0  - > 0 */
    uint32_t  account_id;              /* 8  */
    uint8_t   currency;                /* 12 - TK_CURRENCY_* */
    uint8_t   side;                    /* 13 - TK_ORDER_SIDE_* */
    uint8_t   sector;                  /* 14 - TK_GICS_SECTOR_* */
    uint8_t   malformed;               /* 15 */
    uint32_t  policy_version;          /* 16 - tkpoly */
    uint8_t   industry;                /* 20 - TK_GICS_INDUSTRY_*, child of sector */
    uint8_t   _pad[3];                 /* 21 - zero */
    uint8_t   ticker[TK_ORDER_TICKER_SZ]; /* 24 */
    /* tkpoly's decision inputs, recorded by tkaudt (zeroed by tkings, not
       hashed): the scope dimension that denied the order, and for a buy the
       account's total value and its post-trade ticker and sector exposure in
       the order currency, as tkport reported them plus this run's earlier
       allowed buys. */
    uint8_t   failed_scope;            /* 32 - tkpoly: TK_ORDER_SCOPE_* */
    uint8_t   _pad1[7];                /* 33 - zero */
    int64_t   account_value_cents;     /* 40 - tkpoly */
    int64_t   ticker_exposure_cents;   /* 48 - tkpoly */
    int64_t   sector_exposure_cents;   /* 56 - tkpoly */
} TkEventOrderIntent;                  /* 64 */

/* The scope dimension that denied an order intent (TkEventOrderIntent.
   failed_scope); tkaudt records its name as the decision's failed_scope_dim. */
enum {
    TK_ORDER_SCOPE_NONE                 = 0,
    TK_ORDER_SCOPE_POLICY               = 1, /* no policy for the currency */
    TK_ORDER_SCOPE_NOTIONAL_PER_ORDER   = 2,
    TK_ORDER_SCOPE_PORTFOLIO_EXPOSURE   = 3, /* tkport has no such account or currency */
    TK_ORDER_SCOPE_TICKER_CONCENTRATION = 4,
    TK_ORDER_SCOPE_SECTOR_CONCENTRATION = 5
};

/* A policy update event's fields: the trading order policy of one currency.
   The producer sets op, currency and the three limits; tkpoly stamps result
   and applied_version (tkings zeroes both, tknorm leaves them out of the
   hash).  Create and update require every limit in range: a notional above 0
   and both concentration limits in 1..TK_POLICY_BPS_MAX basis points of the
   account's total value; delete requires all three 0.  The actor is the
   event's (TkEvent.actor_role). */
#define TK_POLICY_BPS_MAX 10000U
typedef struct {
    int64_t   max_order_notional_cents; /* 0  - per order */
    uint32_t  applied_version;         /* 8  - tkpoly: policy version after this event */
    uint8_t   op;                      /* 12 - TK_POLICY_OP_* */
    uint8_t   currency;                /* 13 - TK_CURRENCY_*: the policy's currency */
    uint8_t   result;                  /* 14 - tkpoly: TK_POLICY_RESULT_* */
    uint8_t   _pad0;                   /* 15 - zero */
    uint16_t  max_ticker_bps;          /* 16 - one ticker, post-trade, of account value */
    uint16_t  max_sector_bps;          /* 18 - one sector, post-trade, of account value */
    uint8_t   _pad[4];                 /* 20 - zero */
} TkEventPolicyUpdate;                 /* 24 */

/* An agent tier update: the model tier tkagnt serves every chat request at
   from this event on (plan v2.NN-investment-full-workflow-stubs, Task 15).
   `tier` is a chat tier ordinal (TK_AGENT_TIER_*, not the embedding tier);
   tknorm checks it and the zero padding.  tkpoly allows only POLICY_ADMIN,
   tkdisp forwards an allowed one to tkagnt, and tkagnt applies it if one of
   its tkmodl instances serves the tier.  The actor is the event's. */
typedef struct {
    uint8_t   tier;                    /* 0  - TK_AGENT_TIER_* ordinal */
    uint8_t   _pad[7];                 /* 1  - zero */
} TkEventAgentTierUpdate;              /* 8  */

/* Counts of offsets assigned by tkings, indexed by TK_EVENT_SOURCE_*.
   The zero slot is unused, since source 0 is reserved for this control event. */
typedef struct {
    uint64_t next_offset[TK_EVENT_SOURCE_CNT];
    uint64_t next_ordinal;
} TkEventRunEnd;

/* One lifecycle message from tkgate to tkings after a finite input batch.
   Rejected requests remain at tkgate and consume no source offset. */
#define TK_LINK_SIG_GATE_END 0x47454e44UL
typedef struct {
    uint64_t accepted_count;
} TkGateEndMsg;

typedef struct {
    uint16_t  version;                 /* 0  - TK_EVENT_WIRE_VERSION */
    uint8_t   kind;                    /* 2  - TK_EVENT_KIND_* */
    uint8_t   source;                  /* 3  - TK_EVENT_SOURCE_* */
    uint8_t   flags;                   /* 4  - TK_EVENT_FLAG_* */
    uint8_t   pipeline_hops;           /* 5  */
    uint8_t   duplicate;               /* 6  - tkdedu */
    uint8_t   decision;                /* 7  - PolicyOutcome; tknorm or tkpoly */
    uint8_t   actor_role;              /* 8  - producer: TK_ACTOR_ROLE_*; 0 for an agent request */
    uint8_t   workflow;                /* 9  - producer: TK_WORKFLOW_*; 0 for an agent request */
    uint8_t   _pad0[6];                /* 10 - zero */
    _Alignas(16) uint8_t trace_id[TK_TRACE_ID_SZ]; /* 16 - producer; at least one nonzero byte */
    uint64_t  idempotency_key;         /* 32 - producer */
    uint64_t  source_offset;           /* 40 - tkings */
    uint64_t  event_hash;              /* 48 - tknorm */
    uint64_t  case_id;                 /* 56 - tkcase; 0 until assigned */
    uint8_t   decided_by[6];           /* 64 - tile id that finalized `decision` */
    uint8_t   _pad[2];                 /* 70 */
    uint64_t  global_ordinal;          /* 72 - tkings, monotonically across sources */
    uint64_t  actor_id;                /* 80 - producer; 0 for an agent request */
    uint64_t  capability_envelope_id;  /* 88 - tkpoly: request envelope id; 0 until stamped */
    union {
        TkEventOrderIntent order_intent;
        TkAgentRequestMsg  agent_request;
        TkEventPolicyUpdate policy_update;
        TkEventAgentTierUpdate agent_tier_update;
        TkEventRunEnd    run_end;
    } body;                            /* 96 */
} TkEvent;                             /* 432 */

#define TK_EVENT_SIZE sizeof(TkEvent)

/* A role or workflow code the runtime knows (not 0, below the count). */
static inline int
tk_actor_role_known( uint8_t role ) {
    return role!=(uint8_t)TK_ACTOR_ROLE_NONE && role<(uint8_t)TK_ACTOR_ROLE_CNT;
}

static inline int
tk_workflow_known( uint8_t workflow ) {
    return workflow!=(uint8_t)TK_WORKFLOW_NONE && workflow<(uint8_t)TK_WORKFLOW_CNT;
}

/* The run an allowed agent request becomes: tkdisp stamps it on
   scope.run_id, and tkpoly hashes it into the request's capability envelope
   before tkdisp sees the event.  One definition for both. */
static inline uint64_t
tk_event_agent_run_id( TkEvent const * ev ) {
    return ev->source_offset + 1UL;
}

/* A well-formed order ticker (TK_ORDER_TICKER_SZ above). */
static inline int
tk_order_ticker_ok( uint8_t const ticker[ TK_ORDER_TICKER_SZ ] ) {
    unsigned long n = 0UL;
    while( n<TK_ORDER_TICKER_SZ && ticker[ n ] ) {
        uint8_t ch = ticker[ n ];
        if( !( (ch>='A' && ch<='Z') || (ch>='0' && ch<='9') || ch=='.' || ch=='-' ) ) return 0;
        n++;
    }
    if( n==0UL ) return 0;
    for( unsigned long i=n; i<TK_ORDER_TICKER_SZ; i++ ) if( ticker[ i ] ) return 0;
    return 1;
}

static inline int
tk_event_run_end_ok( TkEvent const * ev ) {
    return ev->version==TK_EVENT_WIRE_VERSION &&
           ev->kind==TK_EVENT_KIND_RUN_END && ev->source==0U &&
           ev->flags==0U && ev->body.run_end.next_offset[0]==0UL;
}

_Static_assert( sizeof(TkEventOrderIntent)==64UL,        "TkEventOrderIntent wire size drift" );
_Static_assert( offsetof(TkEventOrderIntent, account_value_cents)==40UL, "TkEventOrderIntent.account_value_cents ABI drift" );
_Static_assert( offsetof(TkEventOrderIntent, policy_version)==16UL, "TkEventOrderIntent.policy_version ABI drift" );
_Static_assert( offsetof(TkEventOrderIntent, ticker)==24UL, "TkEventOrderIntent.ticker ABI drift" );
_Static_assert( sizeof(TkEventPolicyUpdate)==24UL,       "TkEventPolicyUpdate wire size drift" );
_Static_assert( sizeof(TkEventAgentTierUpdate)==8UL,     "TkEventAgentTierUpdate wire size drift" );
_Static_assert( offsetof(TkEventPolicyUpdate, result)==14UL, "TkEventPolicyUpdate.result ABI drift" );
_Static_assert( offsetof(TkEventPolicyUpdate, currency)==13UL, "TkEventPolicyUpdate.currency ABI drift" );
_Static_assert( offsetof(TkEventPolicyUpdate, max_sector_bps)==18UL, "TkEventPolicyUpdate.max_sector_bps ABI drift" );
_Static_assert( offsetof(TkEventOrderIntent, currency)==12UL,  "TkEventOrderIntent.currency ABI drift" );
_Static_assert( offsetof(TkEventOrderIntent, malformed)==15UL, "TkEventOrderIntent.malformed ABI drift" );
_Static_assert( offsetof(TkEvent, trace_id)==16UL,        "TkEvent.trace_id ABI drift" );
_Static_assert( offsetof(TkEvent, idempotency_key)==32UL, "TkEvent.idempotency_key ABI drift" );
_Static_assert( offsetof(TkEvent, source_offset)==40UL,  "TkEvent.source_offset ABI drift" );
_Static_assert( offsetof(TkEvent, decided_by)==64UL,     "TkEvent.decided_by ABI drift" );
_Static_assert( offsetof(TkEvent, actor_role)==8UL,      "TkEvent.actor_role ABI drift" );
_Static_assert( offsetof(TkEvent, workflow)==9UL,        "TkEvent.workflow ABI drift" );
_Static_assert( offsetof(TkEvent, global_ordinal)==72UL, "TkEvent.global_ordinal ABI drift" );
_Static_assert( offsetof(TkEvent, actor_id)==80UL,       "TkEvent.actor_id ABI drift" );
_Static_assert( offsetof(TkEvent, capability_envelope_id)==88UL, "TkEvent.capability_envelope_id ABI drift" );
_Static_assert( offsetof(TkEvent, body)==96UL,           "TkEvent.body ABI drift" );
_Static_assert( sizeof(TkEvent)==432UL,                  "TkEvent wire size drift" );
_Static_assert( sizeof(TkEvent)<=(unsigned long)TK_EVENT_LINK_MTU, "TkEvent must fit a spine link" );

#endif /* __TK_EVENT_WIRE_H__ */
