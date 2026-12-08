#!/usr/bin/env bash
# Build the item list for a batch: JSON array of {"id", "text"} on stdout.
#
# Sources:
#   files   one item per tracked file matching --glob (default: source-ish files)
#   issues  one item per open issue (needs an authenticated gh in the caller repo)
#   json    pass through a pre-built items file (for bespoke candidates)
#
# custom_id is limited to 64 chars, so ids are "<index>-<basename>" and the
# full path/issue is the first line of the item text (which the brief echoes).

set -euo pipefail

source_kind="files"
glob='\.(ts|tsx|js|jsx|py|go|rb|rs|java|kt|md)$'
limit=25
max_bytes=4000
items_file=""

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --source) source_kind="${2:?}"; shift 2 ;;
    --glob) glob="${2:?}"; shift 2 ;;
    --limit) limit="${2:?}"; shift 2 ;;
    --max-bytes) max_bytes="${2:?}"; shift 2 ;;
    --items) items_file="${2:?}"; shift 2 ;;
    -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
    *) die "unknown arg: $1" ;;
  esac
done

case "$source_kind" in
  json)
    [ -n "$items_file" ] || die "--source json needs --items"
    jq -e 'type == "array"' "$items_file" >/dev/null || die "items must be a JSON array"
    jq -c '[.[] | {id: (.id | tostring | .[0:64]), text: (.text | tostring)}]' "$items_file"
    ;;
  files)
    tmp="$(mktemp)"; trap 'rm -f "$tmp"' EXIT
    i=0
    while IFS= read -r path; do
      [ -f "$path" ] || continue
      i=$((i + 1))
      text="$(head -c "$max_bytes" "$path")"
      jq -nc \
        --arg id "$(printf '%03d' "$i")-$(basename "$path")" \
        --arg path "$path" --arg text "$text" \
        '{id: ($id[0:64]), text: ("FILE: " + $path + "\n```\n" + $text + "\n```")}' >>"$tmp"
    done < <(git ls-files | grep -E "$glob" | head -n "$limit")
    jq -sc '.' "$tmp"
    ;;
  issues)
    command -v gh >/dev/null || die "--source issues needs gh"
    gh issue list --state open --limit "$limit" --json number,title,body |
      jq -c --argjson max "$max_bytes" '
        [ .[] | {
            id: ("issue-" + (.number | tostring)),
            text: ("ISSUE #" + (.number | tostring) + ": " + .title + "\n\n" + ((.body // "")[0:$max]))
          } ]'
    ;;
  *) die "unknown --source: $source_kind (files|issues|json)" ;;
esac
