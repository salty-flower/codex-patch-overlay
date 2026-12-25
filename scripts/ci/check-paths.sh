#!/usr/bin/env bash
set -euo pipefail

# Classify NUL-delimited changed repository paths (from `git diff --no-renames --name-only -z`)
# into check.yml job gates. Emits `nix_build=true|false` and `test=true|false` for $GITHUB_OUTPUT.

event_name="${EVENT_NAME:-}"
head_ref="${HEAD_REF:-}"

# Always run the full check suite on main pushes, manual runs, and auto-release PRs.
# Drain non-TTY stdin before exiting so a piped `git diff ... | check-paths.sh`
# under `set -o pipefail` never fails with SIGPIPE (exit 141) when `git diff`
# writes after an early exit closes the pipe.
if [[ "$event_name" != "pull_request" ]] || [[ "$head_ref" =~ ^auto-release/rust-v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  if [[ ! -t 0 ]]; then
    cat > /dev/null
  fi
  echo "nix_build=true"
  echo "test=true"
  exit 0
fi

nix_build=false
run_test=false
saw_any=false

while IFS= read -r -d '' path || [[ -n "$path" ]]; do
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
