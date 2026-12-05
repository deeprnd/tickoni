#if FD_HAS_MACOS
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE
#endif

#include "fd_http_socket.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <netinet/in.h>
#include <poll.h>
#include <stddef.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <unistd.h>

#ifndef IOV_MAX
#define FD_HTTP_SOCKET_NATIVE_IOV_MAX (1024UL)
#else
#define FD_HTTP_SOCKET_NATIVE_IOV_MAX ((ulong)IOV_MAX)
#endif

static fd_http_socket_result_t
fd_http_socket_macos_result( fd_http_socket_status_t status,
                 int                     native_error ) {
  fd_http_socket_result_t result = { status, native_error };
  return result;
}

static fd_http_socket_status_t
fd_http_socket_macos_status( int error ) {
  if( error==EAGAIN || error==EWOULDBLOCK )
    return FD_HTTP_SOCKET_STATUS_WOULD_BLOCK;
  if( error==EINTR )
    return FD_HTTP_SOCKET_STATUS_INTERRUPTED;
  if( error==ECONNRESET || error==ECONNABORTED || error==EPIPE ||
      error==ENETRESET )
    return FD_HTTP_SOCKET_STATUS_PEER_RESET;
  if( error==ENOTCONN || error==ESHUTDOWN )
    return FD_HTTP_SOCKET_STATUS_PEER_CLOSED;
  if( error==EADDRINUSE )
    return FD_HTTP_SOCKET_STATUS_ADDRESS_IN_USE;
  if( error==EMFILE || error==ENFILE || error==ENOBUFS ||
      error==ENOMEM )
    return FD_HTTP_SOCKET_STATUS_RESOURCE_EXHAUSTED;
  if( error==EACCES || error==EPERM )
    return FD_HTTP_SOCKET_STATUS_ACCESS_DENIED;
  if( error==EINVAL || error==EBADF || error==EFAULT ||
      error==ENOTSOCK )
    return FD_HTTP_SOCKET_STATUS_INVALID_ARGUMENT;
  return FD_HTTP_SOCKET_STATUS_SYSTEM_ERROR;
}

static fd_http_socket_result_t
fd_http_socket_macos_error( int error ) {
  return fd_http_socket_macos_result( fd_http_socket_macos_status( error ), error );
}

static int
fd_http_socket_macos_fd( fd_http_socket_t socket,
             int *             out_fd ) {
  if( FD_UNLIKELY( socket==FD_HTTP_SOCKET_INVALID ||
                   socket>(fd_http_socket_t)INT_MAX ) ) return 0;
  *out_fd = (int)socket;
  return 1;
}

static int
fd_http_socket_macos_configure_socket( int fd ) {
  int flags = fcntl( fd, F_GETFL );
  if( FD_UNLIKELY( flags<0 ) ) return errno;
  if( FD_UNLIKELY( fcntl( fd, F_SETFL, flags | O_NONBLOCK )<0 ) )
    return errno;

  int fd_flags = fcntl( fd, F_GETFD );
  if( FD_UNLIKELY( fd_flags<0 ) ) return errno;
  if( FD_UNLIKELY( fcntl( fd, F_SETFD, fd_flags | FD_CLOEXEC )<0 ) )
    return errno;

  int no_sigpipe = 1;
  if( FD_UNLIKELY( setsockopt( fd, SOL_SOCKET, SO_NOSIGPIPE,
                               &no_sigpipe,
                               (socklen_t)sizeof(no_sigpipe) )<0 ) )
    return errno;
  return 0;
}

static fd_http_socket_result_t
fd_http_socket_macos_runtime_init( void ) {
  return fd_http_socket_macos_result( FD_HTTP_SOCKET_STATUS_OK, 0 );
}

static fd_http_socket_result_t
fd_http_socket_macos_runtime_fini( void ) {
  return fd_http_socket_macos_result( FD_HTTP_SOCKET_STATUS_OK, 0 );
}

static ulong
fd_http_socket_macos_poll_scratch_align( void ) {
  return (ulong)_Alignof(struct pollfd);
}

static ulong
fd_http_socket_macos_poll_scratch_footprint( ulong entry_cnt ) {
  if( FD_UNLIKELY( entry_cnt>
                   FD_HTTP_SOCKET_INVALID/(ulong)sizeof(struct pollfd) ) )
    return FD_HTTP_SOCKET_INVALID;
  return entry_cnt*(ulong)sizeof(struct pollfd);
}

static fd_http_socket_result_t
fd_http_socket_macos_listen( uint               address,
                 ushort             port,
                 ulong              backlog,
                 fd_http_socket_t * out_socket ) {
  if( FD_UNLIKELY( !out_socket || backlog>(ulong)INT_MAX ) )
    return fd_http_socket_macos_error( EINVAL );
  *out_socket = FD_HTTP_SOCKET_INVALID;

  int fd = socket( AF_INET, SOCK_STREAM, 0 );
  if( FD_UNLIKELY( fd<0 ) ) return fd_http_socket_macos_error( errno );

  int error = fd_http_socket_macos_configure_socket( fd );
  if( FD_UNLIKELY( error ) ) {
    (void)close( fd );
    return fd_http_socket_macos_error( error );
  }

  int reuse = 1;
  if( FD_UNLIKELY( setsockopt( fd, SOL_SOCKET, SO_REUSEADDR,
                               &reuse, (socklen_t)sizeof(reuse) )<0 ) ) {
    error = errno;
    (void)close( fd );
    return fd_http_socket_macos_error( error );
  }

  struct sockaddr_in addr;
  memset( &addr, 0, sizeof(addr) );
  addr.sin_family      = AF_INET;
  addr.sin_port        = htons( port );
  addr.sin_addr.s_addr = address;

  if( FD_UNLIKELY( bind( fd, (struct sockaddr *)&addr,
                         (socklen_t)sizeof(addr) )<0 ) ) {
    error = errno;
    (void)close( fd );
    return fd_http_socket_macos_error( error );
  }
  if( FD_UNLIKELY( listen( fd, (int)backlog )<0 ) ) {
    error = errno;
    (void)close( fd );
    return fd_http_socket_macos_error( error );
  }

  *out_socket = (fd_http_socket_t)fd;
  return fd_http_socket_macos_result( FD_HTTP_SOCKET_STATUS_OK, 0 );
}

static fd_http_socket_result_t
fd_http_socket_macos_accept( fd_http_socket_t   listener,
                 fd_http_socket_t * out_socket ) {
  if( FD_UNLIKELY( !out_socket ) ) return fd_http_socket_macos_error( EINVAL );
  *out_socket = FD_HTTP_SOCKET_INVALID;

  int listener_fd;
  if( FD_UNLIKELY( !fd_http_socket_macos_fd( listener, &listener_fd ) ) )
    return fd_http_socket_macos_error( EINVAL );

  int fd = accept( listener_fd, NULL, NULL );
  if( FD_UNLIKELY( fd<0 ) ) return fd_http_socket_macos_error( errno );

  int error = fd_http_socket_macos_configure_socket( fd );
  if( FD_UNLIKELY( error ) ) {
    (void)close( fd );
    return fd_http_socket_macos_error( error );
  }

  *out_socket = (fd_http_socket_t)fd;
  return fd_http_socket_macos_result( FD_HTTP_SOCKET_STATUS_OK, 0 );
}

static fd_http_socket_result_t
fd_http_socket_macos_poll( fd_http_socket_poll_entry_t * entries,
               ulong                         entry_cnt,
               int                           timeout_ms,
               void *                        scratch,
               ulong *                       out_ready_cnt ) {
  if( FD_UNLIKELY( !out_ready_cnt ) ) return fd_http_socket_macos_error( EINVAL );
  *out_ready_cnt = 0UL;

  ulong align = fd_http_socket_macos_poll_scratch_align();
  if( FD_UNLIKELY( (entry_cnt && (!entries || !scratch)) ||
                   entry_cnt>(ulong)(nfds_t)~(nfds_t)0 ||
                   (entry_cnt && ((ulong)scratch & (align-1UL))) ) )
    return fd_http_socket_macos_error( EINVAL );

  struct pollfd * native_entries = (struct pollfd *)scratch;
  for( ulong i=0UL; i<entry_cnt; i++ ) {
    uint requested = entries[ i ].requested_events;
    entries[ i ].returned_events = 0U;
    if( FD_UNLIKELY( requested & ~(FD_HTTP_SOCKET_EVENT_READ |
                                   FD_HTTP_SOCKET_EVENT_WRITE) ) )
      return fd_http_socket_macos_error( EINVAL );

    if( entries[ i ].socket==FD_HTTP_SOCKET_INVALID ) {
      native_entries[ i ].fd = -1;
    } else {
      if( FD_UNLIKELY( entries[ i ].socket>
                       (fd_http_socket_t)INT_MAX ) )
        return fd_http_socket_macos_error( EINVAL );
      native_entries[ i ].fd = (int)entries[ i ].socket;
    }
    native_entries[ i ].events = (short)(
        ((requested & FD_HTTP_SOCKET_EVENT_READ)  ? POLLIN  : 0) |
        ((requested & FD_HTTP_SOCKET_EVENT_WRITE) ? POLLOUT : 0) );
    native_entries[ i ].revents = 0;
  }

  int ready_cnt = poll( native_entries, (nfds_t)entry_cnt, timeout_ms );
  if( FD_UNLIKELY( ready_cnt<0 ) ) return fd_http_socket_macos_error( errno );

  for( ulong i=0UL; i<entry_cnt; i++ ) {
    short returned = native_entries[ i ].revents;
    uint events = 0U;
    if( returned & POLLIN  ) events |= FD_HTTP_SOCKET_EVENT_READ;
    if( returned & POLLOUT ) events |= FD_HTTP_SOCKET_EVENT_WRITE;
    if( returned & POLLERR ) events |= FD_HTTP_SOCKET_EVENT_ERROR;
    if( returned & POLLHUP ) events |= FD_HTTP_SOCKET_EVENT_HANGUP;
    if( returned & POLLNVAL) events |= FD_HTTP_SOCKET_EVENT_INVALID;
    entries[ i ].returned_events = events;
  }

  *out_ready_cnt = (ulong)ready_cnt;
  return fd_http_socket_macos_result( FD_HTTP_SOCKET_STATUS_OK, 0 );
}

static fd_http_socket_result_t
fd_http_socket_macos_receive( fd_http_socket_t socket,
                  void *           buf,
                  ulong            buf_sz,
                  ulong *          out_received_sz ) {
  if( FD_UNLIKELY( !out_received_sz || (!buf && buf_sz) ||
                   buf_sz>(ulong)SSIZE_MAX ) )
    return fd_http_socket_macos_error( EINVAL );
  *out_received_sz = 0UL;
  if( !buf_sz ) return fd_http_socket_macos_result( FD_HTTP_SOCKET_STATUS_OK, 0 );

  int fd;
  if( FD_UNLIKELY( !fd_http_socket_macos_fd( socket, &fd ) ) )
    return fd_http_socket_macos_error( EINVAL );

  ssize_t received_sz = recv( fd, buf, buf_sz, 0 );
  if( FD_UNLIKELY( received_sz<0 ) ) return fd_http_socket_macos_error( errno );
  if( FD_UNLIKELY( !received_sz ) )
    return fd_http_socket_macos_result( FD_HTTP_SOCKET_STATUS_PEER_CLOSED, 0 );

  *out_received_sz = (ulong)received_sz;
  return fd_http_socket_macos_result( FD_HTTP_SOCKET_STATUS_OK, 0 );
}

static fd_http_socket_result_t
fd_http_socket_macos_send( fd_http_socket_t socket,
               void const *     buf,
               ulong            buf_sz,
               ulong *          out_sent_sz ) {
  if( FD_UNLIKELY( !out_sent_sz || (!buf && buf_sz) ||
                   buf_sz>(ulong)SSIZE_MAX ) )
    return fd_http_socket_macos_error( EINVAL );
  *out_sent_sz = 0UL;
  if( !buf_sz ) return fd_http_socket_macos_result( FD_HTTP_SOCKET_STATUS_OK, 0 );

  int fd;
  if( FD_UNLIKELY( !fd_http_socket_macos_fd( socket, &fd ) ) )
    return fd_http_socket_macos_error( EINVAL );

  ssize_t sent_sz = send( fd, buf, buf_sz, 0 );
  if( FD_UNLIKELY( sent_sz<0 ) ) return fd_http_socket_macos_error( errno );
  if( FD_UNLIKELY( !sent_sz ) )
    return fd_http_socket_macos_result( FD_HTTP_SOCKET_STATUS_PEER_CLOSED, 0 );

  *out_sent_sz = (ulong)sent_sz;
  return fd_http_socket_macos_result( FD_HTTP_SOCKET_STATUS_OK, 0 );
}

static fd_http_socket_result_t
fd_http_socket_macos_sendv( fd_http_socket_t               socket,
                fd_http_socket_iovec_t const * iov,
                ulong                          iov_cnt,
                ulong *                        out_sent_sz ) {
  if( FD_UNLIKELY( !out_sent_sz || (!iov && iov_cnt) ||
                   iov_cnt>FD_HTTP_SOCKET_NATIVE_IOV_MAX ) )
    return fd_http_socket_macos_error( EINVAL );
  *out_sent_sz = 0UL;
  if( !iov_cnt ) return fd_http_socket_macos_result( FD_HTTP_SOCKET_STATUS_OK, 0 );

  int fd;
  if( FD_UNLIKELY( !fd_http_socket_macos_fd( socket, &fd ) ) )
    return fd_http_socket_macos_error( EINVAL );

  struct iovec native_iov[ FD_HTTP_SOCKET_NATIVE_IOV_MAX ];
  ulong total_sz = 0UL;
  for( ulong i=0UL; i<iov_cnt; i++ ) {
    if( FD_UNLIKELY( (!iov[ i ].base && iov[ i ].len) ||
                     iov[ i ].len>(ulong)SSIZE_MAX-total_sz ) )
      return fd_http_socket_macos_error( EINVAL );
    native_iov[ i ].iov_base = (void *)iov[ i ].base;
    native_iov[ i ].iov_len  = iov[ i ].len;
    total_sz += iov[ i ].len;
  }
  if( !total_sz ) return fd_http_socket_macos_result( FD_HTTP_SOCKET_STATUS_OK, 0 );

  struct msghdr msg;
  memset( &msg, 0, sizeof(msg) );
  msg.msg_iov    = native_iov;
  msg.msg_iovlen = (int)iov_cnt;

  ssize_t sent_sz = sendmsg( fd, &msg, 0 );
  if( FD_UNLIKELY( sent_sz<0 ) ) return fd_http_socket_macos_error( errno );
  if( FD_UNLIKELY( !sent_sz ) )
    return fd_http_socket_macos_result( FD_HTTP_SOCKET_STATUS_PEER_CLOSED, 0 );

  *out_sent_sz = (ulong)sent_sz;
  return fd_http_socket_macos_result( FD_HTTP_SOCKET_STATUS_OK, 0 );
}

static fd_http_socket_result_t
fd_http_socket_macos_close( fd_http_socket_t socket ) {
  int fd;
  if( FD_UNLIKELY( !fd_http_socket_macos_fd( socket, &fd ) ) )
    return fd_http_socket_macos_error( EINVAL );
  if( FD_UNLIKELY( close( fd )<0 ) ) return fd_http_socket_macos_error( errno );
  return fd_http_socket_macos_result( FD_HTTP_SOCKET_STATUS_OK, 0 );
}

static fd_http_socket_result_t
fd_http_socket_macos_local_port( fd_http_socket_t socket,
                     ushort *        out_port ) {
  if( FD_UNLIKELY( !out_port ) ) return fd_http_socket_macos_error( EINVAL );
  *out_port = 0U;

  int fd;
  if( FD_UNLIKELY( !fd_http_socket_macos_fd( socket, &fd ) ) )
    return fd_http_socket_macos_error( EINVAL );

  struct sockaddr_in addr;
  socklen_t addr_sz = (socklen_t)sizeof(addr);
  if( FD_UNLIKELY( getsockname( fd, fd_type_pun( (void *)&addr ),
                                &addr_sz )<0 ) )
    return fd_http_socket_macos_error( errno );
  if( FD_UNLIKELY( addr_sz<(socklen_t)sizeof(addr) ||
                   addr.sin_family!=AF_INET ) )
    return fd_http_socket_macos_error( EINVAL );

  *out_port = ntohs( addr.sin_port );
  return fd_http_socket_macos_result( FD_HTTP_SOCKET_STATUS_OK, 0 );
}

static fd_http_socket_transport_t const fd_http_socket_macos_transport = {
  .runtime_init          = fd_http_socket_macos_runtime_init,
  .runtime_fini          = fd_http_socket_macos_runtime_fini,
  .poll_scratch_align    = fd_http_socket_macos_poll_scratch_align,
  .poll_scratch_footprint= fd_http_socket_macos_poll_scratch_footprint,
  .listen                = fd_http_socket_macos_listen,
  .accept                = fd_http_socket_macos_accept,
  .poll                  = fd_http_socket_macos_poll,
  .receive               = fd_http_socket_macos_receive,
  .send                  = fd_http_socket_macos_send,
  .sendv                 = fd_http_socket_macos_sendv,
  .close                 = fd_http_socket_macos_close,
  .local_port            = fd_http_socket_macos_local_port,
};

fd_http_socket_transport_t const *
fd_http_socket_transport( void ) {
  return &fd_http_socket_macos_transport;
}

#endif /* FD_HAS_MACOS */
