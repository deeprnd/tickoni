/* tk_event_framing.h — the envelope checks the ingress tiles apply to a
   whole-fragment TkEvent (tk_event_wire.h).

   tkgate checks what the terminal tile sends it; tkings checks what tkgate and
   tkrepl send it.  A known role and workflow are part of the envelope check, so
   tkgate refuses (and counts as wire_invalid) an event whose attribution is
   wrong, and tkings would refuse it the same way. Both use these definitions,
   so an event tkgate forwards is one tkings frames. Each tile adds only its
   own rule on top: tkgate takes user requests only and fills in a missing
   trace id, and tkings requires the trace id.

   Pure functions of the event.  Include after audit_schema.h. */
#ifndef __TK_EVENT_FRAMING_H__
#define __TK_EVENT_FRAMING_H__

#include "util/rng/fd_rng.h"

/* A trace id is absent when all of its bytes are zero. */
static inline int
tk_event_trace_id_is_zero( uint8_t const id[ TK_TRACE_ID_SZ ] ) {
    uint8_t any = 0;
    for( size_t i=0; i<TK_TRACE_ID_SZ; i++ ) any |= id[i];
    return !any;
}

/* Fill `id` with 16 random bytes from the RNG (two 64-bit draws),
   retrying if the result is all-zero (astronomically unlikely).
   Pure RNG-to-buffer operation: any tile that needs a trace id can call
   it, not just tkgate. */
static inline void
fd_trace_id_fill_random( fd_rng_t * rng, uint8_t id[ TK_TRACE_ID_SZ ] ) {
    do {
        for( ulong w=0UL; w<TK_TRACE_ID_SZ/8UL; w++ ) {
            ulong r = fd_rng_ulong( rng );
            for( ulong b=0UL; b<8UL; b++ ) id[ 8UL*w+b ] = (uint8_t)( r >> ( 56UL - 8UL*b ) );
        }
    } while( FD_UNLIKELY( tk_event_trace_id_is_zero( id ) ) );
}

/* One source of actor attribution per event kind (tk_event_wire.h, "who
   stamps what").  An order intent, policy update or agent tier update names a
   known role and workflow on the event; the actor id is the producer's and is not checked here.  An
   agent request names its actor only in its scope, so its event-level actor
   id, role and workflow must all be zero: one event cannot claim two actors. */
static inline int
tk_event_attribution_ok( TkEvent const * ev ) {
    if( ev->kind==TK_EVENT_KIND_AGENT_REQUEST )
        return ev->actor_id==0UL && ev->actor_role==0U && ev->workflow==0U;
    return tk_actor_role_known( ev->actor_role ) && tk_workflow_known( ev->workflow );
}

/* A known wire version, kind, source and flags, the replay bit only from
   tkrepl, and the actor attribution its kind requires. */
static inline int
tk_event_envelope_ok( TkEvent const * ev ) {
    if( ev->version!=TK_EVENT_WIRE_VERSION )                                       return 0;
    if( ev->kind!=TK_EVENT_KIND_ORDER_INTENT && ev->kind!=TK_EVENT_KIND_AGENT_REQUEST &&
        ev->kind!=TK_EVENT_KIND_POLICY_UPDATE && ev->kind!=TK_EVENT_KIND_AGENT_TIER_UPDATE ) return 0;
    if( ev->source!=TK_EVENT_SOURCE_TKGATE && ev->source!=TK_EVENT_SOURCE_TKREPL )  return 0;
    if( ev->flags & (uint8_t)~TK_EVENT_FLAGS_KNOWN )                               return 0;
    if( (ev->flags & TK_EVENT_FLAG_REPLAY) && ev->source!=TK_EVENT_SOURCE_TKREPL ) return 0;
    if( !tk_event_attribution_ok( ev ) )                                           return 0;
    return 1;
}

#endif /* __TK_EVENT_FRAMING_H__ */
