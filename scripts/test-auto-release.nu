#!/usr/bin/env nu

# Tests the pure release-decision helpers that auto-release.nu and auto-release-merge.nu use.

use lib/release.nu *

def expect [condition: bool, message: string] {
  if not $condition {
    error make { msg: $message }
  }
}

def main [] {
  expect ((release-patch-suffix "rust-v0.140.0" "rust-v0.141.0" "patch.3") == "patch.1") "upstream bumps should reset to patch.1"
  expect ((release-patch-suffix "rust-v0.141.0" "rust-v0.141.0" "patch.3") == "patch.3") "same-upstream releases should keep the manifest patch suffix"

  expect (version-greater-than "rust-v0.163.0" "rust-v0.162.1") "a newer minor version should compare greater"
  expect (version-greater-than "rust-v0.162.10" "rust-v0.162.9") "patch numbers should compare numerically"
  expect (not (version-greater-than "rust-v0.162.1" "rust-v0.162.1")) "equal versions should not compare greater"

  # A missing Release with an existing tag must not be retried while that tag is still building.
  let tag = "codex-0.163.0-patch.2"
  let unrelated = [
    { status: "completed", headBranch: $tag, displayTitle: "codex: release" }
    { status: "in_progress", headBranch: "codex-0.163.0-patch.1", displayTitle: "release codex-0.163.0-patch.1" }
    { status: "queued", headBranch: "main", displayTitle: "release codex-0.163.0-patch.10" }
  ]
  expect ((active-release-builds $unrelated $tag | length) == 0) "finished or other-tag builds should not block a retry"

  let pushed = ($unrelated | append { status: "in_progress", headBranch: $tag, displayTitle: "codex: release" })
  expect ((active-release-builds $pushed $tag | length) == 1) "a running tag-push build should block a retry"

  let dispatched = ($unrelated | append { status: "queued", headBranch: "main", displayTitle: $"release ($tag)" })
  expect ((active-release-builds $dispatched $tag | length) == 1) "a queued dispatched build should block a retry"

  # Auto-release branch naming and parsing.
  expect ((auto-release-branch "rust-v0.179.0") == "auto-release/rust-v0.179.0") "auto-release branch format should match convention"
  expect (is-auto-release-branch "auto-release/rust-v0.179.0") "stable auto-release branch should be recognized"
  expect (not (is-auto-release-branch "auto-release/rust-v0.179.0-alpha.1")) "prerelease branch must not match auto-release branch"
  expect (not (is-auto-release-branch "main")) "main must not match auto-release branch"
  expect ((branch-upstream-tag "auto-release/rust-v0.179.0") == "rust-v0.179.0") "branch-upstream-tag should extract rust-v tag"

  # Required check.yml jobs gate.
  let passing_jobs = [
    { name: "changes", status: "completed", conclusion: "success" }
    { name: "nix-fast", status: "completed", conclusion: "success" }
    { name: "nix-build", status: "completed", conclusion: "success" }
    { name: "test", status: "completed", conclusion: "success" }
  ]
  expect (check-run-jobs-passed $passing_jobs) "completed succeeding nix-fast, nix-build, and test jobs should pass gate"
  expect (not (check-run-jobs-passed [])) "empty job list must fail gate"
  expect (not (check-run-jobs-passed [
    { name: "nix-fast", status: "completed", conclusion: "success" }
    { name: "nix-build", status: "completed", conclusion: "success" }
  ])) "missing test job must fail gate"
  expect (not (check-run-jobs-passed [
    { name: "nix-fast", status: "completed", conclusion: "success" }
    { name: "test", status: "completed", conclusion: "success" }
  ])) "missing nix-build job must fail gate"
  expect (not (check-run-jobs-passed [
    { name: "nix-fast", status: "completed", conclusion: "success" }
    { name: "nix-build", status: "completed", conclusion: "skipped" }
    { name: "test", status: "completed", conclusion: "success" }
  ])) "skipped nix-build job must fail gate"
  expect (not (check-run-jobs-passed [
    { name: "nix-fast", status: "completed", conclusion: "success" }
    { name: "nix-build", status: "completed", conclusion: "success" }
    { name: "test", status: "in_progress", conclusion: null }
  ])) "in-progress test job must fail gate"

  # Auto-merge PR selection must reject forks, drafts, wrong base, wrong SHA, and non-auto-release branches.
  let repo = "salty-flower/codex-patch-overlay"
  let branch = "auto-release/rust-v0.179.0"
  let sha = "abcdef1234567890"
  let good_pr = {
    number: 42
    draft: false
    base: { ref: "main" }
    head: { ref: $branch, sha: $sha, repo: { full_name: $repo } }
  }
  let fork_pr = {
    number: 43
    draft: false
    base: { ref: "main" }
    head: { ref: $branch, sha: $sha, repo: { full_name: "attacker/codex-patch-overlay" } }
  }
  let draft_pr = {
    number: 44
    draft: true
    base: { ref: "main" }
    head: { ref: $branch, sha: $sha, repo: { full_name: $repo } }
  }
  let stale_sha_pr = {
    number: 45
    draft: false
    base: { ref: "main" }
    head: { ref: $branch, sha: "0000000000000000", repo: { full_name: $repo } }
  }
  let wrong_base_pr = {
    number: 46
    draft: false
    base: { ref: "other" }
    head: { ref: $branch, sha: $sha, repo: { full_name: $repo } }
  }

  let selected = (select-auto-merge-pr [$fork_pr $draft_pr $stale_sha_pr $wrong_base_pr $good_pr] $repo $branch $sha)
  expect (($selected | length) == 1) "only the exact same-repo non-draft main-targeting PR at head_sha should match"
  expect ($selected.0.number == 42) "matched PR should be #42"
  expect ((select-auto-merge-pr [$good_pr] $repo "feature/other" $sha | length) == 0) "non-auto-release branch must never match"

  print "PASS: release suffix, version order, retry guard, branch parsing, check job gate, and auto-merge PR filter all verified"
}
