/* Shared C/FFI declarations for the tkpoly fd_stem specialization.

   The descriptor and its context remain private to tk_policy_stem.c.  Zig,
   topob, and the eventual tile dispatcher use this narrow surface rather
   than duplicating the descriptor or context layout. */
#ifndef __TK_POLICY_STEM_H__
#define __TK_POLICY_STEM_H__

#include <stdint.h>

#include "../../../disco/topo/fd_topo.h"

extern fd_topo_run_tile_t TK_POLICY_RUN;

extern fd_topo_run_tile_t const * tk_get_policy_run_tile( void );
extern char const * tk_get_policy_run_name( void );
extern void * tk_get_policy_run_run( void );
extern void * tk_get_policy_run_scratch_align( void );
extern void * tk_get_policy_run_scratch_footprint( void );
extern void * tk_get_policy_run_privileged_init( void );
extern void * tk_get_policy_run_unprivileged_init( void );

extern ulong tkpoly_tile_scratch_align( void );
extern ulong tkpoly_tile_scratch_footprint( void );

/* Configures behavior only.  Scratch queries remain valid before the setter
   is called because the policy context has a fixed footprint.  The payment
   policy is not configuration: tkpoly starts with none and changes it only
   through an allowed policy update event. */
extern void tkpoly_set_event_count( uint64_t event_count );

extern uint8_t tkpoly_policy_helper( uint8_t decision,
                                     int is_duplicate,
                                     int64_t amount_cents,
                                     int64_t policy_limit_cents );

/* A payment's outcome with the policy the tile holds for its currency:
   malformed > duplicate > unsupported currency (deny) > no policy for that
   currency (deny) > amount <= 0 (deny) > high-amount.  `currency` is a
   TK_CURRENCY_* code; `policy_present` and `policy_limit_cents` are that
   currency's (SEC-23). */
extern uint8_t tkpoly_payment_helper( uint8_t decision,
                                      int is_duplicate,
                                      int64_t amount_cents,
                                      uint8_t currency,
                                      int policy_present,
                                      int64_t policy_limit_cents );

/* Nonzero when `decision` is an upstream restrictive verdict tkpoly keeps
   rather than replaces: deny, require_approval, escalate or
   require_more_evidence (SEC-23). */
extern int tkpoly_upstream_verdict_preserved( uint8_t decision );

/* A policy update's outcome: malformed > duplicate > unsupported currency >
   actor role > state of that currency's policy.  `*result` receives a
   TK_POLICY_RESULT_* code (tk_event_wire.h). */
extern uint8_t tkpoly_policy_update_helper( uint8_t decision,
                                            int is_duplicate,
                                            uint8_t op,
                                            uint8_t actor_role,
                                            uint8_t currency,
                                            int policy_present,
                                            uint8_t * result );

/* The argument is the owning tile object's scratch base, not a child-process
   pointer.  These accessors expose committed counters without leaking the
   private context layout over FFI. */
/* An agent request's outcome: malformed > duplicate > allow (decision O1).
   Unknown event kinds are denied by default (SEC-17). */
extern uint8_t tkpoly_agent_request_helper( uint8_t decision, int is_duplicate );

extern ulong tkpoly_ctx_processed( void * scratch );
extern ulong tkpoly_ctx_allowed( void * scratch );
extern ulong tkpoly_ctx_denied( void * scratch );

#endif /* __TK_POLICY_STEM_H__ */
