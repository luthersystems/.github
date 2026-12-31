#!/usr/bin/env bash
# Tests the scripts behind the security workflow's checks, each with a case
# that must fail and a case that must pass.
#
# Why both: a check that passes everything looks the same as a working check
# until the day it matters. Each failing case also asserts the reason in the
# log, so a check that fails for another reason (a crash, a missing tool)
# does not pass the test.
#
# Needs on PATH: go, govulncheck, golangci-lint, gitleaks, osv-scanner, trivy,
# semgrep, python3 >= 3.11, git. RULES names a checkout of semgrep-rules.
# Run from the repo root: tests/security/security-test.sh
set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fx="$root/tests/security/testdata"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export RUNNER_TEMP="$work"
fails=0

# expect <want: pass|fail> <name> <grep pattern for the log, or ""> -- cmd...
expect() {
  local want="$1" name="$2" pattern="$3"
  shift 4
  local log="$work/log" status=0
  "$@" >"$log" 2>&1 || status=$?
  local got=pass
  [ "$status" -eq 0 ] || got=fail
  if [ "$got" != "$want" ]; then
    echo "FAIL $name: want $want, got $got (exit $status)"
    sed 's/^/    /' "$log"
    fails=$((fails + 1))
    return
  fi
  if [ -n "$pattern" ] && ! grep -qE "$pattern" "$log"; then
    echo "FAIL $name: log does not match /$pattern/"
    sed 's/^/    /' "$log"
    fails=$((fails + 1))
    return
  fi
  echo "ok   $name"
}

# --- govulncheck -----------------------------------------------------------
gv="$root/actions/govulncheck/govulncheck.sh"
cd "$root" || exit 1
future="$(date -u -d '+30 days' +%F)"
past="$(date -u -d '-1 day' +%F)"
mkdir -p "$work/ex"
echo "GO-2022-1059 | $future | luthersystems/.github#1 | test row" >"$work/ex/live.txt"
echo "GO-2022-1059 | $past | luthersystems/.github#1 | test row" >"$work/ex/expired.txt"
echo "GO-2022-1059 | $future | not-an-issue | test row" >"$work/ex/malformed.txt"
rel() { realpath --relative-to="$root" "$1"; }

expect fail "govulncheck: called finding fails" "GO-2022-1059.*fixed in v0.3.8" -- \
  env DIRS=tests/security/testdata/go-vuln EXEMPTIONS=.github/security/none.txt bash "$gv"
expect pass "govulncheck: live exemption passes" "finding exempted::GO-2022-1059" -- \
  env DIRS=tests/security/testdata/go-vuln EXEMPTIONS="$(rel "$work/ex/live.txt")" bash "$gv"
expect fail "govulncheck: expired exemption fails" "exemption expired::GO-2022-1059 expired $past" -- \
  env DIRS=tests/security/testdata/go-vuln EXEMPTIONS="$(rel "$work/ex/expired.txt")" bash "$gv"
expect fail "govulncheck: malformed exemptions fail" "exemptions malformed" -- \
  env DIRS=tests/security/testdata/go-vuln EXEMPTIONS="$(rel "$work/ex/malformed.txt")" bash "$gv"
expect pass "govulncheck: clean module passes" "0 called finding" -- \
  env DIRS=tests/security/testdata/go-clean EXEMPTIONS= bash "$gv"
expect fail "govulncheck: binary mode reports what it finds" "not exempted::GO-2022-1059 in .*-mode=binary" -- \
  env DIRS=tests/security/testdata/go-vuln EXEMPTIONS= BINARY=true bash "$gv"
expect pass "govulncheck: binary mode honours the exemption" "finding exempted.*\\(-mode=binary" -- \
  env DIRS=tests/security/testdata/go-vuln EXEMPTIONS="$(rel "$work/ex/live.txt")" BINARY=true bash "$gv"
mkdir -p "$work/broken"
printf 'module example.com/broken\n\ngo 1.24.0\n' >"$work/broken/go.mod"
printf 'package main\n\nfunc main() { undefined() }\n' >"$work/broken/main.go"
expect fail "govulncheck: a build failure is not read as clean" "build failure, not a finding" -- \
  env DIRS="$work/broken" EXEMPTIONS= BINARY=true bash "$gv"

# --- gosec -----------------------------------------------------------------
gs="$root/actions/gosec/gosec.sh"
cd "$root" || exit 1
expect fail "gosec: a G204 finding fails" "G204" -- env DIRS=tests/security/testdata/go-gosec bash "$gs"
expect pass "gosec: a clean module passes" "" -- env DIRS=tests/security/testdata/go-clean bash "$gs"

# --- osv-scanner -----------------------------------------------------------
osv="$root/actions/osv-scan/osv-scan.sh"
mkdir -p "$work/npm" "$work/empty"
cp "$fx/npm-vuln/package-lock.json" "$work/npm/"
cd "$work/npm" || exit 1
expect fail "osv: fixable High and Critical fail" "fixable severity 9.8::minimist@1.2.5" -- bash "$osv"
ids="CVE-2021-23337 CVE-2020-8203 CVE-2026-4800 CVE-2021-44906"
for id in $ids; do
  printf '[[IgnoredVulns]]\nid = "%s"\nignoreUntil = %s\nreason = "test row"\n\n' "$id" "$future"
done >osv-scanner.toml
# osv-scanner groups aliases, and the ignore may name either alias; the gate
# must pass once every blocking group is ignored.
expect pass "osv: ignored with an expiry passes" "no fixable High or Critical" -- bash "$osv"
sed -i 's/^reason = .*//' osv-scanner.toml
expect fail "osv: ignore row with no reason fails" "has no reason" -- bash "$osv"
sed -i 's/^ignoreUntil = .*//' osv-scanner.toml
expect fail "osv: ignore row with no expiry fails" "has no ignoreUntil" -- bash "$osv"
rm osv-scanner.toml
mkdir -p "$work/excl/sub"
cp "$fx/npm-vuln/package-lock.json" "$work/excl/sub/"
cd "$work/excl" || exit 1
expect pass "osv: an excluded directory is not scanned" "no fixable High or Critical" -- env EXCLUDE=sub bash "$osv"
expect fail "osv: the same directory, not excluded, fails" "fixable severity" -- bash "$osv"
cd "$work/empty" || exit 1
expect pass "osv: no lockfile passes" "no fixable High or Critical" -- bash "$osv"
cp -r "$fx/go-vuln" "$work/empty/go"
expect pass "osv: Go is left to govulncheck" "no fixable High or Critical" -- bash "$osv"

# A pip-compile file whose pins the deps.dev resolver cannot satisfy, because
# it ignores botocore's `urllib3<1.27; python_version < "3.10"` marker.
mkdir -p "$work/pyres"
cd "$work/pyres" || exit 1
printf 'botocore==1.42.82\n    # via -r requirements.in\nurllib3==2.8.0\n    # via botocore\n' >requirements.txt
expect pass "osv: pinned requirements are not re-resolved" "no fixable High or Critical" -- bash "$osv"
# Not resolving must not mean not scanning: a vulnerable pin still fails.
printf 'pyyaml==5.3.1\n    # via -r requirements.in\n' >requirements.txt
expect fail "osv: a vulnerable requirements pin fails" "fixable severity.*pyyaml@5.3.1" -- bash "$osv"

# --- lockfile warning ------------------------------------------------------
mkdir -p "$work/nolock"
cd "$work/nolock" || exit 1
git init -q .
printf '{"dependencies": {"lodash": "^4.17.21"}}\n' >package.json
printf 'tomli>=2\n' >requirements.txt
git add . && git -c user.email=t@e -c user.name=t commit -qm x
expect pass "osv: a manifest with no lockfile warns" "package.json has dependencies but no lockfile" -- bash "$osv"
expect pass "osv: an unpinned requirements file warns" "Unpinned requirements" -- bash "$osv"
printf 'tomli>=2; python_version == "3.10"\n' >requirements.txt
expect pass "osv: a marker's == does not hide an unpinned range" "Unpinned requirements" -- bash "$osv"
printf 'requests==2.33.1\n' >requirements.txt
expect pass "osv: a hand-pinned requirements file warns" "Requirements not compiled" -- bash "$osv"

# --- security detect -------------------------------------------------------
ff="$root/actions/security-detect/find-files.sh"
det="$work/detect"
mkdir -p "$det" && cd "$det" && git init -q .
add() { mkdir -p "$(dirname "$1")" && printf '%s\n' "${2:-x}" >"$1" && git add "$1"; }
expect pass "detect: nothing to scan" "^iac=false$" -- bash "$ff"
fm="$root/actions/security-detect/find-go-modules.sh"
modules() { echo "modules: $(LC_ALL=C.UTF-8 bash "$fm" | tr '\n' ' ' | cat -v)"; }
expect pass "detect: no Go module" "^modules: $" -- modules
add scripts/dockerfile-lint.sh
expect pass "detect: a script named like a Dockerfile is not one" "^iac=false$" -- bash "$ff"
# git puts the first path in quotes, and in a UTF-8 locale grep does not print
# the second. Neither may hide a file from the scanners.
for dir in 'é "x"' $'\xe9'; do
  add "$dir/Dockerfile" 'FROM alpine'
  expect pass "detect: a Dockerfile in $(printf %q "$dir") counts" "^iac=true$" -- env LC_ALL=C.UTF-8 bash "$ff"
  git rm -rqf "$dir"
done
add $'\xe9/go.mod' "module x/latin1"
add é/go.mod "module x/utf8"
expect pass "detect: a Go module in such a directory" '^modules: M-CM-\) M-i $' -- modules
git rm -rqf $'\xe9' é
add tests/Dockerfile 'FROM alpine'
expect pass "detect: a Dockerfile counts" "^iac=true$" -- bash "$ff"
expect pass "detect: not when its directory is a Trivy skip-dir" "^iac=false$" -- env SKIP_DIRS=tests bash "$ff"
add infra/app.Dockerfile 'FROM alpine'
expect pass "detect: <x>.Dockerfile counts" "^iac=true$" -- env SKIP_DIRS=tests bash "$ff"
git rm -q --cached infra/app.Dockerfile
add cfn/stack.yaml 'AWSTemplateFormatVersion: "2010-09-09"'
expect pass "detect: a CloudFormation template counts" "^iac=true$" -- env SKIP_DIRS=tests bash "$ff"
git rm -q --cached cfn/stack.yaml
# shellcheck disable=SC2016 # a literal ARM $schema key
add arm/main.json '{"$schema": "https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#"}'
expect pass "detect: an ARM template counts" "^iac=true$" -- env SKIP_DIRS=tests bash "$ff"
git rm -q --cached arm/main.json
add k8s/pod.json '{"kind": "Pod", "apiVersion": "v1", "metadata": {"name": "x"}}'
expect pass "detect: a Kubernetes manifest in JSON counts" "^iac=true$" -- env SKIP_DIRS=tests bash "$ff"
git rm -q --cached k8s/pod.json
printf 'apiVersion: v1\nkind: Pod\n' >./-r.yaml && git add ./-r.yaml
expect pass "detect: a manifest whose name starts with - counts" "^iac=true$" -- env SKIP_DIRS=tests bash "$ff"
add pkg/tests/a.py
expect pass "detect: Python counts" "^code=true$" -- bash "$ff"
expect pass "detect: not under a Semgrep exclude, at any depth" "^code=false$" -- env EXCLUDE=tests bash "$ff"
# More paths than a pipe holds: an early exit of a reader must not turn a
# match into no match (the bug was grep -q under pipefail).
mkdir -p many && (cd many && seq -f 'f%.0f_with_a_long_name_to_fill_the_pipe.py' 1 4000 | xargs touch) && git add many
expect pass "detect: a large repo still finds code" "^code=true$" -- bash "$ff"
add go.mod "module x"
add sub/go.mod "module x/sub"
add vendor/y/go.mod "module y"
expect pass "detect: the root module and one in a directory, not a vendored one" "^modules: [.] sub $" -- modules
# Where git fails, each of these must fail, and so must Trivy's and Semgrep's
# scripts below. An empty answer skips the checks that depend on it, or passes a
# comment that hides a finding, and the gate stays green.
mkdir -p "$work/nogit" && cd "$work/nogit" || exit 1
for script in "$fm" "$ff" "$gv" "$gs"; do
  expect fail "detect: no git repository fails $(basename "$script")" "not a git repository" -- env -u DIRS bash "$script"
done
cd "$root" || exit 1

# --- trivy config ----------------------------------------------------------
tv="$root/actions/trivy-config/trivy-config.sh"
mkdir -p "$work/iac"
cp "$fx/iac-misconfig/Dockerfile" "$work/iac/"
cd "$work/iac" || exit 1
git init -q .
git add . && git -c user.email=t@e -c user.name=t commit -qm x
mkdir -p .github/security
expect fail "trivy: a High misconfiguration fails" "Trivy HIGH misconfiguration DS-0002::not exempted" -- \
  env EXEMPTIONS=.github/security/trivy-exemptions.txt bash "$tv"
echo "DS-0002 | Dockerfile | $future | luthersystems/.github#1 | test row" >.github/security/trivy-exemptions.txt
expect pass "trivy: a live exemption passes" "Trivy finding exempted::DS-0002" -- \
  env EXEMPTIONS=.github/security/trivy-exemptions.txt bash "$tv"
echo "AVD-DS-0002 | ** | $future | luthersystems/.github#1 | test row" >.github/security/trivy-exemptions.txt
expect pass "trivy: the AVD id and a ** path match too" "Trivy finding exempted::DS-0002" -- \
  env EXEMPTIONS=.github/security/trivy-exemptions.txt bash "$tv"
echo "DS-0002 | */* | $future | luthersystems/.github#1 | test row" >.github/security/trivy-exemptions.txt
expect fail "trivy: a * path stays in one directory" "DS-0002::not exempted" -- \
  env EXEMPTIONS=.github/security/trivy-exemptions.txt bash "$tv"
printf 'DS-0002\n' >.trivyignore
expect fail "trivy: a .trivyignore cannot hide a finding" "DS-0002::not exempted" -- \
  env EXEMPTIONS=.github/security/trivy-exemptions.txt bash "$tv"
rm .trivyignore
echo "DS-0002 | Dockerfile | $past | luthersystems/.github#1 | test row" >.github/security/trivy-exemptions.txt
expect fail "trivy: an expired exemption fails" "exemption expired $past" -- \
  env EXEMPTIONS=.github/security/trivy-exemptions.txt bash "$tv"
echo "DS-0002 | Dockerfile | $future | not-an-issue | test row" >.github/security/trivy-exemptions.txt
expect fail "trivy: a malformed exemption fails" "Trivy exemptions malformed" -- \
  env EXEMPTIONS=.github/security/trivy-exemptions.txt bash "$tv"
rm .github/security/trivy-exemptions.txt
expect pass "trivy: a skipped directory is not scanned" "no High or Critical misconfiguration blocks" -- \
  env SKIP_DIRS=. EXEMPTIONS= bash "$tv"
printf 'FROM alpine:3.20\nUSER 65534\n# trivy:ignore:DS-0026\nRUN true\n' >Dockerfile
git add . && git -c user.email=t@e -c user.name=t commit -qm y
expect fail "trivy: an inline ignore with no expiry fails" "Inline Trivy ignore without an expiry" -- \
  env EXEMPTIONS= bash "$tv"
sed -i 's/trivy:ignore/tfsec:ignore/' Dockerfile
git add . && git -c user.email=t@e -c user.name=t commit -qm z
expect fail "trivy: a tfsec ignore with no expiry fails" "Inline Trivy ignore without an expiry" -- \
  env EXEMPTIONS= bash "$tv"
for ignore in "# a reason first trivy:ignore:DS-0026" "# trivy:ignore:DS-0026 trivy:ignore:DS-0002:exp:$future" \
  "# trivy:ws:default:ignore:DS-0026" $'# \xc2\xa0trivy:ignore:DS-0026'; do
  printf 'FROM alpine:3.20\nUSER 65534\n%s\nRUN true\n' "$ignore" >Dockerfile
  expect fail "trivy: an ignore with no expiry fails: $ignore" "Dockerfile,line=3,title=Inline Trivy ignore without an expiry" -- \
    env EXEMPTIONS= bash "$tv"
done
printf 'FROM alpine:3.20\nUSER 65534\n# trivy:ignore:DS-0026:exp:%s\nRUN true\n' "$future" >Dockerfile
expect pass "trivy: an ignore with an expiry passes, with a skip-dir /x" "no High or Critical misconfiguration blocks" -- \
  env SKIP_DIRS=/x EXEMPTIONS= bash "$tv"
printf 'FROM alpine:3.20\nUSER 65534\nRUN true\n' >Dockerfile
# shellcheck disable=SC2016 # the backticks are the README's own text
printf 'Write `# trivy:ignore:<id>:exp:YYYY-MM-DD`, or # trivy:ignore:X in prose.\n' >README.md
mkdir -p .github/workflows .github/actions/x .github/e2e
echo '# Use trivy:ignore:<id> only with an expiry' | tee .github/workflows/x.yml >.github/actions/x/action.yml
git add . && git -c user.email=t@e -c user.name=t commit -qm w
expect pass "trivy: prose that names the syntax passes" "no High or Critical misconfiguration blocks" -- \
  env EXEMPTIONS= bash "$tv"
printf 'apiVersion: v1\nkind: Pod\nmetadata:\n  name: x # trivy:ignore:*\n' >.github/e2e/pod.yaml
git add .github/e2e
expect fail "trivy: an ignore with no expiry in a manifest in .github/ fails" ".github/e2e/pod.yaml,line=4,title=Inline Trivy ignore without an expiry" -- \
  env EXEMPTIONS= bash "$tv"
cd "$work/empty" && git init -q . || exit 1
expect pass "trivy: nothing to scan passes" "no High or Critical misconfiguration blocks" -- env EXEMPTIONS= bash "$tv"
cd "$work/nogit" || exit 1
expect fail "trivy: no git repository fails" "not a git repository" -- env EXEMPTIONS= bash "$tv"

# --- semgrep ---------------------------------------------------------------
sg="$root/actions/semgrep/semgrep.sh"
mkdir -p "$work/sast"
cp "$fx/sast-vuln/app.py" "$work/sast/"
cd "$work/sast" || exit 1
git init -q .
git add . && git -c user.email=t@e -c user.name=t commit -qm x
mkdir -p .github/security
expect fail "semgrep: an ERROR security finding fails" "Semgrep python.lang.security.audit.subprocess-shell-true::not exempted" -- \
  env RULES="$RULES" LANGS=python EXEMPTIONS=.github/security/semgrep-exemptions.txt bash "$sg"
echo "python.lang.security.audit.subprocess-shell-true | app.py | $future | luthersystems/.github#1 | test row" >.github/security/semgrep-exemptions.txt
expect pass "semgrep: a live exemption passes" "Semgrep finding exempted" -- \
  env RULES="$RULES" LANGS=python EXEMPTIONS=.github/security/semgrep-exemptions.txt bash "$sg"
sed -i "s/$future/$past/" .github/security/semgrep-exemptions.txt
expect fail "semgrep: an expired exemption fails" "exemption expired $past" -- \
  env RULES="$RULES" LANGS=python EXEMPTIONS=.github/security/semgrep-exemptions.txt bash "$sg"
rm .github/security/semgrep-exemptions.txt
expect pass "semgrep: an excluded file is not scanned" "no security finding blocks" -- \
  env RULES="$RULES" LANGS=python EXCLUDE=app.py bash "$sg"
sed -i 's/shell=True)/shell=True)  # nosemgrep/' app.py
git add . && git -c user.email=t@e -c user.name=t commit -qm y
expect fail "semgrep: a bare nosemgrep fails" "nosemgrep without a rule id" -- \
  env RULES="$RULES" LANGS=python bash "$sg"
sed -i 's/# nosemgrep$/# nosemgrep: python.lang.security.audit.subprocess-shell-true/' app.py
git add . && git -c user.email=t@e -c user.name=t commit -qm z
expect pass "semgrep: a nosemgrep naming the rule passes" "no security finding blocks" -- \
  env RULES="$RULES" LANGS=python bash "$sg"
sed -i 's/# nosemgrep: .*$/# nosem/' app.py
git add . && git -c user.email=t@e -c user.name=t commit -qm v
expect fail "semgrep: a bare nosem fails too" "nosemgrep without a rule id" -- \
  env RULES="$RULES" LANGS=python bash "$sg"
printf 'x = 1  # \xe9 nosem\n' >latin1.py
git add latin1.py
expect fail "semgrep: a bare nosem fails in a line that is not UTF-8" "file=latin1.py,.*nosemgrep without a rule id" -- \
  env LC_ALL=C.UTF-8 RULES="$RULES" LANGS=python bash "$sg"
git rm -qf latin1.py
# A path the gate prints with [ ] in it must match itself as a row, and the
# rule id must read as in the registry when the rules sit under the repo.
mkdir -p 'app/[route]'
git mv app.py 'app/[route]/route.py'
sed -i 's/  # nosem$//' 'app/[route]/route.py'
git -c user.email=t@e -c user.name=t commit -qm u
echo "python.lang.security.audit.subprocess-shell-true | app/[route]/route.py | $future | luthersystems/.github#1 | test row" >.github/security/semgrep-exemptions.txt
expect pass "semgrep: a literal path with [ ] matches itself" "Semgrep finding exempted" -- \
  env RULES="$RULES" LANGS=python EXEMPTIONS=.github/security/semgrep-exemptions.txt bash "$sg"
mkdir -p rules && cp -r "$RULES/python" rules/
expect pass "semgrep: ids are the registry's with the rules under the repo" "Semgrep finding exempted" -- \
  env RULES=rules LANGS=python EXEMPTIONS=.github/security/semgrep-exemptions.txt EXCLUDE=rules bash "$sg"
rm -rf rules .github/security/semgrep-exemptions.txt
# A .semgrepignore, or Semgrep's own default list (which skips tests/),
# must not hide a finding: exemptions go through the exemptions file.
mkdir -p tests && cp "$fx/sast-vuln/app.py" tests/app.py
printf 'tests/\n' >.semgrepignore
git add . && git -c user.email=t@e -c user.name=t commit -qm t
expect fail "semgrep: a .semgrepignore cannot hide a finding" "Semgrep setting not used.*tests/app.py|tests/app.py.*not exempted" -- \
  env RULES="$RULES" LANGS=python EXCLUDE='app' bash "$sg"
git rm -q .semgrepignore && git -c user.email=t@e -c user.name=t commit -qm s
expect fail "semgrep: code under tests/ is scanned" "file=tests/app.py,.*not exempted" -- \
  env RULES="$RULES" LANGS=python EXCLUDE='app' bash "$sg"
git rm -rq tests && git -c user.email=t@e -c user.name=t commit -qm r
cd "$work/nogit" || exit 1
expect fail "semgrep: no git repository fails" "not a git repository" -- env RULES="$RULES" bash "$sg"

# --- gitleaks --------------------------------------------------------------
gl="$root/actions/gitleaks/gitleaks.sh"
repo="$work/leak"
git init -q "$repo"
cd "$repo" || exit 1
git config user.email test@example.com
git config user.name test
echo "clean" >README
git add README && git commit -qm clean
base="$(git rev-parse HEAD)"
# A fake AWS access key id, built at run time so no commit of this repo
# holds one (push protection would refuse the push).
key="AKIA$(head -c 64 /dev/urandom | base32 | tr -dc 'A-Z2-7' | head -c 16)"
printf 'aws_access_key_id = %s\n' "$key" >config.ini
git add config.ini && git commit -qm leak
head="$(git rev-parse HEAD)"
echo "more" >>README
git add README && git commit -qm clean-again
clean="$(git rev-parse HEAD)"

expect fail "gitleaks: PR range with a key fails" "found a secret" -- \
  env EVENT=pull_request BASE="$base" HEAD="$head" bash "$gl"
# A range with one real, clean commit after the leak: only the commits the PR
# adds are scanned, so an older leak does not fail it.
expect pass "gitleaks: PR range without it passes" "" -- \
  env EVENT=pull_request BASE="$head" HEAD="$clean" bash "$gl"
expect fail "gitleaks: push range fails" "found a secret" -- \
  env EVENT=push BEFORE="$base" AFTER="$head" bash "$gl"
expect fail "gitleaks: scheduled scan of HEAD fails" "found a secret" -- env EVENT=schedule bash "$gl"
if grep -q "$key" "$work/log"; then
  echo "FAIL gitleaks: the log shows the secret (it must be redacted)"
  fails=$((fails + 1))
else
  echo "ok   gitleaks: the log redacts the secret"
fi
# The fingerprint of a file finding is file:rule:line.
echo "config.ini:aws-access-token:1" >.gitleaksignore
expect pass "gitleaks: .gitleaksignore fingerprint passes" "" -- env EVENT=schedule bash "$gl"

rm .gitleaksignore

# What a caller's runner has when the checkout is shallow: the tip and nothing
# before it. gitleaks itself passes there, having read no commit, which is how
# every PR and push went unscanned for two months.
git config uploadpack.allowAnySHA1InWant true # as GitHub serves any commit
shallow() { git clone -q --depth 1 "file://$repo" "$work/$1" && cd "$work/$1" || return 1; }
shallow s1 || exit 1
expect pass "gitleaks: the tool still passes a range it cannot read" "Invalid revision range" -- \
  gitleaks git --no-banner --exit-code 99 --log-opts="$base..$head" .
expect fail "gitleaks: a shallow checkout is completed, and the key found" "found a secret" -- \
  env EVENT=pull_request BASE="$base" HEAD="$head" bash "$gl"
shallow s2 || exit 1
expect pass "gitleaks: a shallow checkout, clean range" "scanned 1 commit.*, 1 of which add" -- \
  env EVENT=push BEFORE="$head" AFTER="$clean" bash "$gl"
shallow s3 || exit 1
git remote set-url origin "file://$work/no-such-repo"
expect fail "gitleaks: a shallow checkout that cannot be completed fails" "did not scan::The checkout is shallow" -- \
  env EVENT=pull_request BASE="$base" HEAD="$head" bash "$gl"

# A force push: BEFORE is on no branch, so a full clone lacks it.
cd "$repo" || exit 1
git checkout -q -b dropped "$clean" && git commit -q --allow-empty -m dropped
dropped="$(git rev-parse HEAD)"
git checkout -q - && git branch -q -D dropped
git clone -q "file://$repo" "$work/full" && cd "$work/full" || exit 1
expect pass "gitleaks: a commit a force push dropped is fetched" "fetching commit $dropped" -- \
  env EVENT=push BEFORE="$dropped" AFTER="$clean" bash "$gl"
expect fail "gitleaks: a commit that exists nowhere fails" "did not scan::Commit 1{40} is not in the clone" -- \
  env EVENT=push BEFORE="$(printf '1%.0s' {1..40})" AFTER="$clean" bash "$gl"
expect fail "gitleaks: a PR event with no base fails" "names no base or head" -- \
  env EVENT=pull_request BASE= HEAD="$clean" bash "$gl"

# Ranges with no text to scan are not a failure.
cd "$repo" || exit 1
git mv README README.md && git commit -qm rename
printf '\0\1\2' >blob.bin && git add blob.bin && git commit -qm binary
expect pass "gitleaks: a range that adds no text passes" "scanned 0 commit.*, 0 of which add" -- \
  env EVENT=pull_request BASE="$clean" HEAD="$(git rev-parse HEAD)" bash "$gl"

# Ways to keep a key out of what gitleaks reads. Each starts from $tip.
tip="$(git rev-parse HEAD)"
git checkout -q -b attr "$tip"
echo '*.ini -diff' >.gitattributes && printf 'aws_access_key_id = %s\n' "$key" >attr.ini
git add . && git commit -qm attr
expect fail "gitleaks: .gitattributes cannot hide a key" "found a secret" -- \
  env EVENT=pull_request BASE="$tip" HEAD=attr bash "$gl"
git checkout -q -b allow "$tip"
printf 'aws_access_key_id = %s # gitleaks:allow\n' "$key" >allow.ini
git add . && git commit -qm allow
expect fail "gitleaks: an inline allow comment cannot hide a key" "found a secret" -- \
  env EVENT=pull_request BASE="$tip" HEAD=allow bash "$gl"
echo "attr.ini:aws-access-token:1" >.gitleaksignore
expect pass "gitleaks: a fingerprint without the commit ID passes a commit" "scanned 1 commit" -- \
  env EVENT=pull_request BASE="$tip" HEAD=attr bash "$gl"
rm .gitleaksignore

# main and the branch change one line, and the key is typed into the conflict.
# "commit" in the file name broke gitleaks' reading of git's own merge diff.
git checkout -q -b side-main "$tip" && echo main >commit.go && git add . && git commit -qm side-main
git checkout -q -b side "$tip" && echo side >commit.go && git add . && git commit -qm side
git merge -q side-main >/dev/null 2>&1
echo resolved >commit.go && git add . && git commit -qm merge-clean
expect pass "gitleaks: a merge with a clean resolution passes" "scanned 1 commit\(s\) of the merges" -- \
  env EVENT=pull_request BASE=side-main HEAD=side bash "$gl"
printf 'aws_access_key_id = %s\n' "$key" >commit.go && git commit -qa --amend --no-edit
expect fail "gitleaks: a key typed into a merge is found" "found a secret" -- \
  env EVENT=pull_request BASE=side-main HEAD=side bash "$gl"
echo "commit.go:aws-access-token:1" >.gitleaksignore
# gitleaks reads a relative path in its config from the directory it runs in.
printf '[extend]\npath = "base.toml"\n' >.gitleaks.toml
printf '[extend]\nuseDefault = true\n' >base.toml
expect pass "gitleaks: the fingerprint of a key in a merge passes" "scanned 1 commit\(s\) of the merges" -- \
  env EVENT=pull_request BASE=side-main HEAD=side bash "$gl"
rm .gitleaksignore .gitleaks.toml base.toml
# A merge without a conflict changes a file that holds an old key.
git checkout -q -b old "$tip"
# The key is the last line, with no newline after it, and the branch renames
# the file: neither may make the line look new.
{ seq 1 40; printf 'aws_access_key_id = %s' "$key"; } >old.txt
git add . && git commit -qm old
git checkout -q -b old-main && sed -i 's/^40$/main/' old.txt && git commit -qam old-main
git checkout -q -b old-side old && git mv old.txt new.txt && sed -i '1i side' new.txt && git commit -qam old-side
git merge -q old-main >/dev/null 2>&1
expect pass "gitleaks: an old key in a file that a merge changes passes" "scanned 1 commit" -- \
  env EVENT=pull_request BASE=old-main HEAD=old-side bash "$gl"
# The markers of a private key, split so that this file is no finding itself.
pem_begin="-----BEGIN RSA PRIVATE"" KEY-----" pem_end="-----END RSA PRIVATE"" KEY-----"
# An encrypted key has an empty line in it, and a line of a binary file in a
# parent was never read, so it does not count as old.
git checkout -q -b enc-main "$tip" && echo main >enc && git add . && git commit -qm enc-main
git checkout -q -b enc "$tip" && echo side >enc && printf '\0\n%s\n' "aws_access_key_id = $key" >n.bin && git add . && git commit -qm enc
git merge -q enc-main >/dev/null 2>&1
{ echo "$pem_begin"; echo "Proc-Type: 4,ENCRYPTED"; echo; openssl rand -base64 600; echo "$pem_end"; } >enc
git add . && git commit -qm merge-enc
expect fail "gitleaks: an encrypted private key in a merge is found" "found a secret" -- \
  env EVENT=pull_request BASE=enc-main HEAD=enc bash "$gl"
echo "aws_access_key_id = $key" >enc && git rm -qf n.bin && git add . && git commit -q --amend --no-edit
expect fail "gitleaks: a key that a merge takes from a binary file is found" "found a secret" -- \
  env EVENT=pull_request BASE=enc-main HEAD=enc bash "$gl"
# Rare shapes that must not fail a clean merge: a private key on one line, a
# path that starts with a colon, and a commit message with a huge line.
git checkout -q -b odd "$tip"
{ seq 1 9; printf '{"private_key": "%s\\n%s\\n%s"}\n' "$pem_begin" "$(openssl rand -hex 90)" "$pem_end"
  printf 'pem := "%s\\n%s\\n%s"\n' "$pem_begin" "not a key, only text for a test, long enough to match the rule of gitleaks" "$pem_end"; seq 11 20; } >sa.json
git add . && git commit -qm odd
git checkout -q -b odd-main && sed -i 's/^20$/main/' sa.json && echo x >:memory: && git add . && git commit -qm odd-main
git checkout -q -b odd-side odd && sed -i 's/^1$/side/' sa.json && head -c 70000 /dev/zero | tr '\0' m | git commit -qaF -
git merge -q odd-main >/dev/null 2>&1
echo own >>sa.json && git commit -qa --amend --no-edit
expect pass "gitleaks: a clean merge of odd files passes" "scanned 1 commit\(s\) of the merges" -- \
  env EVENT=pull_request BASE=odd-main HEAD=odd-side bash "$gl"
# A new private key in a merge, while another file there has the same BEGIN line.
pem() { echo "KEY='$pem_begin"; openssl rand -base64 600; echo "$pem_end"; }
git checkout -q -b pem "$tip" && pem >fixture.txt && git add . && git commit -qm pem
git checkout -q -b pem-main && echo main >>fixture.txt && git commit -qam pem-main
git checkout -q -b pem-side pem && sed -i '1i side' fixture.txt && git commit -qam pem-side
git merge -q pem-main >/dev/null 2>&1
expect pass "gitleaks: an old private key in a merged file passes" "of the merges" -- \
  env EVENT=pull_request BASE=pem-main HEAD=pem-side bash "$gl"
pem >prod.txt && git add . && git commit -q --amend --no-edit
expect fail "gitleaks: a new private key in a merge is found" "found a secret" -- \
  env EVENT=pull_request BASE=pem-main HEAD=pem-side bash "$gl"
# A merge that rewrites half of a file with many empty lines and old keys.
git checkout -q -b big "$tip"
awk -v key="$key" 'BEGIN { srand(1); for (i = 1; i <= 1500; i++) print (i % 100 == 0) ? "aws_access_key_id = " key : (rand() < 0.3) ? "" : "line " i }' >big.txt
git add . && git commit -qm big
git checkout -q -b big-main && sed -i 's/^line 1$/main/;s/^line 2$/main/;s/^line 3$/main/' big.txt && git commit -qam big-main
git checkout -q -b big-side big && echo side >>big.txt && git commit -qam big-side
git merge -q big-main >/dev/null 2>&1
awk 'BEGIN { srand(2) } /^aws/ || $0 == "" || rand() < 0.5 { print; next } { print "resolved " NR }' big.txt >"$work/big" && mv "$work/big" big.txt
git commit -qa --amend --no-edit
expect pass "gitleaks: old keys in a file that a merge rewrites pass" "scanned 1 commit\(s\) of the merges" -- \
  env EVENT=pull_request BASE=big-main HEAD=big-side bash "$gl"
# The ignore file is read as settings, but a key in it is still a key.
git checkout -q -b ign-main "$tip" && echo a >.gitleaksignore && git add . && git commit -qm ign-main
git checkout -q -b ign "$tip" && echo b >.gitleaksignore && git add . && git commit -qm ign
git merge -q ign-main >/dev/null 2>&1
echo "$key" >.gitleaksignore && git add . && git commit -qm merge-ign
expect fail "gitleaks: a key typed into .gitleaksignore in a merge is found" "found a secret" -- \
  env EVENT=pull_request BASE=ign-main HEAD=ign bash "$gl"
# The same in a merge of three branches, in a file no parent has.
for b in o1 o2 o3; do git checkout -q -b "$b" "$tip" && echo "$b" >"$b" && git add . && git commit -qm "$b"; done
git merge -q --no-commit o1 o2 >/dev/null 2>&1
mkdir -p "a dir" && printf 'aws_access_key_id = %s\n' "$key" >"a dir/k ü.ini" && git add . && git commit -qm octopus
expect fail "gitleaks: a key added in a merge of three branches is found" "found a secret" -- \
  env EVENT=pull_request BASE="$tip" HEAD=o3 bash "$gl"
git checkout -q "$tip"

# A gitleaks that reads nothing, or is cut off by a git error, and exits 0:
# neither can be produced on demand with the real one, so it is faked.
mkdir -p "$work/fake"
fake() { printf '#!/bin/sh\ngit log -p >/dev/null\ncat <<"EOF"\n%s\nEOF\n' "$1" >"$work/fake/gitleaks" && chmod +x "$work/fake/gitleaks"; }
fake "4:24AM INF 0 commits scanned."
expect fail "gitleaks: no commit scanned of a range that adds text fails" "2 commit\(s\) that add text, and gitleaks scanned only 0" -- \
  env PATH="$work/fake:$PATH" EVENT=pull_request BASE="$base" HEAD="$clean" bash "$gl"
fake "4:24AM INF 1 commits scanned."
expect fail "gitleaks: a scan that stopped partway fails" "2 commit\(s\) that add text, and gitleaks scanned only 1" -- \
  env PATH="$work/fake:$PATH" EVENT=pull_request BASE="$base" HEAD="$clean" bash "$gl"
fake "4:24AM ERR [git] error: unable to read a tree
4:24AM INF 1 commits scanned."
expect fail "gitleaks: a scan cut off by a git error fails" "git failed during the scan" -- \
  env PATH="$work/fake:$PATH" EVENT=pull_request BASE="$base" HEAD="$clean" bash "$gl"
expect fail "gitleaks: a locale that is not installed does not stop the scan" "found a secret" -- \
  env LC_ALL=xx_YY.UTF-8 EVENT=pull_request BASE="$base" HEAD="$clean" bash "$gl"
cat >"$work/fake/git" <<EOF
#!/bin/sh
[ "\$1" = version ] && echo "git version 2.34.1" && exit
exec "$(command -v git)" "\$@"
EOF
chmod +x "$work/fake/git"
rm "$work/fake/gitleaks"
expect fail "gitleaks: a git that ignores GIT_ATTR_SOURCE fails" "git 2.34 is too old" -- \
  env PATH="$work/fake:$PATH" EVENT=pull_request BASE="$base" HEAD="$clean" bash "$gl"
# A git that dies partway through its log, as one out of memory does. gitleaks
# logs that at debug level only, and the commit it was reading counts as read.
cat >"$work/fake/git" <<EOF
#!/bin/bash
case " \$* " in *" log -p "*) "$(command -v git)" "\$@" | head -8; kill -9 \$\$ ;; esac
exec "$(command -v git)" "\$@"
EOF
chmod +x "$work/fake/git"
expect fail "gitleaks: a git killed partway fails" "git failed during the scan" -- \
  env PATH="$work/fake:$PATH" EVENT=pull_request BASE="$base" HEAD="$clean" bash "$gl"

echo
if [ "$fails" -ne 0 ]; then
  echo "$fails case(s) failed"
  exit 1
fi
echo "all cases passed"
