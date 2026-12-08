#!/usr/bin/env bash
# Turn a finished batch into (a) a human brief and (b) a machine shortlist.
#
# Convention: the model is asked to start its answer with "SCORE: <0-3>".
# Rows are ranked by score (unscored rows last), and the brief shows only the
# top N by default so the milk-run agent upstream reads a page, not megabytes.
#
# Usage:
#   batch-brief.sh --batch batch.json --results results.json \
#                  [--top 10] [--title "..."] [--out brief.md] [--shortlist shortlist.json]
#
# results.json is the array printed by `opencode-batch.sh results <id>`
# (a failed item appears as {"custom_id": ..., "error": {...}}).

set -euo pipefail

batch=""; results=""; top=10; title="Batch harvest brief"; out=""; shortlist=""

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --batch) batch="${2:?}"; shift 2 ;;
    --results) results="${2:?}"; shift 2 ;;
    --top) top="${2:?}"; shift 2 ;;
    --title) title="${2:?}"; shift 2 ;;
    --out) out="${2:?}"; shift 2 ;;
    --shortlist) shortlist="${2:?}"; shift 2 ;;
    *) die "unknown arg: $1" ;;
  esac
done
[ -f "$batch" ] || die "--batch file not found"
[ -f "$results" ] || die "--results file not found"

jq -n \
  --slurpfile b "$batch" \
  --slurpfile r "$results" \
  --argjson top "$top" '
  def txt:
    (.response.choices[0].message.content)
    // ((.response.content // []) | map(.text // "") | join(""))
    // (.response.output_text)
    // (.response.output // [])
    // "";
  def norm:
    if type == "array" then map(tostring) | join("") else tostring end;
  def score:
    ([ (txt | norm) | scan("SCORE: *([0-9]+)") ] | first | first | tonumber?) // 0;
  def firstline:
    (txt | norm) as $t
    | ($t | split("\n") | map(select(test("\\S"))) | .[1] // ($t | split("\n") | first) // "")
    | gsub("^#+ *"; "") | .[0:200];
  ($r[0] | if type == "array" then . else [] end) as $rows
  | [ $rows[] | {
        id: .custom_id,
        status: (if .error then "failed" else "ok" end),
        error: (.error.message // null),
        error_code: (.error.code // null),
        score: score,
        preview: firstline
      } ]
  | sort_by(-.score, .id)
  | {
      model: $b[0].model,
      endpoint: $b[0].endpoint,
      requested: ($b[0].requests | length),
      returned: length,
      failed: (map(select(.status == "failed")) | length),
      top: .[0:$top]
    }'

if [ -n "$shortlist" ]; then
  jq -n --slurpfile b "$batch" --slurpfile r "$results" --argjson top "$top" '
    def txt: (.response.choices[0].message.content) // ((.response.content // []) | map(.text // "") | join("")) // (.response.output_text) // "";
    def score: ([ (txt | tostring) | scan("SCORE: *([0-9]+)") ] | first | first | tonumber?) // 0;
    ($r[0] // []) | map(select(.error == null) | {id: .custom_id, score: score})
    | sort_by(-.score, .id) | .[0:$top]
  ' > "$shortlist"
fi

if [ -n "$out" ]; then
  {
    printf '# %s\n\n' "$title"
    printf 'Model `%s`, endpoint `%s`. Requested %s, returned %s, %s failed.\n\n' \
      "$(jq -r '.model' "$batch")" "$(jq -r '.endpoint' "$batch")" \
      "$(jq -r '.requests | length' "$batch")" \
      "$(jq -r 'if type=="array" then length else 0 end' "$results")" \
      "$(jq -r '[.[] | select(.error != null)] | length' "$results" 2>/dev/null || echo 0)"
    printf '| # | score | item | preview |\n|--:|------:|------|---------|\n'
    jq -n --slurpfile b "$batch" --slurpfile r "$results" --argjson top "$top" '
      def txt: (.response.choices[0].message.content) // ((.response.content // []) | map(.text // "") | join("")) // (.response.output_text) // "";
      def score: ([ (txt | tostring) | scan("SCORE: *([0-9]+)") ] | first | first | tonumber?) // 0;
      def preview:
        (txt | tostring) | split("\n") | map(select(test("\\S"))) | .[1:] | join(" ")
        | gsub("[|]"; "\\|") | .[0:160];
      ($r[0] // []) | map(select(.error == null) | {id: .custom_id, s: score, p: preview})
      | sort_by(-.s, .id) | .[0:$top]
      | to_entries[] | "| \(.key + 1) | \(.value.s) | `\(.value.id)` | \(.value.p) |"
    ' -r
    printf '\n## Failures\n\n'
    jq -r '
      def e: if .error then "\(.custom_id) — \(.error.code // "error"): \(.error.message // "")" else empty end;
      ([.[] | e] | if length == 0 then "- none" else .[] end)
    ' "$results"
  } > "$out"
fi
