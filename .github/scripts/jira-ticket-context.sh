#!/usr/bin/env bash
# Turns a JIRA REST v3 issue response into the step outputs the PR review harness pre-loads.
#
# Reads the issue JSON from a file argument, or from stdin when given "-", and appends
# key=value pairs to $GITHUB_OUTPUT (stdout when that is unset, which is how the tests read
# it). Multi-line values use a random delimiter so ticket text cannot close its own block.
#
# Usage: jira-ticket-context.sh <issue.json|->
# Env:   DESC_LIMIT (default 4000), AC_LIMIT (default 8000) — character counts, not bytes.
#
# Exits 2 when the input is not parseable JSON, so the caller can warn and carry on with an
# unpopulated ticket context rather than failing the review job.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
JQ_PROGRAM="$SCRIPT_DIR/jira-ticket-context.jq"

DESC_LIMIT="${DESC_LIMIT:-4000}"
AC_LIMIT="${AC_LIMIT:-8000}"

if [[ $# -ne 1 ]]; then
  echo "Usage: $0 <issue.json|->" >&2
  exit 1
fi

INPUT="$1"
OUT="${GITHUB_OUTPUT:-/dev/stdout}"

if [[ "$INPUT" == "-" ]]; then
  INPUT="$(mktemp)"
  trap 'rm -f "$INPUT"' EXIT
  cat > "$INPUT"
fi

# Parsed once into a single object. Every field below is read from this, so a ticket is never
# converted twice and the acceptance-criteria extract always sees the full description rather
# than the copy that has already been shortened.
if ! FIELDS="$(jq -c --argjson desc_limit "$DESC_LIMIT" --argjson ac_limit "$AC_LIMIT" \
                  -f "$JQ_PROGRAM" "$INPUT" 2>/dev/null)"; then
  echo "Could not parse the JIRA response as JSON" >&2
  exit 2
fi

emit_single() {
  printf '%s=%s\n' "$1" "$(jq -r --arg k "$1" '.[$k] | tostring | gsub("[\r\n]"; " ")' <<< "$FIELDS")"
}

emit_block() {
  local delim
  delim="$(uuidgen)"
  {
    printf '%s<<%s\n' "$1" "$delim"
    # A ticket containing the delimiter would end the block early; a fresh uuid per field
    # makes that unreachable, and dropping any line equal to it makes it impossible.
    jq -r --arg k "$1" '.[$k]' <<< "$FIELDS" | grep -vxF "$delim" || true
    printf '%s\n' "$delim"
  } >> "$OUT"
}

{
  emit_single summary
  emit_single status
  emit_single issue_type
  emit_single priority
  emit_single labels
  emit_single description_truncated
  emit_single acs_truncated
} >> "$OUT"

emit_block description
emit_block acceptance_criteria
