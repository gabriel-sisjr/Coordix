# Releasing Coordix

This is the maintainer runbook for publishing `Coordix`, `Coordix.Background` and `Coordix.CodeGen` to nuget.org.

There is one release workflow, [`.github/workflows/release.yml`](../.github/workflows/release.yml), and pushing a tag is the only way to start it. Its checks live in [`.github/scripts/release.sh`](../.github/scripts/release.sh), so you can run each one locally.

- [Branch model and versions](#branch-model-and-versions)
- [Release a prerelease](#release-a-prerelease)
- [Release a stable version](#release-a-stable-version)
- [What the workflow checks](#what-the-workflow-checks)
- [When a release fails](#when-a-release-fails)
- [One-time setup](#one-time-setup)
- [First release: 0.2.1](#first-release-021)

## Branch model and versions

| Branch    | Role                                                   | Releases                                          |
| --------- | ------------------------------------------------------ | ------------------------------------------------- |
| `develop` | Default branch. Every PR targets it.                   | Prereleases: `vX.Y.Z-alpha.N`, `-beta.N`, `-preview.N`, `-rc.N` |
| `main`    | Production. It only moves through a PR from `develop`. | Stable versions: `vX.Y.Z`                         |

- **One version for all three packages.** It is the single `<Version>X.Y.Z</Version>` line in [`src/Directory.Build.props`](../src/Directory.Build.props). That line holds only the base version and never a suffix. The prerelease suffix comes from the tag.
- **Tag format:** `^v[0-9]+\.[0-9]+\.[0-9]+(-(alpha|beta|preview|rc)\.[0-9]+)?$`, without leading zeros. Write `v0.2.1-rc.1`, not `v0.2.1-RC1` or `v0.2.1-rc1`. The dot matters: under SemVer 2.0, `rc.10` sorts after `rc.9`, but `rc10` sorts before `rc9`.
- **Order matters on nuget.org.** A prerelease sorts below its stable version. `0.2.1-rc.2` is therefore useless once `0.2.1` is out, because no client would offer it as an update. The workflow refuses that case. After a stable `X.Y.Z`, the next prerelease must have a higher base, such as `X.Y.(Z+1)-rc.1`.
- **Every published version is permanent.** nuget.org does not allow deleting or replacing a version, only unlisting or deprecating it.

## Release a prerelease

1. **Prepare `develop` through a PR.** If the base version changes, bump `<Version>` in `src/Directory.Build.props`. A `## [X.Y.Z]` section in `CHANGELOG.md` is optional for a prerelease. If it exists, its text becomes the release notes; otherwise the workflow writes a generic note.
2. **Tag the merged commit on `develop`.**

   ```bash
   git fetch origin
   git tag -a v0.2.1-rc.1 -m "Coordix 0.2.1-rc.1" origin/develop
   git push origin v0.2.1-rc.1
   ```

   Push the tag from git; there is no need to create the release in the GitHub UI. If you do publish one there, publishing it creates the tag and starts this workflow, which then overwrites that release's title, notes, flags and files with its own.

3. **Approve the deployment.** The `build` job validates, tests and packs. Then the `publish` job waits for approval of the `nuget` environment under **Actions → the run → Review deployments**.
4. **Verify.** Check that the three packages appear on nuget.org; validation and indexing take a few minutes. Also check that a GitHub Release marked as prerelease exists with the three `.nupkg` files attached.

## Release a stable version

1. **Finish `develop` through a PR.** `<Version>` must be `X.Y.Z`, and `CHANGELOG.md` must have a non-empty `## [X.Y.Z] - YYYY-MM-DD` section. The workflow fails a stable tag without it.
2. **Open a PR from `develop` to `main`** and merge it. The repository ruleset requires linear history on `main`, so use **Squash and merge** (as PR #29 did) or **Rebase and merge**. A merge commit is not allowed.
3. **Tag the resulting commit on `main`.**

   ```bash
   git fetch origin
   git log -1 --oneline origin/main   # must be the commit you just merged
   git tag -a v0.2.1 -m "Coordix 0.2.1" origin/main
   git push origin v0.2.1
   ```

4. **Approve the deployment and verify**, as for a prerelease.
5. **Back-merge `main` into `develop` before the next `develop` → `main` PR.** It is not needed for the release you just made, so it can wait, but skipping it breaks the next promotion. After a squash or rebase merge, the commit on `main` is not in `develop`'s history and the merge base stays at the old commit. Every release edits the `<Version>` line and the top of `CHANGELOG.md`, so the next `develop` → `main` merge conflicts on exactly those lines. This was reproduced in a test repository. A merge of `main` into `develop` (as commit `4aa24ae` did) fixes it. `develop` also requires linear history, so the merge commit needs the ruleset's admin bypass:

   ```bash
   git switch develop && git pull
   git merge --no-ff origin/main -m "chore: back-merge main into develop after vX.Y.Z"
   git push origin develop   # admin bypass of the linear-history rule
   ```

   Otherwise, drop the linear-history rule for `develop` and do the back-merge as a PR with a merge commit.

## What the workflow checks

Before anything is published, the `build` job checks the following (permissions: `contents: read`):

| Check                                                                                                                                                                                                                                                                           | Why                                                                                                                                                                          |
| ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| The tag matches the format above.                                                                                                                                                                                                                                               | Any other `v*` tag fails instead of publishing an odd version.                                                                                                               |
| A prerelease tag's commit is an ancestor of `origin/develop`, and a stable tag's commit is an ancestor of `origin/main` (`git merge-base --is-ancestor`).                                                                                                                       | Enforces the branch model. The old workflows could publish `develop` code as a stable version.                                                                               |
| The tag's base version equals `<Version>` in `src/Directory.Build.props`.                                                                                                                                                                                                       | The code and the tag cannot disagree.                                                                                                                                        |
| No package has this version on nuget.org yet. For a prerelease, the stable base version must not exist either.                                                                                                                                                                  | Prevents a partial publish. Only an HTTP 404 from the flat container counts as "no versions". Any other error fails the run. `--skip-duplicate` is never used.               |
| For a stable tag, `CHANGELOG.md` has a non-empty `## [X.Y.Z]` section.                                                                                                                                                                                                          | The GitHub Release needs notes. Relative links in the section are rewritten to absolute URLs at the tag.                                                                     |
| Restore, build in Release, test, then pack the three projects with `-p:Version=<full version>`.                                                                                                                                                                                 | One version everywhere: in the assemblies, the packages, and the dependency on `Coordix`.                                                                                    |
| Exactly three `.nupkg` files with the expected IDs and version. `Coordix.Background` and `Coordix.CodeGen` depend on `Coordix` at exactly that version with `exclude="Build,Analyzers"` and no `include`. `Coordix.CodeGen` contains `analyzers/dotnet/cs/Coordix.CodeGen.dll`. | Guards against the 0.2.0 defect, where `Coordix.Background` depended on `Coordix` without compile assets and a project installing only `Coordix.Background` did not compile. |

The `publish` job (environment `nuget`, permissions `contents: write` and `id-token: write`) then works as follows:

1. It checks that all three packages are in the artifact and runs the nuget.org check again, because approval may come much later.
2. It gets a nuget.org API key valid for one hour through Trusted Publishing (`NuGet/login`). No API key is stored in the repository.
3. It pushes `Coordix`, then `Coordix.Background`, then `Coordix.CodeGen`.
4. It creates the GitHub Release with `gh release create <tag> --verify-tag`, attaching the three packages, with `--prerelease` for prerelease tags. If a release for the tag already exists (for example, one published from the GitHub UI, which also creates the tag), it updates that release instead: title, notes from `CHANGELOG.md`, the prerelease/latest flags, and the packages (`--clobber`).

Two release runs never overlap: the concurrency group is `release`, with `cancel-in-progress: false`. GitHub keeps at most one run waiting in the group, so if a third tag arrives, the earlier waiting run is cancelled.

### Running the checks locally

```bash
bash .github/scripts/release.sh validate-tag v0.2.1-rc.1
bash .github/scripts/release.sh check-version src/Directory.Build.props 0.2.1
bash .github/scripts/release.sh check-nuget 0.2.1 Coordix Coordix.Background Coordix.CodeGen
bash .github/scripts/release.sh release-notes CHANGELOG.md 0.2.1 false /tmp/notes.md v0.2.1
dotnet pack src/Core/Core.csproj -c Release -p:Version=0.2.1-rc.1 -o /tmp/pkgs   # and the other two
bash .github/scripts/release.sh verify-packages /tmp/pkgs 0.2.1-rc.1
```

`check-nuget` needs `curl` and `jq`, and `verify-packages` needs `python3`.

## When a release fails

- **The `build` job failed, or the deployment was rejected.** Nothing was published. Fix the cause, then delete the tag and tag again:

  ```bash
  git push origin --delete v0.2.1-rc.1
  git tag -d v0.2.1-rc.1
  ```

- **A push failed after `Coordix` (or `Coordix.Background`) was already published.** Re-running the job fails by design, because the version now exists. You have two options:
  - Release the next version: `-rc.(N+1)` for a prerelease, or the next patch for a stable version. This is the simple path for a prerelease.
  - Push the missing packages by hand from the run's artifact (`release-<version>`). Trusted Publishing keys are only issued inside the workflow. For a manual push, create a short-lived API key on nuget.org with only the **Push** scope, limited to the missing package and expiring in one day. Delete the key afterwards.

    ```bash
    gh run download <run-id> -n release-0.2.1 -D artifacts
    dotnet nuget push artifacts/Coordix.CodeGen.0.2.1.nupkg --api-key <temporary key> --source https://api.nuget.org/v3/index.json
    ```

- **Only the GitHub Release step failed.** All three packages are on nuget.org. Create the release by hand from the artifact, and add `--prerelease` for a prerelease:

  ```bash
  gh run download <run-id> -n release-0.2.1 -D artifacts
  gh release create v0.2.1 --verify-tag --title v0.2.1 --notes-file artifacts/release-notes.md \
    artifacts/Coordix.0.2.1.nupkg artifacts/Coordix.Background.0.2.1.nupkg artifacts/Coordix.CodeGen.0.2.1.nupkg
  ```

- **`NuGet/login` failed.** Check that the Trusted Publishing policy exists and is active, and that its values match exactly (see below). Also check that `NUGET_USER` is the nuget.org profile name.

## One-time setup

These steps cover roadmap item REL-01 and must be done by hand in the nuget.org and GitHub UIs **before the first tag is pushed**.

### 1. nuget.org Trusted Publishing policy

Sign in to nuget.org as the owner of the three packages, click your username, open **Trusted Publishing** and add a policy. The values below are a contract with `release.yml`; if either side changes, publishing fails until the other is updated.

| Field            | Value                                                        |
| ---------------- | ------------------------------------------------------------ |
| Policy owner     | The nuget.org account that owns the three packages           |
| Repository Owner | `gabriel-sisjr`                                              |
| Repository       | `Coordix`                                                    |
| Workflow File    | `release.yml` (file name only, without `.github/workflows/`) |
| Environment      | `nuget`                                                      |

- The policy covers every package owned by the selected owner.
- A new policy may show as _temporarily active for 7 days_; this happens mostly with private repositories. A successful publish within that window activates it permanently. The window can be restarted from the UI.

### 2. GitHub environment `nuget`

Referencing `environment: nuget` in the workflow does **not** protect anything. If the environment does not exist, GitHub creates it on the first run **without any protection rules**, and the publish job starts right away. Configure it first under **Settings → Environments → New environment → `nuget`**:

- **Required reviewers:** add yourself. As the only maintainer you approve your own release, so leave **Prevent self-review** unchecked.
- **Deployment branches and tags:** choose **Selected branches and tags** and add a rule of type **Tag** with pattern `v*`. Without this rule, a workflow on any branch could deploy to this environment.
- **Allow administrators to bypass configured protection rules:** uncheck it if you want the approval step to apply to you too.
- **Environment secret `NUGET_USER`:** your nuget.org **profile name**, as in `https://www.nuget.org/profiles/<name>`, not your e-mail. `NuGet/login` sends it as its required `user` input. It is not sensitive, but Microsoft's documentation recommends a secret, and scoping it to the environment keeps it in the publish job.

### 3. Remove the long-lived API key

- Delete the repository secret `NUGET_API_KEY` under **Settings → Secrets and variables → Actions**.
- On nuget.org, open **API Keys** and delete the key it held.

### 4. Recommended

Add a tag ruleset for `refs/tags/v*` that limits who can create, update or delete release tags. Anyone with write access can push a tag and start a run, so today the environment approval is the only gate.

## First release: 0.2.1

This section covers roadmap items REL-00 and REL-04. Do the [one-time setup](#one-time-setup) first.

1. **Merge the M0 PR** (`chore/m0-release-pipeline`) into `develop`.
2. **Optional: release `v0.2.1-rc.1` from `develop`.** This is **not a dry run**. It publishes three real, permanent prerelease packages, which can only be unlisted afterwards. It does test Trusted Publishing, the environment and the package checks end to end before the stable release. For a rehearsal that publishes nothing, push the rc tag, let the `build` job finish, **reject** the `nuget` deployment, and then delete the tag. That rehearsal runs restore, build, test, pack and the package checks. It only works once the environment has required reviewers. Follow [Release a prerelease](#release-a-prerelease). Then confirm that installing only `Coordix.Background` compiles:

   ```bash
   dotnet new console -o /tmp/coordix-smoke && cd /tmp/coordix-smoke
   dotnet add package Coordix.Background --version 0.2.1-rc.1
   echo 'using Coordix.Interfaces;' > Smoke.cs
   dotnet build   # 0.2.0 fails here with CS0234 or CS0246
   ```

3. **Date the changelog.** Change `## [0.2.1] - Unreleased` to `## [0.2.1] - YYYY-MM-DD` through a PR to `develop`.
4. **Open a PR from `develop` to `main`** and squash-merge it.
5. **Tag `v0.2.1` on `main`** and approve the deployment, following [Release a stable version](#release-a-stable-version).
6. **Verify.** All three packages should be at `0.2.1` on nuget.org, and a GitHub Release `v0.2.1` should exist. Because of the squash merge, `git log origin/main..origin/develop` will not be empty. Check the content instead: `git diff origin/main origin/develop` should be empty.
7. **Back-merge `main` into `develop`**, as in step 5 of [Release a stable version](#release-a-stable-version). Do this before work for 0.2.2 is promoted to `main`.
8. **Clean up nuget.org by hand**, from each package's **Manage** page:
   - **Done on 2026-11-30:** every version of `Coordix.Background` and `Coordix.CodeGen` was deprecated and unlisted. Until 0.2.1 is published, `dotnet add package Coordix.Background` without a version finds nothing; projects that pin an old version still restore it.
   - **After 0.2.1 is live (optional):** edit those deprecations to set the alternate package to the same ID at `0.2.1`, so the warning points users to the fix.
   - **`Coordix` (core):** keep 0.2.0 listed until 0.2.1 is published. It is the only usable version of the core package until then. Afterwards, consider deprecating it in favor of 0.2.1.
9. **Add the retroactive tag `v0.2.0`** on `1bdfe7a`. That is the PR #29 squash commit on `main`, from which `Coordix 0.2.0`, `Coordix.Background 0.2.0` and `Coordix.CodeGen 0.1.0` were published:

   ```bash
   git fetch origin
   git tag -a v0.2.0 1bdfe7a -m "Coordix 0.2.0, Coordix.Background 0.2.0, Coordix.CodeGen 0.1.0 (tagged retroactively)"
   git push origin v0.2.0
   ```

   **Pushing this tag publishes nothing.** For a tag push, GitHub runs the workflows that exist in the tagged commit, not the ones on the default branch. At `1bdfe7a`, there is no `release.yml`. `ci.yml` and `publish-core.yml` filter `push` by `branches` only, and a workflow that filters only by branches does not run for tag pushes. `publish-background.yml` and `publish-codegen.yml` are `workflow_dispatch` only, `dependabot.yml` is `pull_request`, and `security.yml` is `schedule` or `workflow_dispatch`. You can check this with `git show 1bdfe7a:.github/workflows/<file>`.

   The tag also passes `validate-tag`. That is harmless, because the release workflow does not exist at that commit.
