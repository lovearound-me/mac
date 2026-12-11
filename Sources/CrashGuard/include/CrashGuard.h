#ifndef CRASH_GUARD_H
#define CRASH_GUARD_H

/// The last line of defence: signal handlers for the signals a crash ends in
/// (SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE; Swift's fatalError and
/// a failed force-unwrap are SIGTRAP). In C, because a handler may only do
/// async-signal-safe work, and Swift can't promise that (retain/release, the
/// runtime's locks). The handler writes the reason and the raw return
/// addresses to the log's file descriptor and to the crash marker's, renames
/// the marker into place (`rename` is async-signal-safe), then lets the
/// signal kill the process as it would have, so macOS still writes its own
/// crash report. Nothing is allocated, formatted by libc or locked.
///
/// `pending` is opened (created, emptied) here and kept open; `marker` is the
/// name it gets once there was a crash. Both paths are copied.
void crash_guard_install(int log_fd, const char *pending, const char *marker);

/// The log file was rotated: write to this descriptor from now on.
void crash_guard_set_log_fd(int log_fd);

/// Adds text to the marker before a crash we see coming (an uncaught
/// Objective-C exception, just before it aborts). Not for a signal handler.
void crash_guard_note(const char *text);

/// The marker is put in place now (the exception path: the abort that
/// follows would do it too, but it may be caught by someone else first).
void crash_guard_commit(void);

#endif
