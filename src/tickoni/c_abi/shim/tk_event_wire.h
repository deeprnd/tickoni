/* tk_event_wire.h — the canonical spine event envelope, TkEvent.

   Every event enters the runtime as one TkEvent fragment on tkings's input
   link and travels the spine unchanged in shape:

     producer -> tkings -> tknorm -> tkdedu -> tkcase -> tkpoly -> tkaudt
                                                tkpoly -> tkdisp

   One C definition, included at the end of audit_schema.h, so Zig sees it
   through the same translate-c step as audit_mod.TkEvent*; nothing mirrors it
   by hand.

   Who stamps what (plans/v2.NN-tkings-test-build-cleanup.md, revision 2):

     producer  version, kind, source, flags, trace_id, idempotency_key, body
               (tkgate for user requests, tkrepl for replay; the integration
               test harness stands in for tkgate).  The producer owns trace_id:
               one inbound request keeps one nonzero trace_id until its reply.
     tkings    validates framing (size, version, kind, source, flags,
               trace_id not all zero), drops what fails, and stamps source_offset: a
               per-source counter, deterministic in arrival order.  It resets
               every field a later tile owns, so a producer cannot pre-decide
               anything.
     tknorm    validates the kind's fields and stamps event_hash.
     tkdedu    stamps duplicate.
     tkcase    stamps case_id: the run's case (tk_case_stem.c).
     tkpoly    stamps decision and decided_by (tknorm stamps them for a
               malformed event); for a payment also policy_version, the
               payment policy version it decided under; for a policy update
               also result and applied_version.
     every     spine tile increments pipeline_hops.

   An event carries no prompt bytes: an agent request names its prompt by
   reference (TkAgentRequestMsg.prompt_ref, tk_agent_wire.h). */
#ifndef __TK_EVENT_WIRE_H__
#define __TK_EVENT_WIRE_H__

#include "tk_currency.h"

#define TK_EVENT_WIRE_VERSION  2

/* Event kinds with a consumer today. */
enum {
    TK_EVENT_KIND_PAYMENT       = 1,
    TK_EVENT_KIND_AGENT_REQUEST = 2,
    TK_EVENT_KIND_POLICY_UPDATE = 3,
    TK_EVENT_KIND_RUN_END       = 4  /* tkings only; never accepted at ingress */
};

/* Policy update operations.  Read is not an operation: the current policy is
   tkpoly's CNC gauges and the audit chain (plans/v2.NN-sXX-tkpoly-policy-crud.md). */
enum {
    TK_POLICY_OP_CREATE = 1,
    TK_POLICY_OP_UPDATE = 2,
    TK_POLICY_OP_DELETE = 3
};

/* The actor roles of a policy update.  tkpoly allows only POLICY_ADMIN; any
   other value, known or not, is denied. */
enum {
    TK_POLICY_ROLE_ADMIN = 1
};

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

/* A payment event's fields (the former RawPayment, less what moved into the
   envelope).  `malformed` is the producer's own framing verdict, which tknorm
   honors as before.  tkpoly stamps policy_version, the version of the payment
   policy it decided under (0: no policy yet), which tkaudt records as the
   decision's rule_id and header policy version; tkings zeroes it and tknorm
   leaves it out of the hash. */
typedef struct {
    int64_t   amount_cents;            /* 0  */
    uint32_t  account_id;              /* 8  */
    uint8_t   currency;                /* 12 - TK_CURRENCY_* */
    uint8_t   _pad[2];                 /* 13 - zero */
    uint8_t   malformed;               /* 15 */
    uint32_t  policy_version;          /* 16 - tkpoly */
    uint8_t   _pad1[4];                /* 20 - zero */
} TkEventPayment;                      /* 24 */

/* A policy update event's fields: the payment limit of one currency.  The producer sets
   op, actor_role, currency and limit_cents; tkpoly stamps result and
   applied_version (tkings zeroes both, tknorm leaves them out of the hash). */
typedef struct {
    int64_t   limit_cents;             /* 0  - create/update: > 0; delete: 0 */
    uint32_t  applied_version;         /* 8  - tkpoly: policy version after this event */
    uint8_t   op;                      /* 12 - TK_POLICY_OP_* */
    uint8_t   actor_role;              /* 13 - TK_POLICY_ROLE_* */
    uint8_t   currency;                /* 14 - TK_CURRENCY_*: the limit's currency */
    uint8_t   _pad0[2];                /* 15 - zero */
    uint8_t   result;                  /* 17 - tkpoly: TK_POLICY_RESULT_* */
    uint8_t   _pad[6];                 /* 18 - zero */
} TkEventPolicyUpdate;                 /* 24 */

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
    _Alignas(16) uint8_t trace_id[TK_TRACE_ID_SZ]; /* 16 - producer; at least one nonzero byte */
    uint64_t  idempotency_key;         /* 24 - producer */
    uint64_t  source_offset;           /* 32 - tkings */
    uint64_t  event_hash;              /* 40 - tknorm */
    uint64_t  case_id;                 /* 48 - tkcase; 0 until assigned */
    uint8_t   decided_by[6];           /* 56 - tile id that finalized `decision` */
    uint8_t   _pad[2];                 /* 62 */
    uint64_t  global_ordinal;          /* 72 - tkings, monotonically across sources */
    union {
        TkEventPayment     payment;
        TkAgentRequestMsg  agent_request;
        TkEventPolicyUpdate policy_update;
        TkEventRunEnd    run_end;
    } body;                            /* 80 */
} TkEvent;                             /* 416 */

#define TK_EVENT_SIZE sizeof(TkEvent)

static inline int
tk_event_run_end_ok( TkEvent const * ev ) {
    return ev->version==TK_EVENT_WIRE_VERSION &&
           ev->kind==TK_EVENT_KIND_RUN_END && ev->source==0U &&
           ev->flags==0U && ev->body.run_end.next_offset[0]==0UL;
}

_Static_assert( sizeof(TkEventPayment)==24UL,            "TkEventPayment wire size drift" );
_Static_assert( offsetof(TkEventPayment, policy_version)==16UL, "TkEventPayment.policy_version ABI drift" );
_Static_assert( sizeof(TkEventPolicyUpdate)==24UL,       "TkEventPolicyUpdate wire size drift" );
_Static_assert( offsetof(TkEventPolicyUpdate, result)==17UL, "TkEventPolicyUpdate.result ABI drift" );
_Static_assert( offsetof(TkEventPolicyUpdate, currency)==14UL, "TkEventPolicyUpdate.currency ABI drift" );
_Static_assert( offsetof(TkEventPayment, currency)==12UL,  "TkEventPayment.currency ABI drift" );
_Static_assert( offsetof(TkEventPayment, malformed)==15UL, "TkEventPayment.malformed ABI drift" );
_Static_assert( offsetof(TkEvent, trace_id)==16UL,        "TkEvent.trace_id ABI drift" );
_Static_assert( offsetof(TkEvent, idempotency_key)==32UL, "TkEvent.idempotency_key ABI drift" );
_Static_assert( offsetof(TkEvent, source_offset)==40UL,  "TkEvent.source_offset ABI drift" );
_Static_assert( offsetof(TkEvent, decided_by)==64UL,     "TkEvent.decided_by ABI drift" );
_Static_assert( offsetof(TkEvent, body)==80UL,           "TkEvent.body ABI drift" );
_Static_assert( offsetof(TkEvent, global_ordinal)==72UL, "TkEvent.global_ordinal ABI drift" );
_Static_assert( sizeof(TkEvent)==416UL,                  "TkEvent wire size drift" );
_Static_assert( sizeof(TkEvent)<=(unsigned long)TK_EVENT_LINK_MTU, "TkEvent must fit a spine link" );

#endif /* __TK_EVENT_WIRE_H__ */
