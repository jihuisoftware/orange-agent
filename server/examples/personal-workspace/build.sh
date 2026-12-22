#!/bin/bash
set -eu
: "${ZIG_BIN:?select a pinned Zig 0.14.1 installation}"
[[ "$("$ZIG_BIN" version)" = 0.14.1 ]]
[[ $# = 1 && ! -e "$1" && ! -L "$1" ]]
here=$(cd "$(dirname "$0")" && pwd -P)
"$ZIG_BIN" cc -target wasm32-freestanding -Os -fno-builtin -nostdlib -Wl,--no-entry -Wl,--export-memory -Wl,--strip-all -o "$1" "$here/summary.c"
