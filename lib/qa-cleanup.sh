#!/usr/bin/env bash
# qa-cleanup.sh — remove what /qa-cycle leaves behind once an MR is merged or closed.
#
# Usage:
#   qa-cleanup.sh <scratch-dir>...                  these rounds' leftovers
#   qa-cleanup.sh --sweep [--checkout <dir>] [--skip <scratch-dir>]
#                                                   every qa-cycle-* dir under the scratch
#                                                   root ($QA_CYCLE_SCRATCH_ROOT, else /tmp);
#                                                   --checkout limits it to that checkout's
#
# For each scratch dir whose MR the forge reports merged or closed it removes the
# round's tree (<scratch>/wt, a targets.<t>.worktree round), that tree's CMM project,
# and the scratch dir itself. The plugin owns this so callers (a runbook's post-merge
# step, preflight) only trigger it and never remove anything themselves.
#
# A dir is KEPT, never guessed at, when: its round is live (status written recently
# and not done), its preflight.json or checkout is unreadable, its MR state cannot be
# read, the MR is open, or its tree holds work -- uncommitted or untracked files
# (`worktree remove --force` would discard them), or a HEAD that neither a remote ref
# nor the forge's MR head names. Another cleanup working on the same dir (a lock) is
# skipped, so concurrent callers cannot race.
#
# stdout: {"removed":[{mr,project,scratch}],"kept":[{mr,project,scratch,reason}]}
# "kept" omits open MRs and live rounds: those are not leftovers yet.
# Exit 0 whatever was kept; 2 on a usage error.
#
# CMM: $QA_CMM_CLI is the server's launch argv as a JSON array ('[]' = none);
# unset, codebase-memory-mcp on PATH is used if present.
set -uo pipefail
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "$LIB/forge.sh"

usage() { echo "usage: qa-cleanup.sh <scratch-dir>... | --sweep [--checkout <dir>] [--skip <scratch-dir>]" >&2; exit 2; }

SWEEP=false; ONLY_CHECKOUT=""; SKIP=""; DIRS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --sweep)    SWEEP=true ;;
    --checkout) [ $# -ge 2 ] || usage; ONLY_CHECKOUT=$(cd "$2" 2>/dev/null && pwd -P) || usage; shift ;;
    --skip)     [ $# -ge 2 ] || usage; SKIP=$(cd "$2" 2>/dev/null && pwd -P); shift ;;
    -*)         usage ;;
    *)          DIRS+=("$1") ;;
  esac
  shift
done
if [ "$SWEEP" = true ]; then
  root="${QA_CYCLE_SCRATCH_ROOT:-/tmp}"
  for d in "$root"/qa-cycle-*/; do [ -d "$d" ] && DIRS+=("${d%/}"); done
fi
[ "$SWEEP" = true ] || [ ${#DIRS[@]} -gt 0 ] || usage

CMM_CLI=()
if [ -n "${QA_CMM_CLI+set}" ]; then
  while IFS= read -r x; do CMM_CLI+=("$x"); done < <(printf '%s' "$QA_CMM_CLI" | jq -r '.[]?' 2>/dev/null)
elif command -v codebase-memory-mcp >/dev/null 2>&1; then
  CMM_CLI=(codebase-memory-mcp)
fi

REMOVED='[]'; KEPT='[]'
keep() {  # $1 reason
  KEPT=$(jq -c --argjson m "${mr:-null}" --arg p "${project:-}" --arg s "$sd" --arg r "$1" \
    '. + [{mr: $m, project: $p, scratch: $s, reason: $r}]' <<<"$KEPT")
}

for sd in ${DIRS[@]+"${DIRS[@]}"}; do
  mr=null; project=""
  sd=$(cd "$sd" 2>/dev/null && pwd -P) || continue           # already gone: nothing to do
  case "${sd##*/}" in qa-cycle-*-[0-9]*) ;; *) continue ;; esac   # never a dir we did not make
  [ -n "$SKIP" ] && [ "$sd" = "$SKIP" ] && continue
  pf="$sd/preflight.json"
  if ! jq -e . "$pf" >/dev/null 2>&1; then
    [ -n "$ONLY_CHECKOUT" ] || keep "no readable preflight.json"; continue
  fi
  mr=$(jq '.mr // null' "$pf"); project=$(jq -r '.project // ""' "$pf")
  checkout=$(jq -r '.checkout_abs // .target_abs // ""' "$pf")
  remote=$(jq -r '.remote // "origin"' "$pf")
  checkout=$(cd "$checkout" 2>/dev/null && pwd -P) || { [ -n "$ONLY_CHECKOUT" ] || keep "checkout $checkout is gone"; continue; }
  [ -n "$ONLY_CHECKOUT" ] && [ "$checkout" != "$ONLY_CHECKOUT" ] && continue

  # A live round: the same rule as preflight's concurrent-round guard.
  if [ -f "$sd/status" ]; then
    IFS='|' read -r _ _ _ ph _ _ _ _ ls < "$sd/status"
    mt=$(stat -c %Y "$sd/status" 2>/dev/null || stat -f %m "$sd/status" 2>/dev/null || echo 0)
    case "${ls:-}" in ''|*[!0-9]*) ls=1200 ;; esac
    [ "${ph:-}" != "done" ] && [ $(( $(date +%s) - mt )) -lt $(( ls * 2 )) ] && continue
  fi
  mkdir "$sd/.cleanup" 2>/dev/null || continue                # another cleanup has it

  # The forge preflight resolved for this round (config or QA_FORGE included),
  # not a re-detection from the URL, which misses a self-hosted host.
  QA_FORGE=$(jq -r '.forge // ""' "$pf")
  url=$(git -C "$checkout" remote get-url "$remote" 2>/dev/null) && forge_init "$url" "$LIB" \
    || { keep "cannot resolve the forge from $checkout"; rmdir "$sd/.cleanup"; continue; }
  [ "$FORGE" = github ] && export GH_REPO="$project"
  if ! ov=$(forge_view_mr "$checkout" "$mr"); then
    keep "could not read the MR's state from $FORGE"; rmdir "$sd/.cleanup"; continue
  fi
  case "$(jq -r '.state // ""' <<<"$ov")" in merged|closed) ;; *) rmdir "$sd/.cleanup"; continue ;; esac

  wt="$sd/wt"
  if [ -e "$wt/.git" ]; then
    if ! d=$(git -C "$wt" status --porcelain 2>/dev/null) || [ -n "$d" ]; then
      keep "the tree has uncommitted or untracked files"; rmdir "$sd/.cleanup"; continue
    fi
    oh=$(jq -r '.head_sha // ""' <<<"$ov")
    if ! { [ -n "$oh" ] && [ "$(git -C "$wt" rev-parse HEAD 2>/dev/null)" = "$oh" ]; } \
       && ! { u=$(git -C "$wt" rev-list HEAD --not --remotes 2>/dev/null) && [ -z "$u" ]; }; then
      keep "the tree holds commits on no remote; push or drop them"; rmdir "$sd/.cleanup"; continue
    fi
    wtp=$(cd "$wt" && pwd -P)
    if ! rmo=$(git -C "$checkout" worktree remove --force "$wtp" 2>&1); then
      keep "git worktree remove failed: $rmo"; rmdir "$sd/.cleanup"; continue
    fi
    if [ ${#CMM_CLI[@]} -gt 0 ]; then
      p="${wtp#/}"; p="${p//\//-}"
      st=$(perl -e 'alarm shift; exec @ARGV' 60 "${CMM_CLI[@]}" cli --quiet --json delete_project \
             "$(jq -nc --arg p "$p" '{project: $p}')" 2>/dev/null \
           | jq -r '.structuredContent.status // ""' 2>/dev/null)
      case "$st" in deleted|not_found) ;; *)
        echo "qa-cleanup: CMM project $p may remain (delete_project said ${st:-nothing})" >&2 ;; esac
    fi
  fi
  rm -rf -- "$sd"
  REMOVED=$(jq -c --argjson m "$mr" --arg p "$project" --arg s "$sd" '. + [{mr: $m, project: $p, scratch: $s}]' <<<"$REMOVED")
done
jq -nc --argjson r "$REMOVED" --argjson k "$KEPT" '{removed: $r, kept: $k}'
