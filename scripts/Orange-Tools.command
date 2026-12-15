#!/bin/bash
set -eu
umask 077
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/bin:/bin"
here="$(cd "$(dirname "$0")" && pwd -P)"
exec python3.12 -I "$here/orange-tools.py" --port 43148
