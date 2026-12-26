#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/.."
mkdir -p build
pixi run mojo precompile io_uring -o build/io_uring.mojoc
