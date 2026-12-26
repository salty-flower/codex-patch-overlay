{
  description = "Local patch overlay for OpenAI Codex";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    systems.url = "github:nix-systems/default";
  };

  outputs =
    {
      self,
      nixpkgs,
      rust-overlay,
      systems,
    }:
    let
      # nixpkgs 26.11 dropped Intel macOS; do not advertise unevaluable outputs.
      eachSystem = nixpkgs.lib.genAttrs (
        builtins.filter (system: system != "x86_64-darwin") (import systems)
      );
      manifest = builtins.fromTOML (builtins.readFile ./patches/manifest.toml);
      patchSuffix = manifest.release.patch_suffix;
      overlay = nixpkgs.lib.composeManyExtensions [
        rust-overlay.overlays.default
        (import ./overlays/codex-patched.nix {
          patchManifest = manifest;
          patchRoot = ./.;
          inherit patchSuffix;
        })
      ];
    in
    {
      overlays.default = overlay;

      packages = eachSystem (
        system:
        let
          pkgs = import nixpkgs {
            inherit system;
            overlays = [ overlay ];
          };
        in
        {
          default = pkgs.codex-patched;
          codex-patched = pkgs.codex-patched;
          codex-cargo-deps = pkgs.codex-cargo-deps;
          rust-toolchain = pkgs.codex-rust-toolchain;
        }
      );

      checks = eachSystem (
        system:
        let
          pkgs = import nixpkgs {
            inherit system;
            overlays = [ overlay ];
          };
        in
        {
          codex-patched = pkgs.codex-patched;
          package-layout =
            pkgs.runCommand "codex-package-layout-check"
              {
                nativeBuildInputs = [
                  pkgs.fd
                  pkgs.coreutils
                  pkgs.jq
                  pkgs.procps
                  pkgs.python3
                ];
              }
              ''
                package=${pkgs.codex-patched}
                CODEX_REPO_ROOT=${pkgs.codex-patched.src} \
                  PYTHONPATH=${pkgs.codex-patched.src}/scripts \
                  CODEX_PACKAGE_DIR="$package" \
                  CODEX_TARGET=${pkgs.stdenv.hostPlatform.rust.rustcTarget} \
                  python3 -c 'import os; from pathlib import Path; from codex_package.layout import validate_package_dir; from codex_package.targets import TARGET_SPECS, PACKAGE_VARIANTS; validate_package_dir(Path(os.environ["CODEX_PACKAGE_DIR"]), PACKAGE_VARIANTS["codex"], TARGET_SPECS[os.environ["CODEX_TARGET"]])'
                bash ${./scripts/ci/check-installed-binaries.sh} ${pkgs.codex-patched.src} \
                  ${pkgs.stdenv.hostPlatform.rust.rustcTarget} "$package" ${./scripts/ci/list-upstream-binaries.sh}
                while IFS= read -r -d "" link; do
                  resolved="$(realpath "$link")"
                  case "$resolved" in
                    "$package"/*) test ! -d "$link" ;;
                    *) echo "package link escapes its root: $link" >&2; exit 1 ;;
                  esac
                done < <(fd --hidden --no-ignore --type symlink --print0 . "$package")
                test -d "$package/codex-resources"
                jq -e '.execServer == "bin/codex-exec-server"' "$package/codex-package.json"
                test -f "$package/bin/codex-exec-server"
                test -x "$package/bin/codex-exec-server"
                for helper in codex-path/rg ${pkgs.lib.optionalString pkgs.stdenv.hostPlatform.isLinux "codex-resources/bwrap"}; do
                  test -f "$package/$helper"
                  test -x "$package/$helper"
                  test ! -L "$package/$helper"
                  "$package/$helper" --version
                done
                export CODEX_HOME="$NIX_BUILD_TOP/codex-home"
                export TMPDIR="$NIX_BUILD_TOP/codex-tmp"
                unset CODEX_SQLITE_HOME
                mkdir -p "$CODEX_HOME/app-server-daemon" "$TMPDIR"
                printf '%s\n' '{"updater":{"autoUpdateEnabled":false},"shutdownGraceSeconds":0}' > "$CODEX_HOME/app-server-daemon/settings.json"
                trap '"$package/bin/codex" app-server daemon stop' EXIT
                "$package/bin/codex" app-server daemon start
                "$package/bin/codex" app-server daemon version > daemon-version.json
                jq -e '.status == "running" and .appServerVersion == .cliVersion and .managedCodexVersion == .cliVersion' daemon-version.json
                "$package/bin/codex" app-server daemon stop
                trap - EXIT
                touch "$out"
              '';
          manifest = pkgs.runCommand "codex-patch-manifest-check" { } ''
            test -f ${./patches/manifest.toml}
            ${pkgs.yq-go}/bin/yq -o=json ${./patches/manifest.toml} > /dev/null
            touch $out
          '';
          upstream-package-contract =
            pkgs.runCommand "codex-upstream-package-contract-check"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gawk
                  pkgs.gnutar
                  pkgs.gzip
                  pkgs.jq
                  pkgs.perl
                  pkgs.python3
                  pkgs.yq-go
                ];
              }
              ''
                bash ${./scripts/ci/check-package-contract.sh} ${pkgs.codex-patched.src} ${./.}
                bash ${./scripts/ci/test-package-contract.sh} ${pkgs.codex-patched.src} ${./.} ${./scripts/ci/check-package-contract.sh} ${./scripts/ci/check-installed-binaries.sh} ${./scripts/ci/list-upstream-binaries.sh}
                touch "$out"
              '';
          latest-release-ref =
            pkgs.runCommand "codex-latest-release-ref-check"
              {
                nativeBuildInputs = [
                  pkgs.git
                  pkgs.nushell
                ];
              }
              ''
                ${pkgs.nushell}/bin/nu --no-config-file -c '
                  source ${./scripts/move-latest-release-ref.nu}

                  if ((compare-release-tags "codex-0.138.0-patch.1" "codex-0.137.0-patch.1") <= 0) {
                    error make { msg: "newer upstream version should compare greater" }
                  }

                  if ((compare-release-tags "codex-0.137.0-patch.2" "codex-0.137.0-patch.1") <= 0) {
                    error make { msg: "newer patch release should compare greater" }
                  }

                  if not (should-move-latest-release-ref "codex-0.137.0-patch.1" "") {
                    error make { msg: "latest release ref should be created when absent" }
                  }

                  if (should-move-latest-release-ref "codex-0.136.0-patch.1" "codex-0.137.0-patch.1") {
                    error make { msg: "older release should not move latest release ref backward" }
                  }
                '

                nu --no-config-file ${./scripts/test-move-latest-release-ref.nu} ${./scripts/move-latest-release-ref.nu}

                ${pkgs.yq-go}/bin/yq -e '.jobs.publish.steps[] | select(.uses == "actions/checkout@v7").with."persist-credentials" == true' ${./.github/workflows/release.yml} > /dev/null
                ${pkgs.yq-go}/bin/yq -e '.jobs.publish.steps[] | select(.name == "Move latest release ref").run | contains("scripts/move-latest-release-ref.nu")' ${./.github/workflows/release.yml} > /dev/null
                ${pkgs.yq-go}/bin/yq -e '.jobs.build."timeout-minutes" >= 120' ${./.github/workflows/release.yml} > /dev/null
                ${pkgs.yq-go}/bin/yq -e '.jobs.build.steps[] | select(.uses == "Swatinem/rust-cache@v2").with.key == "''${{ matrix.target }}"' ${./.github/workflows/release.yml} > /dev/null
                ${pkgs.yq-go}/bin/yq -e ${pkgs.lib.escapeShellArg ''(.jobs.build.steps[] | select(.uses == "Swatinem/rust-cache@v2").with."save-if") == "''${{ github.ref_type != 'tag' }}"''} ${./.github/workflows/release.yml} > /dev/null
                touch $out
              '';
          # Codex resolves helper executables next to its own binary at runtime
          # and never fetches a missing one, so a release that forgets a --bin
          # target ships a silently degraded package: from upstream 0.147.0 a
          # missing codex-code-mode-host makes code mode fail closed.
          release-binaries = pkgs.runCommand "codex-release-binaries-check" { } ''
            workflow=${./.github/workflows/release.yml}
            build_run="$(${pkgs.yq-go}/bin/yq -r '.jobs.build.steps[] | select(.name == "Build release binaries").run' "$workflow")"
            rg_run="$(${pkgs.yq-go}/bin/yq -r '.jobs.build.steps[] | select(.name == "Fetch packaged ripgrep").run' "$workflow")"
            schema_run="$(${pkgs.yq-go}/bin/yq -r '.jobs.build.steps[] | select(.name == "Install carried schema payloads").run' "$workflow")"
            package_run="$(${pkgs.yq-go}/bin/yq -r '.jobs.build.steps[] | select(.name == "Package artifact").run' "$workflow")"
            printf '%s' "$schema_run" | ${pkgs.ripgrep}/bin/rg -qF -- 'for kind in stable experimental; do' \
              || { echo "release.yml does not install both carried schema payloads" >&2; exit 1; }
            printf '%s' "$schema_run" | ${pkgs.ripgrep}/bin/rg -qF -- 'cp "patches/editable-enter-queue-app-server-exports-''${kind}.json.zst"' \
              || { echo "release.yml does not copy the carried schema payloads" >&2; exit 1; }
            printf '%s' "$schema_run" | ${pkgs.ripgrep}/bin/rg -qF -- '"staging/openai-codex/codex-rs/app-server-protocol/schema/precomputed/app-server-exports-''${kind}.json.zst"' \
              || { echo "release.yml does not install the schemas at their embedded source paths" >&2; exit 1; }
            printf '%s' "$rg_run" | ${pkgs.ripgrep}/bin/rg -qF -- 'from codex_package.ripgrep import fetch_rg' \
              || { echo "release.yml does not fetch ripgrep through upstream's verified DotSlash helper" >&2; exit 1; }
            printf '%s' "$rg_run" | ${pkgs.ripgrep}/bin/rg -qF -- 'fetch_rg(TARGET_SPECS[os.environ["TARGET"]])' \
              || { echo "release.yml does not select ripgrep for the matrix target" >&2; exit 1; }
            printf '%s' "$package_run" | ${pkgs.ripgrep}/bin/rg -qF -- '"$CODEX_RG_BIN" "$package_dir/codex-path/rg"' \
              || { echo "release.yml package step does not ship ripgrep at codex-path/rg" >&2; exit 1; }
            printf '%s' "$package_run" | ${pkgs.ripgrep}/bin/rg -qF -- 'chmod 0755 "$package_dir/codex-path/rg"' \
              || { echo "release.yml package step does not mark codex-path/rg executable" >&2; exit 1; }
            printf '%s' "$package_run" | ${pkgs.ripgrep}/bin/rg -qF -- 'mkdir -p "$package_dir/bin" "$package_dir/codex-resources" "$package_dir/codex-path"' \
              || { echo "release.yml package step does not create every required package directory" >&2; exit 1; }
            printf '%s' "$package_run" | ${pkgs.ripgrep}/bin/rg -qF -- 'validate_package_dir(' \
              || { echo "release.yml does not validate its package layout" >&2; exit 1; }
            printf '%s' "$package_run" | ${pkgs.ripgrep}/bin/rg -qF -- '--arg version "''${upstream_base#rust-v}" --arg target "$TARGET"' \
              || { echo "release.yml does not record the upstream version and target" >&2; exit 1; }
            printf '%s' "$package_run" | ${pkgs.ripgrep}/bin/rg -qF -- 'execServer: "bin/codex-exec-server"' \
              || { echo "release.yml does not record the exec server in package metadata" >&2; exit 1; }
            for binary in codex codex-responses-api-proxy codex-code-mode-host codex-exec-server; do
              printf '%s' "$build_run" | ${pkgs.ripgrep}/bin/rg -qF -- "--bin $binary" \
                || { echo "release.yml build step does not build $binary" >&2; exit 1; }
              printf '%s' "$package_run" | ${pkgs.ripgrep}/bin/rg -qF -- "$binary" \
                || { echo "release.yml package step does not ship $binary" >&2; exit 1; }
            done
            printf '%s' "$package_run" | ${pkgs.ripgrep}/bin/rg -qF -- '$package_dir/bin/' \
              || { echo "release.yml package step does not populate bin/" >&2; exit 1; }
            touch $out
          '';
          auto-release =
            pkgs.runCommand "codex-auto-release-check"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.codex-rust-toolchain
                  pkgs.git
                  pkgs.nushell
                  pkgs.python3
                  pkgs.ripgrep
                  pkgs.yq-go
                ];
              }
              ''
                # Copy the whole directory so the tests can `use` sibling lib/ modules.
                nu --no-config-file ${./scripts}/test-auto-release.nu
                nu --no-config-file ${./scripts}/test-patch-rebase.nu
                nu --no-config-file ${./scripts}/test-merge-verify.nu
                bash ${./scripts/ci/test-check-paths.sh} ${./scripts/ci/check-paths.sh}
                bash ${./scripts/ci/test-stub-workspace-sources.sh} ${./scripts/ci/stub-workspace-sources.py}

                ${pkgs.yq-go}/bin/yq -o=json -e '."test-groups".overlay_process_heavy."max-threads" == 2 and .profile."overlay-ci".inherits == "default" and .profile."overlay-ci"."test-threads" == "num-cpus" and .profile."overlay-ci".overrides[0]."threads-required" == 2' ${./scripts/ci/nextest-overlay.toml} > /dev/null
                ${pkgs.yq-go}/bin/yq -e '.permissions."pull-requests" == "write"' ${./.github/workflows/auto-release.yml} > /dev/null
                ${pkgs.yq-go}/bin/yq -e '(.on.workflow_run.workflows | length) == 1 and .on.workflow_run.workflows[0] == "check"' ${./.github/workflows/auto-release-merge.yml} > /dev/null
                ${pkgs.yq-go}/bin/yq -e '.jobs."merge-and-tag".if | contains("head_repository.full_name == github.repository")' ${./.github/workflows/auto-release-merge.yml} > /dev/null
                ${pkgs.yq-go}/bin/yq -e '.jobs."merge-and-tag".if | contains("auto-release/rust-v")' ${./.github/workflows/auto-release-merge.yml} > /dev/null
                ${pkgs.yq-go}/bin/yq -e '(.jobs | has("changes")) and (.jobs | has("nix-fast")) and (.jobs | has("nix-build")) and (.jobs | has("test"))' ${./.github/workflows/check.yml} > /dev/null
                ${pkgs.yq-go}/bin/yq -e '[.jobs."nix-build".steps[].uses == "actions/cache/restore@v4"] | any' ${./.github/workflows/check.yml} > /dev/null
                ${pkgs.yq-go}/bin/yq -e '[.jobs."nix-build".steps[].uses == "actions/cache/save@v4"] | any' ${./.github/workflows/check.yml} > /dev/null
                ${pkgs.yq-go}/bin/yq -e '[.jobs.test.steps[].uses // "" | contains("mozilla-actions/sccache-action@")] | any' ${./.github/workflows/check.yml} > /dev/null
                ${pkgs.yq-go}/bin/yq -e '(.jobs.test.steps[] | select(.uses == "Swatinem/rust-cache@v2").with) | (."cache-targets" == "false" and ."cache-bin" == "false" and ."cache-on-failure" == "true")' ${./.github/workflows/check.yml} > /dev/null
                ${pkgs.yq-go}/bin/yq -e '.jobs.test.env.SCCACHE_GHA_ENABLED == "true" and .jobs.test.env.SCCACHE_IDLE_TIMEOUT == "0" and .jobs.test.env.CARGO_INCREMENTAL == "0"' ${./.github/workflows/check.yml} > /dev/null
                ${pkgs.ripgrep}/bin/rg -qF -- '.#packages.x86_64-linux.codex-cargo-deps' ${./.github/workflows/check.yml}
                ${pkgs.ripgrep}/bin/rg -qF -- 'RUSTC_WRAPPER=sccache' ${./.github/workflows/check.yml}
                ${pkgs.ripgrep}/bin/rg -qF -- 'sccache --show-stats' ${./.github/workflows/check.yml}
                ${pkgs.ripgrep}/bin/rg -qF -- '--profile overlay-ci' ${./.github/workflows/check.yml}
                ${pkgs.ripgrep}/bin/rg -qF -- '--format=posix --sort=name' ${./overlays/codex-patched.nix}
                ${pkgs.ripgrep}/bin/rg -qF -- 'build-top' ${./overlays/codex-patched.nix}
                ${pkgs.ripgrep}/bin/rg -qF -- "touch -h -d '@1'" ${./overlays/codex-patched.nix}
                if ${pkgs.ripgrep}/bin/rg -qF -- '--touch' ${./overlays/codex-patched.nix}; then
                  echo "overlays/codex-patched.nix must not pass --touch to tar (destroys causal Cargo mtimes)" >&2
                  exit 1
                fi
                ${pkgs.ripgrep}/bin/rg -qF -- '--no-renames --name-only -z' ${./.github/workflows/check.yml}
                ${pkgs.ripgrep}/bin/rg -qF -- '--squash --delete-branch --match-head-commit' ${./scripts/auto-release-merge.nu}
                ${pkgs.ripgrep}/bin/rg -qF -- '--force-with-lease=' ${./scripts/auto-release.nu}
                if ${pkgs.ripgrep}/bin/rg -qF -- '|| github.token' ${./.github/workflows/auto-release.yml}; then
                  echo "auto-release.yml must not fall back to github.token" >&2
                  exit 1
                fi
                if ${pkgs.ripgrep}/bin/rg -qF -- '|| github.token' ${./.github/workflows/auto-release-merge.yml}; then
                  echo "auto-release-merge.yml must not fall back to github.token" >&2
                  exit 1
                fi
                touch $out
              '';
        }
      );

      devShells = eachSystem (
        system:
        let
          pkgs = import nixpkgs {
            inherit system;
            overlays = [ overlay ];
          };
        in
        {
          default = pkgs.mkShell {
            packages = [
              pkgs.git
              pkgs.gh
              pkgs.jq
              pkgs.nushell
              pkgs.perl
              pkgs.python3
              pkgs.ripgrep
              pkgs.yq-go
              pkgs.codex-rust-toolchain
              # For `cargo check` of the staged upstream tree.
              pkgs.pkg-config
              pkgs.openssl
            ];
          };
        }
      );
    };
}
