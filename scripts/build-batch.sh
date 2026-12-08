#!/usr/bin/env bash
# Build a batch.json from a list of items.
#
# Input (stdin or --items FILE): JSON array of {"id": "...", "text": "..."}.
# Output: a Batch API request body on stdout (one model, one endpoint, unique
# custom_ids, explicit output cap on every request so the pre-authorised hold
# stays small).
#
# Usage:
#   build-batch.sh --items items.json --model claude-haiku-5-5 \
#                  [--endpoint /v1/messages|/v1/chat/completions|/v1/responses] \
#                  [--max-tokens 1024] [--instructions-file prompt.md] \
#                  [--instructions "inline text"] > batch.json

set -euo pipefail

items_file=""
model=""
endpoint="/v1/messages"
max_tokens=1024
instructions=""

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --items) items_file="${2:?}"; shift 2 ;;
    --model) model="${2:?}"; shift 2 ;;
    --endpoint) endpoint="${2:?}"; shift 2 ;;
    --max-tokens) max_tokens="${2:?}"; shift 2 ;;
    --instructions-file) instructions="$(cat "${2:?}")"; shift 2 ;;
    --instructions) instructions="${2:?}"; shift 2 ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) die "unknown arg: $1" ;;
  esac
done

[ -n "$model" ] || die "--model is required"
case "$endpoint" in
  /v1/messages|/v1/chat/completions|/v1/responses) ;;
  *) die "unsupported endpoint: $endpoint (embeddings have no text to brief)" ;;
esac

items="$( [ -n "$items_file" ] && cat "$items_file" || cat )"
[ -n "$items" ] || die "no items on stdin or --items"
jq -e 'type == "array" and length > 0' >/dev/null <<<"$items" || die "items must be a non-empty JSON array"

jq -n \
  --arg model "$model" \
  --arg endpoint "$endpoint" \
  --arg instructions "$instructions" \
  --argjson max "$max_tokens" \
  --argjson items "$items" '
  def clipped: if length > 64 then .[0:64] else . end;
  def body($item):
    if $endpoint == "/v1/messages" then
      ({ max_tokens: $max,
         messages: [{ role: "user", content: $item.text }] })
      + (if $instructions == "" then {} else { system: $instructions } end)
    elif $endpoint == "/v1/chat/completions" then
      { max_tokens: $max,
        messages: (
          (if $instructions == "" then [] else [{ role: "system", content: $instructions }] end)
          + [{ role: "user", content: $item.text }]
        ) }
    else
      ({ max_output_tokens: $max, input: $item.text })
      + (if $instructions == "" then {} else { instructions: $instructions } end)
    end;
  {
    endpoint: $endpoint,
    model: $model,
    completion_window: "24h",
    requests: [ $items[] | { custom_id: (.id | tostring | clipped), body: body(.) } ]
  }'
