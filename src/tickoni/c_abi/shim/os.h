#ifndef HEADER_tickoni_c_abi_shim_os_h
#define HEADER_tickoni_c_abi_shim_os_h

#include "../../../util/fd_util_base.h"

typedef enum {
  TK_PROCESS_REAP_RUNNING = 0,
  TK_PROCESS_REAP_EXITED,
  TK_PROCESS_REAP_SIGNALED,
  TK_PROCESS_REAP_STOPPED,
  TK_PROCESS_REAP_NO_CHILD,
  TK_PROCESS_REAP_FAILED
} tk_process_reap_kind_t;

typedef enum {
  TK_PROCESS_ERROR_NONE = 0,
  TK_PROCESS_ERROR_ACCESS_DENIED,
  TK_PROCESS_ERROR_INVALID_PROCESS,
  TK_PROCESS_ERROR_INVALID_ARGUMENT,
  TK_PROCESS_ERROR_RESOURCE_EXHAUSTED,
  TK_PROCESS_ERROR_UNSUPPORTED,
  TK_PROCESS_ERROR_SYSTEM
} tk_process_error_t;

typedef struct {
  uint kind;
  uint exit_code;
  uint signal;
  uint native_status;
  uint error;
  uint native_error;
} tk_process_reap_result_t;

typedef enum {
  TK_PROCESS_TERMINATION_NONE = 0,
  TK_PROCESS_TERMINATION_SIGNAL,
  TK_PROCESS_TERMINATION_EXIT_CODE
} tk_process_termination_kind_t;

typedef struct {
  uint accepted;
  uint action_kind;
  uint action_value;
  uint error;
  uint native_error;
} tk_process_terminate_result_t;

typedef struct {
  uint error;
  uint native_error;
} tk_process_control_result_t;

uint
tk_process_diagnostic_pid( ulong process_token );

void
tk_process_reap_nohang( ulong                      process_token,
                        tk_process_reap_result_t * out );

void
tk_process_force_terminate( ulong                           process_token,
                            tk_process_terminate_result_t * out );

/* What tk_process_reap_nohang reports for a child that called the C
   runtime's abort() with the default SIGABRT action (POSIX: killed by
   SIGABRT; Windows UCRT: fast-fail exit status). */

void
tk_process_abort_reap( tk_process_reap_result_t * out );

/* Freezes / thaws every thread of the child (POSIX SIGSTOP / SIGCONT,
   Windows NtSuspendProcess / NtResumeProcess).  Not an exit: the child
   stays alive and reapable. */

void
tk_process_suspend( ulong                          process_token,
                    tk_process_control_result_t *  out );

void
tk_process_resume( ulong                          process_token,
                   tk_process_control_result_t *  out );

void
tk_process_release( ulong process_token,
                    ulong thread_token );

long
tk_getenv_len( const char * name );

/* Calls visit once per variable in this process's environment, passing the
   "NAME=VALUE" entry (valid only during the call).  A nonzero return from
   visit stops the walk and is returned; otherwise returns 0.  Windows'
   hidden per-drive "=C:=..." entries are skipped. */

typedef int (* tk_environ_visit_fn)( char const * entry, void * ctx );

int
tk_environ_each( tk_environ_visit_fn visit,
                 void *              ctx );
int tk_unsetenv( char const * name );

/* A separate append descriptor for Tickoni's structured Zig log lines. */
int tk_log_open_append( char const * path );
int tk_log_write_line( int fd, void const * buf, size_t count );
int tk_log_close( int fd );
uint tk_log_process_id( void );

#if TK_PROCESS_TEST
void
tk_process_test_eintr_then_exit( uint exit_code );

uint
tk_process_test_native_call_count( void );

void
tk_process_test_force_failure( uint error,
                               uint native_error );
#endif

#endif /* HEADER_tickoni_c_abi_shim_os_h */
