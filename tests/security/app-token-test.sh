#!/usr/bin/env bash
# Tests actions/go-private-modules/app-token.sh: GOPRIVATE becomes the list
# of repositories the App token reads, and git then sends exactly those
# repositories' URLs to HTTPS with the token, through GIT_CONFIG_*
# variables, even where another git rule would send them elsewhere.
#
# Needs on PATH: bash, git, base64. The token is fake text.
# Run from the repo root: tests/security/app-token-test.sh
set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
script="$root/actions/go-private-modules/app-token.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fails=0

# Start from no GIT_CONFIG_* settings, whatever the shell running the tests
# has (the offset case sets its own).
while IFS='=' read -r k _; do
  case "$k" in GIT_CONFIG_*) unset "$k" ;; esac
done < <(env)

fail() {
  echo "FAIL: $*"
  fails=$((fails + 1))
}

token=ghs_faketoken123
header="AUTHORIZATION: basic $(printf 'x-access-token:%s' "$token" | base64 -w0)"

# repos <case> <goprivate> [repository]: runs the repos step as a job of
# that repository (default luthersystems/metrics); the output is in
# $work/<case>/out.
repos() {
  local d="$work/$1"
  mkdir -p "$d"
  : >"$d/out"
  OWNER=luthersystems REPOSITORY="${3:-luthersystems/metrics}" GOPRIVATE_IN="$2" GITHUB_OUTPUT="$d/out" \
    bash "$script" repos >"$d/log" 2>&1
}

expect_repos() {
  if repos "$1" "$2" "${4:-}"; then
    [ "$(cat "$work/$1/out")" = "repositories=$3" ] || fail "$1: got $(cat "$work/$1/out"), want $3"
  else
    fail "$1: failed: $(cat "$work/$1/log")"
  fi
}

expect_repos_fail() {
  if repos "$1" "$2"; then
    fail "$1: passed"
  fi
  grep -q "$3" "$work/$1/log" || fail "$1: wrong reason: $(cat "$work/$1/log")"
  [ -s "$work/$1/out" ] && fail "$1: wrote an output"
}

expect_repos one 'github.com/luthersystems/license' license
expect_repos two ' github.com/luthersystems/substrate/sub/pkg , github.com/luthersystems/license,github.com/luthersystems/substrate' substrate,license
expect_repos other-host 'bitbucket.org/luthersystems/*,github.com/luthersystems/license' license
grep -q '::notice::GOPRIVATE entry bitbucket.org' "$work/other-host/log" || fail "other-host: no notice"
# The job's own repository is left out (license runs security.yml with the
# default goprivate); when it was the only one, the list is empty.
expect_repos self 'github.com/luthersystems/license,github.com/luthersystems/substrate' substrate luthersystems/license
expect_repos self-only 'github.com/luthersystems/license' '' luthersystems/license
grep -q 'is this repository' "$work/self-only/log" || fail "self-only: no notice"
expect_repos_fail glob 'github.com/luthersystems/*' 'name the repository'
expect_repos_fail owner 'github.com/someone/license' "another owner"
expect_repos_fail empty '' 'names no github.com/luthersystems repository'
expect_repos_fail only-other 'bitbucket.org/x/y' 'names no github.com/luthersystems repository'

# git <case> <repos> [VAR=value ...]: runs the git step in the case's own git
# config, then loads what it wrote to GITHUB_ENV into $work/<case>/vars.
git_step() {
  local r="$2" d="$work/$1"
  shift 2
  mkdir -p "$d"
  touch "$d/gitconfig" "$d/system"
  : >"$d/env"
  env "$@" OWNER=luthersystems TOKEN="$token" REPOS="$r" KEY_DIR="$d/keys" \
    GIT_CONFIG_GLOBAL="$d/gitconfig" GIT_CONFIG_SYSTEM="$d/system" GITHUB_ENV="$d/env" \
    bash "$script" git >"$d/log" 2>&1
}

# genv <case> <command...>: runs a git command with the case's config and the
# variables the git step wrote (and any that were set before it).
genv() {
  local d="$work/$1"
  shift
  (
    export GIT_CONFIG_GLOBAL="$d/gitconfig" GIT_CONFIG_SYSTEM="$d/system"
    [ -f "$d/pre" ] && while IFS='=' read -r k v; do export "$k=$v"; done <"$d/pre"
    while IFS='=' read -r k v; do export "$k=$v"; done <"$d/env"
    "$@"
  )
}

# Pass: two repositories, both URL forms, both header URLs; nothing else.
if git_step basic license,substrate; then
  for r in license substrate; do
    [ "$(genv basic git ls-remote --get-url "https://github.com/luthersystems/$r")" = "https://github.com/luthersystems/$r" ] ||
      fail "basic: $r's https URL"
    [ "$(genv basic git ls-remote --get-url "git@github.com:luthersystems/$r")" = "https://github.com/luthersystems/$r" ] ||
      fail "basic: $r's ssh URL"
    for u in "https://github.com/luthersystems/$r" "https://github.com/luthersystems/$r.git"; do
      [ "$(genv basic git config --get-urlmatch http.extraheader "$u/info/refs")" = "$header" ] ||
        fail "basic: no header for $u"
    done
  done
  genv basic git config --get-urlmatch http.extraheader https://github.com/luthersystems/other/info/refs >/dev/null &&
    fail "basic: a header for another repository"
  genv basic git config --get-urlmatch http.extraheader https://github.com/luthersystems/license-tools/info/refs >/dev/null &&
    fail "basic: a header for a repository whose name starts with license"
  grep -qx 'GIT_CONFIG_COUNT=12' "$work/basic/env" || fail "basic: GIT_CONFIG_COUNT"
  [ -s "$work/basic/gitconfig" ] && fail "basic: wrote the global git config"
  grep -rq "$token" "$work/basic/gitconfig" "$work/basic/system" && fail "basic: the token is in a config file"
  grep -q "$token" "$work/basic/log" && fail "basic: the log shows the token"
  grep -q "::add-mask::${header#AUTHORIZATION: basic }" "$work/basic/log" || fail "basic: the header is not masked"
  grep -q 'GIT_CONFIG_SYSTEM' "$work/basic/env" && fail "basic: GIT_CONFIG_SYSTEM with no system rule"
else
  fail "basic: the script failed: $(cat "$work/basic/log")"
fi

# Pass: GIT_CONFIG_* settings set before the step are kept.
mkdir -p "$work/offset"
printf 'GIT_CONFIG_COUNT=1\nGIT_CONFIG_KEY_0=core.autocrlf\nGIT_CONFIG_VALUE_0=input\n' >"$work/offset/pre"
if git_step offset license GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.autocrlf GIT_CONFIG_VALUE_0=input; then
  grep -qx 'GIT_CONFIG_KEY_1=url.https://github.com/luthersystems/license.insteadOf' "$work/offset/env" ||
    fail "offset: the first new setting is not number 1"
  grep -qx 'GIT_CONFIG_COUNT=7' "$work/offset/env" || fail "offset: GIT_CONFIG_COUNT"
  [ "$(genv offset git config core.autocrlf)" = input ] || fail "offset: the earlier setting was lost"
  [ "$(genv offset git config --get-urlmatch http.extraheader https://github.com/luthersystems/license/info/refs)" = "$header" ] ||
    fail "offset: no header"
else
  fail "offset: the script failed: $(cat "$work/offset/log")"
fi

# Pass: a second run (a fresh token, an hour on) replaces the first run's
# header. git sends every extraheader that matches, so the second run must
# clear the list (an empty value) before it adds its own; otherwise GitHub
# would see the expired token beside the new one.
d="$work/refresh"
mkdir -p "$d"
touch "$d/gitconfig" "$d/system"
cp "$work/basic/env" "$d/pre"
: >"$d/env"
mapfile -t first <"$d/pre"
# A second token whose header has no base64 padding: genv reads the env file
# with IFS='=', which drops a trailing "=".
if env "${first[@]}" OWNER=luthersystems TOKEN="${token}23" REPOS=license KEY_DIR="$d/keys" \
  GIT_CONFIG_GLOBAL="$d/gitconfig" GIT_CONFIG_SYSTEM="$d/system" GITHUB_ENV="$d/env" \
  bash "$script" git >"$d/log" 2>&1; then
  newheader="AUTHORIZATION: basic $(printf 'x-access-token:%s' "${token}23" | base64 -w0)"
  for k in http.https://github.com/luthersystems/license.extraheader http.https://github.com/luthersystems/license.git.extraheader; do
    vals="$(genv refresh git config --get-all "$k")"
    [ "$(printf '%s\n' "$vals" | grep -cx "$header")" = 1 ] || fail "refresh: $k lost the first run's header (test setup)"
    [ "$(printf '%s\n' "$vals" | tail -n 2 | head -n 1)" = "" ] || fail "refresh: $k is not cleared before the new header"
    [ "$(printf '%s\n' "$vals" | tail -n 1)" = "$newheader" ] || fail "refresh: $k does not end with the new header"
  done
else
  fail "refresh: the script failed: $(cat "$d/log")"
fi

expect_git_fail() {
  if git_step "$@"; then
    fail "$1: passed"
  fi
  [ -s "$work/$1/env" ] && fail "$1: wrote to GITHUB_ENV"
}
expect_git_fail badcount license GIT_CONFIG_COUNT=x
grep -q 'not a number' "$work/badcount/log" || fail "badcount: wrong reason: $(cat "$work/badcount/log")"
expect_git_fail badname 'license,../x'
grep -q 'repository name' "$work/badname/log" || fail "badname: wrong reason: $(cat "$work/badname/log")"

# Pass: a general global rule (the SSH path's https://github.com/ -> SSH) is
# beaten by the longer rule and kept for other repositories; a global rule
# for the exact URL is removed; a system rule for the exact URL, as
# luthersystems/build-go has, is left out of the copy later steps read.
d="$work/rules"
mkdir -p "$d"
printf '[url "git@github.com:"]\n\tinsteadOf = https://github.com/\n[url "git@github.com:luthersystems/license.git"]\n\tinsteadOf = https://github.com/luthersystems/license\n' >"$d/gitconfig.pre"
cat >"$d/system.pre" <<'EOF'
[url "git@github.com:luthersystems/substrate.git"]
	insteadOf = https://github.com/luthersystems/substrate
	insteadOf = https://github.com/luthersystems/substrate.git
[url "git@github.com:luthersystems/chainidentifier.git"]
	insteadOf = https://github.com/luthersystems/chainidentifier
[http]
	sslVerify = true
EOF
# git_step touches the files; fill them in first.
cp "$d/system.pre" "$d/system"
# A rule the SSH path left in a kept HOME (self-hosted runner) is removed
# too: it would send license to an SSH alias this job never set up.
printf '[url "git@key-luthersystems--license.github.com:luthersystems/license"]\n\tinsteadOf = https://github.com/luthersystems/license\n' >>"$d/gitconfig.pre"
cp "$d/gitconfig.pre" "$d/gitconfig"
if git_step rules license,substrate; then
  sysf="$(grep '^GIT_CONFIG_SYSTEM=' "$d/env" | cut -d= -f2-)"
  [ "$sysf" = "$d/keys/system-gitconfig" ] || fail "rules: GIT_CONFIG_SYSTEM is $sysf"
  rin() { (GIT_CONFIG_GLOBAL="$d/gitconfig" genv rules "$@"); }
  for u in https://github.com/luthersystems/license https://github.com/luthersystems/substrate https://github.com/luthersystems/substrate.git; do
    [ "$(rin git ls-remote --get-url "$u")" = "$u" ] || fail "rules: $u goes to $(rin git ls-remote --get-url "$u")"
  done
  [ "$(rin git ls-remote --get-url https://github.com/luthersystems/other)" = "git@github.com:luthersystems/other" ] ||
    fail "rules: the general rule was removed"
  [ "$(rin git ls-remote --get-url https://github.com/luthersystems/chainidentifier)" = "git@github.com:luthersystems/chainidentifier.git" ] ||
    fail "rules: a system rule for another repository was removed"
  [ "$(rin git config http.sslVerify)" = true ] || fail "rules: other system config was removed"
  grep -q 'key-luthersystems--license' "$d/gitconfig" && fail "rules: the SSH path's stale rule was kept"
  cmp -s "$d/system" "$d/system.pre" || fail "rules: the system file itself was changed"
else
  fail "rules: the script failed: $(cat "$d/log")"
fi

# Pass: the KMS path's TOKENS, one token per App, each repository with its
# own App's token, in one call.
token2=ghs_secondtoken456
header2="AUTHORIZATION: basic $(printf 'x-access-token:%s' "$token2" | base64 -w0)"
if git_step pairs '' TOKEN= REPOS= TOKENS="license,chainidentifier $token
substrate $token2"; then
  for r in license chainidentifier; do
    [ "$(genv pairs git config --get-urlmatch http.extraheader "https://github.com/luthersystems/$r/info/refs")" = "$header" ] ||
      fail "pairs: $r has not the first token"
  done
  [ "$(genv pairs git config --get-urlmatch http.extraheader https://github.com/luthersystems/substrate.git/info/refs)" = "$header2" ] ||
    fail "pairs: substrate has not the second token"
  grep -qx 'GIT_CONFIG_COUNT=18' "$work/pairs/env" || fail "pairs: GIT_CONFIG_COUNT"
  grep -q "::add-mask::${header2#AUTHORIZATION: basic }" "$work/pairs/log" || fail "pairs: the second header is not masked"
  grep -q "$token2" "$work/pairs/log" && fail "pairs: the log shows a token"
else
  fail "pairs: the script failed: $(cat "$work/pairs/log")"
fi
expect_git_fail pairs-bad '' TOKEN= REPOS= TOKENS="license $token extra"
grep -q 'want' "$work/pairs-bad/log" || fail "pairs-bad: wrong reason: $(cat "$work/pairs-bad/log")"

if [ "$fails" -gt 0 ]; then
  echo "$fails failure(s)"
  exit 1
fi
echo "all app-token cases pass"
