#!/usr/bin/env bash
# Decide whether a pull request's tests can be skipped because every file it
# changes matches a caller-supplied list of skippable globs (docs, plans, ...).
# Writes run-tests=true|false and reason=<word> to $GITHUB_OUTPUT (or stdout).
#
# Fails toward running tests. run-tests is "false" only when ALL of these hold:
# the event is pull_request, the glob list is non-empty, both SHAs are present
# and well formed, git can diff base...head, the diff names at least one file,
# and every named file matches a glob. Anything else gives "true". The script
# exits 0 in every one of those cases; a non-zero exit means it could not
# write its outputs.
#
# Usage (from inside a full-history checkout of the PR's repository):
#   EVENT_NAME=pull_request BASE_SHA=<40-hex> HEAD_SHA=<40-hex> \
#   SKIPPABLE_PATHS=$'docs/**\n**/*.md' bash classify-changes/classify-changes.sh
#
# Inputs, all environment variables, set by the action through env:
#   EVENT_NAME       github.event_name; only "pull_request" can skip
#   BASE_SHA         github.event.pull_request.base.sha
#   HEAD_SHA         github.event.pull_request.head.sha
#   SKIPPABLE_PATHS  newline-separated globs; blank lines and lines starting
#                    with # are ignored, surrounding whitespace is trimmed
#
# Glob rules (matched against the whole repo-relative path):
#   *    any characters within one path segment (never "/")
#   ?    one character within one path segment
#   **   as a whole segment: zero or more directories (docs/**, **/*.md,
#        docs/**/*.png); written inside a segment (**.md) it acts as *
#   A wildcard never matches a segment that starts with ".". Dotfiles and
#   dot-directories match only when the pattern names that segment literally
#   (.github/ISSUE_TEMPLATE/**, docs/.nojekyll). There are no character
#   classes, braces or negation: [ ] { } ! are literal characters.
#
# Reasons: not-pull-request, no-globs, missing-sha, invalid-sha,
# diff-failed, no-changes, unmatched (run tests), all-skippable (skip).
#
# Tested by tests/classify-changes-test.sh.
set -euo pipefail

OUT="${GITHUB_OUTPUT:-/dev/stdout}"
NODOT='[^./][^/]*'   # one path segment that does not start with "."

finish() { # RUN_TESTS REASON MESSAGE
  echo "classify-changes: run-tests=$1 ($2): $3"
  printf 'run-tests=%s\nreason=%s\n' "$1" "$2" >> "$OUT"
  exit 0
}

lit() { # one literal character, escaped for ERE
  local meta='.^$+(){}[]|\*?'
  if [[ $meta == *"$1"* ]]; then printf '\\%s' "$1"; else printf '%s' "$1"; fi
}

seg_ere() { # one pattern segment (not "**") -> ERE
  local s=$1 out="" c i
  while [[ $s == *'**'* ]]; do s=${s//\*\*/*}; done
  # Guard the segment's first character against ".", through a leading *.
  if [[ $s == '*' ]]; then printf '%s' "$NODOT"; return; fi
  if [[ $s == '*'* ]]; then
    c=${s:1:1}; s=${s:2}
    case "$c" in
      '?') out="([^./][^/]*[^/]|[^./])" ;;
      '.') out="${NODOT}\\." ;;
      *)   out="([^./][^/]*)?$(lit "$c")" ;;
    esac
  elif [[ $s == '?'* ]]; then
    out='[^./]'; s=${s:1}
  fi
  for ((i = 0; i < ${#s}; i++)); do
    c=${s:i:1}
    case "$c" in
      '*') out+='[^/]*' ;;
      '?') out+='[^/]' ;;
      *)   out+=$(lit "$c") ;;
    esac
  done
  printf '%s' "$out"
}

glob_ere() { # whole pattern -> anchored ERE
  local -a segs
  local out="" n i seg prev_dstar=0
  IFS='/' read -r -a segs <<< "$1"
  [[ $1 == */ ]] && segs+=("")   # keep a trailing empty segment: never matches
  n=${#segs[@]}
  for ((i = 0; i < n; i++)); do
    seg=${segs[i]}
    if (( i > 0 && ! prev_dstar )); then out+='/'; fi
    if [[ $seg == '**' ]]; then
      if (( i < n - 1 )); then out+="(${NODOT}/)*"; else out+="${NODOT}(/${NODOT})*"; fi
      prev_dstar=1
    else
      out+=$(seg_ere "$seg"); prev_dstar=0
    fi
  done
  printf '^%s$' "$out"
}

[ "${EVENT_NAME:-}" = "pull_request" ] \
  || finish true not-pull-request "event is '${EVENT_NAME:-}'; only pull_request can skip"

REGEXES=()
GLOBS=()
while IFS= read -r line || [ -n "$line" ]; do
  line=${line%$'\r'}
  line="${line#"${line%%[![:space:]]*}"}"
  line="${line%"${line##*[![:space:]]}"}"
  if [ -z "$line" ] || [[ $line == '#'* ]]; then continue; fi
  GLOBS+=("$line")
  REGEXES+=("$(glob_ere "$line")")
done <<< "${SKIPPABLE_PATHS:-}"
[ "${#GLOBS[@]}" -gt 0 ] || finish true no-globs "the skippable-paths list is empty"

[ -n "${BASE_SHA:-}" ] && [ -n "${HEAD_SHA:-}" ] \
  || finish true missing-sha "base sha '${BASE_SHA:-}' or head sha '${HEAD_SHA:-}' is empty"
SHA_RE='^[0-9a-f]{40}([0-9a-f]{24})?$'
[[ $BASE_SHA =~ $SHA_RE && $HEAD_SHA =~ $SHA_RE ]] \
  || finish true invalid-sha "base or head is not a full hex commit sha"

LIST=$(mktemp); trap 'rm -f "$LIST"' EXIT
# --no-renames lists both sides of a rename, so moving src/x to docs/x still
# names src/x. Three dots diff against the merge base, which needs full history.
git diff --name-only --no-renames -z "$BASE_SHA...$HEAD_SHA" -- > "$LIST" 2>/dev/null \
  || finish true diff-failed "git could not diff $BASE_SHA...$HEAD_SHA (shallow or partial checkout, or a sha that is not in it)"

count=0
while IFS= read -r -d '' path; do
  count=$((count + 1))
  hit=""
  for i in "${!REGEXES[@]}"; do
    if [[ $path =~ ${REGEXES[i]} ]]; then hit=${GLOBS[i]}; break; fi
  done
  [ -n "$hit" ] || finish true unmatched "'${path//[^[:print:]]/?}' matches no skippable glob"
  echo "  skippable: $path  ($hit)"
done < "$LIST"
[ "$count" -gt 0 ] || finish true no-changes "the diff names no files"
finish false all-skippable "all $count changed files match a skippable glob"
