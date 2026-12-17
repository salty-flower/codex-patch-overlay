#!/usr/bin/env bash
set -euo pipefail

script="${1:-scripts/ci/check-paths.sh}"

assert_case() {
  local label="$1"
  local event_name="$2"
  local head_ref="$3"
  local files="$4"
  local expected_nix="$5"
  local expected_test="$6"

  local output
  output="$(printf '%s' "$files" | EVENT_NAME="$event_name" HEAD_REF="$head_ref" bash "$script")"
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
  "push" "" "" "true" "true"

assert_case "auto-release PR forces full suite even if only scripts listed" \
  "pull_request" "auto-release/rust-v0.179.0" $'scripts/auto-release.nu\n' "true" "true"

assert_case "scripts and auto-release workflow PR skips heavy builds" \
  "pull_request" "ci/tweaks" $'scripts/auto-release.nu\n.github/workflows/auto-release-merge.yml\n' "false" "false"

assert_case "overlay-only PR runs nix-build only" \
  "pull_request" "fix/overlay" $'overlays/codex-patched.nix\n' "true" "false"

assert_case "flake-only PR runs nix-build only" \
  "pull_request" "chore/flake" $'flake.nix\nflake.lock\n' "true" "false"

assert_case "patch PR runs both nix-build and test" \
  "pull_request" "feat/patch" $'patches/timed-queue.patch\n' "true" "true"

assert_case "check.yml PR runs both nix-build and test" \
  "pull_request" "ci/check" $'.github/workflows/check.yml\n' "true" "true"

assert_case "scripts/ci PR runs both nix-build and test" \
  "pull_request" "ci/helper" $'scripts/ci/check-paths.sh\n' "true" "true"

assert_case "empty PR diff fails closed to full suite" \
  "pull_request" "ci/empty" "" "true" "true"

echo "PASS: check-paths.sh path classification verified"
