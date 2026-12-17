#!/usr/bin/env nu

# Git fixture tests for verify-merged-pr-commit (shared by auto-release-merge.nu and auto-release.nu recovery).

use lib/merge-verify.nu *

def expect [condition: bool, message: string] {
  if not $condition {
    error make { msg: $message }
  }
}

def run-git [dir: string, args: list<string>] {
  let result = (^git -C $dir ...$args | complete)
  if $result.exit_code != 0 {
    error make { msg: $"git ($args | str join ' ') failed: ($result.stderr | str trim)" }
  }
  $result.stdout | str trim
}

def write-manifest [dir: string, upstream_base: string, patch_suffix: string] {
  mkdir ($dir | path join "patches")
  let content = ([
    "[release]"
    $"patch_suffix = \"($patch_suffix)\""
    'upstream_repo = "openai/codex"'
    'upstream_package = "codex"'
    ""
    "[[patches]]"
    'name = "sample"'
    "enabled = true"
    'file = "patches/sample.patch"'
    $"upstream_base = \"($upstream_base)\""
    'upstream_sha = "1111111111111111111111111111111111111111"'
  ] | str join (char nl)) + (char nl)
  $content | save -f ($dir | path join "patches/manifest.toml")
}

def main [] {
  let fixture = (^mktemp -d | str trim)
  let repo = ($fixture | path join "repo")
  mkdir $repo

  run-git $repo ["init" "-b" "main" "--quiet"] | ignore
  run-git $repo ["config" "user.name" "Merge Verify Test"] | ignore
  run-git $repo ["config" "user.email" "merge-verify@example.invalid"] | ignore
  run-git $repo ["config" "commit.gpgsign" "false"] | ignore

  write-manifest $repo "rust-v0.178.0" "patch.1"
  "base\n" | save -f ($repo | path join "note.txt")
  run-git $repo ["add" "-A"] | ignore
  run-git $repo ["commit" "--quiet" "-m" "base"] | ignore
  let base_sha = (run-git $repo ["rev-parse" "HEAD"])

  # PR branch adds 0.179.0 patch.1 on top of base_sha.
  run-git $repo ["checkout" "-b" "auto-release/rust-v0.179.0" "--quiet"] | ignore
  write-manifest $repo "rust-v0.179.0" "patch.1"
  run-git $repo ["add" "-A"] | ignore
  run-git $repo ["commit" "--quiet" "-m" "auto-release 0.179.0 patch.1"] | ignore
  let pr_head_sha = (run-git $repo ["rev-parse" "HEAD"])

  # Case 1: Clean squash-merge onto main (identical tree to pr_head_sha) -> passes!
  run-git $repo ["checkout" "main" "--quiet"] | ignore
  run-git $repo ["merge" "--squash" "--quiet" "auto-release/rust-v0.179.0"] | ignore
  run-git $repo ["commit" "--quiet" "-m" "codex: release 0.179.0 patch.1"] | ignore
  let clean_merge_sha = (run-git $repo ["rev-parse" "HEAD"])

  let ok_res = (verify-merged-pr-commit $clean_merge_sha $pr_head_sha "rust-v0.179.0" --expected-patch-suffix "patch.1" --main-ref "main" --repo-dir $repo)
  expect $ok_res.ok $"clean squash-merge should verify, got ($ok_res.reason): ($ok_res.message)"
  expect ($ok_res.release_tag == "codex-0.179.0-patch.1") $"expected codex-0.179.0-patch.1, got ($ok_res.release_tag)"

  # Case 2: Suffix mismatch (recovering patch.2 must reject an earlier patch.1 squash commit).
  let suffix_res = (verify-merged-pr-commit $clean_merge_sha $pr_head_sha "rust-v0.179.0" --expected-patch-suffix "patch.2" --main-ref "main" --repo-dir $repo)
  expect (not $suffix_res.ok) "patch.1 commit must not match patch.2 recovery"
  expect ($suffix_res.reason == "patch-suffix-mismatch") $"expected patch-suffix-mismatch, got ($suffix_res.reason)"

  # Case 3: Stale base race (main advanced before squash-merge, so squash tree != pr_head_sha tree) -> rejected!
  run-git $repo ["reset" "--hard" "--quiet" $base_sha] | ignore
  "concurrent main change\n" | save -f ($repo | path join "note.txt")
  run-git $repo ["commit" "--quiet" "-am" "concurrent main commit"] | ignore
  run-git $repo ["merge" "--squash" "--quiet" "auto-release/rust-v0.179.0"] | ignore
  run-git $repo ["commit" "--quiet" "-m" "raced squash merge"] | ignore
  let raced_merge_sha = (run-git $repo ["rev-parse" "HEAD"])

  let raced_res = (verify-merged-pr-commit $raced_merge_sha $pr_head_sha "rust-v0.179.0" --expected-patch-suffix "patch.1" --main-ref "main" --repo-dir $repo)
  expect (not $raced_res.ok) "raced squash-merge with extra main changes must be rejected"
  expect ($raced_res.reason == "tree-mismatch") $"expected tree-mismatch, got ($raced_res.reason)"

  rm -rf $fixture
  print "PASS: clean squash-merge verification, patch-suffix guard, and raced-tree rejection all verified"
}
