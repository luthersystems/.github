#!/usr/bin/env bash
# Runs golangci-lint with the repo's own .golangci.yml on each Go module, and
# reports how far each repo config has drifted from the shared baseline.
#
# Why the repo's own config: golangci-lint v2 cannot import a shared config,
# and each repo has exclusions it has reviewed. golangci-lint finds the
# config from the module directory upward, so a module with no file of its
# own uses the repo root's.
#
# Why it collects failures (set -u, not -e): one module that fails must not
# hide the result of the next, so every module runs and the script exits 1
# at the end if any failed.
#
# Env:
#   DIRS             module directories, space separated; empty = every go.mod
#   BASELINE_REPORT  "true" writes the drift report (never fails the job)
#   BASELINE         baseline config; empty = quality/golangci-baseline.yml
#                    of this repo
#   TIMEOUT          time for all modules together, as <n>s, <n>m or <n>h;
#                    empty = 35m
# golangci-lint must be on PATH.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
dirs="${DIRS:-$("$here/../security-detect/find-go-modules.sh")}" || exit 1
baseline="${BASELINE:-$here/../../quality/golangci-baseline.yml}"
report="${BASELINE_REPORT:-true}"
# Why the timeout is set here and not left to each repo's .golangci.yml: the
# same code type-checks several times slower on a two-core GitHub-hosted
# ubuntu-latest than on the GKE runners, and the org switches between the two
# (common-infrastructure ci_runners). Most repos copied `timeout: 5m`, which
# held on the GKE runners and failed about half of substrate's runs on
# hosted ones with "Timeout exceeded" and no findings. The --timeout flag
# overrides the config, so one value here holds on either runner. A local
# `golangci-lint run` keeps the repo's value.
#
# Why one budget for all modules, not a value per module: the modules run one
# after another inside one job (quality.yml lint, 45 minutes), so a
# per-module value would let a slow repo with several modules reach the job
# limit, and a cancelled job names no module and skips the drift report. Each
# module gets what is left of the budget; 35m leaves the job's setup (checkout,
# Go, a cold build of golangci-lint) ten minutes.
budget="${TIMEOUT:-35m}"
case "$budget" in
  *[0-9]s) budget_s="${budget%s}" ;;
  *[0-9]m) budget_s="$((${budget%m} * 60))" ;;
  *[0-9]h) budget_s="$((${budget%h} * 3600))" ;;
  *) budget_s="" ;;
esac
case "$budget_s" in
  '' | *[!0-9]*)
    echo "::error title=golangci-lint::TIMEOUT must be <n>s, <n>m or <n>h, not \"$budget\""
    exit 1
    ;;
esac
deadline=$((SECONDS + budget_s))
export GOTOOLCHAIN="${GOTOOLCHAIN:-auto}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

if [ -z "$dirs" ]; then
  echo "::notice title=golangci-lint::no Go module to lint"
  exit 0
fi

# -c needs a path that still holds after the cd into each module.
case "$baseline" in /*) ;; *) baseline="$PWD/$baseline" ;; esac
if [ "$report" = "true" ] && [ ! -r "$baseline" ]; then
  echo "::warning title=golangci-lint baseline::cannot read the baseline $baseline; no drift report"
  report=false
fi
if [ "$report" = "true" ]; then
  {
    echo "### golangci-lint: drift from the shared baseline"
    echo
    echo "A report only; it does not fail the job. The baseline is quality/golangci-baseline.yml in luthersystems/.github."
    echo
  } >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
fi

failed=0
for d in $dirs; do
  echo "::group::golangci-lint $d"
  status=0
  left=$((deadline - SECONDS))
  if [ "$left" -le 0 ]; then
    echo "::endgroup::"
    echo "::error title=golangci-lint::the lint time budget ($budget) was spent before $d"
    failed=1
    continue
  fi
  (cd "$d" && golangci-lint run --timeout "${left}s" --max-issues-per-linter 0 --max-same-issues 0 ./...) 2>&1 || status=$?
  echo "::endgroup::"
  if [ "$status" -ne 0 ]; then
    echo "::error title=golangci-lint::golangci-lint found issues (or could not type-check the code) in $d"
    failed=1
  fi

  [ "$report" = "true" ] || continue
  # The drift report must never change the job's result: each step that can
  # fail turns into a warning, and the loop goes on.
  key="$(printf '%s' "$d" | tr '/' '_')"
  if ! (cd "$d" && golangci-lint linters --color never) >"$work/$key.repo" 2>&1 ||
    ! (cd "$d" && golangci-lint linters --color never -c "$baseline") >"$work/$key.base" 2>&1; then
    echo "::warning title=golangci-lint baseline::golangci-lint linters failed in $d; no drift report for it"
    continue
  fi
  bash "$here/baseline-drift.sh" "$work/$key.repo" "$work/$key.base" "$d" ||
    echo "::warning title=golangci-lint baseline::cannot compare the linters of $d with the baseline"
done
exit "$failed"
