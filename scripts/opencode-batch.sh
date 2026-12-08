#!/usr/bin/env bash
# Thin client for the OpenCode Console Batch API.
# https://opencode.ai/docs/console/api/batches/
#
# Fabricated batches cannot run an agent loop (no tool execution, no
# webhooks, one stateless request per item). This is the "harvest" half of a
# milk run: fan out cheap one-shot prompts, poll, read every result.
#
# Env:
#   OPENCODE_API_KEY   required (paid workspace key; free/Go models can't batch)
#   OPENCODE_BASE_URL  default https://opencode.ai (point at the mock for tests)
#   POLL_INTERVAL      seconds between polls (default 60)
#   POLL_TIMEOUT       seconds before `wait` gives up (default 1800)
#
# Usage:
#   opencode-batch.sh submit  --file batch.json     # -> batch id on stdout
#   opencode-batch.sh wait    <batch_id>            # -> final batch JSON on stdout
#   opencode-batch.sh get     <batch_id>
#   opencode-batch.sh results <batch_id>            # -> JSON array, all pages
#   opencode-batch.sh cancel  <batch_id>
#   opencode-batch.sh list    [--limit 20]
#
# Exit codes: 4 = wait timed out (batch still open; caller should resume),
#             5 = batch ended with status failed/cancelled/expired.

set -euo pipefail

BASE="${OPENCODE_BASE_URL:-https://opencode.ai}"
KEY="${OPENCODE_API_KEY:-}"
POLL_INTERVAL="${POLL_INTERVAL:-60}"
POLL_TIMEOUT="${POLL_TIMEOUT:-1800}"

HTTP_CODE=""
HTTP_BODY=""

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# call METHOD PATH [BODY_FILE] -> sets HTTP_CODE, HTTP_BODY
call() {
  local method=$1 path=$2 body=${3:-} tmp
  tmp="$(mktemp)"
  local args=(-sS -o "$tmp" -w '%{http_code}' -X "$method" "$BASE$path")
  [ -n "$KEY" ] && args+=(-H "Authorization: Bearer $KEY")
  if [ -n "$body" ]; then
    args+=(-H 'Content-Type: application/json' --data-binary "@$body")
  fi
  if ! HTTP_CODE="$(curl "${args[@]}")"; then
    rm -f "$tmp"
    die "request failed: $method $path"
  fi
  HTTP_BODY="$(cat "$tmp")"
  rm -f "$tmp"
}

api_error() {
  local body="$1"
  printf '%s' "$body" | jq -r '.error.message? // empty' 2>/dev/null || true
}

require_ok() {
  case "$HTTP_CODE" in
    2??) return 0 ;;
  esac
  local msg; msg="$(api_error "$HTTP_BODY")"
  die "HTTP $HTTP_CODE${msg:+: $msg}"
}

cmd_submit() {
  local file=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --file) file="${2:?--file needs a path}"; shift 2 ;;
      *) die "submit: unknown arg $1" ;;
    esac
  done
  [ -n "$file" ] || die "submit: --file is required"
  [ -f "$file" ] || die "submit: no such file: $file"

  # Refuse obvious mistakes before spending money: one model, one endpoint,
  # unique ids, and an explicit output cap on every request (the default
  # 8,192-token hold per request is how a "small" batch reserves a fortune).
  local endpoint model n
  endpoint="$(jq -r '.endpoint // empty' "$file")"
  model="$(jq -r '.model // empty' "$file")"
  n="$(jq -r '.requests | length' "$file")"
  [ -n "$endpoint" ] || die "submit: batch.json has no endpoint"
  [ -n "$model" ] || die "submit: batch.json has no model"
  [ "$n" -ge 1 ] && [ "$n" -le 50000 ] || die "submit: requests must be 1..50000 (got $n)"
  if [ "$(jq -r '.requests | map(.custom_id) | length - (unique | length)' "$file")" != "0" ]; then
    die "submit: duplicate custom_id in batch.json"
  fi
  if [ "$(jq -r '[.requests[] | select(.body.max_tokens == null and .body.max_output_tokens == null and .body.max_completion_tokens == null)] | length' "$file")" != "0" ]; then
    die "submit: every request needs an explicit output limit (max_tokens)"
  fi

  call POST /inference/v1/batches "$file"
  require_ok
  jq -r '.id' <<<"$HTTP_BODY"
}

cmd_get() {
  local id="${1:?batch id required}"
  call GET "/inference/v1/batches/$id"
  require_ok
  printf '%s\n' "$HTTP_BODY"
}

cmd_wait() {
  local id="${1:?batch id required}"
  local deadline=$(( $(date +%s) + POLL_TIMEOUT )) status
  while :; do
    call GET "/inference/v1/batches/$id"
    require_ok
    status="$(jq -r '.status' <<<"$HTTP_BODY")"
    case "$status" in
      completed)
        printf '%s\n' "$HTTP_BODY"; return 0 ;;
      failed|cancelled|expired)
        printf '%s\n' "$HTTP_BODY"; exit 5 ;;
    esac
    jq -r '"status=\(.status) completed=\(.request_counts.completed)/\(.request_counts.total) failed=\(.request_counts.failed)"' <<<"$HTTP_BODY" >&2
    if [ "$(date +%s)" -ge "$deadline" ]; then
      printf 'timeout: batch %s still %s after %ss; re-run with batch_id=%s\n' \
        "$id" "$status" "$POLL_TIMEOUT" "$id" >&2
      exit 4
    fi
    sleep "$POLL_INTERVAL"
  done
}

# All result pages as a single JSON array. The /results endpoint answers 409
# until the batch has ended, so a 409 here means "not ready" — same as an
# empty read, not an error.
cmd_results() {
  local id="${1:?batch id required}"
  local cursor="" pagefile has_more next limit=1000
  # Accumulate as JSONL then slurp: avoids growing a single argv for a 50k row batch.
  pagefile="$(mktemp)"
  while :; do
    local q="?limit=$limit"
    [ -n "$cursor" ] && q="$q&cursor=$cursor"
    call GET "/inference/v1/batches/$id/results$q"
    if [ "$HTTP_CODE" = 409 ]; then
      rm -f "$pagefile"; printf '[]\n'; return 0
    fi
    require_ok
    jq -c '.data[]' <<<"$HTTP_BODY" >>"$pagefile"
    has_more="$(jq -r '.has_more' <<<"$HTTP_BODY")"
    if [ "$has_more" != "true" ]; then break; fi
    next="$(jq -r '.next_cursor // empty' <<<"$HTTP_BODY")"
    [ -n "$next" ] || break
    cursor="$next"
  done
  jq -sc '.' <"$pagefile"
  rm -f "$pagefile"
}

cmd_cancel() {
  local id="${1:?batch id required}"
  call POST "/inference/v1/batches/$id/cancel"
  require_ok
  printf '%s\n' "$HTTP_BODY"
}

cmd_list() {
  local limit=20
  while [ $# -gt 0 ]; do
    case "$1" in
      --limit) limit="${2:?--limit needs a number}"; shift 2 ;;
      *) die "list: unknown arg $1" ;;
    esac
  done
  call GET "/inference/v1/batches?limit=$limit"
  require_ok
  printf '%s\n' "$HTTP_BODY"
}

main() {
  local cmd="${1:-}"; shift || true
  case "$cmd" in
    submit)  [ -n "$KEY" ] || die "OPENCODE_API_KEY is not set"; cmd_submit "$@" ;;
    wait)    [ -n "$KEY" ] || die "OPENCODE_API_KEY is not set"; cmd_wait "$@" ;;
    get)     [ -n "$KEY" ] || die "OPENCODE_API_KEY is not set"; cmd_get "$@" ;;
    results) [ -n "$KEY" ] || die "OPENCODE_API_KEY is not set"; cmd_results "$@" ;;
    cancel)  [ -n "$KEY" ] || die "OPENCODE_API_KEY is not set"; cmd_cancel "$@" ;;
    list)    [ -n "$KEY" ] || die "OPENCODE_API_KEY is not set"; cmd_list "$@" ;;
    *) die "usage: $(basename "$0") {submit|wait|get|results|cancel|list} ..." ;;
  esac
}

main "$@"
