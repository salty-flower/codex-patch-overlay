# Release Workflow

## Release Gate

| Gate | Required |
| --- | --- |
| Manifest check | Enabled patches have SHA and patch file |
| Build check | `nix flake check --all-systems` |
| Patch check | `nu scripts/check-release.nu` |
| Tracking check | Carried patches are recorded in `patches/manifest.toml` |
| Package contract | Release build and packaging steps pass the target upstream validator for Linux and macOS |

`nix flake check` builds `codex-patched` with
`cargoBuildFlags = --package codex-cli --package codex-code-mode-host --package codex-responses-api-proxy --package codex-exec-server-cli` and `doCheck`
empty — it runs **no tests**, for any crate, including `codex-tui`. A patch's own
bundled test (e.g. one added alongside a struct/behavior change) can be permanently
broken and this gate will never catch it; treat such tests as unverified until run
separately. `git apply --check` passing does not mean the workspace compiles either —
a patch that adds a field to an existing struct must be re-checked against every
construction site on the new upstream, and `auto-release`'s `verify-patches-apply`
stops at the first failing patch, so a reported failure understates the real scope.
Always verify ALL enabled patches applied cumulatively, not just the one you touched.

Use `--all-systems` to evaluate every declared platform without omitted-system warnings.
Nix still builds only the current platform's checks, so macOS and Linux build gates run on their respective hosts.

## Incremental CI Caching

| Lane | Cache Unit | Quota Guard & Concurrency |
| --- | --- | --- |
| `check.yml` (`nix-build`) | Two-stage Linux split: `packages.x86_64-linux.codex-cargo-deps` (stubbed workspace `.rs`, pure-Nix manifest-only patch diffs, recorded `$NIX_BUILD_TOP`) + `checks.x86_64-linux.codex-patched` via `actions/cache` + `nix copy` | Stage 1 compiles `.rlib`s across `--cores 4` and saves before Stage 2 runs; Stage 2 skips artifact extraction if `$NIX_BUILD_TOP` differs and links at `--cores 2` within 16 GiB RAM |
| `check.yml` (`test`) | `mozilla-actions/sccache-action` (`SCCACHE_GHA_ENABLED=true`, `SCCACHE_IDLE_TIMEOUT=0`) per-crate cache + `Swatinem/rust-cache` (`cache-targets: false`, `cache-bin: false`, `cache-on-failure: true`) for registry/git checkouts | `scripts/ci/nextest-overlay.toml` (`--profile overlay-ci`) runs in-memory unit tests at `num-cpus` and caps `codex-core`, `codex-app-server`, `codex-login`, `codex-arg0` at `max-threads = 2` with `threads-required = 2` |
| `release.yml` (`build`) | `Swatinem/rust-cache` restores from `main` with `save-if: ${{ github.ref_type != 'tag' }}` | Blocks ~8.5 GiB of tag-isolated write-only archives on routine tag releases while leaving `workflow_dispatch --ref main` recovery/prerelease builds eligible to populate reusable `main` caches (which count toward the 10 GB repo quota) |

## Packaged Binaries

A release must ship every executable the `codex` entrypoint resolves at runtime,
because neither the tarball nor the Nix package fetches a missing helper later.

| Path in package | Built by | Needed for |
| --- | --- | --- |
| `bin/codex` | `--bin codex` | the CLI/TUI entrypoint |
| `bin/codex-responses-api-proxy` | `--bin codex-responses-api-proxy` | `codex responses-api-proxy` |
| `bin/codex-code-mode-host` | `--bin codex-code-mode-host` | code mode, mandatory from upstream 0.147.0 |
| `bin/codex-exec-server` | `--bin codex-exec-server` | execution server, required by upstream package layout from 0.166.0 |
| `codex-path/rg` | upstream `scripts/codex_package/rg`, fetched by `ripgrep.py` | file search; required by upstream's package layout |
| `codex-resources/bwrap` | `--bin bwrap`, Linux only | sandboxed exec on Linux |

`codex-resources/` must exist even when it is empty, as on macOS; upstream's layout validator requires it.
Upstream 0.163.0 removed the zsh-fork shell backend and ignores `shell_zsh_fork`,
so packages no longer ship `codex-resources/zsh/bin/zsh`.

The release workflow fetches the target-specific ripgrep archive from the staged
upstream DotSlash manifest and verifies its SHA-256 before packaging it.
The publish job downloads this run's two target artifacts through the Actions API and verifies each API-provided ZIP digest before extraction.
CI-only OpenSSL installer patches come from the exact workflow commit, while the application patch stack and package metadata come from the release tag.
This lets a corrected workflow rebuild an existing source tag without moving that tag.
Before compiling, it installs both carried compressed app-server schema exports,
matching the test workflow and Nix `postPatch`; these payloads are embedded in the binary.
It writes the upstream package metadata, including the upstream version and target,
and runs the upstream layout validator before archiving each package.
The Nix overlay installs the same metadata and copies
Nix's ripgrep and Linux bubblewrap into the package resource paths.
Helper executables must be regular files: the daemon installer rejects links that escape the package root.
The overlay disables nixpkgs' ripgrep PATH wrapper because Codex adds `codex-path` itself,
and the daemon requires the packaged entrypoint to match the running executable.
The `package-layout` flake check verifies helper execution, rejects escaping links and directory links,
validates the actual Nix package with the pinned upstream validator,
checks its executable files against upstream's source-build list,
and starts and stops a daemon in an isolated home with automatic updates disabled.
The `upstream-package-contract` check executes the release workflow's real build and packaging steps with stub executables,
compares built and packaged binaries with upstream's source-build list,
and runs the upstream validator for both release targets without compiling Rust.

`codex-rs/install-context` looks for `codex-code-mode-host` under
`codex-resources/` first and then next to the running `codex` executable,
so `bin/` placement satisfies both upstream's own layout
(`scripts/codex_package/layout.py`) and a Nix install that copies only `bin/`.

Upstream 0.147.0 promoted `features.code_mode_host` to stable with
`default_enabled: true` and dropped the in-process runtime.
With the host binary absent, codex reports
`Code Mode is unavailable because failed to spawn code-mode host …` and code mode
fails closed.
Setting `features.code_mode_host = false` does not restore an in-process
fallback: it selects `DisabledCodeModeSessionProvider`, which rejects every
session.

Re-check this table on each upstream bump.
A new helper binary shows up as a `--bin` target in
`scripts/codex_package/cargo.py` and as a `required_files` entry in
`scripts/codex_package/layout.py`.

## Release Steps

1. Set `release.patch_suffix` in `patches/manifest.toml`.
2. Confirm enabled patch list.
3. Run `nu scripts/check-release.nu`.
4. Tag release as `codex-<upstream-version>-<patch-suffix>`.
5. Push the tag; `.github/workflows/release.yml` builds and publishes GitHub
   Release artifacts.
6. Publish release notes from manifest entries.
7. Move the `latest-release` branch to the released commit after GitHub Release
   publication succeeds.
   The publish checkout uses `RELEASE_PUSH_TOKEN` so ref updates can include workflow files.

## Auto Release

`.github/workflows/auto-release.yml` polls official `openai/codex` releases every
six hours. The workflow ignores prereleases and only considers stable
`rust-vX.Y.Z` tags.

When a newer upstream release exists, `scripts/auto-release.nu`:

1. Checks whether the patched GitHub Release already exists.
   If only its tag exists and no `release.yml` run for that tag is queued or running, dispatches the release build again to recover from an interrupted build.
   A tag cut by hand is still building for over an hour; dispatching then would rebuild it and overwrite the published assets with different digests, as happened once for `codex-0.163.0-patch.2`.
   Dispatched runs are titled `release <tag>` so this check can see them.
2. Checks whether an open `auto-release/<upstream-tag>` PR already exists for an upstream bump and exits early if so, avoiding duplicate runs or overwriting manual fixes on that branch.
3. Checks out the upstream tag and tries applying enabled patches directly with `git apply --check` / `git apply`.
   Pure line-number offsets pass this step directly with no patch rewrites.
4. If direct `git apply` fails on an upstream bump (for example when upstream edits a non-overlapping line inside a hunk's 3-line context), replays the enabled patch stack onto the recorded `upstream_sha` and runs a deterministic 3-way `git rebase --onto <target-sha>`.
   Any merge conflict or dropped/empty patch aborts immediately for manual or AI porting.
   When rebase succeeds cleanly, patches whose old bytes still apply and reproduce the exact rebased tree stay byte-identical, and only the remaining patches are refreshed from their PRE→TARGET commits.
5. Updates enabled manifest entries to the new upstream tag, commit SHA, source hash, and Cargo vendor hash, then runs `nix flake check --all-systems`.
6. Chooses the release path based on whether any `.patch` file changed:
   - **No patch files refreshed (pure offset / clean apply)**: commits the manifest and release record directly to `main`, tags `codex-<upstream-version>-patch.1`, and pushes the tag to trigger `release.yml`.
   - **One or more patch files refreshed via 3-way rebase**: pushes branch `auto-release/<upstream-tag>` and opens a PR against `main` without tagging yet so `check.yml` runs `nix-fast`, `nix-build`, and `test` (unit and integration tests).
     When `check.yml` completes with `nix-fast`, `nix-build`, and `test` all passing on the exact same-repo PR head SHA, `.github/workflows/auto-release-merge.yml` (`scripts/auto-release-merge.nu`) squash-merges the PR, deletes its branch, and tags the resulting squash commit on `main` to trigger `release.yml`.
     Converting the PR to Draft pauses auto-merge.
7. Lets the release workflow move `latest-release` after artifacts are published.
   The move script refuses to move the ref backward if an older release job finishes after a newer one.

If patch application or `nix flake check` fails, no tag or GitHub Release is
created. Patch state remains in `patches/manifest.toml` and the docs tree, not
GitHub Issues or Projects.

Consumers that want the newest published patch release can use:

```nix
inputs.codex-patch-overlay.url = "github:salty-flower/codex-patch-overlay/latest-release";
```

## Manual Prerelease

`gh release create <tag> --prerelease --target <sha>`, then
`gh workflow run release.yml --ref main -f tag=<tag>`. Requires
`RELEASE_PUSH_TOKEN` (see below) — the default `GITHUB_TOKEN` can create a
release on a tag push but cannot update one that already exists
(`403 Resource not accessible by integration`). `isPrerelease=true` keeps
`latest-release` from moving.

## Hand-Assembled Release

Reuse published binaries instead of rebuilding when a release only has to add or
replace a helper binary — a full CI run spends one to two hours rebuilding v8 for
artifacts that would be equivalent.
`codex-0.147.0-patch.2` did this: `codex` and `codex-responses-api-proxy` came
from `codex-0.147.0-patch.1`, `codex-code-mode-host` came from upstream's own
`rust-v0.147.0` release assets.

1. Bump `release.patch_suffix`, commit, push `main`.
2. Rebuild each `<tag>-<target>/` tree from the previous release's tarball, drop
   the added binary into `bin/`, and refresh the packaged `manifest.toml` from the
   released commit.
3. Re-tar with GNU tar and write a `shasum -a 256` sidecar naming the archive
   itself.
4. `gh release create <tag> --target <full-sha> --notes-file … <assets>`.
5. **Cancel the `release.yml` run that this triggers, immediately.** Creating a
   release through the API creates the tag, which fires `on: push: tags:`; that
   run would rebuild from source and overwrite the uploaded assets with different
   SHA-256 digests, breaking any pin made in the meantime.
6. Move the release ref: `nu scripts/move-latest-release-ref.nu <tag>`.
   The script resolves the tag's commit independently of the current checkout.
   Run it after publication when the publish job did not move the ref.
7. Record the provenance in `docs/records/`, since the release notes are the only
   other place that says the artifacts are not purely CI-built.

Only reuse binaries whose source is unaffected by the patch stack, and say why in
the record.
For a helper taken from upstream, check that no enabled patch touches its crate
or the protocol it speaks before mixing it with a patched `codex`.

## `RELEASE_PUSH_TOKEN`

Required by `auto-release.yml` (commit/tag/PR/dispatch) and `auto-release-merge.yml` (squash-merge/tag) so PR creation and tag pushes trigger downstream `check.yml` and `release.yml` workflows (which `GITHUB_TOKEN` suppresses).
Also read by `release.yml`'s publish checkout and release upload, where it still falls back to `github.token` when unset.

Fine-grained PAT requirements, repo-scoped to `codex-patch-overlay`:

| Permission | Level | Used for |
| --- | --- | --- |
| Contents | Read and write | commit, tag, push, create/update release, upload assets |
| Pull requests | Read and write | open auto-release rebase PRs and squash-merge them after `check.yml` passes |
| Workflows | Read and write | `gh workflow run` dispatch; also required for release **update** (`Contents` alone 403s with `Resource not accessible by personal access token`) |

For a classic PAT, grant `repo` and `workflow` scopes.
The [`workflow` scope](https://docs.github.com/en/apps/oauth-apps/building-oauth-apps/scopes-for-oauth-apps) permits pushes that add or update workflow files.

## Known CI Failure Modes

Workflows use the shared `.github/actions/install-nix` action to retain upstream Nix installation while selecting unused Linux system UIDs for its build users.
The selection fails if the runner has no sufficiently large free range; it does not modify the runner's account policy.

| Symptom | Cause | Fix |
| --- | --- | --- |
| macOS build cancelled after two hours during release verification | A cold runner can exceed the previous 120-minute job limit before the V8 sandbox test finishes | Use the 240-minute build job limit and dispatch the existing tag after the previous run stops |
| Build: `could not find native static library rusty_v8` | `Swatinem/rust-cache` full-matches on an unchanged `Cargo.lock` (e.g. a patch.N+1 re-release) and restores `v8`'s build-script output, whose baked linker path only the fresh build populates | `release.yml` stages the archive at `$GITHUB_WORKSPACE/.rusty_v8` (run-stable) and runs `cargo clean -p v8` after cache restore, forcing `v8` to rebuild every run |
| `nix flake check` fails on `checks.<system>.latest-release-ref`: `no matches found` | `flake.nix` pins the build jobs' `Swatinem/rust-cache` key to `${{ matrix.target }}` via a `yq` assertion — do not change it to bust a cache | bust a poisoned cache with `gh cache delete <id>` instead of changing the key |
| `publish`: `403 Resource not accessible by integration` | `GITHUB_TOKEN` cannot update a release that already exists (only create one on tag push) | pass `token: ${{ secrets.RELEASE_PUSH_TOKEN \|\| github.token }}` to `action-gh-release` |
| `publish`: `403 Resource not accessible by personal access token` | fine-grained PAT has `Contents: write` but not `Workflows: write` | add `Workflows: write` to the PAT |
| `test`: `could not locate binary "codex-code-mode-host"` or `"test_stdio_server"` | Rust 1.100's cargo makes the `assert_cmd` fallback in `codex-utils-cargo-bin` look under `target/debug/build/`, where the prebuilt helpers are not | `check.yml` passes `CARGO_BIN_EXE_codex_code_mode_host` and `CARGO_BIN_EXE_test_stdio_server` to the unit-test step |
| `nix`: vendor-staging hash mismatch right after pinning `cargo_hash` | A single fresh vendor fetch occasionally returns a tree that later fresh fetches do not reproduce; it happened on both the 0.167.0 and 0.169.0 ports, once locally and once in CI | Pin the hash only after two fresh fetches agree, in CI or on separate machines; do not chase a one-off value |
| `publish`: push rejected for missing `workflows` permission | checkout persisted `GITHUB_TOKEN`; the `latest-release` ref update contains workflow-file changes | pass the existing `RELEASE_PUSH_TOKEN` to `actions/checkout` |
