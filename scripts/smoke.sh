#!/usr/bin/env bash
# End-to-end smoke of the batch-harvest path.
#
#   scripts/smoke.sh            # offline against the mock (no key, no spend)
#   REAL=1 scripts/smoke.sh     # against opencode.ai (needs OPENCODE_API_KEY)
#
# Mock mode checks: submit -> poll -> paged results -> ranked brief, failure
# rows, both spend guards, the >timeout resume path, and that every shell block
# in the reusable workflow parses.

set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/.." && pwd)"
work="$(mktemp -d)"
port="${PORT:-8787}"
pids=()

cleanup() {
  for p in "${pids[@]:-}"; do
    [ -n "$p" ] && { kill "$p" 2>/dev/null; wait "$p" 2>/dev/null; } || true
  done
  rm -rf "$work"
}
trap cleanup EXIT

pass() { printf '  ok   %s\n' "$*"; }
fail() { printf '  FAIL %s\n' "$*" >&2; exit 1; }
step() { printf '%s\n' "$*"; }

start_mock() { # port, env...
  local p=$1; shift
  env "$@" python3 "$here/mock-opencode.py" --port "$p" >"$work/mock-$p.log" 2>&1 &
  pids+=("$!")
  for _ in $(seq 1 80); do
    [ "$(curl -s -o /dev/null -m 2 -w '%{http_code}' "http://127.0.0.1:$p/inference/v1/batches" \
        -H 'Authorization: Bearer healthcheck' || true)" != "000" ] && return 0
    sleep 0.1
  done
  fail "mock on $p did not start (see $work/mock-$p.log)"
}

LIVE=0
[ "${REAL:-0}" = "1" ] && LIVE=1

step "0. static checks"
for f in "$here"/*.sh; do bash -n "$f" || fail "bash -n $f"; done
python3 -m py_compile "$here/mock-opencode.py" || fail "mock does not compile"
ruby -ryaml -e '
  wf = YAML.load_file(ARGV[0])
  blocks = []
  wf["jobs"].each_value { |j| j["steps"].each { |s| blocks << (s["run"] || s["with"]&.fetch("script", nil)) } }
  blocks.compact.each_with_index { |b, i| File.write(ARGV[1] + "/#{i}.sh", b) }
  puts blocks.compact.length
' "$repo/.github/workflows/batch-harvest.yml" "$work" >"$work/nblocks" || fail "workflow yaml invalid"
for f in "$work"/*.sh; do bash -n "$f" || fail "bash -n in workflow step: $(basename "$f")"; done
pass "scripts parse, workflow yaml valid, $(cat "$work/nblocks") shell blocks parse"

step "1. build items + batch"
"$here/build-items.sh" --source files --limit 5 --glob '\.md$' >"$work/files-items.json" 2>/dev/null \
  || (cd "$repo" && "$here/build-items.sh" --source files --limit 5 --glob '\.md$' >"$work/files-items.json")
jq -e 'length > 0' "$work/files-items.json" >/dev/null || fail "build-items produced nothing"
jq -e 'all(.[]; (.id | length) >= 1 and (.id | length) <= 64)' "$work/files-items.json" >/dev/null || fail "custom_id length"
jq -e '[.[].id] | length == (unique | length)' "$work/files-items.json" >/dev/null || fail "custom_ids not unique"
pass "build-items produced $(jq 'length' "$work/files-items.json") candidates"

cat >"$work/items.json" <<'JSON'
[
  {"id": "triage-1", "text": "src/a.ts: TODO: rename this variable"},
  {"id": "triage-2", "text": "src/b.ts: TODO: add a doc comment"},
  {"id": "triage-3", "text": "src/c.ts: NOTE: unrelated, large refactor"},
  {"id": "bad-item", "text": "src/d.ts: something the provider refuses"}
]
JSON

"$here/build-batch.sh" \
  --items "$work/items.json" --model claude-haiku-5-5 --max-tokens 256 \
  --instructions "Score how suitable this TODO is for one small milk-run PR. Start with SCORE: <0-3>." \
  >"$work/batch.json"
jq -e '.requests | length == 4' "$work/batch.json" >/dev/null || fail "4 requests built"
jq -e '[.requests[].body.max_tokens] | unique == [256]' "$work/batch.json" >/dev/null || fail "output cap on every request"
jq -e '.requests[0].body.system | test("SCORE")' "$work/batch.json" >/dev/null || fail "instructions not attached"
pass "batch.json: 4 requests, output cap, instructions attached"

step "2. spend guards (no network)"
jq '.requests[1].custom_id = .requests[0].custom_id' "$work/batch.json" >"$work/dup.json"
"$here/opencode-batch.sh" submit --file "$work/dup.json" >/dev/null 2>&1 && fail "duplicate custom_id accepted"
pass "duplicate custom_id rejected before submit"

jq 'del(.requests[].body.max_tokens)' "$work/batch.json" >"$work/nocap.json"
"$here/opencode-batch.sh" submit --file "$work/nocap.json" >/dev/null 2>&1 && fail "missing output cap accepted"
pass "missing output cap rejected (no 8,192-token surprise hold)"

if [ "$LIVE" = "0" ]; then
  export OPENCODE_BASE_URL="http://127.0.0.1:$port"
  export OPENCODE_API_KEY="test-key"
  export POLL_INTERVAL=0
  export POLL_TIMEOUT=30
  start_mock "$port" MOCK_PAGE_SIZE=2 MOCK_POLLS_UNTIL_DONE=2 MOCK_FAIL_IDS=bad-item
else
  export OPENCODE_BASE_URL="${OPENCODE_BASE_URL:-https://opencode.ai}"
  [ -n "${OPENCODE_API_KEY:-}" ] || fail "REAL=1 needs OPENCODE_API_KEY"
  export POLL_INTERVAL="${POLL_INTERVAL:-60}"
  export POLL_TIMEOUT="${POLL_TIMEOUT:-1800}"
  step "   LIVE against $OPENCODE_BASE_URL"
fi

step "3. submit"
id="$("$here/opencode-batch.sh" submit --file "$work/batch.json")"
[ -n "$id" ] || fail "no batch id"
pass "batch $id"

step "4. wait"
"$here/opencode-batch.sh" wait "$id" >"$work/final.json"
jq -e '.status == "completed"' "$work/final.json" >/dev/null || fail "batch did not complete"
pass "completed, $(jq -r '.request_counts.total' "$work/final.json") requests"

step "5. results (paged)"
"$here/opencode-batch.sh" results "$id" >"$work/results.json"
jq -e 'length == 4' "$work/results.json" >/dev/null || fail "expected 4 rows across pages"
jq -e '[.[].custom_id] | sort == ["bad-item","triage-1","triage-2","triage-3"]' "$work/results.json" >/dev/null \
  || fail "custom_id set mismatch"
pass "4 rows fetched"

step "6. brief + shortlist"
"$here/batch-brief.sh" --batch "$work/batch.json" --results "$work/results.json" \
  --top 3 --title "Smoke brief" --out "$work/brief.md" --shortlist "$work/shortlist.json" >/dev/null
jq -e '.[0].id == "triage-1" and .[0].score == 3' "$work/shortlist.json" >/dev/null \
  || fail "shortlist not ranked by score: $(cat "$work/shortlist.json")"
jq -e '[.[].id] | index("bad-item") == null' "$work/shortlist.json" >/dev/null || fail "failed row leaked into shortlist"
grep -q 'bad-item' "$work/brief.md" || fail "failure not listed in brief"
grep -q 'SCORE' "$work/brief.md" && fail "raw SCORE lines should not leak into the brief table"
pass "ranked, failures excluded from selection and listed separately"

step "7. idempotent wait"
"$here/opencode-batch.sh" wait "$id" >/dev/null || fail "wait on an ended batch should still print it"
pass "safe to resume"

if [ "$LIVE" = "0" ]; then
  step "8. long batch is resumable (timeout -> exit 4)"
  start_mock 8788 MOCK_POLLS_UNTIL_DONE=9999
  slow="$(OPENCODE_BASE_URL="http://127.0.0.1:8788" "$here/opencode-batch.sh" submit --file "$work/batch.json")"
  set +e
  POLL_TIMEOUT=1 POLL_INTERVAL=0 OPENCODE_BASE_URL="http://127.0.0.1:8788" \
    "$here/opencode-batch.sh" wait "$slow" >/dev/null 2>"$work/timeout.err"
  code=$?
  set -e
  [ "$code" -eq 4 ] || fail "expected exit 4 on timeout, got $code"
  grep -q 're-run with batch_id' "$work/timeout.err" || fail "timeout message does not say how to resume"
  pass "times out with a resume hint instead of hanging or resubmitting"

  step "9. cancelled batch is distinct from success"
  start_mock 8789 MOCK_POLLS_UNTIL_DONE=1 MOCK_STATUS=cancelled
  dying="$(OPENCODE_BASE_URL="http://127.0.0.1:8789" "$here/opencode-batch.sh" submit --file "$work/batch.json")"
  set +e
  OPENCODE_BASE_URL="http://127.0.0.1:8789" POLL_INTERVAL=0 \
    "$here/opencode-batch.sh" wait "$dying" >"$work/cancelled.json" 2>/dev/null
  code=$?
  set -e
  [ "$code" -eq 5 ] || fail "expected exit 5 for cancelled batch, got $code"
  jq -e '.status == "cancelled"' "$work/cancelled.json" >/dev/null || fail "cancelled payload missing"
  pass "cancelled/expired/failed end with exit 5, not a silent empty brief"
fi

step ""
step "brief preview:"
sed -n '1,14p' "$work/brief.md" | sed 's/^/    /'
step ""
step "smoke: PASS"
