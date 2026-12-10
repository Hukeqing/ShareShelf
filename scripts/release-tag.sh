#!/usr/bin/env bash
set -euo pipefail

# Read the merge commit message on stdin. An empty result means no release.
command_count=0
tag=
while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ ^[[:space:]]*/release([[:space:]]|$) ]]; then
        command_count=$((command_count + 1))
        if [[ "$line" =~ ^[[:space:]]*/release[[:space:]]+(v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*))[[:space:]]*$ ]]; then
            tag=${BASH_REMATCH[1]}
        else
            echo "Use a standalone /release vMAJOR.MINOR.PATCH command." >&2
            exit 1
        fi
    fi
done
if (( command_count > 1 )); then
    echo "Only one /release command is allowed per commit." >&2
    exit 1
fi
if [[ -n "$tag" ]]; then
    printf '%s\n' "$tag"
fi
