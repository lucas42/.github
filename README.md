# lucas42/.github

This repository hosts org-wide reusable GitHub Actions workflows for the `lucas42` organisation.

## Naming convention

Workflow files are named with a prefix indicating their type:

- `reusable-*` — reusable workflows intended to be called from other repos via `uses:`
- No prefix — local workflows that run directly in this repo (e.g. `auto-merge.yml`, `smoke-test.yml`)

## Reusable workflows

| Workflow | Purpose |
|---|---|
| `.github/workflows/reusable-dependabot-auto-merge.yml` | Auto-merges Dependabot pull requests, closes any that move an image in a Dockerfile or compose file to a pre-release version, and disarms auto-merge if any commit on the PR is not authored by `dependabot[bot]` |
| `.github/workflows/reusable-code-reviewer-auto-merge.yml` | Merges a pull request once every required approver has approved it: `lucos-code-reviewer[bot]`, lucas42 on supervised repos, and configy's `additionalReviewers`, excluding the author |
| `.github/workflows/reusable-convention-check.yml` | Checks that a repo follows the standard lucos conventions |

## Versioning

This repo uses semantic versioning tags (e.g. `v1.0.0`, `v1.1.0`). A new tag is created automatically after every merge to `main`, once the smoke test suite passes:

- **Minor bump** (`v1.0.0` → `v1.1.0`): every merge to `main`
- **Major bump** (`v1.0.0` → `v2.0.0`): reserved for breaking changes to the caller workflow interface (e.g. new required secrets, changed trigger requirements) — done manually

### Smoke test gate

The `release.yml` workflow only tags a commit if the smoke test suite passes, so callers aren't automatically updated to a version that fails these tests.

There are two kinds of test:

- **Offline script tests** run the merge steps and the provenance guard from the commit being tested, against a fake `gh`.
- **End-to-end tests** open real PRs in [lucas42/.github-test](https://github.com/lucas42/.github-test), which calls the reusable workflows at `@main`. After a merge here, they run the new version before it's tagged.

| Workflow | Tested end to end | Not tested end to end |
|---|---|---|
| `reusable-code-reviewer-auto-merge` | An approved PR is merged directly | Turning on auto-merge to wait for required checks (offline tests only) |
| `reusable-dependabot-auto-merge` | It starts and skips a PR that isn't from Dependabot, and fails to start without its secrets | Merging or closing a Dependabot PR, or turning off auto-merge (offline tests only) |
| `reusable-convention-check` | Nothing | Everything (no offline tests either) |

On a PR here, the end-to-end tests run the version on `main`, not the PR's. A broken workflow can still be merged, but it won't be tagged if these tests catch it.

### Pinning callers

Callers should pin to a tag (not a bare SHA) so Dependabot can detect and open PRs when new versions are published:

```yaml
jobs:
  auto-merge:
    uses: lucas42/.github/.github/workflows/reusable-dependabot-auto-merge.yml@v1.0.0
```

Dependabot will open PRs to update `@v1.0.0` → `@v1.1.0` etc., which auto-merge via the `reusable-dependabot-auto-merge` workflow itself.

## Usage

Call a reusable workflow from any repo in the `lucas42` org:

```yaml
jobs:
  auto-merge:
    uses: lucas42/.github/.github/workflows/reusable-dependabot-auto-merge.yml@v1.0.0
```

For the code-reviewer workflow, secrets must be passed explicitly:

```yaml
jobs:
  auto-merge:
    uses: lucas42/.github/.github/workflows/reusable-code-reviewer-auto-merge.yml@v1.0.0
    secrets:
      LUCOS_CI_APP_ID: ${{ secrets.LUCOS_CI_APP_ID }}
      LUCOS_CI_PRIVATE_KEY: ${{ secrets.LUCOS_CI_PRIVATE_KEY }}
```

See each workflow file for full documentation.
