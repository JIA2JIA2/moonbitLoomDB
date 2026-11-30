#!/usr/bin/env sh
set -eu
root=${LOOMBOX_ROOT:-.loombox}
exec python3 "$(dirname "$0")/../cli/loombox.py" --root "$root" check --all