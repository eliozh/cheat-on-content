#!/usr/bin/env bash
#
# cheat-on-content / Antigravity prediction-immutability hook
#
# Wires PreToolUse(edit_file|write_file|write_to_file|replace_file_content|multi_replace_file_content)
# → blocks any modification or overwrite that alters the immutable
# '## 预测' / '## Prediction' section(s) of a file under predictions/.
#
# Allows:
#   - Creating brand-new prediction files (including *_redo.md)
#   - Editing metadata header (above first ##)
#   - Editing or appending to '## 复盘' / '## Retro' / '## Retrospective'
#   - Appending a new '## 预测 v2' section without altering existing prediction section(s)
#   - write_file / write_to_file with Append=true when existing prediction section(s) remain intact
#   - Touching files outside predictions/
#
# Blocks:
#   - Any edit that changes, deletes, or splits an existing '## 预测' / '## Prediction' section
#   - Non-append write_file / write_to_file overwriting an existing prediction file
#   - Append write_file that appends text directly into an unclosed prediction section
#
# Bypass (rare, for true formatting-only fixes):
#   CHEAT_BYPASS_IMMUTABILITY=1 — single-shot bypass; logs a warning to stderr
#
# Antigravity contract:
#   - ALWAYS exits 0 (Antigravity fails open on non-zero exit codes!)
#   - Allow: stdout '{}'
#   - Deny:  stdout '{"decision":"deny","reason":"..."}'
#
# Requirements: bash 3+, jq.

set -uo pipefail

allow() {
  printf '{}\n'
  exit 0
}

deny() {
  local reason="$1"
  if command -v jq >/dev/null 2>&1; then
    jq -cn --arg reason "$reason" '{decision: "deny", reason: $reason}'
  else
    # Minimal JSON fallback if jq disappeared
    local escaped="${reason//\\/\\\\}"
    escaped="${escaped//\"/\\\"}"
    escaped="${escaped//$'\n'/\\n}"
    printf '{"decision":"deny","reason":"%s"}\n' "$escaped"
  fi
  exit 0
}

# Single-shot bypass — opt-in, logs prominently to stderr (never stdout)
if [[ "${CHEAT_BYPASS_IMMUTABILITY:-0}" == "1" ]]; then
  echo "[cheat-on-content] ⚠️  IMMUTABILITY BYPASS active (CHEAT_BYPASS_IMMUTABILITY=1)" >&2
  echo "[cheat-on-content] ⚠️  This should only be used for pure markdown-formatting fixes." >&2
  echo "[cheat-on-content] ⚠️  Bypass will be visible in git history." >&2
  allow
fi

# Require jq; fail open cleanly if unavailable
if ! command -v jq >/dev/null 2>&1; then
  echo "[cheat-on-content] jq not found — skipping prediction immutability check." >&2
  allow
fi

# Read Antigravity PreToolUse payload from stdin
input=$(cat 2>/dev/null || echo "")
if [[ -z "$input" ]]; then
  allow
fi

# Extract tool name, file path, and cwd (one per line to preserve empty fields)
tool_name=""
file_path=""
cwd=""
meta_lines=$(printf '%s' "$input" | jq -r '
  ((.toolCall.name // "") | tostring | gsub("[\r\n]"; " ")),
  ((.toolCall.args.Path // .toolCall.args.TargetFile // "") | tostring | gsub("[\r\n]"; " ")),
  ((.cwd // (.workspacePaths[0] // "")) | tostring | gsub("[\r\n]"; " "))
' 2>/dev/null || echo "")

if [[ -z "$meta_lines" ]]; then
  allow
fi

{
  IFS= read -r tool_name || true
  IFS= read -r file_path || true
  IFS= read -r cwd || true
} <<< "$meta_lines"

# Only intercept supported Antigravity file modification tools
case "$tool_name" in
  edit_file|write_file|write_to_file|replace_file_content|multi_replace_file_content)
    ;;
  *)
    allow
    ;;
esac

if [[ -z "$file_path" ]]; then
  allow
fi

# Resolve relative paths against payload cwd / workspacePaths[0]
if [[ "$file_path" == /* ]]; then
  resolved_path="$file_path"
elif [[ -n "$cwd" ]]; then
  resolved_path="${cwd%/}/$file_path"
else
  resolved_path="$file_path"
fi

# Canonicalize parent directory when it exists so '..' segments don't spoof checks
parent_dir=$(dirname "$resolved_path")
if [[ -d "$parent_dir" ]]; then
  canon_dir=$(cd "$parent_dir" 2>/dev/null && pwd) || canon_dir="$parent_dir"
  resolved_path="${canon_dir}/$(basename "$resolved_path")"
fi

# Only intercept markdown files under predictions/
case "$resolved_path" in
  */predictions/*.md|predictions/*.md)
    ;;
  *)
    allow
    ;;
esac

# Allow creating brand-new prediction files (including *_redo.md)
if [[ ! -f "$resolved_path" ]]; then
  allow
fi

# Handle write_file / write_to_file
if [[ "$tool_name" == "write_file" || "$tool_name" == "write_to_file" ]]; then
  append_flag=$(printf '%s' "$input" | jq -r '(.toolCall.args.Append // false) | tostring' 2>/dev/null || echo "false")

  # Non-append write on an existing prediction file is always a full overwrite — block
  if [[ "$append_flag" != "true" ]]; then
    reason=$(cat <<EOF
[cheat-on-content] 🚫 BLOCKED: ${tool_name} would overwrite an existing prediction file:
  ${resolved_path}

Use edit_file (or write_file with Append=true) to append '## 复盘' / '## Retro' / '## 预测 v2' content.
Use a new '_redo.md' file path to create a redo prediction.
The original prediction file must be preserved verbatim.

See: shared-references/blind-prediction-protocol.md
EOF
)
    deny "$reason"
  fi

  # Append=true: allow ONLY if appending does not alter any existing prediction section
  verdict=$(printf '%s' "$input" | jq -r --rawfile orig "$resolved_path" '
    def pred_sections:
      reduce (split("\n")[]) as $line (
        {in_pred: false, heading: "", body: [], sections: []};
        ($line | sub("\r$"; "")) as $clean
        | if ($clean | test("^## ")) then
            (if .in_pred then
              .sections += [{
                heading: (.heading | sub("[ \t]+$"; "")),
                body: (.body | join("\n") | sub("[ \t\r\n]+$"; ""))
              }]
            else . end)
            | if ($clean | test("^## (预测|Prediction)([^a-zA-Z]|$)")) then
                .in_pred = true | .heading = $clean | .body = []
              else
                .in_pred = false | .heading = "" | .body = []
              end
          elif .in_pred then
            .body += [$clean]
          else
            .
          end
      )
      | if .in_pred then
          .sections += [{
            heading: (.heading | sub("[ \t]+$"; "")),
            body: (.body | join("\n") | sub("[ \t\r\n]+$"; ""))
          }]
        else . end
      | .sections;

    ($orig | pred_sections) as $before
    | if ($before | length) == 0 then
        "allow"
      else
        ($orig + ((.toolCall.args.Content // .toolCall.args.CodeContent // "") | tostring)) as $after_text
        | ($after_text | pred_sections) as $after
        | if ($after | length) >= ($before | length) and ($after[0:($before | length)] == $before) then
            "allow"
          else
            "deny"
          end
      end
  ' 2>/dev/null || echo "allow")

  if [[ "$verdict" == "deny" ]]; then
    reason=$(cat <<EOF
[cheat-on-content] 🚫 BLOCKED: append targets the immutable '## 预测' / '## Prediction' section of:
  ${resolved_path}

To append a new section after the prediction, start your appended Content with a newline and a new H2 heading (e.g., '\\n\\n## 复盘', '\\n\\n## Retro', or '\\n\\n## 预测 v2').
Existing prediction sections can never be modified.

See: shared-references/blind-prediction-protocol.md
EOF
)
    deny "$reason"
  fi

  allow
fi

# Handle edit_file / replace_file_content / multi_replace_file_content
verdict=$(printf '%s' "$input" | jq -r --rawfile orig "$resolved_path" '
  def pred_sections:
    reduce (split("\n")[]) as $line (
      {in_pred: false, heading: "", body: [], sections: []};
      ($line | sub("\r$"; "")) as $clean
      | if ($clean | test("^## ")) then
          (if .in_pred then
            .sections += [{
              heading: (.heading | sub("[ \t]+$"; "")),
              body: (.body | join("\n") | sub("[ \t\r\n]+$"; ""))
            }]
          else . end)
          | if ($clean | test("^## (预测|Prediction)([^a-zA-Z]|$)")) then
              .in_pred = true | .heading = $clean | .body = []
            else
              .in_pred = false | .heading = "" | .body = []
            end
        elif .in_pred then
          .body += [$clean]
        else
          .
        end
    )
    | if .in_pred then
        .sections += [{
          heading: (.heading | sub("[ \t]+$"; "")),
          body: (.body | join("\n") | sub("[ \t\r\n]+$"; ""))
        }]
      else . end
    | .sections;

  def extract_edits:
    .toolCall.args as $args
    | if (($args.Edits // null) | type) == "array" and (($args.Edits // []) | length) > 0 then
        [$args.Edits[] | {
          target: ((.Target // .TargetContent // "") | tostring),
          replacement: ((.Replacement // .ReplacementContent // "") | tostring)
        }]
      elif (($args.ReplacementChunks // null) | type) == "array" and (($args.ReplacementChunks // []) | length) > 0 then
        [$args.ReplacementChunks[] | {
          target: ((.TargetContent // .Target // "") | tostring),
          replacement: ((.ReplacementContent // .Replacement // "") | tostring)
        }]
      else
        [{
          target: (($args.Target // $args.TargetContent // "") | tostring),
          replacement: (($args.Replacement // $args.ReplacementContent // "") | tostring)
        }]
      end;

  ($orig | pred_sections) as $before
  | if ($before | length) == 0 then
      "allow"
    else
      (reduce (extract_edits[]) as $edit (
        $orig;
        if $edit.target != "" then
          split($edit.target) | join($edit.replacement)
        else
          .
        end
      )) as $after_text
      | ($after_text | pred_sections) as $after
      | if ($after | length) >= ($before | length) and ($after[0:($before | length)] == $before) then
          "allow"
        else
          "deny"
        end
    end
' 2>/dev/null || echo "allow")

if [[ "$verdict" == "deny" ]]; then
  reason=$(cat <<EOF
[cheat-on-content] 🚫 BLOCKED: edit targets the '## 预测' / '## Prediction' section of:
  ${resolved_path}

This violates principle #1 of cheat-on-content: predictions are immutable.
Once written, the prediction section can never be modified — only the
'## 复盘' / '## Retro' section (or a new '## 预测 v2' section) can be appended.

What to do instead:
  • If you want to redo the prediction with new info, create a NEW file:
      ${resolved_path%.md}_redo.md
    The original must be preserved.
  • If you noticed a factual mistake AFTER seeing data, document it in the
    '## 复盘' section: "Correction: original probability X% should have been Y%".
  • If this is a pure markdown-formatting fix (no semantic change), you can
    bypass once with: CHEAT_BYPASS_IMMUTABILITY=1 (logs to stderr, visible in git).

See: shared-references/blind-prediction-protocol.md
EOF
)
  deny "$reason"
fi

allow
