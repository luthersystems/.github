#!/usr/bin/env bash
# The GitHub App path of go-private-modules: which repositories the token
# must read, and how git sends it.
#
# Why an App token and not a deploy key: a deploy key reads one repository,
# never expires and is stored in every repo that needs it (six of them, in
# common-infrastructure github-org-admin/deploy_keys.json). A read-only App,
# installed only on the private module repositories, mints a token per job
# that reads just the repositories this job names and expires in an hour.
# The token comes from kms-app-token.cjs, which signs for it with the App's
# KMS-held key, so no key is stored in GitHub either.
#
# Usage:
#   app-token.sh repos   GOPRIVATE_IN, OWNER, REPOSITORY -> repositories=<a,b>
#                        on $GITHUB_OUTPUT: the repository names of the
#                        github.com/OWNER/<name> entries of GOPRIVATE, less
#                        the job's own repository (REPOSITORY, owner/name).
#                        Empty when that was the only one.
#   app-token.sh git     TOKEN, REPOS (a,b), OWNER -> git settings on
#                        $GITHUB_ENV that send those repositories' HTTPS
#                        URLs, and their SSH form, to HTTPS with the token.
#                        Or TOKENS, lines "<a,b> <token>" (the KMS path,
#                        one line per App), in place of TOKEN and REPOS:
#                        one call, because GIT_CONFIG_COUNT set on
#                        $GITHUB_ENV is not seen until the next step.
#
# Where the token goes: only into GIT_CONFIG_* variables on $GITHUB_ENV (a
# file in the runner's temp directory, emptied after the job), never into a
# git config file, because a self-hosted runner may keep HOME between jobs.
# The variables are added after any GIT_CONFIG_COUNT already set, so a
# caller's own GIT_CONFIG_* settings stay.
#
# Why an insteadOf to the same URL: git uses the longest insteadOf that
# matches, so this rule beats a shorter general one, such as the
# https://github.com/ -> SSH rule the SSH path of this action used to set.
# Rules of the same length or longer are removed first
# (drop-shadowing-rules.sh).
#
# KEY_DIR (default $RUNNER_TEMP/go-private-modules) holds the copy of the
# system git config, when one is needed; the tests set it.
set -euo pipefail

out="${GITHUB_OUTPUT:-/dev/stdout}"
envf="${GITHUB_ENV:-/dev/null}"

err() {
  echo "::error::$*"
  exit 1
}

owner="${OWNER:?OWNER is not set}"
self="${REPOSITORY:-}"
name_re='^[A-Za-z0-9_.-]+$'

case "${1:-}" in
repos)
  names=()
  skipped=false
  IFS=',' read -ra entries <<<"${GOPRIVATE_IN:-}"
  for e in "${entries[@]}"; do
    e="${e//[[:space:]]/}"
    [ -n "$e" ] || continue
    case "$e" in
    "github.com/$owner/"*)
      rest="${e#"github.com/$owner/"}"
      name="${rest%%/*}"
      [[ "$name" =~ $name_re ]] ||
        err "GOPRIVATE entry $e: name the repository (github.com/$owner/<repo>); the App token cannot follow a pattern"
      ;;
    github.com/*)
      err "GOPRIVATE entry $e is in another owner's repository; the App token reads only $owner's"
      ;;
    *)
      echo "::notice::GOPRIVATE entry $e is not on GitHub; the App token does not cover it"
      continue
      ;;
    esac
    # The job's own repository: its checkout already has it, and a header
    # for its URL would replace the credential a later step pushes with
    # (the security autofix job pushes its fix branch to this repository).
    # license calls security.yml with the default goprivate, its own path.
    if [ "$owner/$name" = "$self" ]; then
      echo "::notice::GOPRIVATE entry $e is this repository; the App token does not cover it"
      skipped=true
      continue
    fi
    case " ${names[*]-} " in
    *" $name "*) ;;
    *) names+=("$name") ;;
    esac
  done
  if [ "${#names[@]}" -eq 0 ] && $skipped; then
    echo "repositories=" >>"$out"
    exit 0
  fi
  [ "${#names[@]}" -gt 0 ] || err "GOPRIVATE (${GOPRIVATE_IN:-empty}) names no github.com/$owner repository for the App token"
  (
    IFS=,
    echo "repositories=${names[*]}"
  ) >>"$out"
  ;;
git)
  key_dir="${KEY_DIR:-${RUNNER_TEMP:?RUNNER_TEMP is not set}/go-private-modules}"
  if [ -n "${TOKENS:-}" ]; then
    pairs="$TOKENS"
  else
    pairs="${REPOS:?REPOS is not set} ${TOKEN:?TOKEN is not set}"
  fi
  # repos[i] is read with tokens[i].
  repos=()
  tokens=()
  while read -r list token rest; do
    [ -n "$list" ] || continue
    if [ -z "$token" ] || [ -n "$rest" ]; then
      err "token line for $list: want \"<a,b> <token>\""
    fi
    IFS=',' read -ra names <<<"$list"
    for name in "${names[@]}"; do
      [[ "$name" =~ $name_re ]] || err "repository name $name"
      repos+=("$owner/$name")
      tokens+=("$token")
    done
  done <<<"$pairs"
  [ "${#repos[@]}" -gt 0 ] || err "no repository to send a token for"

  # shellcheck source=actions/go-private-modules/drop-shadowing-rules.sh
  . "$(dirname "${BASH_SOURCE[0]}")/drop-shadowing-rules.sh"
  drop_shadowing_rules

  n="${GIT_CONFIG_COUNT:-0}"
  [[ "$n" =~ ^[0-9]+$ ]] || err "GIT_CONFIG_COUNT is $n, not a number"
  vars=()
  add() {
    vars+=("GIT_CONFIG_KEY_$n=$1" "GIT_CONFIG_VALUE_$n=$2")
    n=$((n + 1))
  }
  for i in "${!repos[@]}"; do
    repo="${repos[$i]}"
    auth="$(printf 'x-access-token:%s' "${tokens[$i]}" | base64 -w0)"
    # Actions masks the token itself; the header is another string.
    echo "::add-mask::$auth"
    url="https://github.com/$repo"
    add "url.$url.insteadOf" "$url"
    add "url.$url.insteadOf" "git@github.com:$repo"
    # git matches http.<url> settings on whole path segments, so the
    # header needs the URL with and without .git: go fetches the first,
    # a go.mod replace or a script may use the second.
    # An empty value first: git sends every extraheader that matches, and
    # an empty one clears the list. Without it, a second run of this action
    # in the same job (to replace a token about to expire, after an hour)
    # would add its header beside the expired one, and GitHub would refuse
    # the request.
    add "http.$url.extraheader" ""
    add "http.$url.extraheader" "AUTHORIZATION: basic $auth"
    add "http.$url.git.extraheader" ""
    add "http.$url.git.extraheader" "AUTHORIZATION: basic $auth"
    echo "the App token reads $repo" >&2
  done
  {
    printf '%s\n' "${vars[@]}"
    echo "GIT_CONFIG_COUNT=$n"
  } >>"$envf"
  ;;
*)
  err "usage: app-token.sh repos|git"
  ;;
esac
