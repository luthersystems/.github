#!/usr/bin/env bash
# Prints the directory of each Go module in the repo, one per line, relative
# to the current directory ("." for the root module).
#
# Why it skips vendor, testdata and node_modules: a go.mod there is a copy or
# a test input, not a module we ship, and scanning a test input that holds a
# known vulnerability on purpose would fail every run. A repo that needs a
# different list passes go-directories to the workflow instead.
set -euo pipefail

# A path is bytes. In a UTF-8 locale, one path that is not UTF-8 makes grep take
# the whole list for a binary file, and print none of it.
export LC_ALL=C

# Read git's list before the pipe. When git fails in a pipe, its error reads
# as a repo with no Go module: the workflow then skips every Go check, and a
# skipped check counts as passed. -z: git else quotes and escapes a path that
# is not plain ASCII, and the result names no directory.
files="$(git ls-files -z -- '*go.mod' 'go.mod' | tr '\0' '\n')"
[ -n "$files" ] || exit 0
grep -vE '(^|/)(vendor|testdata|node_modules)/' <<<"$files" |
  sed -e 's|/\?go\.mod$||' -e 's|^$|.|' |
  sort -u || true
