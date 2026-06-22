#!/usr/bin/env bash
# SPDX-License-Identifier: 0BSD
#
# crash-backtrace-preload.sh — near-zero-overhead nextest run-wrapper that
# injects crash-bt-preload.so via LD_PRELOAD, then symbolizes the resulting
# backtrace with addr2line so crashes show function names and source lines.
#
# Non-crashing tests run at native speed; the only cost is loading a small .so.
# When a test crashes, the shim prints a raw backtrace (module + offset) to the
# test's stderr; this wrapper rewrites those frames into "function at file:line"
# using addr2line, then re-raises the signal so nextest still reports the abort.
#
# Build the shim first:
#   cc -shared -fPIC -O2 -g -rdynamic -o crash-bt-preload.so crash-bt-preload.c
#
# Tunables:
#   CRASH_BT_PRELOAD    path to crash-bt-preload.so (default: alongside this script).
#   CRASH_BT_ADDR2LINE  addr2line binary to use (default: addr2line).

set -u

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
preload=${CRASH_BT_PRELOAD:-$script_dir/crash-bt-preload.so}
addr2line=${CRASH_BT_ADDR2LINE:-addr2line}

if [[ $# -eq 0 ]]; then
    echo "crash-backtrace-preload: no test binary was provided" >&2
    exit 64 # EX_USAGE.
fi

# Without the shim, run the test unchanged so the suite still works.
if [[ ! -e "$preload" ]]; then
    echo "crash-backtrace-preload: shim '$preload' not found; running without backtrace capture" >&2
    exec "$@"
fi

if [[ -n "${LD_PRELOAD:-}" ]]; then
    export LD_PRELOAD="$preload:$LD_PRELOAD"
else
    export LD_PRELOAD="$preload"
fi

# Without addr2line, run with the shim but leave backtraces unsymbolized. exec
# keeps native semantics: the test dies from its own signal and nextest reports
# it directly, with no need to re-raise.
if ! command -v "$addr2line" >/dev/null 2>&1; then
    exec "$@"
fi

# Rewrite "module(+0xoffset)[0xaddr]" frames within a crash-backtrace block into
# "function at file:line". All other lines pass through unchanged.
symbolize() {
    # off_re matches frames of the form "module(+0xoffset)[0xaddr]" (no dynamic
    # symbol), which is what addr2line can turn into a source line. addr_re just
    # recognizes any backtrace frame line by its trailing "[0xaddr]".
    local off_re='^(.+)\(\+0x([0-9a-fA-F]+)\)\[0x[0-9a-fA-F]+\]$'
    local addr_re='\[0x[0-9a-fA-F]+\]$'
    local preload_base=${preload##*/}
    local line module module_base off lookup frame=0 in_block=0 resolved j
    while IFS= read -r line; do
        case $line in
            *"crash-backtrace (preload): signal"*)
                in_block=1
                frame=0
                printf '%s\n' "$line"
                continue
                ;;
            *"end crash-backtrace"*)
                in_block=0
                printf '%s\n' "$line"
                continue
                ;;
        esac

        # Outside a crash block, or not a frame line: pass through unchanged.
        if [[ $in_block != 1 || ! $line =~ $addr_re ]]; then
            printf '%s\n' "$line"
            continue
        fi

        if [[ $line =~ $off_re ]]; then
            module=${BASH_REMATCH[1]}
            module_base=${module##*/}
            off=0x${BASH_REMATCH[2]}
            # Drop the shim's own handler frame; it is always at the top.
            if [[ $module_base == "$preload_base" ]]; then
                continue
            fi
            # backtrace() records return addresses, which point just past the
            # call. Look up addr-1 for every frame except the innermost (the
            # faulting instruction), so the source line is the call site.
            if ((frame == 0)); then
                lookup=$off
            else
                lookup=$(printf '0x%x' $((off - 1)))
            fi
            mapfile -t resolved < <("$addr2line" -fpiC -e "$module" "$lookup" 2>/dev/null)
            # Drop the kernel signal-return trampoline that sits below the handler.
            if [[ ${#resolved[@]} -gt 0 && ${resolved[0]} == __restore_rt* ]]; then
                continue
            fi
            if [[ ${#resolved[@]} -gt 0 && ${resolved[0]} != *'??'* ]]; then
                printf '    #%-2d %s\n' "$frame" "${resolved[0]}"
                for ((j = 1; j < ${#resolved[@]}; j++)); do
                    printf '            %s\n' "${resolved[j]}"
                done
            else
                printf '    #%-2d %s\n' "$frame" "$line"
            fi
        else
            # A frame with a resolved dynamic symbol but no module-relative
            # offset; addr2line cannot add a source line, so show it as-is.
            printf '    #%-2d %s\n' "$frame" "$line"
        fi
        frame=$((frame + 1))
    done
}

err_file=$(mktemp "${TMPDIR:-/tmp}/crash-bt-stderr.XXXXXX")
trap 'rm -f "$err_file"' EXIT

# Capture the test's stderr so we can symbolize it; stdout streams through live.
"$@" 2>"$err_file"
status=$?

symbolize <"$err_file" >&2

rm -f "$err_file"
trap - EXIT

# libtest exits 0 (pass) or 101 (fail); a status above 128 therefore means the
# test was killed by a signal (status - 128). Re-raise it so nextest reports the
# abort exactly as it does without the wrapper.
if ((status > 128)); then
    sig=$((status - 128))
    ulimit -c 0 2>/dev/null || true
    kill -"$sig" "$$"
    exit "$status" # Fallback if the signal did not terminate us.
fi

exit "$status"
