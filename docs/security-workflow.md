# The shared security workflow

Every luthersystems repo runs the same security checks through one reusable
workflow, `.github/workflows/security.yml`. This page says what it checks,
how a repo calls it, how to exempt a finding, and how it is rolled out.

## Why it exists

An inventory of the 49 repos (October 2026) found that each repo picked its
own checks:

- govulncheck ran in 19 repos, in three versions, with five copies of the
  same scripts. Eight installed `@latest`, so one commit could pass on one
  day and fail on the next.
- No private repo had secret scanning. GitHub gives it free only to public
  repos.
- No repo scanned JS lockfiles in CI.
- A red security check blocked a merge in only four repos.

One workflow, released with this repo's tags, gives every repo the same
checks, the same tool versions and the same fail rule. A fix reaches every
repo when `v1` moves.

## What it checks

| Job | Runs when | Fails on | Exempt a finding with |
|---|---|---|---|
| `govulncheck` | the repo has a Go module | a called vulnerability (source mode on every run, binary mode too on a scheduled run) | a row in `.github/security/govulncheck-exemptions.txt` |
| `gosec` | the repo has a Go module | a gosec finding, through golangci-lint and the repo's own `.golangci.yml` | the repo's `.golangci.yml` exclusions, or `//nolint:gosec // reason` |
| `secrets` | always | a secret (key, token) in the commits a PR or push adds, or in the files at HEAD on a scheduled run | its fingerprint in `.gitleaksignore`, or the allowlist of `.gitleaks.toml` |
| `dependencies` | always (passes when there is no lockfile) | a fixable High or Critical vulnerability in a lockfile that is not Go's. It also warns, without failing, about a `package.json` with no lockfile and a `requirements*.txt` line with no `==` pin. It reads `requirements*.txt` as written and does not resolve it through deps.dev, whose resolver ignores environment markers and fails on valid pip-compile files, so it also warns about a requirements file that pip-compile or uv did not write: the packages its lines pull in go unscanned | an `[[IgnoredVulns]]` row in `osv-scanner.toml` |
| `iac` | git tracks a Terraform, Dockerfile, Helm, Kubernetes, CloudFormation or ARM file outside `trivy-skip-dirs` | a High or Critical misconfiguration that `trivy config` finds | a row in `.github/security/trivy-exemptions.txt`, or an inline `#trivy:ignore:<id>:exp:YYYY-MM-DD` |
| `sast` | git tracks a Python, JavaScript or TypeScript file outside `semgrep-exclude` | a Semgrep finding that is ERROR severity, category security, and MEDIUM or HIGH confidence | a row in `.github/security/semgrep-exemptions.txt`, or an inline `# nosemgrep: <rule-id>` |
| `result` | always | any job above that failed or was cancelled | — |

A job with nothing to scan is skipped, which counts as passed. So the one
check to require is `security / result`, in every repo.

Each tool is pinned (govulncheck v1.8.0, golangci-lint v2.15.0, gitleaks
v8.30.1, osv-scanner v2.6.0, Trivy v0.69.3) and installed with `go install`,
which checks the module against the Go checksum database. Semgrep (1.180.0)
is a Python package, so pip installs it from a file that pins it and every
dependency to a hash. Trivy v0.69.3 builds only with the Go its `go.mod`
names (1.25.6), so the action pins that Go for the build, and the `iac` job
sets up that same Go (a test keeps the two equal), so a cold run downloads
one Go, not two. The `iac` and `sast` jobs set up Python 3.12, so the gates
and Semgrep's hashed wheels do not depend on the runner image. Semgrep's
venv is cached, keyed on the Python and the hash of its requirements file.
Semgrep's rules come from a pinned commit of
[semgrep/semgrep-rules](https://github.com/semgrep/semgrep-rules), not from
the registry, which changes every day. Trivy uses the checks built into its
release (`--skip-check-update`) for the same reason. A new tool or rules
version is a change to this repo, reviewed once.

Why Trivy is built from source: on 2026-03-19 the tags of
`aquasecurity/trivy-action` were moved to a credential stealer, and a
malicious Trivy v0.69.4 binary was published (CVE-2026-33634). A `go install`
of a pinned version builds the source that the Go checksum database recorded
for it, so a moved tag or a swapped binary cannot reach us. v0.69.3 is the
release Aqua named as safe.

### The fail rule

The owner's choice (design question 4): fail on any reachable Go
vulnerability and any fixable High or Critical dependency vulnerability,
unless a reviewed exemption with an expiry date covers it.

- An expired exemption exempts nothing, so it cannot outlive its reason.
- An unfixable advisory, or a Low or Medium one, prints a warning and does not
  block: there is nothing to move to, or it is not worth stopping a merge.
  Socket and Dependabot alerts still report them.
- Go modules are left to govulncheck, which reports only code the module
  calls. osv-scanner would fail on every vulnerable module in `go.mod`.
- Trivy reports only High and Critical. A repo's findings on the day it
  adopts the check go into its exemptions file, each row with an expiry date
  and an issue (the owner's choice: "fail on High/Critical; baseline"). New
  findings block at once, and old ones have a deadline.
- Semgrep blocks only ERROR rules of category security with MEDIUM or HIGH
  confidence. The owner chose "block ERROR only". Within ERROR, a
  LOW-confidence rule is an audit hint ("this calls subprocess; check it")
  that fires on safe code too: on the day the check was added, every
  security finding across our repos came from one, and none was a real bug.
  Those, and ERROR rules of other categories, print as warnings.
- Semgrep and Trivy leave out `testdata/`, `vendor/` and `node_modules/`:
  fixtures and third-party code are not ours to fix. That list, plus
  `semgrep-exclude` or `trivy-skip-dirs`, is the whole list: Semgrep's own
  default list (which skips `tests/`, `build/`, `dist/` and `*.min.js`) is
  turned off, since that is our code too.
- A Dockerfile is what Trivy calls one: `Dockerfile` or `Containerfile`
  with at most one extension, or a name that ends in `.dockerfile`. A script
  named `dockerfile-lint.sh` does not start the `iac` job.

### Not in the workflow

- **harden-check** needs the image the repo's build job just built, so repos
  that ship images keep calling `actions/harden-check` in that job.
- **Image CVE scans** (Trivy, Grype or Docker Scout) are a later step. Today
  only buildenv runs them.
- **Socket** is a GitHub App, not a workflow step. It checks every PR in the
  repos it is installed on against the org's Socket policy (malware, install
  scripts, typosquats), which osv-scanner does not. A Socket CLI job
  (`socket ci`) would run the same policy on the same data a second time,
  need a Socket API token in every repo, and spend API quota on each run. So
  the owner chose to keep the app and require its check,
  `Socket Security: Pull Request Alerts`, in the org ruleset instead (see
  [The org ruleset](#the-org-ruleset)).

## How a repo calls it

Add `.github/workflows/security.yml` to the repo:

```yaml
name: Security

on:
  pull_request:
  push:
    branches: [main]
  schedule:
    # Private repo: weekly (Actions minutes cost money there).
    - cron: "23 6 * * 1"
    # Public repo: nightly (minutes are free). Use this line instead:
    # - cron: "23 6 * * *"
  workflow_dispatch:

permissions:
  contents: read

concurrency:
  group: security-${{ github.ref }}
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}

jobs:
  security:
    permissions:
      contents: read
      issues: write # the security-drift issue on scheduled runs
    uses: luthersystems/.github/.github/workflows/security.yml@v1
    # Only a repo that imports a private module (luthersystems/license): add
    #   id-token: write # go-modules-kms: sign for the App token
    # to the permissions above, and
    # with:
    #   go-modules-kms: true
    # (see "Private Go modules" in security-workflow.md). Or, until the repo
    # moves, a read-only deploy key:
    # secrets:
    #   SSH_PRIVATE_KEY: ${{ secrets.LICENSE_DEPLOY_KEY }}
```

The caller's job id must be `security`, so the check is named
`security / result` in every repo.

### Private Go modules

A repo that imports a private module (`github.com/luthersystems/license`,
or `substrate` for libmxf) passes a credential, and the shared
`go-private-modules` action lets go fetch the modules named in `goprivate`.

**The App, signed for in KMS (use this).** Read-only GitHub Apps with
Contents: read are installed only on the private module repositories:
`luther-go-modules-read` on license, `luther-go-modules-substrate-read` on
substrate, and `luther-go-modules-lutherauth-read` on lutherauth (for
ui-infrastructure's lutherauth Redis ACL check, which reads lutherauth's
source with git; only that check's environment may sign for it). Each App's private key was imported into an AWS KMS key that
cannot export it (common-infrastructure `github-org-admin/go_modules_app.tf`),
so no copy is stored in GitHub. The caller sets `go-modules-kms: true` and
grants its job `id-token: write`. Each job that fetches modules then gets
its GitHub OIDC token and assumes the App's role, which admits only that
App's consumer repositories and may only sign. It has KMS sign the App's
JWT and trades the JWT for a token that reads only the repositories in
`goprivate` (less the caller's own repository) and expires in an hour
(`actions/go-private-modules/kms-app-token.cjs`). Git gets the token through
`GIT_CONFIG_*` variables, not a git config file, so a self-hosted runner
that keeps HOME keeps no token. The header is set only for those
repositories' URLs. Those variables are in the environment of every later
step of the job, the Claude agent of the autofix job included, so any of
them can read the private modules until the token expires. A job that
fetches modules more than an hour after its start runs the action again
first; the new header replaces the expired one.

Why an App and not deploy keys: a deploy key reads one repository and never
expires, so six of them were stored across five repos, where any workflow of
the repo, or a job from another repo on the shared luther-ci runners, could
copy one. Why KMS and not the App key as a secret: a copied App key would
work forever from anywhere. A copied token or signature dies within the
hour, and the key never leaves KMS, so nothing needs rotating after a leak.
The trade-off: whoever can sign for an App can mint a token for every
repository it is installed on, and any job of a consumer repo can sign
(any branch, PR or event; fork PRs get no OIDC token). So there is one App
per set of repositories read, and only libmxf may sign for the substrate one.

Why the jobs that fetch modules inherit the caller's permissions: a job of a
reusable workflow that asks for a permission the caller did not grant stops
the whole workflow at startup, even when it would be skipped. So those jobs
cannot ask for `id-token: write`; they take what the caller job grants,
with or without `go-modules-kms`. That gives the PR's code no more than its
author has: a same-repo PR's author can already write to the repository
and its issues, and a fork's run gets a read-only token and no OIDC token
whatever the caller grants. Dependabot's runs do get what the caller grants,
OIDC included (metrics#85 fetched license through KMS), which is what lets
Dependabot PRs build; their code is only Dependabot's version bump. Still,
grant the caller job only what the workflow's docs ask for.

Why not GitHub's App federation (no key at all): a federation policy trusts
one workflow file on one branch, and these jobs run on PR refs, from this
shared workflow in many repos, and on Dependabot PRs.

Two limits of the App path. `goprivate` must name each repository
(`github.com/luthersystems/license`), not a pattern such as
`github.com/luthersystems/*`: the token is minted for named repositories,
and the action fails on a pattern rather than guess. And the token lasts one
hour from when the job mints it, where a deploy key never expired. The scan
and lint jobs fetch their modules in their first minutes, and the
benchmark's first round builds both arms. The autofix agent fetches when it
first builds, early in its run; a private module it first needs after an
hour (a new license version picked late in a long run) fails to download,
and the fix PR is not opened. A new step that fetches late needs its own
token.

**Deploy keys (being retired).** When `go-modules-kms` is false, the action
uses `SSH_PRIVATE_KEY` as before.

A deploy key reads one repository. A repo whose private modules are in two
repositories (libmxf reads substrate and license) passes one key for each in
the one secret, each after a line that names its repository:

```text
# git@github.com:luthersystems/substrate.git
<the substrate key, from its BEGIN line to its END line>
# git@github.com:luthersystems/license.git
<the license key, from its BEGIN line to its END line>
```

common-infrastructure's Terraform writes this secret (github-org-admin
`deploy_keys.json`: two entries with the same consumer and secret). The
`go-private-modules` action gives each key its own SSH host alias and git
URL rewrite (`actions/go-private-modules/tagged-keys.sh`). One key with no
tag line works as before. Another git rule that rewrites a key's URL, or
a longer URL that starts with it, wins over the key's rule (the
`luthersystems/build-go` image has such system rules, one for each private
repo). So the action removes such a rule from the global config, and the
later steps of the job read a copy of the system config without such a rule
(`GIT_CONFIG_SYSTEM`). The rest of the system config stays. Each removed
rule gets a warning.

| Input | Default | When to set it |
|---|---|---|
| `go-directories` | every `go.mod` outside `vendor/`, `testdata/`, `node_modules/` | the repo must skip a module, or scan one in such a directory |
| `govulncheck-exemptions` | `.github/security/govulncheck-exemptions.txt` | the repo keeps its exemptions elsewhere |
| `gosec` | `true` | gosec cannot type-check the repo yet; or, on the events that `quality / lint` runs on, the repo's `.golangci.yml` enables gosec, so that job has found the same already |
| `osv-exclude` | none | a directory holds test lockfiles with known vulnerabilities |
| `goprivate` | `github.com/luthersystems/license` | the repo imports another private module |
| `go-modules-kms` | `false` | the repo imports a private module and is one of the App's consumers; grant the job `id-token: write` |
| `iac` | `true` | never, unless the repo's infrastructure files are scanned another way |
| `trivy-exemptions` | `.github/security/trivy-exemptions.txt` | the repo keeps its exemptions elsewhere |
| `trivy-skip-dirs` | none (`node_modules`, `.terraform`, `vendor` and `testdata` always) | a directory holds fixtures that are insecure on purpose |
| `sast` | `true` | never, unless Semgrep cannot parse the repo's code |
| `semgrep-exemptions` | `.github/security/semgrep-exemptions.txt` | the repo keeps its exemptions elsewhere |
| `semgrep-exclude` | none (`testdata`, `vendor` and `node_modules` always) | generated or third-party code |
| `drift-issue` | `true` | the repo tracks scheduled failures another way |
| `runs-on` | `auto` (see [Runners](#runners)) | the repo needs one fixed runner: a label, or a JSON array such as `["self-hosted","luther-ci-ondemand"]`, which the small jobs use too |
| `autofix` | `false` | the repo wants Claude to propose fixes for scheduled scan failures (see [Auto-fix](#auto-fix)) |
| `autofix-model` | `us.anthropic.claude-opus-5-5` | a cheaper or newer Bedrock model is wanted |

### Runners

With the default `runs-on: auto`, each job runs on the JSON value of the
org variable `LUTHER_CI_RUNNER`, and on `ubuntu-latest` when the variable is
empty or the repo is public.

The `autofix` job is the exception: it always runs on `ubuntu-latest`,
whatever `runs-on` says. It holds the Bedrock role, the Claude App token and
the deploy key, and a GCP pool VM runs jobs from every repo in the group,
each one root on a VM that outlives it, so any writer of any listed repo
could take them.

| Repo | Runner | Why |
|---|---|---|
| Private, listed | `LUTHER_CI_RUNNER`: `["self-hosted","luther-ci"]` (the GCP pool) | GitHub bills hosted minutes on private repos, and this workflow runs on every push and PR |
| Private, not listed | `ubuntu-latest` | The repo is not in the runner group, so it reads the variable as empty |
| Public | `ubuntu-latest` | Hosted runners are free on public repos, and a fork PR must never run on a self-hosted runner: its code would be root on our VM |

Terraform manages the variable and the runner group together, for the
private repos listed in luthersystems/common-infrastructure
`github-org/self_hosted_runners.json`: the variable is visible to exactly the
repos the group admits. To move a repo, add it to that list. The workflow
also checks `github.event.repository.visibility`, in case the variable's
visibility is ever widened to a public repo. To move every listed repo back
to hosted runners, for example while the GCP pool is down, set the variable
to `"ubuntu-latest"` there: no workflow change is needed.

**The small jobs use `ubuntu-slim` on a hosted runner:** `detect`, `secrets`,
`dependencies` and `result` here, and `detect`, `work-markers` and `result` in
the [quality workflow](quality-workflow.md). Each works for seconds, but GitHub bills at least one
minute for every job, on every push. `ubuntu-slim` has one x64 CPU and costs a
third of `ubuntu-latest`. So these jobs take it in place of `ubuntu-latest`
and of a label in `runs-on`, which is there for the jobs that build. A job on
it has no Docker daemon and stops after 15 minutes. To put every job on one
runner, pass a JSON array, such as `["ubuntu-latest"]`.

### The drift issue

A scheduled or manual run that fails opens one issue labelled
`security-drift`, comments on it at each later failure, and closes it at the
first clean run. A cancelled run counts as failed, so it never closes the
issue. This replaces the `govulncheck-drift` issues of the old per-repo
scheduled workflows.

## Auto-fix

With `autofix: true`, a scheduled or manual run of the default branch that
fails `govulncheck` or `dependencies` starts one more job, `autofix`. Claude
reads the drift issue and the failed jobs' logs, reproduces each finding by
running the gate's own scripts with the scan's inputs, and then, for each
one:

| Finding | What it does |
|---|---|
| Fixed by a patch or minor bump (Go module, Go toolchain patch, npm, yarn, pnpm, uv) | Bumps it, builds, tests, scans again, and opens one pull request for all such bumps |
| Needs a major version or a code change | Comments on the drift issue with the advisory, the call sites and a size of the work |
| No upstream fix | Comments on the drift issue |
| Not reproducible (an infrastructure failure) | Comments on the drift issue and stops |

### Why it works this way

- **It proposes, it never lands.** It opens a pull request; a person reviews
  and merges it. govulncheck reports reachable code, and the fix is often not
  a bump: ui-core's argo-workflows findings needed a v3 to v4 migration across
  23 files. The prompt stops the agent at a major version.
- **Go and lockfiles only.** A gosec finding or a leaked secret needs a
  person; a leaked secret needs rotation, not a commit.
- **Only on the default branch.** The Bedrock role admits only runs on
  `main`, and a PR's own failures belong to that PR.
- **It reproduces with the gate, not a plain scan.** A plain
  `osv-scanner` or `govulncheck ./...` reports what the gate exempts or
  leaves out, and the agent would fix those. A test fails when the agent's
  scanner pins differ from the gate's.
- **Builds and tests run without credentials in their environment.** A
  bump downloads code, and the job holds the OIDC request token, AWS
  credentials and the deploy key's ssh-agent. The agent runs builds, tests
  and package managers (but `go get` and `go mod tidy`) through
  `run-untrusted`, which keeps only an allowlist of variables. It is not a
  sandbox: code running as the same user could still read them from
  `/proc`, the ssh-agent socket or the git remote. What such code could do:
  spend on Bedrock, push a branch with the Claude App (it cannot merge past
  branch protection), and read the repos the deploy key reads. A real
  boundary (another user, or a verify job with no credentials) is a later
  step.
- **It does not repeat itself.** It reads the drift issue's comments and the
  open `security-autofix/` pull requests first, and stops without a comment
  when nothing changed.
- **It never changes `security / result`.** The job runs after `result` and
  is not in its needs. If the agent fails (turn limit, rate limit,
  timeout, or a failure before the agent starts), the job's last step
  (`actions/security-autofix-report`) comments on the drift issue, or on one
  issue labelled `security-autofix-failing` that the next finished run
  closes, so a dead fixer does not look like a quiet one. It needs `drift-issue: true`, since
  it reports there.
- **It inherits its permissions.** A job of a reusable workflow that asks
  for a permission its caller did not grant stops the whole workflow at
  startup, even when the job is skipped (probed on luthersystems/.github#13).
  So the `autofix` job asks for none: it inherits the caller's grant, and
  every scan job narrows that to `contents: read`.
  `tests/security/autofix-test.sh` fails if a job asks for more.
- **The Claude App opens the pull request**, not the job's `GITHUB_TOKEN`,
  so the pull request runs the repo's required checks.

### Turning it on

1. Install the Claude GitHub App on the repo. The Bedrock role
   (luthersystems/common-infrastructure,
   `storage/github_actions_claude_bedrock.tf`) admits a run on `main` of any
   luthersystems repo, so the repo needs no entry there.
2. In the repo's caller, add `id-token: write` to the `security` job and
   set the input:

```yaml
jobs:
  security:
    permissions:
      contents: read
      issues: write # the security-drift issue on scheduled runs
      id-token: write # auto-fix: Bedrock and the Claude App token
    uses: luthersystems/.github/.github/workflows/security.yml@v1
    with:
      autofix: true
```

`id-token: write` also applies to the caller's pull request runs. The
`autofix` job runs only on the default branch, and govulncheck and gosec
inherit it too (for `go-modules-kms`, "Private Go modules" above). On a PR
their OIDC token names the pull_request event, which the Bedrock and Claude
App roles refuse; only the go-modules role accepts it.

To test it, run the Security workflow by hand from `main`
(`workflow_dispatch`). The `autofix` job runs only when a scan fails.

## How to exempt a finding

govulncheck, one row per advisory:

```text
# .github/security/govulncheck-exemptions.txt
# id | expires (YYYY-MM-DD) | issue | reason
GO-2026-4321 | 2026-12-31 | luthersystems/substrate#900 | stdlib fix needs Go 1.27; toolchain moves in December
```

osv-scanner, one row per advisory (either alias works):

```toml
# osv-scanner.toml
[[IgnoredVulns]]
id = "GHSA-xxxx-xxxx-xxxx"
ignoreUntil = 2026-12-31
reason = "dev-only dependency; upstream fix tracked in luthersystems/onboard#123"
```

The gate refuses a row with no `ignoreUntil` or no `reason`.

Trivy and Semgrep, one row per rule and file. The path is the file, from
the repo root, or a glob: `*` and `?` stay inside one directory, `**`
crosses directories, and `[ ]` are literal, so a path the error prints
always matches itself. The error prints the row to add:

```text
# .github/security/trivy-exemptions.txt (or semgrep-exemptions.txt)
# id | path | expires (YYYY-MM-DD) | issue | reason
AWS-0086 | aws/s3/main.tf | 2027-01-31 | luthersystems/tf-modules#90 | the preset's public bucket is for a static site
python.lang.security.audit.subprocess-shell-true | scripts/**/*.py | 2027-01-31 | luthersystems/mars#200 | build scripts, arguments are ours
```

A Trivy id may be written `AWS-0086` or `AVD-AWS-0086`. A row that covers no
finding prints a warning, so it can be deleted. An inline exemption must
carry the same facts: Trivy's `#trivy:ignore:<id>` (or the older
`#tfsec:ignore:<id>`) must end in `:exp:YYYY-MM-DD`, and `# nosemgrep` (or
`# nosem`) must name the rule (`# nosemgrep: <rule-id>`) and say why. Both
checks fail otherwise. The Trivy check ignores `.trivyignore`,
`.trivyignore.yaml` and `trivy.yaml`, and the Semgrep check ignores
`.semgrepignore`. Each warns when such a file exists: it could drop a
finding with no expiry.

gitleaks: rotate the secret first. A false positive goes in one of two places:

- an allowlist in the repo's `.gitleaks.toml` that matches its value. Prefer
  this one, because it cannot hide another key.
- `.gitleaksignore`, as `file:rule:line`. It also hides a real key that later
  lands on that line. For a commit, the log prints the fingerprint with the
  commit ID in front. Leave the ID out: a squash merge gives the line a new
  commit, and the push to main would fail on it again.

An inline `gitleaks:allow` comment is ignored, because nothing in the log or
the review would show that it hid a finding. So are `.gitattributes` rules that
mark a file as binary. The header of `actions/gitleaks/gitleaks.sh` lists what
the scan of a PR does not cover.

The `secrets` job fails with "gitleaks did not scan" when it could not read
the commits it was asked to. That is not a finding, and an ignore row does not
help: the message says what is missing. It exists because gitleaks passes when
git cannot read the range. From 2026-10-22 the job checked out one commit, so
gitleaks scanned no commit of any PR or push, and passed. No later run looks
back at those commits, so they were scanned once by hand in December 2026. A
shallow checkout is now completed by the action, so a caller that pins an older
`security.yml` is scanned too.

## Rollout

1. Merge the workflow and release this repo (`release.yml`), which moves `v1`.
2. Add the caller to one pilot repo and fix what it finds.
3. Add the caller to every active repo, one PR per repo. Each PR removes the
   repo's own copies of the govulncheck workflows and scripts, and moves any
   exemptions (substrate's `scripts/govulncheck-exemptions.txt`) to
   `.github/security/govulncheck-exemptions.txt`.
4. In the org settings, add a ruleset that requires `security / result` on
   the default branch of every repo (design question 1). Add it after every
   repo has the caller: a required check that no workflow reports blocks
   every merge.

### The org ruleset

An org owner adds it at
<https://github.com/organizations/luthersystems/settings/rules>:

1. **New ruleset** → **New branch ruleset**.
2. **Ruleset name**: `security`. **Enforcement status**: `Active`.
3. **Bypass list**: leave it empty, so the rule holds for admins too. (Add
   `Organization admin` only if you want a break-glass merge.)
4. **Target repositories**: **All repositories**.
5. **Target branches**: **Add target** → **Include default branch**.
6. **Rules**: tick only **Require status checks to pass**. Under it:
   - **Add checks** → type `security / result`, and pick the
     **GitHub Actions** source, so another app cannot report the name.
   - **Add checks** → type `Socket Security: Pull Request Alerts`, and pick
     the **Socket Security** app as its source. The app reports it on every
     PR (it passes when the PR changes no dependency), so it cannot block a
     PR by not running. Only repos the app is installed on report it, so
     install the app on every repo first (org settings → GitHub Apps →
     Socket Security → **All repositories**).
   - Leave **Require branches to be up to date** off: the check does not
     depend on the base.
   - Tick **Do not require status checks on creation**, so a new repo can
     push its first commit (and its caller) to main.
7. **Create**.

A new repo must add the caller in its first PR; until then the ruleset
blocks every PR in it. Each repo's older per-repo govulncheck workflows can
go after the ruleset is on (one cleanup PR per repo), and a repo that lists
one of them as a required check in branch protection drops it from that
list in the same step.

## Tests

`tests/security/security-test.sh` runs each check (Trivy and Semgrep
included, with the lockfile warning) on fixtures that must fail
and on fixtures that must pass, and asserts the reason in the log.
`tests/security/drift-test.cjs` tests the drift issue logic, and
`tests/security/osv_gate_test.py` tests how the osv gate orders versions and
finds the fix for the installed release line.
`tests/security/autofix-test.sh` tests the auto-fix prompt builder and the
permissions rule above, and `tests/security/autofix-report-test.cjs` tests
the failed-run report. The `CI`
workflow runs both, and runs each action as a caller does. The fixtures are
described in `tests/security/testdata/README.md`.
