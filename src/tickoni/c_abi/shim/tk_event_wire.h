/* tk_event_wire.h — the canonical spine event envelope, TkEvent.

   Every event enters the runtime as one TkEvent fragment on tkings's input
   link and travels the spine unchanged in shape:

     producer -> tkings -> tknorm -> tkdedu -> tkcase -> tkpoly -> tkaudt
                                                tkpoly -> tkdisp

   One C definition, included at the end of audit_schema.h, so Zig sees it
   through the same translate-c step as audit_mod.TkEvent*; nothing mirrors it
   by hand.

   Who stamps what (plans/v2.NN-tkings-test-build-cleanup.md, revision 2):

     producer  version, kind, source, flags, trace_id, idempotency_key,
               actor_id, actor_role, workflow, body (tkgate for user
               requests, tkrepl for replay; the integration test harness
               stands in for tkgate).  The producer owns trace_id: one inbound
               request keeps one nonzero trace_id until its reply.  A payment
               or policy update names its actor, a known role and a known
               workflow (TK_ACTOR_ROLE_*, TK_WORKFLOW_*); an agent request
               names its actor only in its scope, and leaves the three
               event-level fields zero, so one event cannot claim two actors.
               The terminal tile owns authentication; until it exists the
               producer sets these fields.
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
               malformed event); for a payment also policy_version, the
               payment policy version it decided under; for a policy update
               also result and applied_version.  For every payment, agent
               request and policy update it decides, it stamps
               capability_envelope_id, the content hash of the event's
               request envelope (tk_capability_envelope.h); a drop, a
               preserved upstream verdict and an unknown kind keep 0.
               It authorizes a policy update on the event-level actor_role:
               the policy update body's former actor_role byte (wire
               version 2) is padding.
     every     spine tile increments pipeline_hops.

   An event carries no prompt bytes: an agent request names its prompt by
   reference (TkAgentRequestMsg.prompt_ref, tk_agent_wire.h). */
#ifndef __TK_EVENT_WIRE_H__
#define __TK_EVENT_WIRE_H__

#include "tk_currency.h"

#define TK_EVENT_WIRE_VERSION  3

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

/* The actor roles and workflows a payment or policy update names
   (TkEvent.actor_role, TkEvent.workflow): only the names the docs define
   (doc/strategy/capabilities.md, Identity And Case Scope).  Codes are wire and
   envelope-hash values: append only, never renumber or reuse one.  0 is none,
   so a zeroed field fails closed.  tkgate and tkings check only that a value
   is known, not that a role fits the event kind: that pairing is policy.
   tkpoly lets only POLICY_ADMIN change the policy. */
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
#define TK_CAPABILITY_PAYMENT_RETRY_PROPOSE "payment_retry.propose"
#define TK_CAPABILITY_POLICY_MODIFY         "policy.modify"

/* The capability envelope's encoding constants (tk_capability_envelope.h
   encodes and hashes; these are here so the Zig mirror reads the same values
   through translate-c): the domain-separation tag, the encoding version, and
   the scope kinds.  Hash values: append only. */
#define TK_CAPENV_TAG              "tk.capenv"
#define TK_CAPENV_ENCODING_VERSION 1
enum {
    TK_CAPENV_SCOPE_PAYMENT = 1,
    TK_CAPENV_SCOPE_MODEL   = 2,
    TK_CAPENV_SCOPE_POLICY  = 3
};

/* tkpoly's payment policy at version N is named TK_PAYMENT_POLICY_VERSION_PREFIX
   followed by N in decimal ("payment.v3"). */
#define TK_PAYMENT_POLICY_VERSION_PREFIX "payment.v"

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

/* A policy update event's fields: the payment limit of one currency.  The
   producer sets op, currency and limit_cents; tkpoly stamps result and
   applied_version (tkings zeroes both, tknorm leaves them out of the hash).
   The actor is the event's (TkEvent.actor_role): the byte at 13 held a second
   copy of the role until wire version 3, and is padding now. */
typedef struct {
    int64_t   limit_cents;             /* 0  - create/update: > 0; delete: 0 */
    uint32_t  applied_version;         /* 8  - tkpoly: policy version after this event */
    uint8_t   op;                      /* 12 - TK_POLICY_OP_* */
    uint8_t   _pad1;                   /* 13 - zero; ignored */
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
        TkEventPayment     payment;
        TkAgentRequestMsg  agent_request;
        TkEventPolicyUpdate policy_update;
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
_Static_assert( offsetof(TkEvent, actor_role)==8UL,      "TkEvent.actor_role ABI drift" );
_Static_assert( offsetof(TkEvent, workflow)==9UL,        "TkEvent.workflow ABI drift" );
_Static_assert( offsetof(TkEvent, global_ordinal)==72UL, "TkEvent.global_ordinal ABI drift" );
_Static_assert( offsetof(TkEvent, actor_id)==80UL,       "TkEvent.actor_id ABI drift" );
_Static_assert( offsetof(TkEvent, capability_envelope_id)==88UL, "TkEvent.capability_envelope_id ABI drift" );
_Static_assert( offsetof(TkEvent, body)==96UL,           "TkEvent.body ABI drift" );
_Static_assert( sizeof(TkEvent)==432UL,                  "TkEvent wire size drift" );
_Static_assert( sizeof(TkEvent)<=(unsigned long)TK_EVENT_LINK_MTU, "TkEvent must fit a spine link" );

#endif /* __TK_EVENT_WIRE_H__ */
