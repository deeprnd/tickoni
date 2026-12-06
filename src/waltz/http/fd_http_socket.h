/* fd_http_socket.h — the portable socket transport fd_http_server runs on.

   One interface (listen, accept, poll, receive, send, sendv, close, local
   port) with one implementation per OS, selected at build time by
   Local.mk: fd_http_socket_linux.c and fd_http_socket_macos.c over POSIX
   sockets and poll(2), fd_http_socket_windows.c over Winsock and WSAPoll.
   Errors map to fd_http_socket_status_t, keeping the native code. It is
   generic substrate: it knows nothing of the servers built on it. */

#ifndef HEADER_fd_src_waltz_http_fd_http_socket_h
#define HEADER_fd_src_waltz_http_fd_http_socket_h

#include "../../util/fd_util_base.h"

typedef ulong fd_http_socket_t;

/* FD_HTTP_SOCKET_INVALID has ULONG_MAX semantics for the project ulong.
   Unlike the C ULONG_MAX macro, it remains 64 bits on Windows. */
#define FD_HTTP_SOCKET_INVALID ((fd_http_socket_t)~(fd_http_socket_t)0)

#define FD_HTTP_SOCKET_EVENT_READ    (1U<<0)
#define FD_HTTP_SOCKET_EVENT_WRITE   (1U<<1)
#define FD_HTTP_SOCKET_EVENT_ERROR   (1U<<2)
#define FD_HTTP_SOCKET_EVENT_HANGUP  (1U<<3)
#define FD_HTTP_SOCKET_EVENT_INVALID (1U<<4)

typedef struct {
  fd_http_socket_t socket;
  uint             requested_events;
  uint             returned_events;
} fd_http_socket_poll_entry_t;

typedef struct {
  void const * base;
  ulong        len;
} fd_http_socket_iovec_t;

typedef enum {
  FD_HTTP_SOCKET_STATUS_OK = 0,
  FD_HTTP_SOCKET_STATUS_WOULD_BLOCK,
  FD_HTTP_SOCKET_STATUS_INTERRUPTED,
  FD_HTTP_SOCKET_STATUS_PEER_CLOSED,
  FD_HTTP_SOCKET_STATUS_PEER_RESET,
  FD_HTTP_SOCKET_STATUS_ADDRESS_IN_USE,
  FD_HTTP_SOCKET_STATUS_RESOURCE_EXHAUSTED,
  FD_HTTP_SOCKET_STATUS_ACCESS_DENIED,
  FD_HTTP_SOCKET_STATUS_INVALID_ARGUMENT,
  FD_HTTP_SOCKET_STATUS_SYSTEM_ERROR
} fd_http_socket_status_t;

typedef struct {
  fd_http_socket_status_t status;
  uint                    native_error;
} fd_http_socket_result_t;

typedef struct fd_http_socket_transport {
  fd_http_socket_result_t
  (*runtime_init)( void );

  fd_http_socket_result_t
  (*runtime_fini)( void );

  ulong
  (*poll_scratch_align)( void );

  ulong
  (*poll_scratch_footprint)( ulong entry_cnt );

  fd_http_socket_result_t
  (*listen)( uint               address,
             ushort             port,
             ulong              backlog,
             fd_http_socket_t * out_socket );

  fd_http_socket_result_t
  (*accept)( fd_http_socket_t   listener,
             fd_http_socket_t * out_socket );

  fd_http_socket_result_t
  (*poll)( fd_http_socket_poll_entry_t * entries,
           ulong                         entry_cnt,
           int                           timeout_ms,
           void *                        scratch,
           ulong *                       out_ready_cnt );

  fd_http_socket_result_t
  (*receive)( fd_http_socket_t socket,
              void *           buf,
              ulong            buf_sz,
              ulong *          out_received_sz );

  fd_http_socket_result_t
  (*send)( fd_http_socket_t socket,
           void const *     buf,
           ulong            buf_sz,
           ulong *          out_sent_sz );

  fd_http_socket_result_t
  (*sendv)( fd_http_socket_t               socket,
            fd_http_socket_iovec_t const * iov,
            ulong                          iov_cnt,
            ulong *                        out_sent_sz );

  fd_http_socket_result_t
  (*close)( fd_http_socket_t socket );

  fd_http_socket_result_t
  (*local_port)( fd_http_socket_t socket,
                 ushort *        out_port );
} fd_http_socket_transport_t;

/* fd_http_socket_transport returns the backend for the build target. */
fd_http_socket_transport_t const *
fd_http_socket_transport( void );

#endif /* HEADER_fd_src_waltz_http_fd_http_socket_h */
