#!/usr/bin/env sh
set -eu
task=${1:?usage: loombox-history.sh <task>}
events=$(python3 "$(dirname "$0")/../cli/loombox.py" path "$task")
git diff -- "$events"