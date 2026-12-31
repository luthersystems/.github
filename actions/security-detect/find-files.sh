#!/usr/bin/env bash
# Prints iac=true|false and code=true|false: whether git tracks a file the
# Trivy job or the Semgrep job would scan. Only tracked files count, and
# vendor/, node_modules/ and testdata/ do not (the scanners skip them too).
# SKIP_DIRS (Trivy skip-dirs) and EXCLUDE (Semgrep excludes), one per line,
# leave out more, so a repo whose only infrastructure or code sits in a
# directory its scanner skips does not pay to install a scanner that would
# scan nothing.
#
# Why the Kubernetes and CloudFormation tests read the file: such a file is
# a .yaml or .json like any other, and only its content (apiVersion and
# kind, or AWSTemplateFormatVersion, or an ARM $schema) tells it apart from,
# say, a workflow file. .github/ is left out, since nothing there is one.
#
# Why the Dockerfile test is on the whole file name: it is Trivy's own test
# (pkg/iac/detection): Dockerfile or Containerfile with at most one
# extension, case-sensitive, or any name ending in .dockerfile or
# .containerfile in any case. A name that only holds the word, such as
# dockerfile-lint.sh, is not one, and must not start a Trivy build.
set -euo pipefail

# A path is bytes, and need not be UTF-8. In a UTF-8 locale grep leaves such a
# path out of what it prints.
export LC_ALL=C

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Two steps, so that an error of git fails the job. Behind the `|| true` that
# grep needs, it would read as a repo with nothing to scan, and a skipped scan
# counts as passed. -z: git else puts a path that is not plain ASCII in quotes,
# and no pattern below would match it.
files="$(git ls-files -z | tr '\0' '\n')"
files="$(grep -vE '(^|/)(vendor|node_modules|testdata)/' <<<"$files" || true)"

iac=false code=false
iacfiles="$(python3 -B "$here/keep.py" iac <<<"$files")"
if grep -qE '(\.tf|\.tf\.json|(^|/)(Dockerfile|Containerfile)(\.[^./]*)?|(^|/)Chart\.yaml)$' <<<"$iacfiles" ||
   grep -qiE '\.(dockerfile|containerfile)$' <<<"$iacfiles"; then
  iac=true
else
  while IFS= read -r f; do
    f="./$f" # so that a name that starts with - is no option
    [ -f "$f" ] || continue
    # A Kubernetes key can be in quotes, and in JSON anywhere on a line.
    # shellcheck disable=SC2016 # the $ in $schema is a literal ARM key
    if { grep -qE "(^|[^[:alnum:]_])apiVersion[\"']?[[:space:]]*:" "$f" &&
         grep -qE "(^|[^[:alnum:]_])kind[\"']?[[:space:]]*:" "$f"; } ||
       grep -qE '^[[:space:]{"]*AWSTemplateFormatVersion"?[[:space:]]*:' "$f" ||
       grep -qE '"\$schema"[[:space:]]*:[[:space:]]*"https?://schema\.management\.azure\.com/schemas/[^"]*[dD]eploymentTemplate\.json' "$f"; then
      iac=true
      break
    fi
  done < <(grep -E '\.(ya?ml|json)$' <<<"$iacfiles" | grep -v '^\.github/' || true)
fi
# Into a variable first: piped into grep -q, keep.py could be cut off
# mid-write, and pipefail would then read a match as no match.
codefiles="$(python3 -B "$here/keep.py" code <<<"$files")"
if grep -qE '\.(py|js|jsx|mjs|cjs|ts|tsx)$' <<<"$codefiles"; then
  code=true
fi
echo "iac=$iac"
echo "code=$code"
