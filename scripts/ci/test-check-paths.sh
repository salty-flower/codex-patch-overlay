#!/usr/bin/env bash
set -euo pipefail

script="${1:-scripts/ci/check-paths.sh}"

assert_case() {
  local label="$1"
  local event_name="$2"
  local head_ref="$3"
  local expected_nix="$4"
  local expected_test="$5"
  shift 5

  local output
  if (( $# == 0 )); then
    output="$(EVENT_NAME="$event_name" HEAD_REF="$head_ref" bash "$script" < /dev/null)"
  else
    output="$(printf '%s\0' "$@" | EVENT_NAME="$event_name" HEAD_REF="$head_ref" bash "$script")"
  fi
  local expected
  expected="$(printf 'nix_build=%s\ntest=%s' "$expected_nix" "$expected_test")"
  if [[ "$output" != "$expected" ]]; then
    echo "FAIL ($label): expected:" >&2
    printf '%s\n' "$expected" >&2
    echo "got:" >&2
    printf '%s\n' "$output" >&2
    exit 1
  fi
}

assert_case "push to main always runs full suite" \
  "push" "" "true" "true"

assert_case "auto-release PR forces full suite even if only scripts listed" \
  "pull_request" "auto-release/rust-v0.179.0" "true" "true" \
  "scripts/auto-release.nu"

assert_case "scripts and auto-release workflow PR skips heavy builds" \
  "pull_request" "ci/tweaks" "false" "false" \
  "scripts/auto-release.nu" ".github/workflows/auto-release-merge.yml"

assert_case "overlay-only PR runs nix-build only" \
  "pull_request" "fix/overlay" "true" "false" \
  "overlays/codex-patched.nix"

assert_case "flake-only PR runs nix-build only" \
  "pull_request" "chore/flake" "true" "false" \
  "flake.nix" "flake.lock"

assert_case "patch PR runs both nix-build and test" \
  "pull_request" "feat/patch" "true" "true" \
  "patches/timed-queue.patch"

assert_case "check.yml PR runs both nix-build and test" \
  "pull_request" "ci/check" "true" "true" \
  ".github/workflows/check.yml"

assert_case "scripts/ci PR runs both nix-build and test" \
  "pull_request" "ci/helper" "true" "true" \
  "scripts/ci/check-paths.sh"

assert_case "empty PR diff fails closed to full suite" \
  "pull_request" "ci/empty" "true" "true"

# Real git rename test: moving a file out of patches/ into docs/ must still trigger both checks
# when fed from `git diff --no-renames --name-only -z`.
tmp_repo="$(mktemp -d)"
trap 'rm -rf "$tmp_repo"' EXIT
git -C "$tmp_repo" init -b main --quiet
git -C "$tmp_repo" config user.name "Path Test"
git -C "$tmp_repo" config user.email "path-test@example.invalid"
git -C "$tmp_repo" config commit.gpgsign false
mkdir -p "$tmp_repo/patches" "$tmp_repo/docs"
printf 'example patch\n' > "$tmp_repo/patches/old.patch"
git -C "$tmp_repo" add -A
git -C "$tmp_repo" commit --quiet -m "add patch"
base_sha="$(git -C "$tmp_repo" rev-parse HEAD)"
git -C "$tmp_repo" mv "patches/old.patch" "docs/old.patch"
git -C "$tmp_repo" commit --quiet -m "move patch out of patches/"

rename_output="$(git -C "$tmp_repo" diff --no-renames --name-only -z "${base_sha}...HEAD" | EVENT_NAME="pull_request" HEAD_REF="refactor/move-patch" bash "$script")"
expected_rename="$(printf 'nix_build=true\ntest=true')"
if [[ "$rename_output" != "$expected_rename" ]]; then
  echo "FAIL (rename out of patches/): expected $expected_rename, got $rename_output" >&2
  exit 1
fi

# Delayed piped git diff into an early-returning auto-release branch must not SIGPIPE (exit 141) under pipefail.
auto_release_pipe_output="$({ git -C "$tmp_repo" rev-parse HEAD >/dev/null; git -C "$tmp_repo" diff --no-renames --name-only -z "${base_sha}...HEAD"; } | EVENT_NAME="pull_request" HEAD_REF="auto-release/rust-v0.180.0" bash "$script")"
if [[ "$auto_release_pipe_output" != "$expected_rename" ]]; then
  echo "FAIL (piped git diff on auto-release branch): expected $expected_rename, got $auto_release_pipe_output" >&2
  exit 1
fi

echo "PASS: check-paths.sh NUL-delimited and rename-safe path classification verified"
