#!/usr/bin/env bash
# parent-mode-hook.sh — record this session's permission mode for the round's lenses.
#
# PreToolUse hook, registered by skills/qa-cycle/SKILL.md's frontmatter on the Agent
# tool. On the qa-manager spawn it writes `permission_mode` to <scratch>/parent-mode,
# which lib/run-panel.sh consumes. Nothing else in the plugin can see the mode: it is
# in hook input and nowhere in a script's environment.
#
# Capture on the spawn, not on the run-panel.sh call: a skill's hooks do not fire for a
# subagent's tool calls, and the manager is one. Do NOT move this into a plugin-level
# hooks.json, which fires in every session of every operator who installs the plugin.
#
# Always exits 0 and writes no stdout, which a PreToolUse caller may read as a decision.
# A mode that is not recorded is reported by the round as not determined.
exec >/dev/null 2>&1

in=$(cat)
brief=$(jq -r '
  select((.tool_name == "Agent" or .tool_name == "Task")
         and .tool_input.subagent_type == "qa-panel:qa-manager")
  | .tool_input.prompt
  | capture("brief_path *[=:] *[\"'\''`]?(?<p>[^\n\"'\''`]*manager-brief\\.txt)").p' <<<"$in")
[ -n "$brief" ] && [ -f "$brief" ] || exit 0
jq -r '.permission_mode // empty' <<<"$in" > "$(dirname "$brief")/parent-mode"
exit 0
