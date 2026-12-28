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
# How it closes the ways past the scan. gitleaks reads `git log -p`, which shows
# nothing for a merge commit, so a key typed while resolving a merge went
# unread: see merge-commits.py. A line in .gitattributes cannot mark a file as
# binary, and an inline gitleaks:allow comment is ignored: either would hide a
# secret with no trace in the log.
#
# Not covered in a PR or push:
#   - a UTF-16 file. The scheduled scan does not find a key in it either,
#     because gitleaks matches bytes and does not decode it.
#   - any other file that has a NUL byte, or had one before the commit: git
#     takes it for binary and shows no lines. `git log --text` would, but a scan
#     of one 40 MB program then took 4 minutes and reported random bytes as
#     keys. The scheduled scan reads such files, except programs, archives,
#     databases and PDFs.
#   - a private key put between BEGIN and END lines that were there before: a
#     diff holds only the new lines, and gitleaks knows such a key by its BEGIN
#     line. The scheduled scan of the whole files finds it.
#   - .gitleaks.toml, which gitleaks never scans.
#   - a file whose name ends with a backslash: gitleaks cannot parse the
#     quotes that git puts around it. The scheduled scan reads it.
#   - a key that moves out of a path that .gitleaks.toml allows: by a rename,
#     which has no new lines, or by a merge that repeats a line of such a file.
#     The scheduled scan finds it.
#
# A false positive goes in an allowlist in the repo's .gitleaks.toml that
# matches its value, or in .gitleaksignore as file:rule:line, which also lets a
# later key on that line pass. Leave out the commit ID that the log puts in
# front: a squash merge gives the line a new commit, and the push to main would
# fail on it again. Secrets are redacted in the log.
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
# gitleaks takes any warning on git's stderr for an error, and bash, which runs
# the git of wrap_git, warns about a locale that the runner does not have.
export LC_ALL=C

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
  echo "::error title=gitleaks found a secret::Rotate it first, then remove it. A false positive goes in .gitleaks.toml as an allowed value, or in .gitleaksignore as the fingerprint in the log without the commit ID in front (file:rule:line)."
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

# Only the commit ID, without the author, date and message. gitleaks loses the
# commit when a line of the message is over 64 KB or it cannot parse the date,
# and nobody could repair such a commit on main. %x20 is a space: gitleaks
# splits its --log-opts at spaces.
header="--format=commit%x20%H"

# scan_commits NAME LOG_ARGS: scan the commits that `git log LOG_ARGS` lists.
scan_commits() {
  local name="$1" args="$2" log="$tmp/log" status=0 scanned adds
  rm -f "$tmp/log-ended"
  PATH="$tmp/bin:$PATH" gitleaks git "${common[@]}" --log-opts="$header $args" . 2>&1 | tee "$log" || status=$?
  check_status "$status"
  # gitleaks stops reading at the first error line from git, and still exits 0.
  if [ ! -e "$tmp/log-ended" ] || grep -qE ' ERR .*(\[git\]|stderr is not empty)' "$log"; then
    not_scanned "git failed during the scan of $name (see the log), so some commits were not read."
  fi
  # Compare with git's own count of the commits that add text. gitleaks counts
  # those and a few more (a commit that only removes lines), so fewer means
  # that it could not parse git's output. 0 is right for a range that only
  # renames, deletes files or adds binary ones.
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

# An older git ignores GIT_ATTR_SOURCE without a word.
version="$(git version | sed -E 's/^git version ([0-9]+\.[0-9]+).*/\1/')"
if ! printf '2.41\n%s\n' "$version" | sort -VC; then
  not_scanned "git $version is too old: a .gitattributes line could hide a file from the scan. Install git 2.41 or later."
fi
need_range "$from" "$to"
range="$from..$to"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
wrap_git
echo "gitleaks: scanning commits $range"
scan_commits "$range" "$range"

# merge-commits.py says why. Its objects are kept out of the clone, which a
# self-hosted runner uses again.
objects="$(git rev-parse --path-format=absolute --git-path objects)" || not_scanned "git could not find its objects."
mkdir "$tmp/objects"
export GIT_ALTERNATE_OBJECT_DIRECTORIES="$objects" GIT_OBJECT_DIRECTORY="$tmp/objects"
python3 -I "$(dirname "${BASH_SOURCE[0]}")/merge-commits.py" "$range" >"$tmp/merges" ||
  not_scanned "The merge commits of $range could not be read."
if [ -s "$tmp/merges" ]; then
  sed 's/^\(.*\) \(.*\)$/gitleaks: merge \1 is scanned as commit \2/' "$tmp/merges"
  scan_commits "the merges in $range" "--no-walk $(cut -d' ' -f2 "$tmp/merges" | paste -sd' ')"
fi
