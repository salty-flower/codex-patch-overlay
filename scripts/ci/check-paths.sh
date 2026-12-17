#!/usr/bin/env bash
set -euo pipefail

# Classify changed repository paths (one per line on stdin) into check.yml job gates.
# Emits `nix_build=true|false` and `test=true|false` for $GITHUB_OUTPUT.

event_name="${EVENT_NAME:-}"
head_ref="${HEAD_REF:-}"

# Always run the full check suite on main pushes, manual runs, and auto-release PRs.
if [[ "$event_name" != "pull_request" ]] || [[ "$head_ref" =~ ^auto-release/rust-v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "nix_build=true"
  echo "test=true"
  exit 0
fi

nix_build=false
run_test=false
saw_any=false

while IFS= read -r path; do
  [[ -z "$path" ]] && continue
  saw_any=true
  case "$path" in
    patches/* | scripts/ci/* | .github/workflows/check.yml)
      nix_build=true
      run_test=true
      ;;
    overlays/* | flake.nix | flake.lock | .github/actions/install-nix/*)
      nix_build=true
      ;;
  esac
done

# Fail closed if no changed paths were supplied on a PR.
if [[ "$saw_any" != true ]]; then
  nix_build=true
  run_test=true
fi

echo "nix_build=${nix_build}"
echo "test=${run_test}"
