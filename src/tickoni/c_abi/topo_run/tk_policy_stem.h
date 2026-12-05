/* Shared C/FFI declarations for the tkpoly fd_stem specialization.

   The descriptor and its context remain private to tk_policy_stem.c.  Zig,
   topob, and the eventual tile dispatcher use this narrow surface rather
   than duplicating the descriptor or context layout. */
#ifndef __TK_POLICY_STEM_H__
#define __TK_POLICY_STEM_H__

#include <stdint.h>

#include "../../../disco/topo/fd_topo.h"
#include "../shim/audit_schema.h"

extern fd_topo_run_tile_t TK_POLICY_RUN;

extern fd_topo_run_tile_t const * tk_get_policy_run_tile( void );
extern char const * tk_get_policy_run_name( void );
extern void * tk_get_policy_run_run( void );
extern void * tk_get_policy_run_scratch_align( void );
extern void * tk_get_policy_run_scratch_footprint( void );
extern void * tk_get_policy_run_privileged_init( void );
extern void * tk_get_policy_run_unprivileged_init( void );

extern ulong tkpoly_tile_scratch_align( void );
extern ulong tkpoly_tile_scratch_footprint( ulong event_count );


/* An order intent's precheck: malformed > duplicate > unsupported currency or
   no policy for that currency (deny, scope POLICY) > notional <= 0 or above
   the per-order limit (deny, scope NOTIONAL_PER_ORDER) > allow.  On allow a
   buy then asks tkport.  `*failed_scope` receives a TK_ORDER_SCOPE_* code. */
extern uint8_t tkpoly_order_precheck( uint8_t decision,
                                      int is_duplicate,
                                      TkEventOrderIntent const * o,
                                      int policy_present,
                                      int64_t max_order_notional_cents,
                                      uint8_t * failed_scope );

/* A buy's concentration check on tkport's reply: not held (deny,
   PORTFOLIO_EXPOSURE) > ticker cap > sector cap (MULTI_SECTOR exempt), each
   post-trade (holding + this run's earlier allowed buys + notional) against
   max_bps of the account value; equality allows, overflow denies.  The
   post-trade exposures are written out for the audit record. */
extern uint8_t tkpoly_order_exposure( TkEventOrderIntent const * o,
                                      TkPortExposureMsg const * exposure,
                                      int64_t run_ticker_buys_cents,
                                      int64_t run_sector_buys_cents,
                                      uint16_t max_ticker_bps,
                                      uint16_t max_sector_bps,
                                      uint8_t * failed_scope,
                                      int64_t * ticker_post_cents,
                                      int64_t * sector_post_cents );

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
/* An agent tier update's outcome: malformed > duplicate > deny unless
   POLICY_ADMIN > allow (plan v2.NN-investment-full-workflow-stubs, Task 15). */
extern uint8_t tkpoly_agent_tier_update_helper( uint8_t decision, int is_duplicate, uint8_t actor_role );

extern ulong tkpoly_ctx_processed( void * scratch );
extern ulong tkpoly_ctx_allowed( void * scratch );
extern ulong tkpoly_ctx_denied( void * scratch );
extern ulong tkpoly_ctx_port_queries( void * scratch );
extern ulong tkpoly_ctx_port_refused( void * scratch );

#endif /* __TK_POLICY_STEM_H__ */
