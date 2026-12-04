#!/usr/bin/env bash
# A node's .env after an upgrade (installer stage 6): every value it has is
# kept; keys the new release's template adds are appended (@NODE@, @HOST@
# filled in). Prints the keys it added.
#
#   env_merge.sh <lab.env.template> <.env> <node> <host>
set -euo pipefail
tpl=$1 env=$2 node=$3 host=$4
sed -e "s/@NODE@/$node/" -e "s/@HOST@/$host/" "$tpl" | while IFS= read -r line; do
    [[ $line =~ ^([A-Za-z_][A-Za-z0-9_]*)= ]] || continue
    k=${BASH_REMATCH[1]}
    grep -q "^$k=" "$env" || { printf '%s\n' "$line" >> "$env"; echo "$k"; }
done
