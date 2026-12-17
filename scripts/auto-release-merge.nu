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
  let prs_res = (^gh api $"/repos/($repo)/pulls?state=open&base=main&head=($owner):($head_branch)&per_page=10" | complete)
  if $prs_res.exit_code != 0 {
    fail $"failed to query open PRs for ($head_branch): ($prs_res.stderr)"
  }

  let prs = ($prs_res.stdout | from json)
  let matches = (select-auto-merge-pr $prs $repo $head_branch $head_sha)
  if (($matches | length) == 0) {
    print $"no eligible open auto-release PR for ($head_branch) at ($head_sha); skipping"
    return
  }
  if (($matches | length) != 1) {
    fail $"expected 1 eligible auto-release PR for ($head_branch), found ($matches | length)"
  }

  let pr = $matches.0
  let pr_number = ($pr.number | into string)
  print $"squash-merging auto-release PR #($pr_number) at ($head_sha)"
  ^gh pr merge $pr_number --repo $repo --squash --delete-branch --match-head-commit $head_sha

  mut merge_sha = ""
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

  ^git fetch origin main --tags
  let has_commit = (^git cat-file -e $"($merge_sha)^{commit}" | complete)
  if $has_commit.exit_code != 0 {
    fail $"merge commit ($merge_sha) was not fetched from origin"
  }

  let is_ancestor = (^git merge-base --is-ancestor $merge_sha origin/main | complete)
  if $is_ancestor.exit_code != 0 {
    fail $"merge commit ($merge_sha) is not reachable from origin/main"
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
