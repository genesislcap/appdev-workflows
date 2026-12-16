# Converts a JIRA REST v3 issue into the plain-text fields the PR review harness pre-loads.
#
# Emits one JSON object: {summary, status, issue_type, priority, labels, description,
# acceptance_criteria, description_truncated, acs_truncated}.
#
# Expects $desc_limit and $ac_limit (character counts).
#
# Three things this file exists to get right:
#
# 1. Truncation happens here, on a string, not by piping into `head -c`. `head` closes the
#    pipe as soon as it has its bytes, so jq fails on EPIPE and, under the runner's
#    `bash -eo pipefail`, fails the whole step. Slicing a string also cuts on character
#    boundaries, where `head -c` can split a multi-byte character and emit invalid UTF-8.
#
# 2. The flatten keeps the structure the acceptance criteria live in: headings carry their
#    level, table rows keep their cell boundaries, and images and link cards leave a
#    placeholder. Dropping any of those hands the reviewer criteria it cannot read, with no
#    way to tell that something is missing.
#
# 3. Tickets mark up an "Acceptance Criteria" heading three different ways: a real heading
#    node, a bold paragraph, and a plain paragraph. So the end of the section is found by
#    keyword, not by formatting: a bold paragraph *inside* the section is formatted
#    identically to the bold paragraph that ends it.

def truncation_marker: "\n\n…[truncated]";

# A paragraph acts as a heading when every one of its text runs is bold. Ticket authors use
# this in place of a real heading node more often than they use the heading node itself.
def is_bold_para:
  .type == "paragraph"
  and ([.content[]? | select(.type == "text")] | length) > 0
  and all(.content[]? | select(.type == "text"); ([(.marks // [])[].type] | index("strong")) != null);

def cell_text:
  [(.content // [])[] | [.. | objects | select(.type == "text") | .text // ""] | join("")]
  | join(" ") | gsub("\n"; " ");

def adf2text:
  if type == "array" then map(adf2text) | join("")
  elif type == "object" then
    if .type == "text" then (.text // "")
    elif .type == "hardBreak" then "\n"

    # Heading level is what lets the extract tell a section from its own sub-sections.
    elif .type == "heading" then
      (("#" * ((.attrs.level // 1) | if . < 1 then 1 elif . > 6 then 6 else . end)) + " "
       + ((.content // []) | adf2text) + "\n")

    # Kept distinct from a real heading: the extract must not treat it as a level.
    elif is_bold_para then ("**" + ((.content // []) | adf2text) + "**\n")

    elif .type == "listItem" then "- " + ((.content // []) | adf2text)

    # One line per row with pipes, so a cell stays attached to its column. Rows containing
    # empty cells keep their empty positions; without the pipes those rows silently shift.
    elif .type == "tableRow" then ("| " + ([(.content // [])[] | cell_text] | join(" | ")) + " |\n")
    elif .type == "table" then (((.content // []) | adf2text) + "\n")

    # A criterion resting on an image or a linked ticket cannot be verified, but the reviewer
    # can only say so if it can see that something was there.
    elif (.type == "media" or .type == "mediaInline") then
      ("[image: " + ((.attrs.alt // .attrs.id // "attachment") | tostring) + "]")
    elif .type == "inlineCard" then ("[link: " + ((.attrs.url // "") | tostring) + "]")
    elif .type == "rule" then "\n"

    elif (.type == "paragraph" or .type == "codeBlock" or .type == "blockquote") then
      (((.content // []) | adf2text) + "\n")
    else ((.content // []) | adf2text)
    end
  else "" end;

# Headings that end an acceptance-criteria section, matched on a whole line.
def stop_headings: [
  "out of scope", "additional information", "notes", "background", "user story",
  "requirement", "requirements", "impact", "what causes it", "technical notes",
  "design", "dev notes", "testing", "test plan", "questions", "attachments",
  "solution", "analysis", "scope", "definition of done"
];

# Only a real heading node carries a level. A bold paragraph deliberately does not: on a
# ticket that heads its criteria with one, the sub-sections inside the section are bold too,
# so a level comparison would cut the section off at its first sub-heading.
def heading_level:
  if test("^#{1,6} ") then (capture("^(?<h>#{1,6}) ").h | length) else null end;

# Line reduced to a comparison key: heading markers, bold markers, list numbering and
# trailing punctuation removed, so "**Out of scope:**" and "3. Out Of Scope" both match.
def heading_key:
  gsub("^#{1,6} "; "")
  | gsub("^\\*\\*|\\*\\*$"; "")
  | gsub("^[0-9]+[.)]\\s*"; "")
  | ascii_downcase
  | gsub("^\\s+|\\s*:*\\s*$"; "");

# Guard against a body sentence that happens to open with a stop word. Headings are short.
def is_stop_line: (length <= 60) and ((heading_key) as $k | stop_headings | index($k) != null);

def extract_acs:
  (split("\n")) as $lines
  | ([$lines | to_entries[]
      | select(.value | heading_key | test("^acceptance criteri(a|on)\\b"))] | first) as $start
  | if $start == null then ""
    else
      ($start.value | heading_level) as $lvl
      | ([$lines | to_entries[]
          | select(.key > $start.key)
          | select(
              (.value | is_stop_line)
              or ($lvl != null and ((.value | heading_level) // 99) <= $lvl)
            )] | first) as $stop
      | ($lines[$start.key : (if $stop == null then ($lines | length) else $stop.key end)]
         | join("\n") | sub("\\s+$"; ""))
    end;

def cap($n): if (length > $n) then (.[0:$n] + truncation_marker) else . end;

(.fields.description // null) as $d
| (if $d == null then "No description" else ($d | adf2text) end) as $full
| ($full | extract_acs) as $acs
| {
    summary:    (.fields.summary // "N/A"),
    status:     (.fields.status.name // "Unknown"),
    issue_type: (.fields.issuetype.name // "Unknown"),
    priority:   (.fields.priority.name // "Unknown"),
    labels:     ((.fields.labels // []) | join(", ")),
    description: ($full | cap($desc_limit)),
    acceptance_criteria: ($acs | cap($ac_limit)),
    description_truncated: (($full | length) > $desc_limit),
    acs_truncated: (($acs | length) > $ac_limit)
  }
