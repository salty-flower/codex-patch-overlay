#!/usr/bin/env nu

use lib/release.nu *

def fail [message: string] {
  error make { msg: $message }
}

def remote-tag-exists [tag: string] {
  let result = (^git ls-remote --exit-code --tags origin $tag | complete)
  $result.exit_code == 0
}

def main [
  --repo: string
  --run-id: string
  --head-branch: string
  --head-sha: string
] {
  if not (is-auto-release-branch $head_branch) {
    print $"ignoring non-auto-release branch: ($head_branch)"
    return
  }

  let upstream_tag = (branch-upstream-tag $head_branch)

  let jobs_res = (^gh api $"/repos/($repo)/actions/runs/($run_id)/jobs?per_page=100" | complete)
  if $jobs_res.exit_code != 0 {
    fail $"failed to fetch jobs for check run ($run_id): ($jobs_res.stderr)"
  }

  let jobs_payload = ($jobs_res.stdout | from json)
  if $jobs_payload.total_count != ($jobs_payload.jobs | length) {
    fail $"check run ($run_id) job listing was truncated"
  }

  if not (check-run-jobs-passed $jobs_payload.jobs) {
    fail $"check run ($run_id) did not complete with all required jobs succeeding"
  }

  let owner = ($repo | split row "/" | first)
  let prs_res = (^gh api $"/repos/($repo)/pulls?state=all&base=main&head=($owner):($head_branch)&per_page=20" | complete)
  if $prs_res.exit_code != 0 {
    fail $"failed to query PRs for ($head_branch): ($prs_res.stderr)"
  }

  let prs = ($prs_res.stdout | from json)
  let open_matches = (select-auto-merge-pr $prs $repo $head_branch $head_sha)

  mut merge_sha = ""
  mut pr_number = ""
  if (($open_matches | length) > 1) {
    fail $"expected at most 1 eligible open auto-release PR for ($head_branch), found ($open_matches | length)"
  } else if (($open_matches | length) == 1) {
    let pr = $open_matches.0
    $pr_number = ($pr.number | into string)

    # Ensure origin/main has not advanced past the base tested by check.yml before merging.
    ^git fetch origin main $"refs/pull/($pr_number)/head"
    let up_to_date = (^git merge-base --is-ancestor origin/main $head_sha | complete)
    if $up_to_date.exit_code != 0 {
      fail $"origin/main moved ahead of tested auto-release PR #($pr_number) at ($head_sha); update the PR so check.yml tests the current base"
    }

    print $"squash-merging auto-release PR #($pr_number) at ($head_sha)"
    ^gh pr merge $pr_number --repo $repo --squash --delete-branch --match-head-commit $head_sha

    for attempt in 1..5 {
      let info_res = (^gh api $"/repos/($repo)/pulls/($pr_number)" | complete)
      if $info_res.exit_code == 0 {
        let info = ($info_res.stdout | from json)
        let is_merged = ($info | get -o merged | default false)
        let sha = ($info | get -o merge_commit_sha | default "")
        if $is_merged and not ($sha | is-empty) {
          $merge_sha = $sha
          break
        }
      }
      if $attempt < 5 {
        sleep 2sec
      }
    }

    if ($merge_sha | is-empty) {
      fail $"unable to resolve merge_commit_sha for PR #($pr_number)"
    }
  } else {
    # Recovery path: a previous run merged the PR but failed before pushing the release tag.
    let merged_matches = (select-merged-auto-release-pr $prs $repo $head_branch $head_sha)
    if (($merged_matches | length) == 0) {
      print $"no eligible open or merged auto-release PR for ($head_branch) at ($head_sha); skipping"
      return
    }
    if (($merged_matches | length) != 1) {
      fail $"expected 1 merged auto-release PR for ($head_branch) at ($head_sha), found ($merged_matches | length)"
    }
    let merged_pr = $merged_matches.0
    $pr_number = ($merged_pr.number | into string)
    $merge_sha = $merged_pr.merge_commit_sha
    print $"recovering release tag for already-merged PR #($pr_number) at ($merge_sha)"
  }

  ^git fetch origin main $"refs/pull/($pr_number)/head" --tags
  let has_commit = (^git cat-file -e $"($merge_sha)^{commit}" | complete)
  if $has_commit.exit_code != 0 {
    fail $"merge commit ($merge_sha) was not fetched from origin"
  }

  let is_ancestor = (^git merge-base --is-ancestor $merge_sha origin/main | complete)
  if $is_ancestor.exit_code != 0 {
    fail $"merge commit ($merge_sha) is not reachable from origin/main"
  }

  # Verify the merged commit's tree is byte-for-byte identical to the tested PR head tree,
  # catching any concurrent push to main that raced with gh pr merge.
  let tested_tree = (^git rev-parse $"($head_sha)^{tree}" | str trim)
  let merged_tree = (^git rev-parse $"($merge_sha)^{tree}" | str trim)
  if $merged_tree != $tested_tree {
    fail $"merged tree ($merged_tree) at ($merge_sha) does not match tested PR head tree ($tested_tree) at ($head_sha); refusing to tag"
  }

  let manifest = (^git show $"($merge_sha):patches/manifest.toml" | from toml)
  let enabled = ($manifest.patches | where enabled == true)
  if (($enabled | length) == 0) {
    fail $"merged manifest at ($merge_sha) has no enabled patches"
  }

  let bases = ($enabled | get upstream_base | uniq)
  if (($bases | length) != 1) or ($bases.0 != $upstream_tag) {
    fail $"merged manifest upstream_base mismatch: expected ($upstream_tag), got ($bases | str join ', ')"
  }

  let release_tag = $"codex-(tag-version $upstream_tag)-($manifest.release.patch_suffix)"
  if (remote-tag-exists $release_tag) {
    print $"release tag already exists: ($release_tag)"
    return
  }

  ^git config user.name "github-actions[bot]"
  ^git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
  ^git tag -a $release_tag $merge_sha -m $release_tag
  ^git push origin $release_tag
  print $"tagged ($release_tag) at ($merge_sha)"
}
