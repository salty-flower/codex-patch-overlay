#!/usr/bin/env nu

use lib/release.nu *
use lib/patch-rebase.nu *
use lib/merge-verify.nu *

const FAKE_SHA256 = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="

def env-var [name: string] {
  let matches = ($env | transpose key value | where key == $name)
  if (($matches | length) == 0) {
    ""
  } else {
    $matches.0.value
  }
}

def fail [message: string] {
  error make { msg: $message }
}

def latest-stable-tag [repo: string] {
  let result = (^gh release list --repo $repo --limit 100 --json tagName,isDraft,isPrerelease,publishedAt | complete)
  if $result.exit_code != 0 {
    fail $"failed to list upstream releases for ($repo): ($result.stderr)"
  }

  let releases = ($result.stdout | from json)
  let stable = ($releases | where isDraft == false | where isPrerelease == false | where tagName =~ '^rust-v[0-9]+\.[0-9]+\.[0-9]+$')
  if (($stable | length) == 0) {
    fail $"no stable rust-v release found for ($repo)"
  }

  $stable.0.tagName
}

def overlay-repo [] {
  let from_env = (env-var "GITHUB_REPOSITORY")
  if not ($from_env | is-empty) {
    return $from_env
  }

  let remote = (^git remote get-url origin | complete)
  if $remote.exit_code == 0 {
    let remote_url = ($remote.stdout | str trim)
    let matches = ($remote_url | parse -r 'github\.com[:/](?P<path>.+)$')
    if (($matches | length) > 0) {
      return ($matches.0.path | str replace --regex '\.git$' '')
    }
  }

  let result = (^gh repo view --json nameWithOwner --jq .nameWithOwner | complete)
  if $result.exit_code != 0 {
    fail $"failed to detect overlay repo: ($result.stderr)"
  }

  $result.stdout | str trim
}

def release-exists [repo: string, tag: string] {
  let result = (^gh release view $tag --repo $repo | complete)
  $result.exit_code == 0
}

def remote-tag-exists [tag: string] {
  let result = (^git ls-remote --exit-code --tags origin $tag | complete)
  $result.exit_code == 0
}

# A missing release with an existing tag can mean the tag's build is still running,
# not that it was interrupted; dispatching again would rebuild and overwrite its assets.
def release-build-active [repo: string, tag: string] {
  let result = (^gh run list --repo $repo --workflow release.yml --limit 50 --json status,headBranch,displayTitle | complete)
  if $result.exit_code != 0 {
    fail $"failed to list release builds: ($result.stderr)"
  }
  (active-release-builds ($result.stdout | from json) $tag | length) > 0
}

def remote-branch-sha [branch: string] {
  let result = (^git ls-remote --heads origin $branch | complete)
  if $result.exit_code != 0 {
    fail $"failed to query remote branch ($branch): ($result.stderr)"
  }
  let trimmed = ($result.stdout | str trim)
  if ($trimmed | is-empty) {
    ""
  } else {
    $trimmed | lines | first | split row "\t" | first | str trim
  }
}

def query-auto-release-prs [repo: string, branch: string, state: string] {
  let owner = ($repo | split row "/" | first)
  let result = (^gh api $"/repos/($repo)/pulls?state=($state)&base=main&head=($owner):($branch)&per_page=20" | complete)
  if $result.exit_code != 0 {
    fail $"failed to list ($state) pull requests for ($branch): ($result.stderr)"
  }
  $result.stdout | from json
}

def open-auto-release-prs [repo: string, branch: string] {
  let prs = (query-auto-release-prs $repo $branch "open")
  select-open-auto-release-prs $prs $repo $branch
}

def write-output [release_tag: string, upstream_tag: string, dispatch_release: bool] {
  let output = (env-var "GITHUB_OUTPUT")
  if not ($output | is-empty) {
    let lines = ([
      $"release_tag=($release_tag)"
      $"upstream_tag=($upstream_tag)"
      $"dispatch_release=($dispatch_release)"
    ] | str join (char nl))
    ($lines + (char nl)) | save --append $output
  }
}

def enabled-patches [manifest] {
  $manifest.patches | where enabled == true
}

def assert-enabled-patches [patches] {
  if (($patches | length) == 0) {
    fail "manifest has no enabled patches"
  }

  for patch in $patches {
    if ($patch.upstream_sha | is-empty) {
      fail $"enabled patch missing upstream_sha: ($patch.name)"
    }
    if not ($patch.file | path exists) {
      fail $"enabled patch file missing: ($patch.file)"
    }
  }
}

def checked-out-upstream [repo: string, tag: string] {
  let stage = (^mktemp -d | str trim)
  ^git clone --filter=blob:none $"https://github.com/($repo).git" $stage
  ^git -C $stage checkout --detach $tag
  let sha = (^git -C $stage rev-parse HEAD | str trim)
  { stage: $stage, sha: $sha }
}

def source-hash [repo: string, sha: string] {
  let url = $"https://github.com/($repo)/archive/($sha).tar.gz"
  let prefetch = (^nix-prefetch-url --unpack --type sha256 $url | complete)
  if $prefetch.exit_code != 0 {
    fail $"failed to prefetch upstream source ($sha): ($prefetch.stderr)"
  }

  let nix32 = ($prefetch.stdout | lines | last | str trim)
  let converted = (^nix hash convert --hash-algo sha256 --from nix32 --to sri $nix32 | complete)
  if $converted.exit_code != 0 {
    fail $"failed to convert upstream source hash: ($converted.stderr)"
  }

  $converted.stdout | str trim
}

def refresh-cargo-hash [] {
  let result = (^nix build .#packages.x86_64-linux.codex-patched --no-link --print-build-logs | complete)
  if $result.exit_code == 0 {
    fail "cargo vendor hash refresh unexpectedly succeeded with fake hash"
  }

  let text = ([$result.stdout $result.stderr] | str join (char nl))
  let matches = ($text | parse -r 'got:\s+(?P<hash>sha256-[A-Za-z0-9+/=]+)')
  if (($matches | length) == 0) {
    fail $"failed to parse cargo vendor hash from nix output: ($text)"
  }

  $matches | last | get hash
}

def update-manifest [
  path: string
  upstream_tag: string
  upstream_sha: string
  new_source_hash: string
  new_cargo_hash: string
  patch_suffix: string
] {
  let raw = (open --raw $path)
  mut in_patch = false
  mut patch_enabled = false
  mut out = []

  for line in ($raw | lines) {
    mut next = $line

    if ($line == "[[patches]]") {
      $in_patch = true
      $patch_enabled = false
    }

    if ($line =~ '^patch_suffix = ') {
      $next = $"patch_suffix = \"($patch_suffix)\""
    }

    if ($in_patch and ($line =~ '^enabled = ')) {
      $patch_enabled = ($line =~ 'true')
    }

    if ($in_patch and $patch_enabled) {
      if ($line =~ '^upstream_base = ') {
        $next = $"upstream_base = \"($upstream_tag)\""
      } else if ($line =~ '^upstream_sha = ') {
        $next = $"upstream_sha = \"($upstream_sha)\""
      } else if ($line =~ '^source_hash = ') {
        $next = $"source_hash = \"($new_source_hash)\""
      } else if ($line =~ '^cargo_hash = ') {
        $next = $"cargo_hash = \"($new_cargo_hash)\""
      }
    }

    $out = ($out | append $next)
  }

  (($out | str join (char nl)) + (char nl)) | save -f $path
}

def write-record [
  release_tag: string
  upstream_repo: string
  upstream_tag: string
  upstream_sha: string
  patches
  refreshed_names: list<string> = []
] {
  let date = (date now | format date "%Y-%m-%d")
  let path = $"docs/records/($date)-($release_tag).md"
  if not ($path | path exists) {
    let patch_lines = ($patches | each {|patch| $"- `($patch.name)`" } | str join (char nl))
    let gate_lines = (if (($refreshed_names | length) == 0) {
      [
        "- Enabled patches applied with `git apply --check`."
        "- `nix flake check --all-systems` passed before tagging."
        "- GitHub Actions builds release artifacts from the tag."
      ]
    } else {
      let refreshed_list = ($refreshed_names | each {|name| $"`($name)`" } | str join ", ")
      [
        $"- Refreshed patches via conflict-free 3-way rebase: ($refreshed_list)."
        "- Unchanged patches kept byte-identical after exact tree verification."
        "- `nix flake check --all-systems` passed before opening the auto-release PR."
        "- PR squash-merge and tagging wait for `check.yml` (`nix-fast`, `nix-build`, and `test`) to pass."
      ]
    })
    let body = ([
      $"# ($release_tag)"
      ""
      "## Source"
      ""
      $"- Upstream: `($upstream_repo)@($upstream_tag)`"
      $"- Upstream SHA: `($upstream_sha)`"
      $"- Patch release: `($release_tag)`"
      ""
      "## Gate"
      ""
    ] | append $gate_lines | append [
      ""
      "## Enabled Patches"
      ""
      $patch_lines
    ] | str join (char nl))
    ($body + (char nl)) | save -f $path
  }

  $path
}

def build-pr-body [
  release_tag: string
  upstream_repo: string
  upstream_tag: string
  upstream_sha: string
  refreshed_names: list<string>
  kept_names: list<string>
] {
  let refreshed_lines = ($refreshed_names | each {|name| $"- `($name)`" } | str join (char nl))
  let kept_lines = (if (($kept_names | length) == 0) {
    "- (none)"
  } else {
    $kept_names | each {|name| $"- `($name)`" } | str join (char nl)
  })

  [
    $"Automated upstream bump to `($upstream_repo)@($upstream_tag)` at `($upstream_sha)` for `($release_tag)`."
    ""
    "Direct `git apply` failed on at least one patch due to surrounding upstream context changes, so `auto-release.nu` ran a conflict-free 3-way rebase and refreshed only the patches whose previous bytes no longer reproduced the rebased tree."
    ""
    "### Refreshed Patches"
    ""
    $refreshed_lines
    ""
    "### Kept Unchanged"
    ""
    $kept_lines
    ""
    "### Gate"
    ""
    "- `nix flake check --all-systems` and `scripts/ci/check-package-contract.sh` passed before opening this PR."
    $"- Once `check.yml` `nix-fast`, `nix-build`, and `test` jobs succeed on this commit, `auto-release-merge.yml` will squash-merge this PR and push `($release_tag)` to trigger `release.yml`."
    "- Convert this PR to Draft to pause auto-merge."
  ] | str join (char nl)
}

def main [
  --upstream-tag: string = ""
  --apply
] {
  ^nu scripts/check-editable-enter-queue.nu
  ^nu scripts/check-manifest-fields.nu

  let manifest_path = "patches/manifest.toml"
  let manifest = (open $manifest_path)
  let manifest_patch_suffix = $manifest.release.patch_suffix
  let upstream_repo = $manifest.release.upstream_repo
  let current_tag = (enabled-patches $manifest).0.upstream_base
  let target_tag = (if ($upstream_tag | is-empty) { latest-stable-tag $upstream_repo } else { $upstream_tag })

  if not ($target_tag =~ '^rust-v[0-9]+\.[0-9]+\.[0-9]+$') {
    fail $"target upstream tag is not a stable rust release: ($target_tag)"
  }

  if (($target_tag != $current_tag) and not (version-greater-than $target_tag $current_tag)) {
    fail $"target upstream tag ($target_tag) is older than manifest upstream ($current_tag)"
  }

  let patch_suffix = (release-patch-suffix $current_tag $target_tag $manifest_patch_suffix)
  let release_tag = $"codex-(tag-version $target_tag)-($patch_suffix)"
  let repo = (overlay-repo)

  if (release-exists $repo $release_tag) {
    print $"already released: ($release_tag)"
    return
  }

  if (remote-tag-exists $release_tag) {
    if (release-build-active $repo $release_tag) {
      print $"release build still running for existing tag: not retrying ($release_tag)"
      return
    }
    if $apply {
      print $"release missing for existing tag: retrying ($release_tag)"
      write-output $release_tag $target_tag true
    } else {
      print $"dry run: would retry release for existing tag ($release_tag)"
    }
    return
  }

  let pr_branch = (auto-release-branch $target_tag)
  mut initial_remote_branch_sha = ""
  if $target_tag != $current_tag {
    let existing_prs = (open-auto-release-prs $repo $pr_branch)
    if (($existing_prs | length) > 0) {
      print $"auto-release PR already open for ($target_tag): ($existing_prs.0.html_url)"
      return
    }
    $initial_remote_branch_sha = (remote-branch-sha $pr_branch)
  } else {
    # Recovery path before mutating manifest or writing date-stamped records:
    # if an auto-release PR for this exact release was already squash-merged to main
    # without its tag, verify its exact tested tree and manifest and tag that commit.
    let closed_prs = (query-auto-release-prs $repo $pr_branch "closed")
    let merged_prs = (select-merged-auto-release-pr $closed_prs $repo $pr_branch)
    for pr in $merged_prs {
      let pr_number = ($pr.number | into string)
      let merge_sha = $pr.merge_commit_sha
      let head_sha = $pr.head.sha
      ^git fetch origin main $"refs/pull/($pr_number)/head" --tags

      let verified = (verify-merged-pr-commit $merge_sha $head_sha $target_tag --expected-patch-suffix $patch_suffix --main-ref "origin/main")
      if $verified.ok {
        if $apply {
          ^git config user.name "github-actions[bot]"
          ^git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
          ^git tag -a $release_tag $merge_sha -m $release_tag
          ^git push origin $release_tag
          print $"recovered release tag ($release_tag) at merged PR #($pr_number) commit ($merge_sha)"
          write-output $release_tag $target_tag false
        } else {
          print $"dry run: would recover release tag ($release_tag) at merged PR #($pr_number) commit ($merge_sha)"
        }
        return
      } else if $verified.reason == "patch-suffix-mismatch" {
        # An earlier patch release (e.g. patch.1) for this upstream tag is not a match for a newer suffix (e.g. patch.2).
        continue
      } else {
        fail $"merged auto-release PR #($pr_number) failed recovery verification [($verified.reason)]: ($verified.message)"
      }
    }
  }

  let patches = (enabled-patches $manifest)
  assert-enabled-patches $patches

  let root = (^pwd | str trim)
  let upstream = (checked-out-upstream $upstream_repo $target_tag)
  let direct = (apply-patches-direct $upstream.stage $root $patches)

  mut refreshed = []
  mut kept = []

  if not $direct.ok {
    if $target_tag == $current_tag {
      fail $"patch ($direct.failed_patch) failed to apply on ($target_tag): ($direct.stderr)"
    }

    let old_shas = ($patches | get upstream_sha | uniq)
    if (($old_shas | length) != 1) {
      fail $"enabled patches do not share a single upstream_sha: ($old_shas | str join ', ')"
    }

    print $"direct apply failed on ($direct.failed_patch); attempting conflict-free 3-way rebase from ($old_shas.0) to ($upstream.sha)"
    let rebased = (rebase-patches $upstream.stage $root $old_shas.0 $upstream.sha $patches)
    if not $rebased.ok {
      fail $"3-way rebase failed [($rebased.reason)]: ($rebased.message)"
    }

    $refreshed = $rebased.refreshed
    $kept = $rebased.kept
    let refreshed_names = ($refreshed | get name)
    print $"3-way rebase succeeded; refreshed ($refreshed_names | length) patches: ($refreshed_names | str join ', ')"
    if (($kept | length) > 0) {
      print $"kept unchanged ($kept | length) patches: ($kept | str join ', ')"
    }
  }

  ^bash scripts/ci/check-package-contract.sh $upstream.stage

  if not $apply {
    if (($refreshed | length) > 0) {
      let names = ($refreshed | get name | str join ", ")
      print $"dry run: would open auto-release PR ($pr_branch) for ($release_tag) refreshing ($names)"
    } else {
      print $"dry run: would release ($release_tag) from ($target_tag) at ($upstream.sha)"
    }
    return
  }

  let dirty = (^git status --porcelain | str trim)
  if not ($dirty | is-empty) {
    fail $"working tree must be clean before auto-release: ($dirty)"
  }

  if (($refreshed | length) > 0) {
    ^git checkout -B $pr_branch

    for item in $refreshed {
      cp $item.staged_file $item.file
    }

    ^nu scripts/check-editable-enter-queue.nu
    ^nu scripts/check-manifest-fields.nu

    let new_source_hash = (source-hash $upstream_repo $upstream.sha)
    update-manifest $manifest_path $target_tag $upstream.sha $new_source_hash $FAKE_SHA256 $patch_suffix
    let new_cargo_hash = (refresh-cargo-hash)
    update-manifest $manifest_path $target_tag $upstream.sha $new_source_hash $new_cargo_hash $patch_suffix

    ^nix flake check --all-systems

    let refreshed_names = ($refreshed | get name)
    let record_path = (write-record $release_tag $upstream_repo $target_tag $upstream.sha $patches $refreshed_names)
    ^git config user.name "github-actions[bot]"
    ^git config user.email "41898282+github-actions[bot]@users.noreply.github.com"

    let patch_files = ($refreshed | get file)
    ^git add ...$patch_files $manifest_path $record_path

    let staged = (^git diff --cached --quiet | complete)
    if $staged.exit_code == 0 {
      fail $"no PR changes staged for ($release_tag)"
    }

    let title = $"codex: release (tag-version $target_tag) ($patch_suffix)"
    ^git commit -m $title

    # Re-check open same-repo PRs and enforce --force-with-lease against the branch SHA
    # observed at the start of this run so concurrent manual work is never overwritten.
    let concurrent_prs = (open-auto-release-prs $repo $pr_branch)
    if (($concurrent_prs | length) > 0) {
      print $"auto-release PR opened concurrently for ($target_tag): ($concurrent_prs.0.html_url); skipping push"
      return
    }

    let lease = $"refs/heads/($pr_branch):($initial_remote_branch_sha)"
    ^git push $"--force-with-lease=($lease)" origin $"HEAD:refs/heads/($pr_branch)"

    let pr_body = (build-pr-body $release_tag $upstream_repo $target_tag $upstream.sha $refreshed_names $kept)
    ^gh pr create --repo $repo --base main --head $pr_branch --title $title --body $pr_body
    write-output $release_tag $target_tag false
    return
  }

  let new_source_hash = (if ($target_tag == $current_tag) { $patches.0.source_hash } else { source-hash $upstream_repo $upstream.sha })
  update-manifest $manifest_path $target_tag $upstream.sha $new_source_hash $FAKE_SHA256 $patch_suffix
  let new_cargo_hash = (if ($target_tag == $current_tag) { $patches.0.cargo_hash } else { refresh-cargo-hash })
  update-manifest $manifest_path $target_tag $upstream.sha $new_source_hash $new_cargo_hash $patch_suffix

  ^nix flake check --all-systems

  let record_path = (write-record $release_tag $upstream_repo $target_tag $upstream.sha $patches)
  ^git config user.name "github-actions[bot]"
  ^git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
  ^git add $manifest_path $record_path

  let staged = (^git diff --cached --quiet | complete)
  if $staged.exit_code != 0 {
    ^git commit -m $"codex: release (tag-version $target_tag) ($patch_suffix)"
    ^git push origin HEAD:main
  } else if $target_tag != $current_tag {
    fail $"no release changes staged for ($release_tag)"
  }

  ^git tag -a $release_tag -m $release_tag
  ^git push origin $release_tag
  # Pushing the new tag triggers release.yml through its push event. Only an
  # existing tag with a missing release needs an explicit workflow dispatch.
  write-output $release_tag $target_tag false
}
