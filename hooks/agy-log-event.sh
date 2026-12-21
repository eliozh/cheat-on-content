#!/usr/bin/env bash
#
# cheat-on-content / Antigravity meta-logging hook
#
# Passive, fast, synchronous event recorder for Antigravity hooks
# (PostToolUse, PreInvocation, Stop, SessionStart).
#
# Privacy-safe: stores event metadata only (tool name, file path, success
# boolean, prompt presence & char length, invocation number, termination
# reason). Never stores raw prompt text, command lines, or file contents.
#
# Only writes to <project-dir>/.cheat-cache/usage.jsonl when
# <project-dir>/.cheat-state.json exists.
#
# Always outputs '{}' on stdout and exits 0.

set -uo pipefail

noop() {
  printf '{}\n'
  exit 0
}

input=$(cat 2>/dev/null || echo "")
if [[ -z "$input" ]]; then
  noop
fi

ts=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

if command -v jq >/dev/null 2>&1; then
  project_dir=$(printf '%s' "$input" | jq -r '.cwd // (.workspacePaths[0] // "")' 2>/dev/null || echo "")
  if [[ -z "$project_dir" || ! -f "$project_dir/.cheat-state.json" ]]; then
    noop
  fi

  cache_dir="$project_dir/.cheat-cache"
  log_file="$cache_dir/usage.jsonl"
  mkdir -p "$cache_dir" 2>/dev/null || noop

  event_json=$(printf '%s' "$input" | jq -c --arg ts "$ts" '
    (.hookEventName // "unknown") as $hook_event
    | (if $hook_event == "PostToolUse" then "tool_use"
       elif $hook_event == "PreInvocation" then
         (if (.invocationNum // 0) == 0 then "user_prompt" else "pre_invocation" end)
       elif $hook_event == "SessionStart" then "session_start"
       elif $hook_event == "Stop" then "session_end"
       else "unknown"
       end) as $event
    | {
        ts: $ts,
        event: $event,
        hook_event: $hook_event,
        source: "antigravity",
        tool: (.toolCall.name // null),
        file: (.toolCall.args.Path // .toolCall.args.TargetFile // null),
        success: (if $hook_event == "PostToolUse" then ((.error // "") == "") else null end),
        prompt_present: ((.lastUserInput // null) != null),
        prompt_chars: ((.lastUserInput // "" | tostring) | length),
        invocation_num: (.invocationNum // null),
        termination_reason: (.terminationReason // null)
      }
  ' 2>/dev/null || echo "")

  if [[ -z "$event_json" ]]; then
    event_json=$(printf '{"ts":"%s","event":"unknown","source":"antigravity"}' "$ts")
  fi

  printf '%s\n' "$event_json" >> "$log_file" 2>/dev/null || true
elif command -v python3 >/dev/null 2>&1; then
  printf '%s' "$input" | python3 -c '
import json, os, sys
ts = sys.argv[1]
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
ws = d.get("workspacePaths") or []
project_dir = d.get("cwd") or (ws[0] if ws else "")
if not project_dir or not os.path.isfile(os.path.join(project_dir, ".cheat-state.json")):
    sys.exit(0)
cache_dir = os.path.join(project_dir, ".cheat-cache")
try:
    os.makedirs(cache_dir, exist_ok=True)
    hook_event = d.get("hookEventName") or "unknown"
    inv = d.get("invocationNum")
    if hook_event == "PostToolUse":
        event = "tool_use"
    elif hook_event == "PreInvocation":
        event = "user_prompt" if (inv is None or inv == 0) else "pre_invocation"
    elif hook_event == "SessionStart":
        event = "session_start"
    elif hook_event == "Stop":
        event = "session_end"
    else:
        event = "unknown"
    tc = d.get("toolCall") or {}
    args = tc.get("args") or {}
    lui = d.get("lastUserInput")
    rec = {
        "ts": ts,
        "event": event,
        "hook_event": hook_event,
        "source": "antigravity",
        "tool": tc.get("name"),
        "file": args.get("Path") or args.get("TargetFile"),
        "success": ((d.get("error") or "") == "") if hook_event == "PostToolUse" else None,
        "prompt_present": lui is not None,
        "prompt_chars": len(str(lui)) if lui is not None else 0,
        "invocation_num": inv,
        "termination_reason": d.get("terminationReason"),
    }
    with open(os.path.join(cache_dir, "usage.jsonl"), "a", encoding="utf-8") as f:
        f.write(json.dumps(rec, ensure_ascii=False) + "\n")
except Exception:
    pass
' "$ts" 2>/dev/null || true
fi

noop
