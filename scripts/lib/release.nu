# Pure release-decision helpers shared by auto-release.nu and its tests.
# Keep network, git, and file I/O out of this module so tests can call it directly.

export def tag-version [tag: string] {
  $tag | str replace "rust-v" ""
}

export def version-parts [tag: string] {
  tag-version $tag | split row "." | each {|part| $part | into int }
}

export def version-greater-than [left: string, right: string] {
  let l = (version-parts $left)
  let r = (version-parts $right)

  if ($l.0 != $r.0) {
    $l.0 > $r.0
  } else if ($l.1 != $r.1) {
    $l.1 > $r.1
  } else {
    $l.2 > $r.2
  }
}

export def release-patch-suffix [current_tag: string, target_tag: string, manifest_patch_suffix: string] {
  if $target_tag == $current_tag {
    $manifest_patch_suffix
  } else {
    "patch.1"
  }
}

# Unfinished release.yml runs building `tag`.
# Tag pushes run on the tag ref; dispatched runs carry the tag only in their `run-name`.
export def active-release-builds [runs, tag: string] {
  $runs | where {|run|
    $run.status != "completed" and ($run.headBranch == $tag or $run.displayTitle == $"release ($tag)")
  }
}

export def auto-release-branch [upstream_tag: string] {
  $"auto-release/($upstream_tag)"
}

export def is-auto-release-branch [branch: string] {
  $branch =~ '^auto-release/rust-v[0-9]+\.[0-9]+\.[0-9]+$'
}

export def branch-upstream-tag [branch: string] {
  if not (is-auto-release-branch $branch) {
    error make { msg: $"not an auto-release branch: ($branch)" }
  }
  $branch | str replace "auto-release/" ""
}

# Every job in the check workflow run must succeed, and both required jobs must be present.
export def check-run-jobs-passed [jobs] {
  if (($jobs | length) == 0) {
    return false
  }

  let required = ["nix-fast" "nix-build" "test"]
  let names = ($jobs | get name)
  for req in $required {
    if not ($req in $names) {
      return false
    }
  }

  $jobs | all {|job|
    (($job | get -o status | default "") == "completed") and (($job | get -o conclusion | default "") == "success")
  }
}

# Same-repo open auto-release PRs targeting main on head_branch (ignores forks).
export def select-open-auto-release-prs [prs, repo: string, head_branch: string] {
  if not (is-auto-release-branch $head_branch) {
    return []
  }

  $prs | where {|pr|
    let state = ($pr | get -o state | default "open")
    let base_ref = ($pr | get -o base.ref | default "")
    let pr_head_ref = ($pr | get -o head.ref | default "")
    let pr_head_repo = ($pr | get -o head.repo.full_name | default "")

    ($state == "open") and ($base_ref == "main") and ($pr_head_ref == $head_branch) and ($pr_head_repo == $repo)
  }
}

# Narrow open PRs down to the single same-repo, non-draft auto-release PR targeting main at head_sha.
export def select-auto-merge-pr [prs, repo: string, head_branch: string, head_sha: string] {
  if not (is-auto-release-branch $head_branch) {
    return []
  }

  $prs | where {|pr|
    let state = ($pr | get -o state | default "open")
    let is_draft = ($pr | get -o draft | default false)
    let base_ref = ($pr | get -o base.ref | default "")
    let pr_head_ref = ($pr | get -o head.ref | default "")
    let pr_head_sha = ($pr | get -o head.sha | default "")
    let pr_head_repo = ($pr | get -o head.repo.full_name | default "")

    ($state == "open") and (not $is_draft) and ($base_ref == "main") and ($pr_head_ref == $head_branch) and ($pr_head_sha == $head_sha) and ($pr_head_repo == $repo)
  }
}

# Find already-merged same-repo auto-release PRs targeting main (optionally pinned to head_sha) for tag recovery.
export def select-merged-auto-release-pr [prs, repo: string, head_branch: string, head_sha: string = ""] {
  if not (is-auto-release-branch $head_branch) {
    return []
  }

  $prs | where {|pr|
    let base_ref = ($pr | get -o base.ref | default "")
    let pr_head_ref = ($pr | get -o head.ref | default "")
    let pr_head_sha = ($pr | get -o head.sha | default "")
    let pr_head_repo = ($pr | get -o head.repo.full_name | default "")
    let merged_at = ($pr | get -o merged_at | default null)
    let merge_sha = ($pr | get -o merge_commit_sha | default "")
    let sha_matches = (($head_sha | is-empty) or ($pr_head_sha == $head_sha))

    ($merged_at != null) and (not ($merge_sha | is-empty)) and ($base_ref == "main") and ($pr_head_ref == $head_branch) and ($pr_head_repo == $repo) and $sha_matches
  }
}
