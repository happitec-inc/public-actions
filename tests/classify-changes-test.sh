#!/usr/bin/env bash
# Hermetic tests for classify-changes/classify-changes.sh.
#
# Builds a throwaway repo with a base commit on main, then for each case makes
# a branch with the changes under test and runs the shipped script against
# base...head with the env the workflow would pass. No GitHub, no network.
#
# Every case asserts run-tests AND reason, so a "true" for the wrong reason
# (a broken diff that happens to answer true) is red. Groups: the safe
# defaults, the skip cases, and glob semantics (** and dotfiles).
#
# Usage: bash tests/classify-changes-test.sh
# ok and bad always return 0, so "A && ok || bad" is an if-then-else here (SC2015).
# shellcheck disable=SC2015
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

SCRIPT="$PWD/classify-changes/classify-changes.sh"
[ -f "$SCRIPT" ] || { echo "cannot find $SCRIPT"; exit 1; }

WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid

# ── Fixture repo ───────────────────────────────────────────────────────────
R="$WORK/repo"
git init -q -b main "$R"
for f in README.md Package.swift .gitignore docs/guide.md docs/img/a.png \
         docs/.vitepress/config.js Sources/App/main.swift Sources/App/README.md \
         .github/workflows/ci.yml .github/ISSUE_TEMPLATE/bug.md; do
  mkdir -p "$R/$(dirname "$f")"; echo "base $f" > "$R/$f"
done
git -C "$R" add -A; git -C "$R" commit -q -m base
BASE=$(git -C "$R" rev-parse HEAD)

# branch NAME OP... : new branch from base. OP is +path (write), -path
# (delete), old=>new (rename), or "empty" (an empty commit). Sets HEAD_SHA.
n=0
branch() {
  n=$((n + 1)); git -C "$R" checkout -q -b "b$n" "$BASE"
  local op
  for op in "$@"; do
    case "$op" in
      empty) ;;
      +*) mkdir -p "$R/$(dirname "${op#+}")"; echo "change $n" >> "$R/${op#+}"; git -C "$R" add -- "${op#+}" ;;
      -*) git -C "$R" rm -q -- "${op#-}" ;;
      *'=>'*) mkdir -p "$R/$(dirname "${op#*=>}")"; git -C "$R" mv -- "${op%%=>*}" "${op#*=>}" ;;
    esac
  done
  git -C "$R" commit -q --allow-empty -m "b$n"
  HEAD_SHA=$(git -C "$R" rev-parse HEAD)
  git -C "$R" checkout -q main
}

pass=0; fail=0
ok()  { echo "  ok   $1"; pass=$((pass+1)); }
bad() { echo "  FAIL $1"; fail=$((fail+1)); }

# check NAME WANT_RUN WANT_REASON GLOBS [VAR=value ...]
# Runs against the last branch() with a pull_request event; VAR=value
# overrides EVENT_NAME, BASE_SHA, HEAD_SHA, or REPO (the directory to run in).
check() {
  local name=$1 want_run=$2 want_reason=$3 globs=$4; shift 4
  local repo=$R kv
  local -a env=(EVENT_NAME=pull_request "BASE_SHA=$BASE" "HEAD_SHA=$HEAD_SHA" "SKIPPABLE_PATHS=$globs")
  for kv in "$@"; do
    case "$kv" in
      REPO=*) repo=${kv#REPO=} ;;
      *) env+=("$kv") ;;   # later assignment wins in env(1)
    esac
  done
  local out rc=0 outfile="$WORK/gh-output"
  : > "$outfile"
  out=$(cd "$repo" && env "${env[@]}" GITHUB_OUTPUT="$outfile" bash "$SCRIPT" 2>&1) || rc=$?
  local want
  want=$(printf 'run-tests=%s\nreason=%s' "$want_run" "$want_reason")
  if [ "$rc" != 0 ]; then bad "$name (exit $rc): $out"; return; fi
  if [ "$(cat "$outfile")" != "$want" ]; then
    bad "$name (wanted $want_run/$want_reason, got $(tr '\n' ' ' < "$outfile")): $out"; return
  fi
  ok "$name"
}

DOCS='docs/**'

echo "== safe defaults: each must give run-tests=true =="
branch +docs/guide.md
check "control: docs-only PR skips"            false all-skippable "$DOCS"
check "event push"                             true not-pull-request "$DOCS" EVENT_NAME=push
check "event pull_request_target"              true not-pull-request "$DOCS" EVENT_NAME=pull_request_target
check "event merge_group"                      true not-pull-request "$DOCS" EVENT_NAME=merge_group
check "event empty"                            true not-pull-request "$DOCS" EVENT_NAME=
check "glob list empty"                        true no-globs        ""
check "glob list only blanks and comments"     true no-globs        $'\n  \n# docs/**\n\t\n'
check "base sha empty (missing base)"          true missing-sha     "$DOCS" BASE_SHA=
check "head sha empty"                         true missing-sha     "$DOCS" HEAD_SHA=
check "base is a branch name, not a sha"       true invalid-sha     "$DOCS" BASE_SHA=main
check "base is a short sha"                    true invalid-sha     "$DOCS" "BASE_SHA=${BASE:0:12}"
check "base is an option (injection)"          true invalid-sha     "$DOCS" BASE_SHA=--output=/tmp/x
check "base sha not in the clone"              true diff-failed     "$DOCS" BASE_SHA=0123456789abcdef0123456789abcdef01234567
mkdir -p "$WORK/not-a-repo"
check "no checkout at all (failed checkout)"   true diff-failed     "$DOCS" "REPO=$WORK/not-a-repo"
git clone -q --depth 1 --branch "b$n" "file://$R" "$WORK/shallow"
check "shallow clone lacks the merge base"     true diff-failed     "$DOCS" "REPO=$WORK/shallow"
git -C "$R" checkout -q --orphan orphan; git -C "$R" rm -rq --cached .
git -C "$R" commit -q --allow-empty -m orphan; ORPHAN=$(git -C "$R" rev-parse HEAD)
git -C "$R" checkout -q -f main
check "unrelated histories (no merge base)"    true diff-failed     "$DOCS" "HEAD_SHA=$ORPHAN"
branch empty
check "PR changes no files"                    true no-changes      "$DOCS"
branch +docs/guide.md +Sources/App/main.swift
check "one file outside the list"              true unmatched       "$DOCS"
branch 'Sources/App/main.swift=>docs/main.swift'
check "rename from src into docs"              true unmatched       "$DOCS"
branch -Sources/App/main.swift
check "deleting a source file"                 true unmatched       "$DOCS"

echo "== skip cases: run-tests=false =="
branch +docs/a/b/c/deep.md
check "deeply nested under docs/**"            false all-skippable "$DOCS"
branch -docs/guide.md
check "deleting a doc"                         false all-skippable "$DOCS"
branch '+docs/my file.md'
check "path with a space"                      false all-skippable "$DOCS"
branch +README.md +docs/guide.md +docs/img/b.png
check "files spread over several globs"        false all-skippable $'docs/**\n*.md'
check "CRLF, padding and comments in the list" false all-skippable $'# docs\r\n   docs/**  \r\n\r\n\t*.md\r\n'

echo "== glob semantics =="
branch +Sources/App/README.md
check "*.md is root-only"                      true unmatched       '*.md'
check "**/*.md reaches nested files"           false all-skippable '**/*.md'
check "**.md inside a segment acts as *.md"    true unmatched       '**.md'
branch +README.md
check "**/*.md also matches at the root"       false all-skippable '**/*.md'
check "**.md matches at the root"              false all-skippable '**.md'
branch +notes
check "dir/** does not match a file named dir" true unmatched       'notes/**'
branch +docsextra/x.md
check "docs/** does not match docsextra/"      true unmatched       "$DOCS"
branch +src/docs/x.md
check "docs/** is anchored at the root"        true unmatched       "$DOCS"
branch +docs/x.png +docs/img/y.png
check "docs/**/*.png, zero and one dirs deep"  false all-skippable 'docs/**/*.png'
branch +docs/a.md
check "? matches one character"                false all-skippable 'docs/?.md'
branch +docs/ab.md
check "? does not match two"                   true unmatched       'docs/?.md'
branch +docs/a+b.md
check "regex metacharacters are literal (hit)" false all-skippable 'docs/a+b.md'
branch +docs/aab.md
check "regex metacharacters are literal (miss)" true unmatched      'docs/a+b.md'
branch +docs/guide.md
check "a trailing slash never matches"         true unmatched       'docs/'
check "an exact path matches"                  false all-skippable 'docs/guide.md'

echo "== dotfiles: wildcards never match a segment starting with '.' =="
branch +docs/.vitepress/config.js
check "docs/** skips a dot-directory"          true unmatched       "$DOCS"
check "a literal dot-directory matches"        false all-skippable 'docs/.vitepress/**'
branch +docs/.nojekyll
check "docs/** skips a dotfile"                true unmatched       "$DOCS"
check "docs/* skips a dotfile"                 true unmatched       'docs/*'
check "a literal dotfile matches"              false all-skippable 'docs/.nojekyll'
branch +.github/workflows/ci.yml
check "** skips .github/"                      true unmatched       '**'
branch +.gitignore
check "* skips a root dotfile"                 true unmatched       '*'
check "*ignore skips a root dotfile"           true unmatched       '*ignore'
check "?gitignore skips a root dotfile"        true unmatched       '?gitignore'
check "*?itignore skips a root dotfile"        true unmatched       '*?itignore'
check ".* matches a root dotfile"              false all-skippable '.*'
branch +.md
check "*.md skips a file named .md"            true unmatched       '*.md'
branch +.github/ISSUE_TEMPLATE/bug.md
check "**/*.md skips .github/"                 true unmatched       '**/*.md'
check ".github/ISSUE_TEMPLATE/** matches"      false all-skippable '.github/ISSUE_TEMPLATE/**'

echo
echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
