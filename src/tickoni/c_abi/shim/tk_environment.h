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

#endif /* __TK_ENVIRONMENT_H__ */
