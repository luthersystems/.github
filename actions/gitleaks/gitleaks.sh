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
# How it reads what gitleaks skips. gitleaks reads `git log -p`, which shows
# "Binary files differ" for a file with a NUL byte, and nothing for a merge
# commit, so a key saved in such a file or typed while resolving a merge went
# unread. --text shows every file as text, whatever .gitattributes says. For
# merges see merge_commits. An inline gitleaks:allow comment is ignored: it
# would hide a secret with no trace in the log.
#
# Not covered: a UTF-16 file, because gitleaks matches bytes and does not
# decode it, and a private key put between BEGIN and END lines that were there
# before, because a diff holds only the new lines and gitleaks knows such a key
# by its BEGIN line. The scheduled scan of the whole files finds the second.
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

# gitleaks does not report how its `git log` ended, so a git that was killed
# (out of memory) looks like the end of the range. This `git`, first in PATH
# for gitleaks only, notes each log that ended well.
wrap_git() {
  local real
  real="$(command -v git)"
  mkdir "$tmp/bin"
  cat >"$tmp/bin/git" <<EOF
#!/usr/bin/env bash
"$real" "\$@" || exit
case " \$* " in *" log "*) touch "$tmp/log-ended" ;; esac
EOF
  chmod +x "$tmp/bin/git"
}

# scan_commits NAME LOG_ARGS: scan the commits that `git log LOG_ARGS` lists.
scan_commits() {
  local name="$1" args="$2" log="$tmp/log" status=0 scanned adds
  rm -f "$tmp/log-ended"
  PATH="$tmp/bin:$PATH" gitleaks git "${common[@]}" --log-opts="--text $args" . 2>&1 | tee "$log" || status=$?
  check_status "$status"
  # gitleaks stops reading at the first error line from git, and still exits 0.
  if [ ! -e "$tmp/log-ended" ] || grep -qE ' ERR .*(\[git\]|stderr is not empty)' "$log"; then
    not_scanned "git failed during the scan of $name (see the log), so some commits were not read."
  fi
  # Compare with git's own count of the commits that add text. gitleaks counts
  # those and a few more (a commit that only removes lines), so fewer means
  # that it could not parse git's output. 0 is right for a range that only
  # renames or deletes files.
  scanned="$(sed -nE 's/.* ([0-9]+) commits scanned\..*/\1/p' "$log" | tail -1)"
  # shellcheck disable=SC2086 # args is a list of words, as it is for gitleaks
  adds="$(git log --format=tformat:commit --numstat $args |
    awk '/^commit$/ { seen = 0 } $1 ~ /^[1-9][0-9]*$/ && !seen { seen = 1; n++ } END { print n + 0 }')" ||
    not_scanned "git could not list the commits of $name."
  [ -n "$scanned" ] || not_scanned "gitleaks did not say how many commits it scanned."
  if [ "$scanned" -lt "$adds" ]; then
    not_scanned "$name has $adds commit(s) that add text, and gitleaks scanned only $scanned."
  fi
  echo "gitleaks: scanned $scanned commit(s) of $name, $adds of which add text"
}

# Makes, for each merge in range $1, a commit whose diff is the lines that are
# in no parent of the merge, and sets merges to their IDs.
#
# Why a made-up commit: gitleaks can only read the diff between a commit and
# one parent. Against either parent of a merge, that is the whole other branch,
# with its old, already handled findings. git's own merge diffs do not work:
# gitleaks cannot parse -c, and --remerge-diff has none for a merge of three
# branches and holds notes that gitleaks takes for the start of a commit. Here
# the parent is the merge itself with each new line blanked, so the file names
# and line numbers of a finding are right.
merge_commits() {
  local range="$1" sha parents parent path meta mode type blob base made
  # Kept out of the clone, which on a self-hosted runner is used again.
  local objects
  objects="$(git rev-parse --path-format=absolute --git-path objects)" || return 1
  mkdir "$tmp/objects"
  export GIT_ALTERNATE_OBJECT_DIRECTORIES="$objects" GIT_OBJECT_DIRECTORY="$tmp/objects"
  export GIT_AUTHOR_NAME=gitleaks GIT_AUTHOR_EMAIL=gitleaks@localhost
  export GIT_COMMITTER_NAME=gitleaks GIT_COMMITTER_EMAIL=gitleaks@localhost
  merges=""
  git rev-list --min-parents=2 --parents "$range" >"$tmp/merges" || return 1
  while read -r sha parents; do
    # The files that differ from every parent. A file taken from one parent
    # was read in the commit it came from.
    git diff-tree -r -c --no-commit-id --name-only -z "$sha" >"$tmp/paths" || return 1
    [ -s "$tmp/paths" ] || continue
    # The old lines: every line of every file that the merge changed or
    # deleted from a parent. Not only the file of the same name, because the
    # other side of the merge may have renamed it.
    for parent in $parents; do
      git diff-tree -r --no-renames --diff-filter=DMT "$parent" "$sha" || return 1
    done | awk '{ print $3 }' | sort -u | git cat-file --batch >"$tmp/old" || return 1
    : >"$tmp/index-info"
    while IFS= read -r -d '' path; do
      # A deleted file has no entry, and a submodule is not a blob.
      meta="$(git --literal-pathspecs ls-tree --format='%(objectmode) %(objecttype) %(objectname)' "$sha" -- "$path")" || return 1
      read -r mode type blob <<<"$meta"
      [ "$type" = blob ] || continue
      git cat-file blob "$blob" >"$tmp/new" || return 1
      LC_ALL=C awk -v old="$tmp/old" '
        BEGIN { while ((getline line < old) > 0) seen[line] = 1 }
        { print ($0 in seen) ? $0 : "" }' "$tmp/new" >"$tmp/base" || return 1
      # awk ends every line. If the file does not end its last one, that line
      # would differ and count as new.
      if [ -n "$(tail -c 1 "$tmp/new" | tr '\0' x)" ]; then truncate -s -1 "$tmp/base" || return 1; fi
      base="$(git hash-object -w --no-filters "$tmp/base")" || return 1
      printf '%s %s\t%s\0' "$mode" "$base" "$path" >>"$tmp/index-info"
    done <"$tmp/paths"
    [ -s "$tmp/index-info" ] || continue
    rm -f "$tmp/index"
    base="$(
      export GIT_INDEX_FILE="$tmp/index"
      git read-tree "$sha" && git update-index -z --index-info <"$tmp/index-info" && git write-tree
    )" || return 1
    base="$(git commit-tree -m "$sha without its new lines" "$base")" || return 1
    made="$(git commit-tree -p "$base" -m "merge $sha" "$sha^{tree}")" || return 1
    echo "gitleaks: merge $sha is scanned as commit $made"
    merges="$merges $made"
  done <"$tmp/merges"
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
    # instead, not its history: a project that moves to a new repo can bring
    # old, rotated secrets, and the push cannot be fixed. Callers run on
    # pushes to main only, so every other branch is scanned in its PR.
    if [ -n "${BEFORE:-}" ] && [ "$BEFORE" != "$zero" ]; then from="$BEFORE" to="${AFTER:-}"; fi ;;
esac

if [ -z "$from" ]; then
  echo "gitleaks: scanning the files at HEAD"
  status=0
  gitleaks dir "${common[@]}" . 2>&1 || status=$?
  check_status "$status"
  exit 0
fi

need_range "$from" "$to"
range="$from..$to"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
wrap_git
echo "gitleaks: scanning commits $range"
scan_commits "$range" "$range"
merge_commits "$range" || not_scanned "git could not read the merge commits of $range."
if [ -n "$merges" ]; then scan_commits "the merges in $range" "--no-walk$merges"; fi
