#!/usr/bin/env bash
# SPDX-License-Identifier: 0BSD
#
# crash-backtrace.sh — a nextest run-wrapper prototype for nextest-rs/nextest#3413.
#
# When a test crashes with a fatal signal (SIGSEGV, SIGABRT, SIGBUS, SIGILL,
# SIGFPE), this wrapper prints a stacktrace of the crashing thread (and, by
# default, all threads). It then re-raises the same signal on itself, so that
# nextest still reports the test as "aborted with signal N" exactly as it does
# today. Normal pass/fail exit codes are passed through unchanged.
#
# Strategy: run the test binary under gdb in batch mode. gdb traps the crash
# signal, we capture the backtrace, and the wrapper re-raises the signal. This
# needs no core-dump configuration, which is why it is convenient for a
# prototype. See README.md for the trade-offs versus a core-dump approach.
#
# Tunables (environment variables):
#   CRASH_BT_DEBUGGER     path to gdb (default: "gdb").
#   CRASH_BT_ALL_THREADS  set to "0" to show only the crashing thread.

set -u

debugger=${CRASH_BT_DEBUGGER:-gdb}

if [[ $# -eq 0 ]]; then
    echo "crash-backtrace: no test binary was provided" >&2
    exit 64 # EX_USAGE.
fi

# If gdb is unavailable, run the test unchanged so the suite still works.
if ! command -v "$debugger" >/dev/null 2>&1; then
    echo "crash-backtrace: '$debugger' not found; running the test without backtrace capture" >&2
    exec "$@"
fi

result_file=$(mktemp "${TMPDIR:-/tmp}/crash-bt-result.XXXXXX")
gdb_cmd_file=$(mktemp "${TMPDIR:-/tmp}/crash-bt-gdb.XXXXXX")
# Safety net for early-exit paths; the signal path cleans up explicitly below,
# since a trap on EXIT does not fire when the shell is killed by a signal.
trap 'rm -f "$result_file" "$gdb_cmd_file"' EXIT

cat >"$gdb_cmd_file" <<'GDB_SCRIPT'
set pagination off
set confirm off
set print inferior-events off
set print thread-events off
# Let nextest's own process control (timeouts, Ctrl-C) reach the test instead
# of being trapped by gdb.
handle SIGINT  nostop noprint pass
handle SIGTERM nostop noprint pass
handle SIGQUIT nostop noprint pass
handle SIGTSTP nostop noprint pass
handle SIGCONT nostop noprint pass
# Stop on genuine crash signals so we can capture a backtrace. nopass: we kill
# the inferior ourselves rather than redelivering the signal to it.
handle SIGSEGV stop print nopass
handle SIGABRT stop print nopass
handle SIGBUS  stop print nopass
handle SIGILL  stop print nopass
handle SIGFPE  stop print nopass
python
import gdb
import os

FATAL = {"SIGSEGV", "SIGABRT", "SIGBUS", "SIGILL", "SIGFPE"}
state = {"signal": None, "exit_code": None}
all_threads = os.environ.get("CRASH_BT_ALL_THREADS", "1") != "0"


def emit(text):
    gdb.write(text, gdb.STDERR)


def on_stop(event):
    if not isinstance(event, gdb.SignalEvent):
        return
    signal_name = event.stop_signal
    if signal_name not in FATAL or state["signal"] is not None:
        return
    state["signal"] = signal_name
    emit("\n==== crash-backtrace: test crashed with %s ====\n" % signal_name)
    try:
        emit("\n-- crashing thread --\n")
        emit(gdb.execute("backtrace", to_string=True))
        if all_threads:
            emit("\n-- all threads --\n")
            emit(gdb.execute("thread apply all backtrace", to_string=True))
    except gdb.error as exc:
        emit("crash-backtrace: failed to unwind the stack: %s\n" % exc)
    emit("==== end crash-backtrace ====\n\n")


def on_exit(event):
    state["exit_code"] = getattr(event, "exit_code", None)


gdb.events.stop.connect(on_stop)
gdb.events.exited.connect(on_exit)

try:
    gdb.execute("run")
except gdb.error as exc:
    emit("crash-backtrace: failed to start the test: %s\n" % exc)

result_path = os.environ.get("CRASH_BT_RESULT")
if result_path:
    with open(result_path, "w") as handle:
        if state["signal"] is not None:
            handle.write("signal:%s\n" % state["signal"])
        elif state["exit_code"] is not None:
            handle.write("exit:%d\n" % state["exit_code"])
        else:
            handle.write("unknown:\n")

try:
    gdb.execute("kill")
except gdb.error:
    pass
end
GDB_SCRIPT

CRASH_BT_RESULT="$result_file" \
    "$debugger" --batch --nx -q \
    --command="$gdb_cmd_file" \
    --args "$@"
gdb_status=$?

result=$(cat "$result_file" 2>/dev/null)
rm -f "$result_file" "$gdb_cmd_file"

case "$result" in
    signal:*)
        signal_name=${result#signal:}
        # Re-raise the crash signal on ourselves so nextest reports the test as
        # aborted with this signal. Disable core dumps first so the wrapper does
        # not itself dump core.
        ulimit -c 0 2>/dev/null || true
        kill -s "${signal_name#SIG}" "$$"
        # Fallback if the signal somehow did not terminate us.
        exit 134
        ;;
    exit:*)
        exit "${result#exit:}"
        ;;
    *)
        # gdb failed to produce a result, or the test was terminated some other
        # way (for example, nextest timed it out). Surface gdb's exit status.
        exit "$gdb_status"
        ;;
esac
