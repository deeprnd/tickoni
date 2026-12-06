/* tk_environment.h — the deployment environments, as one-byte codes.

   The deployment manifest declares one (doc/knowledge/version-identity.md,
   section 2); the supervisor carries it to every tile in the tile's own
   configuration (fd_topo_tile_t.tickoni.environment), and the capability
   envelope records it.  The Zig enum (c_abi/environment.zig) takes its values
   from these constants.

   Codes are configuration and envelope-hash values: append only, never
   renumber or reuse one.  Code 0 is never an environment, so a zeroed field
   fails closed. */
#ifndef __TK_ENVIRONMENT_H__
#define __TK_ENVIRONMENT_H__

enum {
    TK_ENVIRONMENT_NONE        = 0,
    TK_ENVIRONMENT_DEVELOPMENT = 1,
    TK_ENVIRONMENT_STAGING     = 2,
    TK_ENVIRONMENT_PRODUCTION  = 3
};

/* An environment a deployment can declare (not NONE, not past PRODUCTION).
   A tile that hashes the environment into a capability envelope refuses to
   start without one. */
static inline int
tk_environment_known( uint8_t environment ) {
    return environment>=(uint8_t)TK_ENVIRONMENT_DEVELOPMENT &&
           environment<=(uint8_t)TK_ENVIRONMENT_PRODUCTION;
}

#endif /* __TK_ENVIRONMENT_H__ */
