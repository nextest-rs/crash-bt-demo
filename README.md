# crash-backtrace wrapper prototypes

Prototype nextest [run-wrappers](https://nexte.st/docs/configuration/wrapper-scripts/)
that capture a stacktrace when a test crashes with a fatal signal. They explore
[nextest-rs/nextest#3413](https://github.com/nextest-rs/nextest/discussions/3413):
"catch segfault and show stacktrace in result."

Today, when a test crashes (rather than panicking), nextest reports a single
line: `(test aborted with signal 11: SIGSEGV)`. These wrappers add a backtrace
pointing at the crashing source location, while preserving that signal report.

There are two prototypes here, exploring opposite ends of the cost/fidelity
trade-off:

| | `crash-backtrace.sh` (gdb) | `crash-backtrace-preload.sh` (LD_PRELOAD) |
|---|---|---|
| Mechanism | runs every test under `gdb --batch` | injects a tiny signal-handler `.so` |
| Per-test overhead | **~123 ms** (≈150× the raw test) | **~0.4 ms** (one extra `dlopen`) |
| Pays cost when | every test | only when a test crashes |
| Backtrace fidelity | function + `file:line` out of the box | function + `file:line` (wrapper runs `addr2line`) |
| Perturbs the test | yes (runs under `ptrace`) | no (native execution) |
| Needs | `gdb` | a C compiler once, to build the shim |

Measured on this machine (6.7 MB demo binary; real workspace binaries are far
larger, which makes gdb's symbol loading much worse):

```
raw (no wrapper)     0.80 ms
LD_PRELOAD shim      1.2  ms     (1.5× the raw test)
under gdb --batch  123    ms     (153× the raw test)
```

**Takeaway:** running every test under gdb is too heavyweight to be a default.
The preload approach pays essentially nothing until a crash actually happens,
and with `addr2line` post-processing reaches the same fidelity as gdb.

## Files

| File | Purpose |
|------|---------|
| `crash-backtrace.sh` | gdb wrapper: runs the test under `gdb --batch`, prints a backtrace on a fatal signal, re-raises the signal. |
| `crash-bt-preload.c` | LD_PRELOAD shim: installs async-signal-safe handlers that print a backtrace and re-raise. |
| `crash-backtrace-preload.sh` | preload wrapper: `exec`s the test with `LD_PRELOAD` set to the shim. |
| `.config/nextest.toml` | wires up both, on profiles `default` (preload), `gdb`, and `nowrap` (baseline). |
| `src/lib.rs`, `Cargo.toml` | demo tests: pass, fail normally, segfault, abort, deep-stack segfault. |

## Try it

```console
$ cargo build -p cargo-nextest          # from the nextest repo
$ cd crash-bt-demo
$ cc -shared -fPIC -O2 -g -rdynamic -o crash-bt-preload.so crash-bt-preload.c

# Low-overhead preload wrapper (default profile):
$ /path/to/nextest/target/debug/cargo-nextest nextest run --no-fail-fast

# High-fidelity gdb wrapper:
$ /path/to/nextest/target/debug/cargo-nextest nextest run --profile gdb --no-fail-fast

# Baseline, no wrapper:
$ /path/to/nextest/target/debug/cargo-nextest nextest run --profile nowrap --no-fail-fast
```

Both wrappers preserve nextest's report: crashing tests still show as
`aborted with signal N`, and ordinary pass/fail is untouched. The preload
wrapper now symbolizes automatically, producing output like:

```
==== crash-backtrace (preload): signal 11 ====
    #0  core::ptr::write_volatile at .../core/src/ptr/mod.rs:2182
    #1  crash_bt_demo::segfaults at src/lib.rs:18
    #2  crash_bt_demo::segfaults::{{closure}} at src/lib.rs:14
    ...
==== end crash-backtrace ====
```

## How each wrapper stays transparent

- **gdb wrapper.** gdb traps the crash signal; the wrapper reads the signal out
  of a result file and re-raises it on itself (`kill -s SEGV $$`), so nextest
  still sees `WIFSIGNALED`. It passes `SIGINT`/`SIGTERM`/`SIGTSTP`/`SIGCONT`
  through to the test so nextest's timeouts and Ctrl-C keep working. If gdb is
  missing, it `exec`s the test unchanged.
- **preload shim.** The handler prints a raw backtrace (`module(+offset)[addr]`),
  then re-raises with the default disposition (`SA_RESETHAND` + `raise`) so the
  test dies from the original signal. It runs on an alternate stack so
  stack-overflow crashes can still be reported.
- **preload wrapper symbolization.** Because the wrapper has to outlive the test
  to post-process its output, it no longer `exec`s: it captures the test's
  stderr, rewrites each `module(+offset)[addr]` frame into `function at
  file:line` with `addr2line`, drops the shim's own handler frame and the signal
  trampoline, and uses `addr-1` for return-address frames so call sites resolve
  correctly. It then re-raises the crash signal (`status - 128`) so nextest's
  report is unchanged.

## Limitations

- **gdb wrapper:** every test pays the gdb tax; runs under `ptrace`; a test that
  installs its own handler for these signals and recovers is misreported as
  crashed; gdb only (no lldb/WinDbg yet).
- **preload shim:** does not work for fully static (musl) binaries, since there
  is no dynamic linker to preload into; Linux + glibc only (macOS uses
  `DYLD_INSERT_LIBRARIES` with SIP caveats; Windows needs a vectored exception
  handler).
- **preload wrapper symbolization:** to post-process, the wrapper buffers the
  test's stderr and emits it after the test exits, so it does not stream live —
  fine for nextest's default capture mode, but it would defeat `--no-capture`.
  Frames that already carry a dynamic symbol (for example libc internals) have no
  module-relative offset, so they keep their symbol but get no source line. It
  spawns `addr2line` once per frame, which costs a few hundred ms per crash
  (batchable); non-crashing tests pay nothing. Signal detection relies on
  libtest's convention of exiting 0 or 101, so a status above 128 means a signal.

## How a real nextest feature would differ

These wrappers are the "scout it inline first" step. A first-class feature would
likely:

- Default to a **non-perturbing, pay-only-on-crash** mechanism: either the
  preload-style handler (symbolized in nextest with `addr2line`/`gimli`), or a
  **core dump captured post-mortem** (`setrlimit(RLIMIT_CORE)` in nextest's
  existing double-spawn child, then `gdb`/`lldb`/`coredumpctl` on the core). The
  core approach keeps gdb's fidelity at native speed but needs `core_pattern`
  cooperation, which a wrapper cannot control but nextest can guide.
- **Thread the backtrace into nextest's result model** as structured data, so it
  flows to the terminal, JUnit XML, and the libtest-json output, rather than
  living in captured stderr.
- Symbolize centrally so the per-test path stays async-signal-safe and cheap.

See the discussion thread for the full design comparison.

## License

Licensed under the [0BSD](LICENSE) license (BSD Zero Clause). Use it however you
like, with no conditions.
