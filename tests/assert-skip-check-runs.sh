#!/usr/bin/env bash
# Reads this workflow run's jobs from the GitHub API and asserts how a skipped
# swift-test.yml or bash-test.yml reports.
# Run by test-classify-changes.yml after its callers:
#   skip-inside, skip-inside-bash
#                   pass skip: true, so the job is skipped INSIDE the reusable.
#                   Each must report a check-run named "<caller> / test",
#                   conclusion skipped, with no runner (runner_name null).
#   run-bash        passes skip: false. It must have run on a runner and passed.
#   skip-at-caller  has if: on the caller job (the trap). Must report as
#                   "skip-at-caller", and "skip-at-caller / test" must NOT exist.
#                   This is the negative control: the same assertion that passes
#                   for skip-inside fails for it.
#
# Usage (needs actions: read and checks: read on GH_TOKEN):
#   GH_TOKEN=... REPO=owner/repo RUN_ID=123 RUN_ATTEMPT=1 \
#     bash tests/assert-skip-check-runs.sh
# ok and bad always return 0, so "A && ok || bad" is an if-then-else here.
# shellcheck disable=SC2015
set -euo pipefail

: "${REPO:?}" "${RUN_ID:?}" "${RUN_ATTEMPT:?}"
fail=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }

# One TSV row per job: name, conclusion, runner_name as JSON (null or "..."), check_run_url.
JOBS=$(gh api --paginate "repos/$REPO/actions/runs/$RUN_ID/attempts/$RUN_ATTEMPT/jobs" \
  --jq '.jobs[] | [.name, (.conclusion // "none"), (.runner_name | tojson), .check_run_url] | @tsv')
echo "jobs in run $RUN_ID attempt $RUN_ATTEMPT:"
printf '%s\n' "$JOBS" | sed 's/^/  | /'

row() { printf '%s\n' "$JOBS" | awk -F'\t' -v n="$1" '$1 == n' ; }

# A caller whose job was skipped inside the reusable: named "<caller> / test",
# skipped, no runner, with a check-run of the same name and conclusion.
skipped_inside() { # CALLER
  local want="$1 / test" line conclusion runner url check
  line=$(row "$want")
  if [ "$(printf '%s\n' "$line" | grep -c .)" != 1 ]; then
    bad "expected exactly one job named '$want', found: ${line:-none}"; return
  fi
  IFS=$'\t' read -r _ conclusion runner url <<< "$line"
  [ "$conclusion" = skipped ] && ok "'$want' conclusion is skipped" || bad "'$want' conclusion is '$conclusion', wanted skipped"
  [ "$runner" = null ] && ok "'$want' runner_name is null (took no runner)" || bad "'$want' runner_name is $runner, wanted null"
  check=$(gh api "$url" --jq '[.name, (.conclusion // "none")] | @tsv')
  [ "$check" = "$want"$'\t'"skipped" ] \
    && ok "check-run is named '$want', conclusion skipped" \
    || bad "check-run is '$check', wanted '$want<TAB>skipped'"
}

# The control: the same reusable with skip: false ran, on a runner, and passed.
ran() { # CALLER
  local want="$1 / test" line conclusion runner
  line=$(row "$want")
  IFS=$'\t' read -r _ conclusion runner _ <<< "$line"
  [ "$conclusion" = success ] && [ "$runner" != null ] \
    && ok "'$want' ran on $runner and passed" || bad "'$want' did not run and pass: ${line:-none}"
}

skipped_inside skip-inside
skipped_inside skip-inside-bash
ran run-bash

[ -z "$(row "skip-at-caller / test")" ] \
  && ok "trap: no 'skip-at-caller / test' exists" || bad "trap: 'skip-at-caller / test' exists, so the caller-side if: no longer drops the name"
caller=$(row "skip-at-caller")
[ -n "$caller" ] && [ "$(printf '%s' "$caller" | cut -f2)" = skipped ] \
  && ok "trap: the caller-side skip reports as 'skip-at-caller', skipped" || bad "trap: no skipped 'skip-at-caller' job: ${caller:-none}"

exit "$fail"
