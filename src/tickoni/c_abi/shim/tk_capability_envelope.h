/* tk_capability_envelope.h — the request capability envelope and its id.

   The envelope is the concrete action an event asks for, as checked against
   policy: capability name, actor, role, workflow, case and run, environment,
   policy version, budget, and the domain scope of the event's kind.  Its id,
   capability_envelope_id, is a SipHash-1-3 of one canonical encoding of those
   fields (doc/knowledge/architecture.md, Audit Journal, Capability Envelope):

     "tk.capenv"  u8 encoding version (TK_CAPENV_ENCODING_VERSION)
     capability   str
     actor_id     u64
     actor_role   str
     workflow     str
     case_id      u64
     run_id       u64
     environment  u8   (TK_ENVIRONMENT_*)
     policy_version str
     budget_id    str
     scope kind   u8   (TK_CAPENV_SCOPE_*), then that kind's fields:
       model      account_id u64, model_id str
       policy     op u8, currency u8, max_order_notional_cents i64,
                  max_ticker_bps u16, max_sector_bps u16
       order      account_id u32, currency u8, side u8, sector u8,
                  industry u8, ticker str, notional_cents i64
       agent_tier tier u8

   Encoding version 2 (wire version 4): the order scope replaced the payment
   scope (kind 1, retired) and the policy scope gained the two concentration
   limits.  The agent_tier scope (kind 5) was added under version 2: a new
   scope kind changes no existing encoding and cannot collide with one.

   Integers are fixed-width little-endian, whatever the host.  A str is a u8
   length followed by the bytes up to the field's first NUL (or the whole
   field, if it has none).  Nothing else is hashed: not the idempotency key,
   trace id, source offset, event hash, prompt hash, request id, token limits
   or timeouts, and never the limits of the policy that judged the request
   (those are the policy version's).  A change to the encoding is a new
   encoding version.

   This is the one implementation: tkpoly, tkmodl and tkagnt build the
   envelope with the builders below and hash it with
   tk_capability_envelope_hash().  The Zig mirror
   (src/tickoni/schema/capability/envelope.zig) serves the fixtures and is kept
   equal by a parity test.

   Include after audit_schema.h. */
#ifndef __TK_CAPABILITY_ENVELOPE_H__
#define __TK_CAPABILITY_ENVELOPE_H__

#include <string.h>

#include "../../../ballet/siphash13/fd_siphash13.h"

/* TK_CAPENV_TAG, TK_CAPENV_ENCODING_VERSION and the TK_CAPENV_SCOPE_* kinds
   are in tk_event_wire.h, where the Zig mirror reads them. */

/* A string field: the bytes of a fixed-width field up to its first NUL.  At
   most 255 bytes, the most a u8 length can say. */
typedef struct {
    uint8_t const * bytes;
    uint8_t         len;
} TkCapEnvStr;

typedef struct {
    TkCapEnvStr capability;
    uint64_t    actor_id;
    TkCapEnvStr actor_role;
    TkCapEnvStr workflow;
    uint64_t    case_id;
    uint64_t    run_id;
    uint8_t     environment;
    TkCapEnvStr policy_version;
    TkCapEnvStr budget_id;
    uint8_t     scope_kind;            /* TK_CAPENV_SCOPE_* */
    union {
        struct { uint64_t account_id; TkCapEnvStr model_id; }                  model;
        struct { uint8_t op; uint8_t currency; int64_t max_order_notional_cents;
                 uint16_t max_ticker_bps; uint16_t max_sector_bps; }             policy;
        struct { uint32_t account_id; uint8_t currency; uint8_t side; uint8_t sector;
                 uint8_t industry; TkCapEnvStr ticker; int64_t notional_cents; } order;
        struct { uint8_t tier; }                                                agent_tier;
    } scope;
} TkCapabilityEnvelope;

/* The longest encoding: the tag, the version, five header strings and the
   model id at 1+255 bytes, three u64 ids, the environment, the scope kind and
   the model scope's account id. */
#define TK_CAPENV_ENCODING_MAX ( (sizeof(TK_CAPENV_TAG)-1UL) + 1UL + 6UL*256UL + 3UL*8UL + 1UL + 1UL + 8UL )

/* "trading_order.v<v>", NUL-padded to 32 bytes: the version string of tkpoly's
   trading order policy at version `v`.  tkpoly hashes it into an order intent
   or policy update envelope, and tkaudt writes it into the record header, from
   this one definition. */
#define TK_ORDER_POLICY_VERSION_SZ 32UL
_Static_assert( sizeof(((AuditHeader *)0)->policy_version)==TK_ORDER_POLICY_VERSION_SZ,
                "the order policy version fills the audit header's policy_version" );
static inline void
tk_order_policy_version( uint8_t out[ TK_ORDER_POLICY_VERSION_SZ ], uint32_t v ) {
    static char const prefix[] = TK_ORDER_POLICY_VERSION_PREFIX;
    char digits[10];
    ulong n = 0UL;
    do { digits[n++] = (char)( '0' + (int)( v % 10U ) ); v /= 10U; } while( v );
    memset( out, 0, TK_ORDER_POLICY_VERSION_SZ );
    memcpy( out, prefix, sizeof(prefix)-1UL );
    for( ulong i=0UL; i<n; i++ ) out[ sizeof(prefix)-1UL+i ] = (uint8_t)digits[ n-1UL-i ];
}

/* A string field from `cap` bytes at `field`: up to the first NUL. */
static inline TkCapEnvStr
tk_capenv_str( void const * field, ulong cap ) {
    uint8_t const * p = (uint8_t const *)field;
    ulong n = 0UL;
    if( cap>255UL ) cap = 255UL;
    while( n<cap && p[n] ) n++;
    TkCapEnvStr s = { p, (uint8_t)n };
    return s;
}

static inline TkCapEnvStr
tk_capenv_cstr( char const * s ) {
    return tk_capenv_str( s, strlen( s ) );
}

/* The name of a role or workflow code (tk_event_wire.h), as the envelope
   hashes it: the same name an agent request writes in its scope.  "" for a
   code with no name; tkgate and tkings never pass one to tkpoly. */
static inline char const *
tk_actor_role_name( uint8_t role ) {
    switch( role ) {
    case TK_ACTOR_ROLE_POLICY_ADMIN:                   return "policy_admin";
    case TK_ACTOR_ROLE_PAYMENT_EXCEPTION_INVESTIGATOR: return "payment_exception_investigator";
    case TK_ACTOR_ROLE_RECONCILIATION_INVESTIGATOR:    return "reconciliation_investigator";
    case TK_ACTOR_ROLE_TRADING_OPS_REVIEWER:           return "trading_ops_reviewer";
    default:                                           return "";
    }
}

static inline char const *
tk_workflow_name( uint8_t workflow ) {
    switch( workflow ) {
    case TK_WORKFLOW_PAYMENT_EXCEPTION:     return "payment_exception";
    case TK_WORKFLOW_RECONCILIATION_BREAK:  return "reconciliation_break";
    case TK_WORKFLOW_TRADING_CONTROL:       return "trading_control";
    case TK_WORKFLOW_POLICY_ADMINISTRATION: return "policy_administration";
    default:                                return "";
    }
}

/* ─── Builders: one per event kind ─── */

/* The fields an order intent, a policy update and an agent tier update share: the event's actor, by code
   and name, its case, no run and no budget.  `policy_version` must outlive
   the envelope. */
static inline void
tk_capenv_event_common( TkCapabilityEnvelope * e, TkEvent const * ev, char const * capability,
                        uint8_t environment, uint8_t const policy_version[ TK_ORDER_POLICY_VERSION_SZ ] ) {
    memset( e, 0, sizeof(*e) );
    e->capability     = tk_capenv_cstr( capability );
    e->actor_id       = ev->actor_id;
    e->actor_role     = tk_capenv_cstr( tk_actor_role_name( ev->actor_role ) );
    e->workflow       = tk_capenv_cstr( tk_workflow_name( ev->workflow ) );
    e->case_id        = ev->case_id;
    e->run_id         = 0UL;
    e->environment    = environment;
    e->policy_version = tk_capenv_str( policy_version, TK_ORDER_POLICY_VERSION_SZ );
    e->budget_id      = tk_capenv_str( "", 0UL );
}

/* An order intent, decided under the trading order policy version string
   `policy_version`.  `ev` must outlive the envelope (the ticker is a view). */
static inline void
tk_capenv_from_order_intent( TkCapabilityEnvelope * e, TkEvent const * ev, uint8_t environment,
                             uint8_t const policy_version[ TK_ORDER_POLICY_VERSION_SZ ] ) {
    TkEventOrderIntent const * o = &ev->body.order_intent;
    tk_capenv_event_common( e, ev, TK_CAPABILITY_TRADING_ORDER_PROPOSE, environment, policy_version );
    e->scope_kind                 = (uint8_t)TK_CAPENV_SCOPE_ORDER;
    e->scope.order.account_id     = o->account_id;
    e->scope.order.currency       = o->currency;
    e->scope.order.side           = o->side;
    e->scope.order.sector         = o->sector;
    e->scope.order.industry       = o->industry;
    e->scope.order.ticker         = tk_capenv_str( o->ticker, TK_ORDER_TICKER_SZ );
    e->scope.order.notional_cents = o->notional_cents;
}

/* A policy update, decided under the policy version before it. */
static inline void
tk_capenv_from_policy_update( TkCapabilityEnvelope * e, TkEvent const * ev, uint8_t environment,
                              uint8_t const policy_version[ TK_ORDER_POLICY_VERSION_SZ ] ) {
    TkEventPolicyUpdate const * u = &ev->body.policy_update;
    tk_capenv_event_common( e, ev, TK_CAPABILITY_POLICY_MODIFY, environment, policy_version );
    e->scope_kind                            = (uint8_t)TK_CAPENV_SCOPE_POLICY;
    e->scope.policy.op                       = u->op;
    e->scope.policy.currency                 = u->currency;
    e->scope.policy.max_order_notional_cents = u->max_order_notional_cents;
    e->scope.policy.max_ticker_bps           = u->max_ticker_bps;
    e->scope.policy.max_sector_bps           = u->max_sector_bps;
}

/* An agent tier update, decided under the trading order policy version
   string `policy_version` (the policy in force; the update does not change
   it). */
static inline void
tk_capenv_from_agent_tier_update( TkCapabilityEnvelope * e, TkEvent const * ev, uint8_t environment,
                                  uint8_t const policy_version[ TK_ORDER_POLICY_VERSION_SZ ] ) {
    tk_capenv_event_common( e, ev, TK_CAPABILITY_AGENT_TIER_UPDATE, environment, policy_version );
    e->scope_kind            = (uint8_t)TK_CAPENV_SCOPE_AGENT_TIER;
    e->scope.agent_tier.tier = ev->body.agent_tier_update.tier;
}

/* An agent request's scope.  The case and run are passed in: tkpoly hashes the
   event's case and the run tkdisp will give the request (before tkdisp copies
   them into the scope), tkmodl and tkagnt the scope's own, so all three
   compute the same id. */
static inline void
tk_capenv_from_model_scope( TkCapabilityEnvelope * e, ModelRequestMsg const * scope,
                            uint64_t case_id, uint64_t run_id, uint8_t environment ) {
    memset( e, 0, sizeof(*e) );
    e->capability     = tk_capenv_str( scope->capability,     sizeof(scope->capability)     );
    e->actor_id       = scope->actor_id;
    e->actor_role     = tk_capenv_str( scope->actor_role,     sizeof(scope->actor_role)     );
    e->workflow       = tk_capenv_str( scope->workflow,       sizeof(scope->workflow)       );
    e->case_id        = case_id;
    e->run_id         = run_id;
    e->environment    = environment;
    e->policy_version = tk_capenv_str( scope->policy_version, sizeof(scope->policy_version) );
    e->budget_id      = tk_capenv_str( scope->budget_id,      sizeof(scope->budget_id)      );
    e->scope_kind               = (uint8_t)TK_CAPENV_SCOPE_MODEL;
    e->scope.model.account_id   = scope->account_id;
    e->scope.model.model_id     = tk_capenv_str( scope->model_id, sizeof(scope->model_id) );
}

/* ─── Canonical encoding and id ─── */

static inline ulong
tk_capenv_put_u64( uint8_t * out, ulong off, uint64_t x, ulong width ) {
    for( ulong i=0UL; i<width; i++ ) { out[ off+i ] = (uint8_t)( x & 0xffUL ); x >>= 8; }
    return off + width;
}

static inline ulong
tk_capenv_put_str( uint8_t * out, ulong off, TkCapEnvStr s ) {
    out[ off ] = s.len;
    if( s.len ) memcpy( out+off+1UL, s.bytes, s.len );
    return off + 1UL + s.len;
}

/* Writes the canonical encoding of `e` to `out` (TK_CAPENV_ENCODING_MAX
   bytes) and returns its length.  Pure. */
static inline ulong
tk_capability_envelope_encode( TkCapabilityEnvelope const * e, uint8_t out[ TK_CAPENV_ENCODING_MAX ] ) {
    ulong off = sizeof(TK_CAPENV_TAG)-1UL;
    memcpy( out, TK_CAPENV_TAG, off );
    off = tk_capenv_put_u64( out, off, TK_CAPENV_ENCODING_VERSION, 1UL );
    off = tk_capenv_put_str( out, off, e->capability );
    off = tk_capenv_put_u64( out, off, e->actor_id, 8UL );
    off = tk_capenv_put_str( out, off, e->actor_role );
    off = tk_capenv_put_str( out, off, e->workflow );
    off = tk_capenv_put_u64( out, off, e->case_id, 8UL );
    off = tk_capenv_put_u64( out, off, e->run_id, 8UL );
    off = tk_capenv_put_u64( out, off, e->environment, 1UL );
    off = tk_capenv_put_str( out, off, e->policy_version );
    off = tk_capenv_put_str( out, off, e->budget_id );
    off = tk_capenv_put_u64( out, off, e->scope_kind, 1UL );
    switch( e->scope_kind ) {
    case TK_CAPENV_SCOPE_MODEL:
        off = tk_capenv_put_u64( out, off, e->scope.model.account_id, 8UL );
        off = tk_capenv_put_str( out, off, e->scope.model.model_id );
        break;
    case TK_CAPENV_SCOPE_POLICY:
        off = tk_capenv_put_u64( out, off, e->scope.policy.op, 1UL );
        off = tk_capenv_put_u64( out, off, e->scope.policy.currency, 1UL );
        off = tk_capenv_put_u64( out, off, (uint64_t)e->scope.policy.max_order_notional_cents, 8UL );
        off = tk_capenv_put_u64( out, off, e->scope.policy.max_ticker_bps, 2UL );
        off = tk_capenv_put_u64( out, off, e->scope.policy.max_sector_bps, 2UL );
        break;
    case TK_CAPENV_SCOPE_ORDER:
        off = tk_capenv_put_u64( out, off, e->scope.order.account_id, 4UL );
        off = tk_capenv_put_u64( out, off, e->scope.order.currency, 1UL );
        off = tk_capenv_put_u64( out, off, e->scope.order.side, 1UL );
        off = tk_capenv_put_u64( out, off, e->scope.order.sector, 1UL );
        off = tk_capenv_put_u64( out, off, e->scope.order.industry, 1UL );
        off = tk_capenv_put_str( out, off, e->scope.order.ticker );
        off = tk_capenv_put_u64( out, off, (uint64_t)e->scope.order.notional_cents, 8UL );
        break;
    case TK_CAPENV_SCOPE_AGENT_TIER:
        off = tk_capenv_put_u64( out, off, e->scope.agent_tier.tier, 1UL );
        break;
    default:
        break;   /* no scope fields */
    }
    return off;
}

/* capability_envelope_id: SipHash-1-3 under the audit keys of the canonical
   encoding.  Pure, and the same on every host. */
static inline uint64_t
tk_capability_envelope_hash( TkCapabilityEnvelope const * e ) {
    uint8_t buf[ TK_CAPENV_ENCODING_MAX ];
    ulong sz = tk_capability_envelope_encode( e, buf );
    return (uint64_t)fd_siphash13_hash( buf, sz, (ulong)AUDIT_HASH_K0, (ulong)AUDIT_HASH_K1 );
}

/* The id of an agent request's envelope, from its scope. */
static inline uint64_t
tk_model_scope_envelope_id( ModelRequestMsg const * scope, uint64_t case_id, uint64_t run_id,
                            uint8_t environment ) {
    TkCapabilityEnvelope e;
    tk_capenv_from_model_scope( &e, scope, case_id, run_id, environment );
    return tk_capability_envelope_hash( &e );
}

#endif /* __TK_CAPABILITY_ENVELOPE_H__ */
