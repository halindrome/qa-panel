#!/usr/bin/env bash
# permission-summary.sh — the permission mode the panel ran in and the tool calls each
# lens was refused, read from the run record. One source for the round note (--note)
# and the manager's compact return (round-return.sh).
#
# Usage:  permission-summary.sh <scratch-dir> [--note]
# Output: {"state": passed|undetermined|not-recorded, "mode": <mode passed>|null,
#          "denied": {<lens>: [tool, ...]}|null, "mismatch": {<lens>: <mode it ran in, or unverified>},
#          "unrecorded": [<lens with no run record, so its refusals are unknown>]}
#
# `not-recorded` means no panel wrote a record: `denied` is then null, never {}.
# Only tool NAMES are read. A denial's tool_input can hold private text, and round
# notes are posted publicly.
set -uo pipefail

S="${1:-}"
[ -d "$S" ] || { echo "usage: permission-summary.sh <scratch-dir> [--note]" >&2; exit 2; }

LENSES=$(sed -n 's/^lenses=//p' "$S/manager-brief.txt" 2>/dev/null | tail -1)
MODE=$(cat "$S/panel-mode.json" 2>/dev/null)
MODELS=$(cat "$S/panel-models.json" 2>/dev/null)

OUT=$(jq -nc --arg lenses "$LENSES" --arg mode "$MODE" --arg models "$MODELS" '
  ($mode | fromjson? // null) as $m
  | ($models | fromjson? // null) as $p
  | ($lenses | fromjson? // []) as $want
  | if $m == null or $p == null then
      {state: "not-recorded", mode: null, denied: null, mismatch: {}, unrecorded: $want}
    else
      ($p | with_entries(select(.value != null))) as $got
      | { state: (if $m.mode == null then "undetermined" else "passed" end),
          mode: $m.mode,
          denied: ($got | with_entries(.value |= (.denied_tools // []))
                        | with_entries(select(.value != []))),
          mismatch: (if $m.mode == null then {} else
                      $got | with_entries(.value |= (if (.permission_modes // []) == [] then "an unverified mode"
                                                     else .permission_modes - [$m.mode] | join(", ") end))
                           | with_entries(select(.value != "")) end),
          unrecorded: ($want - ($got | keys)) }
    end') || exit 5

if [ "${2:-}" != "--note" ]; then
  printf '%s\n' "$OUT"
  exit 0
fi

jq -r '
  (if .state == "passed" then "Lens permission mode: `\(.mode)`, passed from the parent session."
   elif .state == "undetermined" then "Lens permission mode: NOT DETERMINED. The lenses used the settings default, which can be looser than the parent session."
   else "Lens permission mode: not recorded (no panel run record)." end),
  (.mismatch | to_entries[] | "Permission mode mismatch: \(.key) ran in \(.value)."),
  (if .denied == null then "Refused lens tool calls: not recorded."
   elif .denied == {} then "Refused lens tool calls: none recorded."
   else "Refused lens tool calls: \([.denied | to_entries[] | "\(.key): \(.value | join(", "))"] | join("; "))." end),
  (if .state != "not-recorded" and .unrecorded != [] then "Refusals unknown (no run record): \(.unrecorded | join(", "))." else empty end)
' <<<"$OUT"
