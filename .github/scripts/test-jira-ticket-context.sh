#!/usr/bin/env bash
# Unit tests for jira-ticket-context.sh and jira-ticket-context.jq.
#
# Run: .github/scripts/test-jira-ticket-context.sh
#
# The shell options below match the ones GitHub Actions applies to a `shell: bash` step
# (`bash --noprofile --norc -eo pipefail`). The oversized-description test only reproduces the
# original failure under `pipefail`, so running these tests without it proves nothing.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$SCRIPT_DIR/jira-ticket-context.sh"
FIXTURES="$SCRIPT_DIR/fixtures"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0

ok()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL %s\n     %s\n' "$1" "$2"; }

# Runs the script over a fixture and echoes the path to a JSON file of the emitted outputs,
# so assertions read the values exactly as the workflow's later steps would.
run_fixture() {
  local fixture="$1" out="$TMP/out.$$.$RANDOM" rc=0
  : > "$out"
  # The exit status is returned rather than discarded. A command substitution inside an `if`
  # suppresses `set -e`, so without this the parser below would run on the partial output of a
  # script that had already died and the caller would read a pass.
  GITHUB_OUTPUT="$out" "$SCRIPT" "$fixture" || rc=$?
  [[ "$rc" -eq 0 ]] || return "$rc"
  python3 - "$out" <<'PY'
import json, re, sys
text = open(sys.argv[1], encoding="utf-8").read().split("\n")
res, i = {}, 0
while i < len(text):
    line = text[i]
    m = re.match(r"^([a-z_]+)<<(\S+)$", line)
    if m:
        key, delim = m.groups()
        body = []
        i += 1
        while i < len(text) and text[i] != delim:
            body.append(text[i]); i += 1
        res[key] = "\n".join(body)
    elif "=" in line:
        k, _, v = line.partition("=")
        res[k] = v
    i += 1
print(json.dumps(res))
PY
}

field() { jq -r --arg k "$2" '.[$k] // ""' <<< "$1"; }

assert_contains() {
  if grep -qF -- "$2" <<< "$1"; then ok "$3"; else bad "$3" "expected to contain: $2"; fi
}
assert_lacks() {
  if grep -qF -- "$2" <<< "$1"; then bad "$3" "expected NOT to contain: $2"; else ok "$3"; fi
}
assert_eq() {
  if [[ "$1" == "$2" ]]; then ok "$3"; else bad "$3" "got '$1', want '$2'"; fi
}

echo "AC1 — oversized description does not fail the step under pipefail"
# Sized past the 64KB pipe capacity, where the original `jq | head -c` failed every time.
# Below that capacity it failed only intermittently, so a smaller fixture would pass against
# the unfixed code and prove nothing.
python3 - "$TMP/huge.json" <<'PY'
import json, sys
para = {"type": "paragraph", "content": [{"type": "text", "text": "padding text. " * 12}]}
doc = {"type": "doc", "content": [para] * 1000}
json.dump({"fields": {"summary": "Huge", "description": doc}}, open(sys.argv[1], "w"))
PY
HUGE_CHARS="$(jq -r '[.fields.description.content[].content[].text] | join("") | length' "$TMP/huge.json")"
if [[ "$HUGE_CHARS" -lt 150000 ]]; then
  bad "AC1 fixture is at least 150KB" "fixture is only $HUGE_CHARS characters"
else
  ok "AC1 fixture is at least 150KB ($HUGE_CHARS characters)"
fi
if OUTPUT="$(run_fixture "$TMP/huge.json")"; then
  ok "AC1 script exits 0 on a ${HUGE_CHARS}-character description"
  assert_eq "$(field "$OUTPUT" description_truncated)" "true" "AC1 oversized description is marked truncated"
else
  bad "AC1 script exits 0 on an oversized description" "script exited non-zero"
fi

echo
echo "AC2 — the conversion keeps heading levels, table rows and media placeholders"
OUTPUT="$(run_fixture "$FIXTURES/ac-real-heading.json")"
DESC="$(field "$OUTPUT" description)"
assert_contains "$DESC" "### Acceptance Criteria" "AC2 real heading keeps its level"
assert_contains "$DESC" "#### Non-banded example" "AC2 sub-heading keeps its deeper level"
assert_contains "$DESC" "| AC1 | No flag | No change |" "AC2 table row keeps its cell boundaries"
assert_contains "$DESC" "[image: bands-table.png]" "AC2 image leaves a placeholder"

OUTPUT="$(run_fixture "$FIXTURES/table-empty-cells.json")"
assert_contains "$(field "$OUTPUT" acceptance_criteria)" "| AC1 |  | Must pass |" \
  "AC2 empty cell keeps its column position"

OUTPUT="$(run_fixture "$FIXTURES/media-and-links.json")"
ACS="$(field "$OUTPUT" acceptance_criteria)"
assert_contains "$ACS" "[image: rate-grid.png]" "AC2 image inside the criteria leaves a placeholder"
assert_contains "$ACS" "[link: https://example.invalid/browse/ABC-1]" "AC2 link card leaves a placeholder"

echo
echo "AC3 — the criteria field comes from the full text, not the shortened description"
OUTPUT="$(run_fixture "$FIXTURES/ac-bold-heading.json")"
ACS="$(field "$OUTPUT" acceptance_criteria)"
assert_eq "$(field "$OUTPUT" description_truncated)" "true" "AC3 fixture description is long enough to be cut"
assert_lacks "$(field "$OUTPUT" description)" "B: First group:" "AC3 criteria fall outside the shortened description"
assert_contains "$ACS" "B: First group:" "AC3 criteria field still holds them"

echo
echo "AC4 — heading spellings, section end, and no guessing"
OUTPUT="$(run_fixture "$FIXTURES/ac-lowercase-h2.json")"
ACS="$(field "$OUTPUT" acceptance_criteria)"
assert_contains "$ACS" "The job completes without manual intervention." "AC4 lower-case wording is found"
assert_lacks "$ACS" "Not a criterion." "AC4 stops at the next same-level heading"

OUTPUT="$(run_fixture "$FIXTURES/ac-singular-numbered.json")"
ACS="$(field "$OUTPUT" acceptance_criteria)"
assert_contains "$ACS" "The nightly run reports its own duration." "AC4 singular numbered wording is found"
assert_lacks "$ACS" "Not a criterion." "AC4 stops at a bold heading in the stop list"

OUTPUT="$(run_fixture "$FIXTURES/ac-none.json")"
assert_eq "$(field "$OUTPUT" acceptance_criteria)" "" "AC4 no heading gives an empty field"
assert_lacks "$(field "$OUTPUT" acceptance_criteria)" "AC1" "AC4 an AC1 token in the body is not treated as a list"

OUTPUT="$(run_fixture "$FIXTURES/no-description.json")"
assert_eq "$(field "$OUTPUT" description)" "No description" "AC4 a ticket with no description still produces output"
assert_eq "$(field "$OUTPUT" acceptance_criteria)" "" "AC4 a ticket with no description has no criteria"

echo
echo "AC5 — section boundaries on the two real ticket shapes"
OUTPUT="$(run_fixture "$FIXTURES/ac-bold-heading.json")"
ACS="$(field "$OUTPUT" acceptance_criteria)"
assert_contains "$ACS" "B: First group:" "AC5 bold-heading shape keeps the first sub-group"
assert_contains "$ACS" "C: Second group:" "AC5 bold-heading shape keeps the second sub-group"
assert_contains "$ACS" "| Create a record | Status 0 for the new record |" "AC5 bold-heading shape keeps the tables"
assert_lacks "$ACS" "Additional Information" "AC5 bold-heading shape stops at Additional Information"
assert_lacks "$ACS" "must not be extracted" "AC5 bold-heading shape drops the trailing notes"

OUTPUT="$(run_fixture "$FIXTURES/ac-plain-heading.json")"
ACS="$(field "$OUTPUT" acceptance_criteria)"
assert_contains "$ACS" "A failing visual check no longer blocks" "AC5 plain-heading shape finds the criteria"
assert_lacks "$ACS" "Out of scope" "AC5 plain-heading shape stops at Out of scope"
assert_lacks "$ACS" "baseline images" "AC5 plain-heading shape drops what follows"

echo
echo "AC6 — limits are by character, marked, and never split a character"
# Multi-byte throughout: a byte-wise cut lands mid-character and produces invalid UTF-8.
python3 - "$TMP/utf8.json" <<'PY'
import json, sys
doc = {"type": "doc", "content": [{"type": "paragraph",
       "content": [{"type": "text", "text": "—" * 3000}]}]}
json.dump({"fields": {"summary": "UTF-8", "description": doc}}, open(sys.argv[1], "w"))
PY
OUTPUT="$(DESC_LIMIT=1000 run_fixture "$TMP/utf8.json")"
DESC="$(field "$OUTPUT" description)"
assert_contains "$DESC" "…[truncated]" "AC6 a shortened value is marked"
if python3 -c 'import sys; sys.stdin.buffer.read().decode("utf-8")' <<< "$DESC" 2>/dev/null; then
  ok "AC6 shortening leaves valid UTF-8"
else
  bad "AC6 shortening leaves valid UTF-8" "the value does not decode as UTF-8"
fi
CHARS="$(python3 -c 'import sys; print(len(sys.stdin.read().split("\n\n…[truncated]")[0]))' <<< "$DESC")"
if [[ "$CHARS" -eq 1000 ]]; then
  ok "AC6 the limit counts characters, not bytes (kept $CHARS of 3000)"
else
  bad "AC6 the limit counts characters, not bytes" "kept $CHARS characters, want 1000"
fi

OUTPUT="$(AC_LIMIT=100 run_fixture "$FIXTURES/ac-bold-heading.json")"
assert_eq "$(field "$OUTPUT" acs_truncated)" "true" "AC6 an over-long criteria section is marked truncated"
assert_contains "$(field "$OUTPUT" acceptance_criteria)" "…[truncated]" "AC6 the criteria field carries the marker"

echo
echo "Malformed input is reported, not silently empty"
set +e
GITHUB_OUTPUT="$TMP/bad.out" "$SCRIPT" "$FIXTURES/malformed.json" 2>/dev/null
RC=$?
set -e
assert_eq "$RC" "2" "malformed JSON exits 2"

echo
printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
