#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."

build=$(mktemp -d)
trap 'rm -rf "$build"' EXIT
unset AUTO_SIDECAR_DEVICE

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
