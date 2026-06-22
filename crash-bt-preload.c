/*
 * SPDX-License-Identifier: 0BSD
 *
 * crash-bt-preload.c — an LD_PRELOAD shim that prints a backtrace when a test
 * crashes with a fatal signal, then re-raises the signal so the process still
 * dies normally. Prototype for nextest-rs/nextest#3413.
 *
 * Unlike running under gdb, this costs nothing unless a crash actually happens:
 * the constructor installs handlers at load time, and the handler only runs on
 * SIGSEGV/SIGABRT/SIGBUS/SIGILL/SIGFPE.
 *
 * The handler is async-signal-safe: it uses backtrace() and
 * backtrace_symbols_fd() (which writes directly to the fd without malloc), and
 * only async-signal-safe libc calls. It runs on an alternate stack so that a
 * stack-overflow SIGSEGV can still be reported.
 *
 * Build:
 *   cc -shared -fPIC -O2 -g -rdynamic -o crash-bt-preload.so crash-bt-preload.c
 *
 * Fidelity note: backtrace_symbols_fd resolves dynamic symbols and offsets, not
 * file:line. Pipe the addresses through addr2line/rustfilt for source lines.
 */

#define _GNU_SOURCE
#include <errno.h>
#include <execinfo.h>
#include <signal.h>
#include <string.h>
#include <unistd.h>

#define MAX_FRAMES 128

/* SIGSTKSZ is not a compile-time constant on modern glibc, so use a fixed size
 * comfortably larger than the historical 8 KiB value. */
#define ALT_STACK_SIZE 65536

static const int FATAL_SIGNALS[] = {SIGSEGV, SIGABRT, SIGBUS, SIGILL, SIGFPE};
static const int NUM_FATAL = sizeof(FATAL_SIGNALS) / sizeof(FATAL_SIGNALS[0]);

/* Async-signal-safe write of a NUL-terminated string, handling partial writes
 * and EINTR. */
static void write_str(const char *s) {
    size_t len = strlen(s);
    size_t off = 0;
    while (off < len) {
        ssize_t w = write(STDERR_FILENO, s + off, len - off);
        if (w < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }
        off += (size_t)w;
    }
}

/* Async-signal-safe write of a small non-negative integer. */
static void write_int(int value) {
    char buf[16];
    int i = sizeof(buf);
    buf[--i] = '\0';
    if (value == 0) {
        buf[--i] = '0';
    } else {
        while (value > 0 && i > 0) {
            buf[--i] = (char)('0' + (value % 10));
            value /= 10;
        }
    }
    write_str(&buf[i]);
}

static void handler(int sig, siginfo_t *info, void *ucontext) {
    (void)info;
    (void)ucontext;

    void *frames[MAX_FRAMES];
    int n = backtrace(frames, MAX_FRAMES);

    write_str("\n==== crash-backtrace (preload): signal ");
    write_int(sig);
    write_str(" ====\n");
    backtrace_symbols_fd(frames, n, STDERR_FILENO);
    write_str("==== end crash-backtrace ====\n\n");

    /*
     * SA_RESETHAND has already restored the default disposition, so re-raising
     * terminates the process with the original signal. nextest then reports the
     * test as aborted with that signal, exactly as it does today.
     */
    raise(sig);
}

__attribute__((constructor)) static void install(void) {
    static char alt_stack[ALT_STACK_SIZE];
    stack_t ss;
    ss.ss_sp = alt_stack;
    ss.ss_size = sizeof(alt_stack);
    ss.ss_flags = 0;
    sigaltstack(&ss, NULL);

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = handler;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK | SA_RESETHAND;
    sigemptyset(&sa.sa_mask);

    for (int i = 0; i < NUM_FATAL; i++) {
        sigaction(FATAL_SIGNALS[i], &sa, NULL);
    }
}
