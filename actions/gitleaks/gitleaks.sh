#!/usr/bin/env bash
# Scans for committed secrets with gitleaks.
#
# Why gitleaks: GitHub secret scanning and push protection are free only on
# public repos, and all 23 private luthersystems repos had none. The owner
# chose gitleaks in the shared workflow over the paid add-on (design question
# 3), so every repo gets the same scan at no cost.
#
# What it scans, by event:
#   pull_request  the commits the PR adds (base..head), so a secret that is
#                 added and then deleted in a later commit is still caught:
#                 it is in history once the PR merges.
#   push          the commits the push adds (before..after).
#   other         the files at HEAD (a scheduled run). Not history: a secret
#                 in old history that was rotated would fail every run, and
#                 the PR scan already checked each commit as it came in.
#
# Why it checks that the scan happened: gitleaks v8.30.1 exits 0 with "no
# leaks found" when git cannot read the range or stops partway. With a
# checkout of depth 1, every PR and push scan in every repo read no commit
# and passed, from 2026-10-22 until this check was added. So a range that is
# not in the clone, an error from git, and a scan of fewer commits than the
# range has to scan each fail here.
#
# How it reads what gitleaks skips in a commit range. gitleaks reads `git log
# -p`, which shows no diff for a merge commit and "Binary files differ" for a
# file with a NUL byte, so a key typed while resolving a merge, or saved in
# such a file, went unread. Those files are written out whole and scanned as
# files, the way a scheduled run scans HEAD. Why not a merge diff in the log
# (--remerge-diff): gitleaks loses the commit when a conflict note in it holds
# the word "commit", and git has none for a merge of three branches.
#
# A line in .gitattributes cannot mark a file binary here, and an inline
# gitleaks:allow comment is ignored: either would hide a secret with no trace
# in the log. A file that is UTF-16 is not read: gitleaks cannot decode it.
#
# A false positive goes in .gitleaksignore as file:rule:line, or in the repo's
# .gitleaks.toml allowlist; both are read from the repo root. The fingerprint
# in the log starts with the commit ID. Leave that out: a squash merge gives the
# line a new commit, and the push to main would fail on it again.
# Secrets are redacted in the log.
#
# Env: EVENT, BASE, HEAD, BEFORE, AFTER (from the workflow), FETCH_TOKEN
# (optional: reads the repository when the checkout lacks the range).
set -uo pipefail

zero=0000000000000000000000000000000000000000
# gitleaks exits 1 on its own errors too (a bad config), so a found secret
# gets its own code. Otherwise a scan that never ran would read as "found a
# secret" and send someone to rotate a key that never leaked.
leak=99
common=(--no-banner --no-color --redact -v --ignore-gitleaks-allow --exit-code "$leak")
# git's empty tree. Attributes are read from it, not from the checkout, so git
# decides by content alone what is binary. gitleaks' own git log inherits it.
export GIT_ATTR_SOURCE=4b825dc642cb6eb9a060e54bf8d69288fbee4904

not_scanned() {
  echo "::error title=gitleaks did not scan::$1"
  exit 1
}

# git fetch with FETCH_TOKEN, given through the environment so that it is in
# no process list and no config file a self-hosted runner would keep.
fetch() {
  if [ -n "${FETCH_TOKEN:-}" ]; then
    local auth
    auth="$(printf 'x-access-token:%s' "$FETCH_TOKEN" | base64 | tr -d '\n')"
    echo "::add-mask::$auth"
    # The empty value first drops any header the checkout left behind: two
    # Authorization headers make GitHub refuse the request.
    local key="http.${GITHUB_SERVER_URL:-https://github.com}/.extraheader"
    GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0="$key" GIT_CONFIG_VALUE_0="" \
      GIT_CONFIG_KEY_1="$key" GIT_CONFIG_VALUE_1="AUTHORIZATION: basic $auth" \
      git fetch --quiet --no-tags "$@"
  else
    git fetch --quiet --no-tags "$@"
  fi
}

# Makes the range readable, or fails. The workflow asks checkout for the full
# history, but a caller that pins an older commit of security.yml still gets
# depth 1 with this action at @v1, so a shallow clone is completed here
# rather than failing that caller's every PR. A shallow clone is always
# completed, even when both ends are present: its cut-off commits look like
# roots, so a log of the range can hold old commits or miss new ones.
need_range() {
  local from="$1" to="$2" sha
  if [ "$(git rev-parse --is-shallow-repository)" = true ]; then
    echo "gitleaks: the checkout is shallow; fetching the history of $from..$to"
    fetch --unshallow origin "$from" "$to" ||
      not_scanned "The checkout is shallow and the history of $from..$to could not be fetched. Check out with fetch-depth: 0."
  fi
  for sha in "$from" "$to"; do
    git cat-file -e "$sha^{commit}" 2>/dev/null && continue
    # A force push leaves BEFORE on no branch, so a full clone lacks it;
    # GitHub still serves it by its SHA.
    echo "gitleaks: fetching commit $sha, which is on no branch of the clone"
    fetch origin "$sha" || not_scanned "Commit $sha is not in the clone and could not be fetched."
  done
}

leaked() {
  echo "::error title=gitleaks found a secret::Rotate it first, then remove it. A false positive goes in .gitleaksignore: the fingerprint in the log, without the commit ID in front (file:rule:line)."
  exit 1
}

# check_status STATUS: stop on a finding or on a gitleaks error.
check_status() {
  case "$1" in
    0) ;;
    "$leak") leaked ;;
    *) echo "::error title=gitleaks failed::gitleaks exited $1, so nothing was scanned"
       exit 1 ;;
  esac
}

# The files of commit $1 that `git log -p` does not show, NUL separated: for a
# merge, each file that differs from every parent (a file taken from one
# parent was read in that parent's own commit); otherwise, each binary file.
unread_files() {
  local sha="$1"
  if git rev-parse -q --verify "$sha^2" >/dev/null; then
    git diff-tree -r -c --no-commit-id --name-only -z "$sha"
  else
    # numstat prints "-<tab>-<tab>path" for a binary file.
    git diff-tree -r --root --no-commit-id --no-renames --numstat -z "$sha" |
      sed -zn 's/^-\t-\t//p'
  fi
}

# Scans the files of unread_files for each commit of range $1.
scan_unread() {
  local range="$1" sha path entry config n=0 status
  local repo="$PWD"
  # The files are scanned from a directory outside the repo, so name the
  # repo's settings. With none, name the defaults: otherwise gitleaks would
  # read a .gitleaks.toml among the files it is to scan.
  config="$repo/.gitleaks.toml"
  if [ ! -f "$config" ]; then
    config="$tmp/default.toml"
    printf '[extend]\nuseDefault = true\n' >"$config"
  fi
  git rev-list "$range" >"$tmp/commits" || not_scanned "git could not list the commits of $range."
  while read -r sha; do
    unread_files "$sha" >"$tmp/paths" || not_scanned "git could not list the files of commit $sha."
    [ -s "$tmp/paths" ] || continue
    mkdir -p "$tmp/$sha"
    while IFS= read -r -d '' path; do
      # The type tells a file from a submodule, and a deleted file has none.
      entry="$(git --literal-pathspecs ls-tree "$sha" -- "$path")" || not_scanned "git could not read commit $sha."
      case "$entry" in *" blob "*) ;; *) continue ;; esac
      # gitleaks would obey this one instead of scanning it.
      [ "$path" != .gitleaksignore ] || continue
      if ! mkdir -p "$tmp/$sha/$(dirname "$path")" || ! git cat-file blob "$sha:$path" >"$tmp/$sha/$path"; then
        not_scanned "$path of commit $sha could not be read."
      fi
      n=$((n + 1))
    done <"$tmp/paths"
    echo "gitleaks: scanning the merged or binary files of commit $sha"
    status=0
    (cd "$tmp/$sha" && gitleaks dir "${common[@]}" --config "$config" --gitleaks-ignore-path "$repo" . 2>&1) || status=$?
    check_status "$status"
    rm -rf "${tmp:?}/$sha"
  done <"$tmp/commits"
  echo "gitleaks: scanned $n merged or binary file(s) of $range"
}

from="" to=""
case "${EVENT:-}" in
  pull_request | pull_request_target)
    from="${BASE:-}" to="${HEAD:-}"
    # Without both ends there is no range, and scanning only the files at
    # HEAD would miss a secret the PR adds and then deletes.
    if [ -z "$from" ] || [ -z "$to" ]; then not_scanned "The pull request event names no base or head commit."; fi ;;
  push)
    # The first push of a branch has no BEFORE, so its files are scanned
    # instead. Callers run on pushes to main only, so that is a new repo;
    # every other branch is scanned commit by commit in its PR.
    if [ -n "${BEFORE:-}" ] && [ "$BEFORE" != "$zero" ]; then from="$BEFORE" to="${AFTER:-}"; fi ;;
esac

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
log="$tmp/log"
status=0
if [ -z "$from" ]; then
  echo "gitleaks: scanning the files at HEAD"
  gitleaks dir "${common[@]}" . 2>&1 || status=$?
  check_status "$status"
  exit 0
fi

need_range "$from" "$to"
range="$from..$to"
echo "gitleaks: scanning commits $range"
gitleaks git "${common[@]}" --log-opts="$range" . 2>&1 | tee "$log" || status=$?
check_status "$status"

# gitleaks stops reading at the first error line from git, and still exits 0.
if grep -qE ' ERR .*(\[git\]|stderr is not empty)' "$log"; then
  not_scanned "git reported an error during the scan of $range (see the log), so some commits were not read."
fi
# Compare with git's own count of the commits that add text. gitleaks counts
# those and a few more (a commit that only removes lines), so fewer means that
# it stopped early: git was killed, or its output could not be parsed. 0 is
# right for a range that only renames, deletes files or adds binary ones.
scanned="$(sed -nE 's/.* ([0-9]+) commits scanned\..*/\1/p' "$log" | tail -1)"
adds="$(git log --format=tformat:commit --numstat "$range" |
  awk '/^commit$/ { seen = 0 } $1 ~ /^[1-9][0-9]*$/ && !seen { seen = 1; n++ } END { print n + 0 }')" ||
  not_scanned "git could not list the commits of $range."
[ -n "$scanned" ] || not_scanned "gitleaks did not say how many commits it scanned."
if [ "$scanned" -lt "$adds" ]; then
  not_scanned "$range has $adds commit(s) that add text, and gitleaks scanned only $scanned."
fi
echo "gitleaks: scanned $scanned commit(s) of $range, $adds of which add text"
scan_unread "$range"
