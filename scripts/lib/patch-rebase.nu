# Patch application and conflict-free 3-way rebase helpers shared by auto-release.nu and its tests.
# Never mutates files inside `root`; refreshed patches are written under a staging directory.

def run-git [stage: string, args: list<string>] {
  let result = (^git -C $stage ...$args | complete)
  if $result.exit_code != 0 {
    let stderr = ($result.stderr | str trim)
    let stdout = ($result.stdout | str trim)
    let detail = (if not ($stderr | is-empty) { $stderr } else { $stdout })
    error make { msg: $"git ($args | str join ' ') failed: ($detail)" }
  }
  $result.stdout | str trim
}

def reset-tree [dir: string, rev: string] {
  run-git $dir ["checkout" "--detach" "--force" "--quiet" $rev] | ignore
  run-git $dir ["clean" "-fdx" "--quiet"] | ignore
}

# Try applying every enabled patch directly with plain `git apply` (exact 3-line context, line offsets allowed).
export def apply-patches-direct [stage: string, root: string, patches] {
  for patch in $patches {
    let patch_path = ([$root $patch.file] | path join)
    print $"checking ($patch.name): ($patch.file)"
    let check = (^git -C $stage apply --check $patch_path | complete)
    if $check.exit_code != 0 {
      return {
        ok: false
        failed_patch: $patch.name
        stderr: ($check.stderr | str trim)
      }
    }

    let applied = (^git -C $stage apply $patch_path | complete)
    if $applied.exit_code != 0 {
      return {
        ok: false
        failed_patch: $patch.name
        stderr: ($applied.stderr | str trim)
      }
    }
  }

  {
    ok: true
    failed_patch: ""
    stderr: ""
  }
}

# Replay the enabled patch stack onto `old_sha`, run a deterministic 3-way rebase onto `target_sha`,
# keep any old patch file that still applies cleanly with an identical tree, and refresh only the rest.
# Leaves `stage` checked out at `target_sha` with the final cumulative patch stack applied (unstaged).
export def rebase-patches [
  stage: string
  root: string
  old_sha: string
  target_sha: string
  patches
  --out-dir: string = ""
] {
  if (($patches | length) == 0) {
    return {
      ok: false
      reason: "empty-patch-list"
      message: "no enabled patches provided"
      refreshed: []
      kept: []
      out_dir: $out_dir
    }
  }

  if $old_sha == $target_sha {
    return {
      ok: false
      reason: "same-base"
      message: $"old_sha and target_sha are identical: ($old_sha)"
      refreshed: []
      kept: []
      out_dir: $out_dir
    }
  }

  let has_old = (^git -C $stage cat-file -e $"($old_sha)^{commit}" | complete)
  if $has_old.exit_code != 0 {
    let fetched = (^git -C $stage fetch --quiet origin $old_sha | complete)
    if $fetched.exit_code != 0 {
      return {
        ok: false
        reason: "missing-old-sha"
        message: $"unable to fetch previous upstream commit ($old_sha): ($fetched.stderr | str trim)"
        refreshed: []
        kept: []
        out_dir: $out_dir
      }
    }
  }

  let refreshed_dir = (if ($out_dir | is-empty) {
    ^mktemp -d | str trim
  } else {
    mkdir $out_dir
    $out_dir
  })

  # Clean any partial state from an earlier direct-apply attempt and replay the stack onto old_sha.
  run-git $stage ["reset" "--hard" "--quiet"] | ignore
  run-git $stage ["clean" "-fdx" "--quiet"] | ignore
  run-git $stage ["checkout" "--detach" "--force" "--quiet" $old_sha] | ignore
  run-git $stage ["config" "user.name" "codex-auto-release"] | ignore
  run-git $stage ["config" "user.email" "auto-release@codex-patch-overlay.invalid"] | ignore
  run-git $stage ["config" "commit.gpgsign" "false"] | ignore

  for patch in $patches {
    let patch_path = ([$root $patch.file] | path join)
    let check = (^git -C $stage apply --check $patch_path | complete)
    if $check.exit_code != 0 {
      return {
        ok: false
        reason: "old-base-apply-failed"
        message: $"patch ($patch.name) failed to apply on its recorded upstream_sha ($old_sha): ($check.stderr | str trim)"
        refreshed: []
        kept: []
        out_dir: $refreshed_dir
      }
    }
    run-git $stage ["apply" $patch_path] | ignore
    run-git $stage ["add" "-A"] | ignore
    run-git $stage ["commit" "--quiet" "--no-verify" "-m" $"patch: ($patch.name)"] | ignore
  }

  let rebase = (
    ^git -C $stage -c rerere.enabled=false -c merge.conflictStyle=merge rebase --quiet --onto $target_sha $old_sha HEAD
    | complete
  )
  if $rebase.exit_code != 0 {
    ^git -C $stage rebase --abort | complete | ignore
    let detail = ([$rebase.stderr $rebase.stdout] | str join (char nl) | str trim)
    return {
      ok: false
      reason: "rebase-conflict"
      message: $"3-way rebase conflicted onto ($target_sha): ($detail)"
      refreshed: []
      kept: []
      out_dir: $refreshed_dir
    }
  }

  let rebased_commits = (
    run-git $stage ["rev-list" "--reverse" $"($target_sha)..HEAD"]
    | lines
    | where {|line| not ($line | is-empty) }
  )

  if (($rebased_commits | length) != ($patches | length)) {
    return {
      ok: false
      reason: "commit-count-mismatch"
      message: $"expected ($patches | length) rebased commits, got ($rebased_commits | length); a patch may have been adopted upstream and dropped"
      refreshed: []
      kept: []
      out_dir: $refreshed_dir
    }
  }

  for entry in ($patches | enumerate) {
    let idx = $entry.index
    let patch = $entry.item
    let curr = ($rebased_commits | get $idx)
    let prev = (if $idx == 0 { $target_sha } else { $rebased_commits | get ($idx - 1) })
    let subject = (run-git $stage ["show" "-s" "--format=%s" $curr])
    let expected_subject = $"patch: ($patch.name)"
    if $subject != $expected_subject {
      return {
        ok: false
        reason: "subject-mismatch"
        message: $"rebased commit ($idx) subject mismatch: expected '($expected_subject)', got '($subject)'"
        refreshed: []
        kept: []
        out_dir: $refreshed_dir
      }
    }

    let diff_check = (^git -C $stage diff --quiet $prev $curr | complete)
    if $diff_check.exit_code == 0 {
      return {
        ok: false
        reason: "empty-patch"
        message: $"patch ($patch.name) became empty after rebase onto ($target_sha); manual retirement required"
        refreshed: []
        kept: []
        out_dir: $refreshed_dir
      }
    }
  }

  # Use an isolated worktree to verify each patch independently against its exact PRE commit.
  let verify_root = (^mktemp -d | str trim)
  let verify_wt = ($verify_root | path join "wt")
  run-git $stage ["worktree" "add" "--detach" "--quiet" $verify_wt $target_sha] | ignore

  mut refreshed = []
  mut kept = []
  mut final_patch_paths = []

  for entry in ($patches | enumerate) {
    let idx = $entry.index
    let patch = $entry.item
    let curr = ($rebased_commits | get $idx)
    let prev = (if $idx == 0 { $target_sha } else { $rebased_commits | get ($idx - 1) })
    let expected_tree = (run-git $stage ["rev-parse" $"($curr)^{tree}"])
    let old_patch_path = ([$root $patch.file] | path join)

    reset-tree $verify_wt $prev

    mut keep_old = false
    let old_check = (^git -C $verify_wt apply --check $old_patch_path | complete)
    if $old_check.exit_code == 0 {
      let old_apply = (^git -C $verify_wt apply $old_patch_path | complete)
      if $old_apply.exit_code == 0 {
        run-git $verify_wt ["add" "-A"] | ignore
        let actual_tree = (run-git $verify_wt ["write-tree"])
        if $actual_tree == $expected_tree {
          $keep_old = true
        }
      }
    }

    if $keep_old {
      $kept = ($kept | append $patch.name)
      $final_patch_paths = ($final_patch_paths | append $old_patch_path)
    } else {
      reset-tree $verify_wt $prev
      let staged_file = ($refreshed_dir | path join $"($patch.name).patch")
      ^git -C $stage diff --binary $prev $curr out> $staged_file

      run-git $verify_wt ["apply" "--check" $staged_file] | ignore
      run-git $verify_wt ["apply" $staged_file] | ignore
      run-git $verify_wt ["add" "-A"] | ignore
      let replayed_tree = (run-git $verify_wt ["write-tree"])
      if $replayed_tree != $expected_tree {
        run-git $stage ["worktree" "remove" "--force" $verify_wt] | ignore
        rm -rf $verify_root
        return {
          ok: false
          reason: "tree-mismatch"
          message: $"refreshed patch ($patch.name) did not reproduce its rebased tree"
          refreshed: []
          kept: []
          out_dir: $refreshed_dir
        }
      }

      $refreshed = ($refreshed | append {
        name: $patch.name
        file: $patch.file
        staged_file: $staged_file
      })
      $final_patch_paths = ($final_patch_paths | append $staged_file)
    }
  }

  run-git $stage ["worktree" "remove" "--force" $verify_wt] | ignore
  rm -rf $verify_root

  # Final cumulative verification on a clean checkout of target_sha using the exact selected patch stack.
  let expected_final_tree = (run-git $stage ["rev-parse" $"($rebased_commits | last)^{tree}"])
  reset-tree $stage $target_sha
  for patch_path in $final_patch_paths {
    run-git $stage ["apply" "--check" $patch_path] | ignore
    run-git $stage ["apply" $patch_path] | ignore
  }
  run-git $stage ["add" "-A"] | ignore
  let actual_final_tree = (run-git $stage ["write-tree"])
  run-git $stage ["reset" "--quiet"] | ignore

  if $actual_final_tree != $expected_final_tree {
    return {
      ok: false
      reason: "final-tree-mismatch"
      message: "final cumulative patch stack did not reproduce the rebased tree"
      refreshed: []
      kept: []
      out_dir: $refreshed_dir
    }
  }

  {
    ok: true
    reason: ""
    message: ""
    refreshed: $refreshed
    kept: $kept
    out_dir: $refreshed_dir
  }
}
