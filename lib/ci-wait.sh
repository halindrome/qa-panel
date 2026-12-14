#!/usr/bin/env bash
# ci-wait.sh — wait for CI on the MR's CURRENT head and report its final state.
#
# Usage:
#   ci-wait.sh <scratch-dir> [--timeout <seconds>] [--interval <seconds>]
#     --timeout   total wait before giving up (default 1800; 0 = probe once)
#     --interval  seconds between probes (default 30)
#
# Exit: 0 success on the current head
#       1 failed, or did-not-run (cancelled / timed out / no runner) on the current head
#       2 no verdict: timed out while running, no pipeline, a pipeline only for a
#         stale SHA, or the head/CI could not be read
#       5 usage or internal error
#
# Prints one JSON object on stdout:
#   { state, sha, head_sha, matches_head, waited_seconds }
#
# WHY THIS EXISTS. preflight's sync pushes a merge commit (`sync.pushed: true`) and
# Step 3C may push a fix commit; each starts a new pipeline, so a caller that gates
# on CI right after a round sees it running and has to poll. This is that poll.
#
# The head is resolved LIVE from the remote on every probe, never taken from
# preflight.json: `sync.head_sha` predates any fix commit the round pushed, and
# waiting on it would report CI for code the MR no longer points at.
#
# A pipeline whose SHA is not the current head is treated as "not started yet",
# never as an answer — success on different code is not success (invariant 2).
# Likewise `none` and `unknown` keep waiting, and at the deadline report exit 2:
# an absent check never reports as a pass.
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

die() { echo "ci-wait.sh: $1" >&2; exit 5; }

S="${1:-}"
[ -n "$S" ] || die "usage: ci-wait.sh <scratch-dir> [--timeout <s>] [--interval <s>]"
shift
PF="$S/preflight.json"
[ -f "$PF" ] || die "no preflight.json in $S"

TIMEOUT=1800; INTERVAL=30
while [ $# -gt 0 ]; do
  case "$1" in
    --timeout)  TIMEOUT="${2:-}";  shift 2 || die "$1 needs a value" ;;
    --interval) INTERVAL="${2:-}"; shift 2 || die "$1 needs a value" ;;
    *) die "unknown flag: $1" ;;
  esac
done
case "$TIMEOUT"  in ''|*[!0-9]*) die "--timeout must be a non-negative integer" ;; esac
case "$INTERVAL" in ''|*[!0-9]*) die "--interval must be a non-negative integer" ;; esac

pf() { jq -r "($1) | select(. != null)" "$PF" 2>/dev/null; }
MR=$(pf '.mr'); PROJECT=$(pf '.project'); REMOTE=$(pf '.remote')
TARGET_ABS=$(pf '.target_abs'); SOURCE_BRANCH=$(pf '.source_branch')
QA_TOKEN_ENV=$(pf '.qa_token_env'); QA_TOKEN_FILE=$(pf '.qa_token_file')
for v in MR PROJECT REMOTE TARGET_ABS SOURCE_BRANCH; do
  [ -n "${!v}" ] || die "preflight.json is missing $(echo "$v" | tr 'A-Z' 'a-z')"
done
[ -d "$TARGET_ABS" ] || die "target_abs is not a directory: $TARGET_ABS"

# Same token resolution as gate-approve.sh: env first, then file. Used only to read.
# Only a token preflight VERIFIED (qa_token_ok) is sent: an unverified one (e.g. a
# GitLab token on a GitHub PR) fails every probe, and ci-wait would wait out its
# whole timeout for a verdict it could have read with the operator's own CLI auth.
# printenv, never ${!name} or eval: the name is config data, and both of those
# execute a `$(...)` embedded in it.
QA_TOKEN=""
[ "$(pf '.qa_token_ok')" = "true" ] || { QA_TOKEN_ENV=""; QA_TOKEN_FILE=""; }
[ -n "$QA_TOKEN_ENV" ] && QA_TOKEN=$(printenv "$QA_TOKEN_ENV" 2>/dev/null || true)
if [ -z "$QA_TOKEN" ] && [ -n "$QA_TOKEN_FILE" ]; then
  _tf="${QA_TOKEN_FILE/#\~/$HOME}"
  [ -f "$_tf" ] && QA_TOKEN=$(tr -d '[:space:]' < "$_tf" 2>/dev/null)
fi

# shellcheck disable=SC1090
. "$HERE/forge.sh" || die "could not load the forge seam"
_url=$(git -C "$TARGET_ABS" remote get-url "$REMOTE" 2>/dev/null) || die "remote '$REMOTE' not found in $TARGET_ABS"
forge_init "$_url" "$HERE" || die "could not initialise the forge for $_url"

START=$(date +%s)
STATE=unknown; CI_SHA=""; HEAD_SHA=""; MATCH=false
while :; do
  HEAD_SHA=$(git -C "$TARGET_ABS" ls-remote --exit-code "$REMOTE" "refs/heads/$SOURCE_BRANCH" 2>/dev/null | awk '{ print $1; exit }')
  if _ci=$(forge_head_ci "$PROJECT" "$MR" "$QA_TOKEN" 2>/dev/null); then
    read -r STATE CI_SHA <<EOF
$_ci
EOF
  else
    STATE=unknown; CI_SHA=""
  fi
  MATCH=false
  [ -n "$HEAD_SHA" ] && [ "$CI_SHA" = "$HEAD_SHA" ] && MATCH=true

  RC=""
  if [ "$MATCH" = "true" ]; then
    case "$STATE" in
      success)            RC=0 ;;
      failed|did-not-run) RC=1 ;;
    esac
  fi
  WAITED=$(( $(date +%s) - START ))
  if [ -z "$RC" ] && [ "$WAITED" -ge "$TIMEOUT" ]; then RC=2; fi
  [ -n "$RC" ] && break
  sleep "$INTERVAL"
done

jq -n --arg state "$STATE" --arg sha "$CI_SHA" --arg head_sha "$HEAD_SHA" \
      --argjson matches_head "$MATCH" --argjson waited "$WAITED" \
  '{ state: $state, sha: $sha, head_sha: $head_sha, matches_head: $matches_head, waited_seconds: $waited }'
exit "$RC"
