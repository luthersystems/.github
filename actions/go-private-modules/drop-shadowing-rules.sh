# shellcheck shell=bash
# shellcheck disable=SC2154 # repos, key_dir and envf are the caller's (see Uses below).
# Sourced, not run: drop_shadowing_rules removes the git insteadOf rules that
# would win over the action's own rules for the private repositories.
#
# Why: git applies the longest insteadOf that matches, and of two of the same
# length, the one it reads first: system config, then global, then the
# GIT_CONFIG_* variables. So another rule whose value starts with a URL that
# the action rewrites ties with or beats the action's rule, and git goes
# where that rule says: over SSH with no key ("Permission denied
# (publickey)"), or to HTTPS without the token. luthersystems/build-go has
# system rules for the exact URL of each private repo (to
# git@github.com:owner/repo.git); that broke libmxf CI. So:
#  - global: remove each such rule. The SSH path's own rules, named
#    url.git@key-*, are kept when that path calls this (keep_key_rules=true);
#    the App path removes them too, because one left in a kept HOME by an
#    earlier SSH job on a self-hosted runner ties with the App's rule and
#    sends git to an SSH alias this job never set up;
#  - system: later steps read a copy of the system file without such rules
#    (GIT_CONFIG_SYSTEM); the rest of the system config is kept.
#
# Uses: the array repos (owner/name each), key_dir (where the system copy
# goes), envf (the GITHUB_ENV file) and keep_key_rules (true or unset). Both the SSH path (tagged-keys.sh)
# and the App token path (app-token.sh) call it, so the two cannot drift.

shadows() {
  local value="$1" repo from
  for repo in "${repos[@]}"; do
    for from in "https://github.com/$repo" "git@github.com:$repo"; do
      if [[ "$value" == "$from"* ]]; then
        return 0
      fi
    done
  done
  return 1
}

drop_shadowing_rules() {
  local name value system_copy="" system_file
  while read -r name value; do
    [ -n "$name" ] || continue
    if [[ "$name" == url.git@key-* ]] && [ "${keep_key_rules:-}" = true ]; then
      continue
    fi
    if shadows "$value"; then
      echo "::warning::removed the global git rule $name = $value: it would win over the rule for a private module"
      git config --global --fixed-value --unset-all "$name" "$value"
    fi
  done <<<"$(git config --global --get-regexp '^url\..*\.insteadof$' 2>/dev/null || true)"

  while read -r name value; do
    [ -n "$name" ] || continue
    if shadows "$value"; then
      if [ -z "$system_copy" ]; then
        system_file="$(git config --system --show-origin --list | head -n 1 | cut -f 1)"
        system_file="${system_file#file:}"
        mkdir -p "$key_dir"
        chmod 700 "$key_dir"
        system_copy="$key_dir/system-gitconfig"
        cp "$system_file" "$system_copy"
      fi
      echo "::warning::later steps do not read the system git rule $name = $value: it would win over the rule for a private module"
      git config --file "$system_copy" --fixed-value --unset-all "$name" "$value"
    fi
  done <<<"$(git config --system --get-regexp '^url\..*\.insteadof$' 2>/dev/null || true)"
  if [ -n "$system_copy" ]; then
    echo "GIT_CONFIG_SYSTEM=$system_copy" >>"$envf"
  fi
}
