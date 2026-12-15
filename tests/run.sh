#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."

build=$(mktemp -d)
trap 'rm -rf "$build"' EXIT
unset AUTO_SIDECAR_DEVICE

if grep -nE -e 'dispatch_(after|time|walltime|source_set_timer)|DISPATCH_SOURCE_TYPE_TIMER' \
             -e 'CFRunLoop(RunInMode|Timer)|NSTimer|NSDate|[sS]leep(For|Until)|performSelector:.*afterDelay:' \
             -e '(^|[^[:alnum:]_])(sleep|usleep|nanosleep|alarm|poll|select)\(' \
             -e '@"(show|--timeout|--last|--start|--end)"' auto-sidecar.m; then
    echo "The watcher must only react to live events" >&2
    exit 1
fi
echo "PASS no timers or historical log queries"

for test in watch log-reader disconnect; do
    xcrun clang -fobjc-arc -O2 -Wall -Werror -framework Foundation -framework AppKit -framework IOKit -framework CoreGraphics \
        "tests/$test.m" -o "$build/$test"
    if ! "$build/$test" 2>"$build/log"; then
        cat "$build/log" >&2
        exit 1
    fi
    echo "PASS $test"
done

if ! "$build/watch" wake 2>"$build/log"; then
    cat "$build/log" >&2
    exit 1
fi
echo "PASS wake recovery"

if ! AUTO_SIDECAR_DEVICE=A "$build/watch" 2>"$build/log"; then
    cat "$build/log" >&2
    exit 1
fi
echo "PASS named iPad"
/bin/zsh -f tests/install.sh
echo "PASS install and reinstall"
