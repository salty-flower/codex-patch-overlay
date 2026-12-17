#!/usr/bin/env nu

# Git fixture tests for direct patch application and conflict-free 3-way rebase refresh.

use lib/patch-rebase.nu *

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

def make-lines [lines: list<string>] {
  ($lines | str join (char nl)) + (char nl)
}

def init-fixture-repo [dir: string] {
  mkdir $dir
  run-git $dir ["init" "-b" "main" "--quiet"] | ignore
  run-git $dir ["config" "user.name" "Test Upstream"] | ignore
  run-git $dir ["config" "user.email" "test@example.invalid"] | ignore
  run-git $dir ["config" "commit.gpgsign" "false"] | ignore
}

def main [] {
  let fixture = (^mktemp -d | str trim)
  let upstream = ($fixture | path join "upstream")
  let overlay = ($fixture | path join "overlay")
  mkdir ($overlay | path join "patches")

  init-fixture-repo $upstream

  # Base upstream commit (old_sha): two files with enough context lines.
  let alpha_base = (make-lines [
    "a01" "a02" "a03" "a04" "a05"
    "a06" "a07" "a08" "a09" "a10"
    "a11" "a12" "a13" "a14" "a15"
  ])
  let beta_base = (make-lines [
    "b01" "b02" "b03" "b04" "b05"
    "b06" "b07" "b08" "b09" "b10"
  ])
  $alpha_base | save -f ($upstream | path join "alpha.txt")
  $beta_base | save -f ($upstream | path join "beta.txt")
  run-git $upstream ["add" "-A"] | ignore
  run-git $upstream ["commit" "--quiet" "-m" "upstream old"] | ignore
  let old_sha = (run-git $upstream ["rev-parse" "HEAD"])

  # Generate patch-alpha (edits a12) and patch-beta (edits b06) against old_sha.
  let alpha_patched = (make-lines [
    "a01" "a02" "a03" "a04" "a05"
    "a06" "a07" "a08" "a09" "a10"
    "a11" "a12-patched" "a13" "a14" "a15"
  ])
  $alpha_patched | save -f ($upstream | path join "alpha.txt")
  let alpha_patch_path = ($overlay | path join "patches/alpha.patch")
  ^git -C $upstream diff --binary out> $alpha_patch_path
  run-git $upstream ["checkout" "--" "alpha.txt"] | ignore

  let beta_patched = (make-lines [
    "b01" "b02" "b03" "b04" "b05"
    "b06-patched" "b07" "b08" "b09" "b10"
  ])
  $beta_patched | save -f ($upstream | path join "beta.txt")
  let beta_patch_path = ($overlay | path join "patches/beta.patch")
  ^git -C $upstream diff --binary out> $beta_patch_path
  run-git $upstream ["checkout" "--" "beta.txt"] | ignore

  let patches = [
    { name: "patch-alpha", file: "patches/alpha.patch" }
    { name: "patch-beta", file: "patches/beta.patch" }
  ]

  # Case 1: Pure line-number offset on alpha.txt -> direct apply succeeds without rebase.
  run-git $upstream ["checkout" "--detach" "--quiet" $old_sha] | ignore
  let alpha_shifted = (make-lines [
    "u01" "u02" "u03" "u04" "u05"
    "a01" "a02" "a03" "a04" "a05"
    "a06" "a07" "a08" "a09" "a10"
    "a11" "a12" "a13" "a14" "a15"
  ])
  $alpha_shifted | save -f ($upstream | path join "alpha.txt")
  run-git $upstream ["commit" "--quiet" "-am" "upstream pure offset"] | ignore
  let offset_sha = (run-git $upstream ["rev-parse" "HEAD"])

  let direct_ok = (apply-patches-direct $upstream $overlay $patches)
  expect $direct_ok.ok $"pure line offset should pass direct git apply, got: ($direct_ok.stderr)"

  # Case 2: Mixed upstream bump:
  # - alpha.txt has pure line offset (keep byte-identical!)
  # - beta.txt changes b04 (inside 3-line context of b06, non-overlapping -> direct apply fails, 3-way rebase succeeds!)
  run-git $upstream ["reset" "--hard" "--quiet" $offset_sha] | ignore
  let beta_context_changed = (make-lines [
    "b01" "b02" "b03" "b04-upstream" "b05"
    "b06" "b07" "b08" "b09" "b10"
  ])
  $beta_context_changed | save -f ($upstream | path join "beta.txt")
  run-git $upstream ["commit" "--quiet" "-am" "upstream adjacent context change"] | ignore
  let mixed_sha = (run-git $upstream ["rev-parse" "HEAD"])

  let direct_mixed = (apply-patches-direct $upstream $overlay $patches)
  expect (not $direct_mixed.ok) "direct git apply should fail when adjacent context line changed"
  expect ($direct_mixed.failed_patch == "patch-beta") $"expected patch-beta to fail direct apply, got ($direct_mixed.failed_patch)"

  let orig_beta_bytes = (open --raw $beta_patch_path)
  let rebased = (rebase-patches $upstream $overlay $old_sha $mixed_sha $patches)
  expect $rebased.ok $"expected conflict-free 3-way rebase to succeed, got ($rebased.reason): ($rebased.message)"
  expect ($rebased.kept == ["patch-alpha"]) $"expected patch-alpha to be kept unchanged, got ($rebased.kept)"
  expect (($rebased.refreshed | get name) == ["patch-beta"]) $"expected only patch-beta to be refreshed, got ($rebased.refreshed | get name)"
  expect ((open --raw $beta_patch_path) == $orig_beta_bytes) "rebase-patches must not mutate overlay repo files directly"

  let final_alpha = (open --raw ($upstream | path join "alpha.txt"))
  let final_beta = (open --raw ($upstream | path join "beta.txt"))
  expect ($final_alpha | str contains "u01") "final alpha.txt must retain upstream lines"
  expect ($final_alpha | str contains "a12-patched") "final alpha.txt must apply patch-alpha"
  expect ($final_beta | str contains "b04-upstream") "final beta.txt must retain upstream context change"
  expect ($final_beta | str contains "b06-patched") "final beta.txt must apply patch-beta"

  # Case 3: True conflict on b06 -> rebase-patches fails cleanly with rebase-conflict.
  run-git $upstream ["checkout" "--detach" "--force" "--quiet" $old_sha] | ignore
  let beta_conflict = (make-lines [
    "b01" "b02" "b03" "b04" "b05"
    "b06-upstream-conflict" "b07" "b08" "b09" "b10"
  ])
  $beta_conflict | save -f ($upstream | path join "beta.txt")
  run-git $upstream ["commit" "--quiet" "-am" "upstream real conflict"] | ignore
  let conflict_sha = (run-git $upstream ["rev-parse" "HEAD"])

  let conflict_res = (rebase-patches $upstream $overlay $old_sha $conflict_sha $patches)
  expect (not $conflict_res.ok) "true conflict must fail 3-way rebase"
  expect ($conflict_res.reason == "rebase-conflict") $"expected rebase-conflict reason, got ($conflict_res.reason)"

  # Case 4: Upstream already adopted patch-beta -> rebase drops commit -> rejected cleanly.
  run-git $upstream ["checkout" "--detach" "--force" "--quiet" $old_sha] | ignore
  $beta_patched | save -f ($upstream | path join "beta.txt")
  run-git $upstream ["commit" "--quiet" "-am" "upstream adopted beta patch"] | ignore
  let adopted_sha = (run-git $upstream ["rev-parse" "HEAD"])

  let adopted_res = (rebase-patches $upstream $overlay $old_sha $adopted_sha $patches)
  expect (not $adopted_res.ok) "upstream-adopted empty patch must not silently succeed"
  expect ($adopted_res.reason == "commit-count-mismatch" or $adopted_res.reason == "empty-patch") $"unexpected reason for adopted patch: ($adopted_res.reason)"

  # Case 5: Cumulative stack where patch-gamma depends on patch-beta's context in beta.txt.
  run-git $upstream ["checkout" "--detach" "--force" "--quiet" $old_sha] | ignore
  run-git $upstream ["apply" $alpha_patch_path] | ignore
  run-git $upstream ["apply" $beta_patch_path] | ignore
  let beta_gamma = (make-lines [
    "b01" "b02" "b03" "b04" "b05"
    "b06-patched" "b07" "b08-gamma" "b09" "b10"
  ])
  $beta_gamma | save -f ($upstream | path join "beta.txt")
  let gamma_patch_path = ($overlay | path join "patches/gamma.patch")
  # Diff only patch-gamma's delta on top of alpha+beta.
  run-git $upstream ["checkout" "--detach" "--force" "--quiet" $old_sha] | ignore
  run-git $upstream ["apply" $alpha_patch_path] | ignore
  run-git $upstream ["apply" $beta_patch_path] | ignore
  run-git $upstream ["add" "-A"] | ignore
  run-git $upstream ["commit" "--quiet" "-m" "pre-gamma"] | ignore
  $beta_gamma | save -f ($upstream | path join "beta.txt")
  ^git -C $upstream diff --binary out> $gamma_patch_path
  let stack3 = ($patches | append { name: "patch-gamma", file: "patches/gamma.patch" })

  let rebased3 = (rebase-patches $upstream $overlay $old_sha $mixed_sha $stack3)
  expect $rebased3.ok $"cumulative 3-patch rebase should succeed, got ($rebased3.reason): ($rebased3.message)"
  expect ($rebased3.kept | any {|n| $n == "patch-alpha" }) "patch-alpha should remain unchanged in 3-patch stack"
  expect (($rebased3.refreshed | get name) | any {|n| $n == "patch-beta" }) "patch-beta should be refreshed in 3-patch stack"
  let final_beta3 = (open --raw ($upstream | path join "beta.txt"))
  expect ($final_beta3 | str contains "b04-upstream") "3-patch result must keep upstream context"
  expect ($final_beta3 | str contains "b06-patched") "3-patch result must keep patch-beta"
  expect ($final_beta3 | str contains "b08-gamma") "3-patch result must keep patch-gamma"

  # Case 6: Patch modifies a tracked file AND adds a new file matching .gitignore.
  let ign_repo = ($fixture | path join "ignored-upstream")
  let ign_overlay = ($fixture | path join "ignored-overlay")
  mkdir ($ign_overlay | path join "patches")
  init-fixture-repo $ign_repo
  "*.ignored\n" | save -f ($ign_repo | path join ".gitignore")
  $beta_base | save -f ($ign_repo | path join "beta.txt")
  run-git $ign_repo ["add" "-A"] | ignore
  run-git $ign_repo ["commit" "--quiet" "-m" "base with gitignore"] | ignore
  let ign_old = (run-git $ign_repo ["rev-parse" "HEAD"])

  $beta_patched | save -f ($ign_repo | path join "beta.txt")
  "secret-payload\n" | save -f ($ign_repo | path join "carried.ignored")
  run-git $ign_repo ["add" "-f" "beta.txt" "carried.ignored"] | ignore
  let ign_patch_path = ($ign_overlay | path join "patches/with-ignored.patch")
  ^git -C $ign_repo diff --cached --binary out> $ign_patch_path

  run-git $ign_repo ["reset" "--hard" "--quiet" $ign_old] | ignore
  run-git $ign_repo ["clean" "-fdx" "--quiet"] | ignore
  $beta_context_changed | save -f ($ign_repo | path join "beta.txt")
  run-git $ign_repo ["commit" "--quiet" "-am" "upstream context change with gitignore"] | ignore
  let ign_new = (run-git $ign_repo ["rev-parse" "HEAD"])

  let ign_res = (rebase-patches $ign_repo $ign_overlay $ign_old $ign_new [{ name: "with-ignored", file: "patches/with-ignored.patch" }])
  expect $ign_res.ok $"ignored-file rebase should succeed, got ($ign_res.reason): ($ign_res.message)"
  expect (($ign_res.refreshed | get name) == ["with-ignored"]) "with-ignored patch should be refreshed"
  let refreshed_ign_patch = (open --raw $ign_res.refreshed.0.staged_file)
  expect ($refreshed_ign_patch | str contains "carried.ignored") "refreshed patch must retain newly added ignored file"
  expect (($ign_repo | path join "carried.ignored") | path exists) "final staged tree must contain newly added ignored file"

  rm -rf $fixture
  print "PASS: direct offset, selective 3-way rebase refresh, true conflict abort, upstream-adopted rejection, cumulative stack rebase, and ignored-file preservation all verified"
}
