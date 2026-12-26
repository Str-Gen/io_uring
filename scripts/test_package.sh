#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$root/tests/mojix/test_abi.mojo" "$root/tests/io_uring/test_positioned.mojo" \
    "$root/tests/io_uring/test_direct.mojo" \
    "$root/tests/io_uring/test_read_queue.mojo" \
    "$root/tests/io_uring/test_write.mojo" "$tmp/"
cd "$tmp"
for probe in test_abi test_positioned test_direct test_read_queue test_write; do
    mojo run -D ASSERT=all -I "$root/build" "$probe.mojo"
done
