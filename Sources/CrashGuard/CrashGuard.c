#include "CrashGuard.h"

#include <execinfo.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static volatile int g_log_fd = -1;
static int g_marker_fd = -1;
static char g_pending[PATH_MAX];
static char g_marker[PATH_MAX];
static volatile sig_atomic_t g_handling = 0;
static volatile sig_atomic_t g_committed = 0;

static const int kSignals[] = { SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE };
#define SIGNAL_COUNT (sizeof(kSignals) / sizeof(kSignals[0]))

/* A stack of its own, so a stack overflow (SIGSEGV on the guard page) can
   still run the handler. Only for the thread that installs it: the main one. */
static char g_alt_stack[64 * 1024];

static size_t length(const char *s) {
    size_t n = 0;
    while (s[n]) n++;
    return n;
}

static void put(int fd, const char *s, size_t n) {
    if (fd < 0) return;
    while (n > 0) {
        ssize_t w = write(fd, s, n);
        if (w <= 0) return;
        s += w;
        n -= (size_t)w;
    }
}

static void both(const char *s, size_t n) {
    put(g_log_fd, s, n);
    put(g_marker_fd, s, n);
}

static void both_str(const char *s) { both(s, length(s)); }

/* Unsigned number in base 10 or 16 into buf (not terminated); returns the length. */
static size_t number(char *buf, uintptr_t value, int base) {
    char tmp[32];
    size_t n = 0;
    do {
        unsigned digit = (unsigned)(value % (uintptr_t)base);
        tmp[n++] = (char)(digit < 10 ? '0' + digit : 'a' + digit - 10);
        value /= (uintptr_t)base;
    } while (value && n < sizeof(tmp));
    for (size_t i = 0; i < n; i++) buf[i] = tmp[n - 1 - i];
    return n;
}

static void both_number(uintptr_t value, int base) {
    char buf[40];
    size_t n = 0;
    if (base == 16) { buf[n++] = '0'; buf[n++] = 'x'; }
    n += number(buf + n, value, base);
    both(buf, n);
}

static const char *name_of(int sig) {
    switch (sig) {
    case SIGABRT: return "SIGABRT";
    case SIGSEGV: return "SIGSEGV";
    case SIGBUS: return "SIGBUS";
    case SIGILL: return "SIGILL";
    case SIGTRAP: return "SIGTRAP";
    case SIGFPE: return "SIGFPE";
    default: return "signal";
    }
}

static const char *meaning_of(int sig) {
    switch (sig) {
    case SIGABRT: return "abort (an uncaught exception or a failed check)";
    case SIGSEGV: return "bad memory access";
    case SIGBUS: return "bad memory access (bus error)";
    case SIGILL: return "illegal instruction";
    case SIGTRAP: return "trap (a Swift runtime error: fatalError, force unwrap, out of range)";
    case SIGFPE: return "arithmetic error";
    default: return "";
    }
}

static void handler(int sig, siginfo_t *info, void *context) {
    (void)context;
    if (g_handling) {
        /* A second fault inside the handler: give up at once. */
        signal(sig, SIG_DFL);
        raise(sig);
        return;
    }
    g_handling = 1;

    /* Epoch seconds: localtime() isn't safe here; the log's own lines around
       this one carry the local time. */
    struct timespec now;
    clock_gettime(CLOCK_REALTIME, &now);

    both_str("FATAL ");
    both_str(name_of(sig));
    both_str(" (");
    both_number((uintptr_t)sig, 10);
    both_str("): ");
    both_str(meaning_of(sig));
    if (info && (sig == SIGSEGV || sig == SIGBUS)) {
        both_str(", address ");
        both_number((uintptr_t)info->si_addr, 16);
    }
    both_str("; pid ");
    both_number((uintptr_t)getpid(), 10);
    both_str(", epoch ");
    both_number((uintptr_t)now.tv_sec, 10);
    both_str("\n");

    /* backtrace() walks frame pointers into a buffer of ours: no malloc on
       Darwin. The addresses are symbolicated from macOS's own crash report,
       which the report includes, or by hand with the image base logged at start. */
    void *frames[64];
    int count = backtrace(frames, 64);
    both_str("backtrace:");
    for (int i = 0; i < count; i++) {
        both_str(" ");
        both_number((uintptr_t)frames[i], 16);
    }
    both_str("\n");

    if (g_marker_fd >= 0) fsync(g_marker_fd);
    if (!g_committed && g_pending[0] && g_marker[0]) {
        rename(g_pending, g_marker);
        g_committed = 1;
    }

    /* Die of the same signal, the way it would have without us: macOS writes
       its crash report and the exit status stays honest. */
    signal(sig, SIG_DFL);
    raise(sig);
}

static void copy_path(char *to, const char *from) {
    size_t n = from ? length(from) : 0;
    if (n >= PATH_MAX) n = 0;
    memcpy(to, from ? from : "", n);
    to[n] = 0;
}

void crash_guard_install(int log_fd, const char *pending, const char *marker) {
    g_log_fd = log_fd;
    copy_path(g_pending, pending);
    copy_path(g_marker, marker);
    if (g_pending[0]) {
        g_marker_fd = open(g_pending, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND | O_CLOEXEC, 0600);
    }

    /* Warm up backtrace(): its first call may load what it needs. */
    void *warm[4];
    backtrace(warm, 4);

    stack_t alt;
    alt.ss_sp = g_alt_stack;
    alt.ss_size = sizeof(g_alt_stack);
    alt.ss_flags = 0;
    sigaltstack(&alt, NULL);

    struct sigaction action;
    memset(&action, 0, sizeof(action));
    action.sa_sigaction = handler;
    action.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&action.sa_mask);
    for (size_t i = 0; i < SIGNAL_COUNT; i++) {
        sigaction(kSignals[i], &action, NULL);
    }
}

void crash_guard_set_log_fd(int log_fd) {
    g_log_fd = log_fd;
}

void crash_guard_note(const char *text) {
    if (!text) return;
    put(g_marker_fd, text, length(text));
}

void crash_guard_commit(void) {
    if (g_marker_fd >= 0) fsync(g_marker_fd);
    if (!g_committed && g_pending[0] && g_marker[0]) {
        rename(g_pending, g_marker);
        g_committed = 1;
    }
}
