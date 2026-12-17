# Shared git-backed verification for a merged auto-release PR commit.
# Used by both auto-release-merge.nu and auto-release.nu recovery so both paths
# enforce the exact same ancestry, tree-identity, and manifest checks.

use release.nu *

def fail [message: string] {
  error make { msg: $message }
}

# Inspect a candidate merged PR commit locally (assumes commit and PR head are fetched).
# Returns `{ ok: bool, reason: string, message: string, release_tag: string, patch_suffix: string }`.
export def verify-merged-pr-commit [
  merge_sha: string
  head_sha: string
  expected_upstream_tag: string
  --expected-patch-suffix: string = ""
  --main-ref: string = "origin/main"
  --repo-dir: string = "."
] {
  let has_merge = (^git -C $repo_dir cat-file -e $"($merge_sha)^{commit}" | complete)
  if $has_merge.exit_code != 0 {
    return {
      ok: false
      reason: "missing-merge-commit"
      message: $"merge commit ($merge_sha) is not present locally"
      release_tag: ""
      patch_suffix: ""
    }
  }

  let has_head = (^git -C $repo_dir cat-file -e $"($head_sha)^{commit}" | complete)
  if $has_head.exit_code != 0 {
    return {
      ok: false
      reason: "missing-head-commit"
      message: $"tested PR head commit ($head_sha) is not present locally"
      release_tag: ""
      patch_suffix: ""
    }
  }

  let is_ancestor = (^git -C $repo_dir merge-base --is-ancestor $merge_sha $main_ref | complete)
  if $is_ancestor.exit_code != 0 {
    return {
      ok: false
      reason: "not-on-main"
      message: $"merge commit ($merge_sha) is not reachable from ($main_ref)"
      release_tag: ""
      patch_suffix: ""
    }
  }

  let manifest_res = (^git -C $repo_dir show $"($merge_sha):patches/manifest.toml" | complete)
  if $manifest_res.exit_code != 0 {
    return {
      ok: false
      reason: "missing-manifest"
      message: $"unable to read patches/manifest.toml at ($merge_sha)"
      release_tag: ""
      patch_suffix: ""
    }
  }

  let manifest = ($manifest_res.stdout | from toml)
  let enabled = ($manifest.patches | where enabled == true)
  if (($enabled | length) == 0) {
    return {
      ok: false
      reason: "no-enabled-patches"
      message: $"merged manifest at ($merge_sha) has no enabled patches"
      release_tag: ""
      patch_suffix: ""
    }
  }

  let bases = ($enabled | get upstream_base | uniq)
  if (($bases | length) != 1) or ($bases.0 != $expected_upstream_tag) {
    return {
      ok: false
      reason: "upstream-base-mismatch"
      message: $"merged manifest upstream_base mismatch: expected ($expected_upstream_tag), got ($bases | str join ', ')"
      release_tag: ""
      patch_suffix: ""
    }
  }

  let actual_suffix = $manifest.release.patch_suffix
  if (not ($expected_patch_suffix | is-empty)) and ($actual_suffix != $expected_patch_suffix) {
    return {
      ok: false
      reason: "patch-suffix-mismatch"
      message: $"merged manifest patch_suffix mismatch: expected ($expected_patch_suffix), got ($actual_suffix)"
      release_tag: ""
      patch_suffix: $actual_suffix
    }
  }

  let tested_tree = (^git -C $repo_dir rev-parse $"($head_sha)^{tree}" | str trim)
  let merged_tree = (^git -C $repo_dir rev-parse $"($merge_sha)^{tree}" | str trim)
  if $merged_tree != $tested_tree {
    return {
      ok: false
      reason: "tree-mismatch"
      message: $"merged tree ($merged_tree) at ($merge_sha) does not match tested PR head tree ($tested_tree) at ($head_sha); refusing to tag"
      release_tag: ""
      patch_suffix: $actual_suffix
    }
  }

  let release_tag = $"codex-(tag-version $expected_upstream_tag)-($actual_suffix)"
  {
    ok: true
    reason: ""
    message: ""
    release_tag: $release_tag
    patch_suffix: $actual_suffix
  }
}
