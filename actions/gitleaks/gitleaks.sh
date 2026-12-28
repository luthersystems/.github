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
# not in the clone, an error from git, and a scan of no commits when the range
# adds text each fail here.
#
# A false positive goes in .gitleaksignore (its fingerprint, from the log) or
# the repo's .gitleaks.toml allowlist; gitleaks reads both from the repo root.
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
common=(--no-banner --no-color --redact -v --exit-code "$leak")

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

from="" to=""
case "${EVENT:-}" in
  pull_request | pull_request_target)
    from="${BASE:-}" to="${HEAD:-}"
    # Without both ends there is no range, and scanning only the files at
    # HEAD would miss a secret the PR adds and then deletes.
    if [ -z "$from" ] || [ -z "$to" ]; then not_scanned "The pull request event names no base or head commit."; fi ;;
  push)
    # A new branch has no BEFORE, so its files are scanned instead.
    if [ -n "${BEFORE:-}" ] && [ "$BEFORE" != "$zero" ]; then from="$BEFORE" to="${AFTER:-}"; fi ;;
esac

log="$(mktemp)"
trap 'rm -f "$log"' EXIT
status=0
if [ -n "$from" ]; then
  need_range "$from" "$to"
  range="$from..$to"
  echo "gitleaks: scanning commits $range"
  gitleaks git "${common[@]}" --log-opts="$range" . 2>&1 | tee "$log" || status=$?
else
  echo "gitleaks: scanning the files at HEAD"
  gitleaks dir "${common[@]}" . 2>&1 | tee "$log" || status=$?
fi

case "$status" in
  0) ;;
  "$leak") echo "::error title=gitleaks found a secret::Rotate it first, then remove it. A false positive goes in .gitleaksignore (the fingerprint is in the log)."
     exit 1 ;;
  *) echo "::error title=gitleaks failed::gitleaks exited $status, so nothing was scanned"
     exit 1 ;;
esac
[ -n "$from" ] || exit 0

# gitleaks stops reading at the first error line from git, and still exits 0.
if grep -qE ' ERR .*(\[git\]|stderr is not empty)' "$log"; then
  not_scanned "git reported an error during the scan of $range (see the log), so some commits were not read."
fi
# gitleaks counts the commits that add text, so 0 is right for a range that
# only deletes, renames, merges or adds binary files. Compare with git's own
# count of such commits: only "some to scan, none scanned" is a failure.
scanned="$(sed -nE 's/.* ([0-9]+) commits scanned\..*/\1/p' "$log" | tail -1)"
adds="$(git log --format=tformat:commit --numstat "$range" |
  awk '/^commit$/ { seen = 0 } $1 ~ /^[1-9][0-9]*$/ && !seen { seen = 1; n++ } END { print n + 0 }')" ||
  not_scanned "git could not list the commits of $range."
[ -n "$scanned" ] || not_scanned "gitleaks did not say how many commits it scanned."
if [ "$adds" -gt 0 ] && [ "$scanned" -eq 0 ]; then
  not_scanned "$range has $adds commit(s) that add text, and gitleaks scanned none."
fi
echo "gitleaks: scanned $scanned of the $adds commit(s) in $range that add text"
