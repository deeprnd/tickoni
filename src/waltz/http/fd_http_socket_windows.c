#if FD_HAS_WINDOWS

#include "fd_http_socket.h"

#include <winsock2.h>
#include <windows.h>

#include <limits.h>
#include <stddef.h>
#include <string.h>

#define FD_HTTP_SOCKET_NATIVE_IOV_MAX (1024UL)

_Static_assert( sizeof(fd_http_socket_t)==8UL,
                "Windows socket handles require a 64-bit project ulong" );
_Static_assert( sizeof(fd_http_socket_t)>=sizeof(SOCKET),
                "fd_http_socket_t must hold SOCKET without narrowing" );

static volatile LONG fd_http_socket_windows_runtime_initialized;

static fd_http_socket_result_t
fd_http_socket_windows_result( fd_http_socket_status_t status,
                   uint                    native_error ) {
  fd_http_socket_result_t result = { status, native_error };
  return result;
}

static fd_http_socket_status_t
fd_http_socket_windows_status( uint error ) {
  if( error==(uint)WSAEWOULDBLOCK )
    return FD_HTTP_SOCKET_STATUS_WOULD_BLOCK;
  if( error==(uint)WSAEINTR )
    return FD_HTTP_SOCKET_STATUS_INTERRUPTED;
  if( error==(uint)WSAECONNRESET || error==(uint)WSAECONNABORTED ||
      error==(uint)WSAENETRESET || error==(uint)WSAETIMEDOUT )
    return FD_HTTP_SOCKET_STATUS_PEER_RESET;
  if( error==(uint)WSAENOTCONN || error==(uint)WSAESHUTDOWN ||
      error==(uint)WSAEDISCON )
    return FD_HTTP_SOCKET_STATUS_PEER_CLOSED;
  if( error==(uint)WSAEADDRINUSE )
    return FD_HTTP_SOCKET_STATUS_ADDRESS_IN_USE;
  if( error==(uint)WSAEMFILE || error==(uint)WSAENOBUFS ||
      error==(uint)WSA_NOT_ENOUGH_MEMORY ||
      error==(uint)ERROR_NOT_ENOUGH_MEMORY ||
      error==(uint)ERROR_NO_SYSTEM_RESOURCES ||
      error==(uint)ERROR_TOO_MANY_OPEN_FILES )
    return FD_HTTP_SOCKET_STATUS_RESOURCE_EXHAUSTED;
  if( error==(uint)WSAEACCES || error==(uint)ERROR_ACCESS_DENIED )
    return FD_HTTP_SOCKET_STATUS_ACCESS_DENIED;
  if( error==(uint)WSAEINVAL || error==(uint)WSAEFAULT ||
      error==(uint)WSAENOTSOCK || error==(uint)ERROR_INVALID_HANDLE ||
      error==(uint)ERROR_INVALID_PARAMETER )
    return FD_HTTP_SOCKET_STATUS_INVALID_ARGUMENT;
  return FD_HTTP_SOCKET_STATUS_SYSTEM_ERROR;
}

static fd_http_socket_result_t
fd_http_socket_windows_error( uint error ) {
  return fd_http_socket_windows_result( fd_http_socket_windows_status( error ), error );
}

static SOCKET
fd_http_socket_windows_socket( fd_http_socket_t socket ) {
  return (SOCKET)(UINT_PTR)socket;
}

static fd_http_socket_t
fd_http_socket_windows_handle( SOCKET socket ) {
  return (fd_http_socket_t)(UINT_PTR)socket;
}

static uint
fd_http_socket_windows_configure_socket( SOCKET socket ) {
  /* WSASocketW already requested WSA_FLAG_NO_HANDLE_INHERIT.  SOCKET is a
     Winsock resource, not a Win32 HANDLE for SetHandleInformation; the latter
     fails before the listener reaches bind/listen on Windows. */
  u_long nonblocking = 1UL;
  if( FD_UNLIKELY( ioctlsocket( socket, FIONBIO, &nonblocking )==
                   SOCKET_ERROR ) )
    return (uint)WSAGetLastError();
  return 0U;
}

static fd_http_socket_result_t
fd_http_socket_windows_runtime_init( void ) {
  if( InterlockedCompareExchange( &fd_http_socket_windows_runtime_initialized, 1L, 0L )==0L ) {
    WSADATA data;
    int error = WSAStartup( MAKEWORD( 2, 2 ), &data );
    if( FD_UNLIKELY( error ) ) {
      InterlockedExchange( &fd_http_socket_windows_runtime_initialized, 0L );
      return fd_http_socket_windows_error( (uint)error );
    }

    if( FD_UNLIKELY( LOBYTE( data.wVersion )!=2 ||
                     HIBYTE( data.wVersion )!=2 ) ) {
      InterlockedExchange( &fd_http_socket_windows_runtime_initialized, 0L );
      return fd_http_socket_windows_error( (uint)WSAVERNOTSUPPORTED );
    }
  }
  return fd_http_socket_windows_result( FD_HTTP_SOCKET_STATUS_OK, 0U );
}

static fd_http_socket_result_t
fd_http_socket_windows_runtime_fini( void ) {
  /* Winsock is process-global.  Keep the provider initialized until process
     exit so a port probe or another tile cannot tear it down underneath an
     active HTTP server. */
  return fd_http_socket_windows_result( FD_HTTP_SOCKET_STATUS_OK, 0U );
}

static ulong
fd_http_socket_windows_poll_scratch_align( void ) {
  return (ulong)_Alignof(WSAPOLLFD);
}

static ulong
fd_http_socket_windows_poll_scratch_footprint( ulong entry_cnt ) {
  if( FD_UNLIKELY( entry_cnt>
                   FD_HTTP_SOCKET_INVALID/(ulong)sizeof(WSAPOLLFD) ) )
    return FD_HTTP_SOCKET_INVALID;
  return entry_cnt*(ulong)sizeof(WSAPOLLFD);
}

static fd_http_socket_result_t
fd_http_socket_windows_listen( uint               address,
                   ushort             port,
                   ulong              backlog,
                   fd_http_socket_t * out_socket ) {
  if( FD_UNLIKELY( !out_socket || backlog>(ulong)INT_MAX ) )
    return fd_http_socket_windows_error( (uint)WSAEINVAL );
  *out_socket = FD_HTTP_SOCKET_INVALID;

  SOCKET listener_socket = socket( AF_INET, SOCK_STREAM, IPPROTO_TCP );
  if( FD_UNLIKELY( listener_socket==INVALID_SOCKET ) ) {
    return fd_http_socket_windows_error( (uint)WSAGetLastError() );
  }

  uint error = fd_http_socket_windows_configure_socket( listener_socket );
  if( FD_UNLIKELY( error ) ) {
    (void)closesocket( listener_socket );
    return fd_http_socket_windows_error( error );
  }

  BOOL exclusive = TRUE;
  if( FD_UNLIKELY( setsockopt( listener_socket, SOL_SOCKET,
                               SO_EXCLUSIVEADDRUSE,
                               (char const *)&exclusive,
                               (int)sizeof(exclusive) )==SOCKET_ERROR ) ) {
    error = (uint)WSAGetLastError();
    (void)closesocket( listener_socket );
    return fd_http_socket_windows_error( error );
  }

  struct sockaddr_in addr;
  memset( &addr, 0, sizeof(addr) );
  addr.sin_family      = AF_INET;
  addr.sin_port        = htons( port );
  addr.sin_addr.s_addr = address;

  if( FD_UNLIKELY( bind( listener_socket, (struct sockaddr const *)&addr,
                         (int)sizeof(addr) )==SOCKET_ERROR ) ) {
    error = (uint)WSAGetLastError();
    (void)closesocket( listener_socket );
    return fd_http_socket_windows_error( error );
  }
  if( FD_UNLIKELY( listen( listener_socket, (int)backlog )==SOCKET_ERROR ) ) {
    error = (uint)WSAGetLastError();
    (void)closesocket( listener_socket );
    return fd_http_socket_windows_error( error );
  }

  *out_socket = fd_http_socket_windows_handle( listener_socket );
  return fd_http_socket_windows_result( FD_HTTP_SOCKET_STATUS_OK, 0U );
}

static fd_http_socket_result_t
fd_http_socket_windows_accept( fd_http_socket_t   listener,
                   fd_http_socket_t * out_socket ) {
  if( FD_UNLIKELY( !out_socket ||
                   listener==FD_HTTP_SOCKET_INVALID ) )
    return fd_http_socket_windows_error( (uint)WSAEINVAL );
  *out_socket = FD_HTTP_SOCKET_INVALID;

  SOCKET socket = accept( fd_http_socket_windows_socket( listener ), NULL, NULL );
  if( FD_UNLIKELY( socket==INVALID_SOCKET ) )
    return fd_http_socket_windows_error( (uint)WSAGetLastError() );

  uint error = fd_http_socket_windows_configure_socket( socket );
  if( FD_UNLIKELY( error ) ) {
    (void)closesocket( socket );
    return fd_http_socket_windows_error( error );
  }

  *out_socket = fd_http_socket_windows_handle( socket );
  return fd_http_socket_windows_result( FD_HTTP_SOCKET_STATUS_OK, 0U );
}

static fd_http_socket_result_t
fd_http_socket_windows_poll( fd_http_socket_poll_entry_t * entries,
                 ulong                         entry_cnt,
                 int                           timeout_ms,
                 void *                        scratch,
                 ulong *                       out_ready_cnt ) {
  if( FD_UNLIKELY( !out_ready_cnt ) )
    return fd_http_socket_windows_error( (uint)WSAEINVAL );
  *out_ready_cnt = 0UL;

  ulong align = fd_http_socket_windows_poll_scratch_align();
  if( FD_UNLIKELY( (entry_cnt && (!entries || !scratch)) ||
                   entry_cnt>(ulong)ULONG_MAX ||
                   (entry_cnt && ((ulong)scratch & (align-1UL))) ) )
    return fd_http_socket_windows_error( (uint)WSAEINVAL );

  WSAPOLLFD * native_entries = (WSAPOLLFD *)scratch;
  ULONG native_cnt = 0UL;
  for( ulong i=0UL; i<entry_cnt; i++ ) {
    uint requested = entries[ i ].requested_events;
    entries[ i ].returned_events = 0U;
    if( FD_UNLIKELY( requested & ~(FD_HTTP_SOCKET_EVENT_READ |
                                   FD_HTTP_SOCKET_EVENT_WRITE) ) )
      return fd_http_socket_windows_error( (uint)WSAEINVAL );
    if( entries[ i ].socket==FD_HTTP_SOCKET_INVALID ) continue;

    native_entries[ native_cnt ].fd =
        fd_http_socket_windows_socket( entries[ i ].socket );
    native_entries[ native_cnt ].events = (SHORT)(
        ((requested & FD_HTTP_SOCKET_EVENT_READ)  ? POLLIN  : 0) |
        ((requested & FD_HTTP_SOCKET_EVENT_WRITE) ? POLLOUT : 0) );
    native_entries[ native_cnt ].revents = 0;
    native_cnt++;
  }

  if( FD_UNLIKELY( !native_cnt ) ) {
    if( timeout_ms<0 ) Sleep( INFINITE );
    else if( timeout_ms ) Sleep( (DWORD)timeout_ms );
    return fd_http_socket_windows_result( FD_HTTP_SOCKET_STATUS_OK, 0U );
  }

  int ready_cnt = WSAPoll( native_entries, native_cnt, timeout_ms );
  if( FD_UNLIKELY( ready_cnt==SOCKET_ERROR ) )
    return fd_http_socket_windows_error( (uint)WSAGetLastError() );

  ULONG native_idx = 0UL;
  for( ulong i=0UL; i<entry_cnt; i++ ) {
    if( entries[ i ].socket==FD_HTTP_SOCKET_INVALID ) continue;
    SHORT returned = native_entries[ native_idx++ ].revents;
    uint events = 0U;
    if( returned & POLLIN  ) events |= FD_HTTP_SOCKET_EVENT_READ;
    if( returned & POLLOUT ) events |= FD_HTTP_SOCKET_EVENT_WRITE;
    if( returned & POLLERR ) events |= FD_HTTP_SOCKET_EVENT_ERROR;
    if( returned & POLLHUP ) events |= FD_HTTP_SOCKET_EVENT_HANGUP;
    if( returned & POLLNVAL) events |= FD_HTTP_SOCKET_EVENT_INVALID;
    entries[ i ].returned_events = events;
  }

  *out_ready_cnt = (ulong)ready_cnt;
  return fd_http_socket_windows_result( FD_HTTP_SOCKET_STATUS_OK, 0U );
}

static fd_http_socket_result_t
fd_http_socket_windows_receive( fd_http_socket_t socket,
                    void *           buf,
                    ulong            buf_sz,
                    ulong *          out_received_sz ) {
  if( FD_UNLIKELY( !out_received_sz || (!buf && buf_sz) ||
                   buf_sz>(ulong)INT_MAX ||
                   socket==FD_HTTP_SOCKET_INVALID ) )
    return fd_http_socket_windows_error( (uint)WSAEINVAL );
  *out_received_sz = 0UL;
  if( !buf_sz ) return fd_http_socket_windows_result( FD_HTTP_SOCKET_STATUS_OK, 0U );

  int received_sz = recv( fd_http_socket_windows_socket( socket ), (char *)buf,
                          (int)buf_sz, 0 );
  if( FD_UNLIKELY( received_sz==SOCKET_ERROR ) )
    return fd_http_socket_windows_error( (uint)WSAGetLastError() );
  if( FD_UNLIKELY( !received_sz ) )
    return fd_http_socket_windows_result( FD_HTTP_SOCKET_STATUS_PEER_CLOSED, 0U );

  *out_received_sz = (ulong)received_sz;
  return fd_http_socket_windows_result( FD_HTTP_SOCKET_STATUS_OK, 0U );
}

static fd_http_socket_result_t
fd_http_socket_windows_send( fd_http_socket_t socket,
                 void const *     buf,
                 ulong            buf_sz,
                 ulong *          out_sent_sz ) {
  if( FD_UNLIKELY( !out_sent_sz || (!buf && buf_sz) ||
                   buf_sz>(ulong)ULONG_MAX ||
                   socket==FD_HTTP_SOCKET_INVALID ) )
    return fd_http_socket_windows_error( (uint)WSAEINVAL );
  *out_sent_sz = 0UL;
  if( !buf_sz ) return fd_http_socket_windows_result( FD_HTTP_SOCKET_STATUS_OK, 0U );

  WSABUF native_buf = {
    .len = (ULONG)buf_sz,
    .buf = (CHAR *)buf,
  };
  DWORD sent_sz = 0UL;
  if( FD_UNLIKELY( WSASend( fd_http_socket_windows_socket( socket ), &native_buf,
                            1UL, &sent_sz, 0UL, NULL, NULL )==
                   SOCKET_ERROR ) )
    return fd_http_socket_windows_error( (uint)WSAGetLastError() );
  if( FD_UNLIKELY( !sent_sz ) )
    return fd_http_socket_windows_result( FD_HTTP_SOCKET_STATUS_PEER_CLOSED, 0U );

  *out_sent_sz = (ulong)sent_sz;
  return fd_http_socket_windows_result( FD_HTTP_SOCKET_STATUS_OK, 0U );
}

static fd_http_socket_result_t
fd_http_socket_windows_sendv( fd_http_socket_t               socket,
                  fd_http_socket_iovec_t const * iov,
                  ulong                          iov_cnt,
                  ulong *                        out_sent_sz ) {
  if( FD_UNLIKELY( !out_sent_sz || (!iov && iov_cnt) ||
                   iov_cnt>FD_HTTP_SOCKET_NATIVE_IOV_MAX ||
                   socket==FD_HTTP_SOCKET_INVALID ) )
    return fd_http_socket_windows_error( (uint)WSAEINVAL );
  *out_sent_sz = 0UL;
  if( !iov_cnt ) return fd_http_socket_windows_result( FD_HTTP_SOCKET_STATUS_OK, 0U );

  WSABUF native_iov[ FD_HTTP_SOCKET_NATIVE_IOV_MAX ];
  int has_data = 0;
  for( ulong i=0UL; i<iov_cnt; i++ ) {
    if( FD_UNLIKELY( (!iov[ i ].base && iov[ i ].len) ||
                     iov[ i ].len>(ulong)ULONG_MAX ) )
      return fd_http_socket_windows_error( (uint)WSAEINVAL );
    native_iov[ i ].buf = (CHAR *)iov[ i ].base;
    native_iov[ i ].len = (ULONG)iov[ i ].len;
    has_data |= !!iov[ i ].len;
  }
  if( !has_data ) return fd_http_socket_windows_result( FD_HTTP_SOCKET_STATUS_OK, 0U );

  DWORD sent_sz = 0UL;
  if( FD_UNLIKELY( WSASend( fd_http_socket_windows_socket( socket ), native_iov,
                            (DWORD)iov_cnt, &sent_sz, 0UL, NULL, NULL )==
                   SOCKET_ERROR ) )
    return fd_http_socket_windows_error( (uint)WSAGetLastError() );
  if( FD_UNLIKELY( !sent_sz ) )
    return fd_http_socket_windows_result( FD_HTTP_SOCKET_STATUS_PEER_CLOSED, 0U );

  *out_sent_sz = (ulong)sent_sz;
  return fd_http_socket_windows_result( FD_HTTP_SOCKET_STATUS_OK, 0U );
}

static fd_http_socket_result_t
fd_http_socket_windows_close( fd_http_socket_t socket ) {
  if( FD_UNLIKELY( socket==FD_HTTP_SOCKET_INVALID ) )
    return fd_http_socket_windows_error( (uint)WSAEINVAL );
  if( FD_UNLIKELY( closesocket( fd_http_socket_windows_socket( socket ) )==
                   SOCKET_ERROR ) )
    return fd_http_socket_windows_error( (uint)WSAGetLastError() );
  return fd_http_socket_windows_result( FD_HTTP_SOCKET_STATUS_OK, 0U );
}

static fd_http_socket_result_t
fd_http_socket_windows_local_port( fd_http_socket_t socket,
                       ushort *        out_port ) {
  if( FD_UNLIKELY( !out_port || socket==FD_HTTP_SOCKET_INVALID ) )
    return fd_http_socket_windows_error( (uint)WSAEINVAL );
  *out_port = 0U;

  struct sockaddr_in addr;
  int addr_sz = (int)sizeof(addr);
  if( FD_UNLIKELY( getsockname( fd_http_socket_windows_socket( socket ),
                                fd_type_pun( (void *)&addr ),
                                &addr_sz )==SOCKET_ERROR ) )
    return fd_http_socket_windows_error( (uint)WSAGetLastError() );
  if( FD_UNLIKELY( addr_sz<(int)sizeof(addr) ||
                   addr.sin_family!=AF_INET ) )
    return fd_http_socket_windows_error( (uint)WSAEINVAL );

  *out_port = ntohs( addr.sin_port );
  return fd_http_socket_windows_result( FD_HTTP_SOCKET_STATUS_OK, 0U );
}

static fd_http_socket_transport_t const fd_http_socket_windows_transport = {
  .runtime_init          = fd_http_socket_windows_runtime_init,
  .runtime_fini          = fd_http_socket_windows_runtime_fini,
  .poll_scratch_align    = fd_http_socket_windows_poll_scratch_align,
  .poll_scratch_footprint= fd_http_socket_windows_poll_scratch_footprint,
  .listen                = fd_http_socket_windows_listen,
  .accept                = fd_http_socket_windows_accept,
  .poll                  = fd_http_socket_windows_poll,
  .receive               = fd_http_socket_windows_receive,
  .send                  = fd_http_socket_windows_send,
  .sendv                 = fd_http_socket_windows_sendv,
  .close                 = fd_http_socket_windows_close,
  .local_port            = fd_http_socket_windows_local_port,
};

fd_http_socket_transport_t const *
fd_http_socket_transport( void ) {
  return &fd_http_socket_windows_transport;
}

#endif /* FD_HAS_WINDOWS */
