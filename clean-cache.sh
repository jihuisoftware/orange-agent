#!/usr/bin/env bash
set -eu
set -o pipefail

dry_run=false
case "$#:${1-}" in
    0:) ;;
    1:--dry-run) dry_run=true ;;
    *) echo "用法: $0 [--dry-run]" >&2; exit 2 ;;
esac

unset CDPATH
cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")"

# Check every component, including the project and node_modules directories.
is_local_directory() {
    local path=$1
    [[ -d "$path" ]] || return 1
    while [[ "$path" == */* ]]; do
        [[ ! -L "$path" ]] || return 1
        path=${path%/*}
    done
    [[ ! -L "$path" ]]
}

clean_path() {
    printf '%s\n' "$1"
    if [[ "$dry_run" == false ]]; then
        rm -rf -- "$1"
    fi
}

clean_directory() {
    if is_local_directory "$1"; then
        clean_path "$1"
    fi
}

for app in apps/web/apps/web apps/admin/apps/admin; do
    clean_directory "$app/dist"
    clean_directory "$app/.cache"
    clean_directory "$app/node_modules/.vite"
done

for workspace in server apps/desktop; do
    clean_directory "$workspace/target"
    clean_directory "$workspace/.cache"
done

flutter=apps/desktop/apps/desktop
clean_directory "$flutter/.dart_tool"
clean_directory "$flutter/build"

backend=server/backends
if is_local_directory "$backend"; then
    clean_directory "$backend/build"
    clean_directory "$backend/dist"

    # Prune build outputs in preview too, so both modes list the same targets.
    find -P "$backend" \
        -type d \( -path "$backend/build" -o -path "$backend/dist" \
            -o -name .venv -o -name venv -o -name .git -o -name .local \
            -o -name vendor -o -name projects -o -name node_modules \
            -o -exec test -f '{}/pyvenv.cfg' \; \) -prune -o \
        -type d -name __pycache__ -prune -print0 -o \
        -type f -name '*.pyc' -print0 |
        while IFS= read -r -d '' path; do
            clean_path "$path"
        done
fi
