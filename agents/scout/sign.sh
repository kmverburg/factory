#!/usr/bin/env bash
# Usage: sign.sh < array-of-objects-with-.key > array-with-.signature
# Adds a stable `logsig-…` signature (hash of the whole .key) to each object, like group.sh does for errors.
# A key can hold line breaks, so each item is hashed on its own, never line by line.
set -eo pipefail
items=$(cat)
sigs=$(jq -c '.[]' <<<"$items" | while IFS= read -r item; do
  jq -j '.key' <<<"$item" | sha256sum | cut -c1-12
done | jq -R . | jq -s .)
jq --argjson s "$sigs" 'to_entries | map(.value + {signature: ("logsig-" + $s[.key])})' <<<"$items" # small: one 12-char hash per finding
