{
  patchManifest,
  patchRoot,
  patchSuffix,
}:
final: prev:
let
  lib = prev.lib;
  codexRustPlatform = final.makeRustPlatform {
    cargo = final.codex-rust-toolchain;
    rustc = final.codex-rust-toolchain;
  };
  enabledPatches = lib.filter (patch: patch.enabled or false) patchManifest.patches;
  isolatedPatchPath =
    patch:
    builtins.path {
      path = patchRoot + "/${patch.file}";
      name = baseNameOf patch.file;
    };
  patchPaths = map isolatedPatchPath enabledPatches;
  stubWorkspaceScript = builtins.path {
    path = patchRoot + "/scripts/ci/stub-workspace-sources.py";
    name = "stub-workspace-sources.py";
  };
  # Extract only Cargo manifest/lock/config file diffs in pure Nix so Stage 1's
  # input-addressed derivation hash is invariant to .rs changes in carried patches
  # while still tracking any current or future patch that edits Cargo manifests.
  extractCargoManifestPatch =
    patch:
    let
      raw = builtins.readFile (patchRoot + "/${patch.file}");
      parts = builtins.split "\ndiff --git " ("\n" + raw);
      fileDiffs = lib.filter (part: builtins.isString part && part != "") parts;
      isCargoManifestDiff =
        diffBody:
        let
          firstLine = builtins.head (builtins.split "\n" diffBody);
        in
        builtins.match "a/.* b/codex-rs/((.*/)?Cargo\\.(toml|lock)|\\.cargo/config\\.toml)" firstLine
        != null;
      kept = map (body: "diff --git " + body) (lib.filter isCargoManifestDiff fileDiffs);
      joined = lib.concatStringsSep "\n" kept;
    in
    if kept == [ ] then
      null
    else
      final.writeText "${patch.name}-cargo-manifests.patch" (
        joined + lib.optionalString (!lib.hasSuffix "\n" joined) "\n"
      );
  manifestPatches = lib.filter (drv: drv != null) (map extractCargoManifestPatch enabledPatches);
  dependencyPatches = patchManifest.dependency_patches or [ ];
  # Vendored sources carry an empty checksum file list, so their files can be patched in place.
  applyDependencyPatch =
    patch:
    let
      depPatchFile = builtins.path {
        path = patchRoot + "/${patch.file}";
        name = baseNameOf patch.file;
      };
    in
    ''
      grep -qxF ${lib.escapeShellArg ''source = "${patch.source}"''} Cargo.lock \
        || { echo "${patch.name}: Cargo.lock no longer pins ${patch.source}" >&2; exit 1; }
      dependency_dirs=("$cargoDepsCopy"/source-git-*/${patch.crate}-[0-9]*/)
      [ "''${#dependency_dirs[@]}" -eq 1 ] && [ -d "''${dependency_dirs[0]}" ] \
        || { echo "${patch.name}: expected one vendored ${patch.crate} git source" >&2; exit 1; }
      patch -p1 --forward --batch -d "''${dependency_dirs[0]}" -i ${depPatchFile}
    '';
  hasEditableEnterQueue = lib.any (
    patch: (patch.name or null) == "editable-enter-queue" && (patch.enabled or false)
  ) patchManifest.patches;
  editableEnterStableSchema = builtins.path {
    path = patchRoot + "/patches/editable-enter-queue-app-server-exports-stable.json.zst";
    name = "editable-enter-queue-app-server-exports-stable.json.zst";
  };
  editableEnterExperimentalSchema = builtins.path {
    path = patchRoot + "/patches/editable-enter-queue-app-server-exports-experimental.json.zst";
    name = "editable-enter-queue-app-server-exports-experimental.json.zst";
  };
  upstream = lib.findFirst (
    patch: patch.enabled or false
  ) (lib.head patchManifest.patches) patchManifest.patches;
  upstreamVersion = lib.removePrefix "rust-v" upstream.upstream_base;
  upstreamSrc = final.fetchFromGitHub {
    owner = "openai";
    repo = "codex";
    rev = upstream.upstream_sha;
    hash = upstream.source_hash;
  };
  # Default Linux Nix sandboxes mount $NIX_BUILD_TOP at /build, keeping Cargo's
  # build-script linker search paths (such as V8's gn_out/obj) identical between
  # Stage 1 and Stage 2; Stage 2 also verifies $NIX_BUILD_TOP against Stage 1's
  # recorded build-top and falls back cleanly on custom or unsandboxed roots.
  # Darwin sandboxes always embed the derivation name and build index in
  # $NIX_BUILD_TOP, so keep Darwin on the single-stage build.
  useTwoStageDeps = final.stdenv.hostPlatform.isLinux;
  # Codex 0.147.0 enabled the sandbox pointer-compression feature for code
  # mode, and 0.164.0 moved to rusty_v8 152.2.0. Pin the matching artifacts
  # published with Codex independently of nixpkgs' bundled version.
  # When a future bump changes the resolved v8 crate, the stale binding
  # file fails compilation loudly; refresh rustyV8Version and the hashes
  # then.  Keep these targets aligned with .github/workflows/release.yml's
  # rusty_v8 staging step.
  rustyV8Version = "152.2.0";
  rustyV8Target = final.stdenv.hostPlatform.rust.rustcTarget;
  rustyV8Artifacts = {
    "aarch64-apple-darwin" = {
      archiveHash = "sha256-/qua4DhL66qZwdAAZURiydQhI9WHGFx4dqru99dv90k=";
      bindingHash = "sha256-udVlLrylFesr9MLuSmVRslZxF7Wqcg9DDSAyYW3X47U=";
    };
    "aarch64-unknown-linux-gnu" = {
      archiveHash = "sha256-EFRGSmIwBs314lriCHcAK/PtuaLC8+ZPRKhxR0KxXoc=";
      bindingHash = "sha256-Pk1f7Nvg+YpgF+adfKglGad/sDLF615M2+zdPi7FGdU=";
    };
    "aarch64-unknown-linux-musl" = {
      archiveHash = "sha256-GmDzaj3Yd4gC5pgGaMTWWjxzBdhaXS3r9GbZqg2q3XU=";
      bindingHash = "sha256-Pk1f7Nvg+YpgF+adfKglGad/sDLF615M2+zdPi7FGdU=";
    };
    "x86_64-apple-darwin" = {
      archiveHash = "sha256-v+Gdm2M7YdmXgOzolpBCf+9LmFxrQZZTbq+UVxFm/CQ=";
      bindingHash = "sha256-udVlLrylFesr9MLuSmVRslZxF7Wqcg9DDSAyYW3X47U=";
    };
    "x86_64-unknown-linux-gnu" = {
      archiveHash = "sha256-s7SQ8qqAntp/ascn+FH7AM6DVb5ygnV3z6rCjHE3280=";
      bindingHash = "sha256-Pk1f7Nvg+YpgF+adfKglGad/sDLF615M2+zdPi7FGdU=";
    };
    "x86_64-unknown-linux-musl" = {
      archiveHash = "sha256-LyZ5dzoSV23GuJsPfXDoGQ5a6opX+PY2Tvr/3RSX0Oc=";
      bindingHash = "sha256-Pk1f7Nvg+YpgF+adfKglGad/sDLF615M2+zdPi7FGdU=";
    };
  };
  rustyV8Artifact = rustyV8Artifacts.${rustyV8Target};
  rustyV8Base = "https://github.com/openai/codex/releases/download/rusty-v8-v${rustyV8Version}";
  rustyV8Archive = final.fetchurl {
    name = "librusty_v8_ptrcomp_sandbox_release_${rustyV8Target}.a.gz";
    url = "${rustyV8Base}/librusty_v8_ptrcomp_sandbox_release_${rustyV8Target}.a.gz";
    hash = rustyV8Artifact.archiveHash;
  };
  rustyV8Binding = final.fetchurl {
    name = "src_binding_ptrcomp_sandbox_release_${rustyV8Target}.rs";
    url = "${rustyV8Base}/src_binding_ptrcomp_sandbox_release_${rustyV8Target}.rs";
    hash = rustyV8Artifact.bindingHash;
  };
  vendoredCargoDeps = codexRustPlatform.fetchCargoVendor {
    pname = "codex";
    version = upstreamVersion;
    src = upstreamSrc;
    sourceRoot = "${upstreamSrc.name}/codex-rs";
    # Vendor from the same patched lockfile that Stage 1 and Stage 2 validate.
    patches = manifestPatches;
    patchFlags = [ "-p2" ];
    hash = upstream.cargo_hash;
  };
  commonPostPatch = ''
    # webrtc-sys asks rustc to link libwebrtc statically by default,
    # but nixpkgs provides libwebrtc as a shared library.
    # use LK_CUSTOM_WEBRTC to point to the packaged library and adjust linking
    # to use the shared library instead.
    # Upstream dropped the webrtc-sys dependency in rust-v0.145.0, so the glob
    # can match nothing; substituteInPlace hard-errors when given no files
    # ("called without any files to operate on"). Guard it so the overlay works
    # whether or not the vendored crate is present.
    for webrtc_build_rs in $cargoDepsCopy/*/webrtc-sys-*/build.rs; do
      [ -e "$webrtc_build_rs" ] || continue
      substituteInPlace "$webrtc_build_rs" \
        --replace-fail "cargo:rustc-link-lib=static=webrtc" "cargo:rustc-link-lib=dylib=webrtc"
    done
    substituteInPlace Cargo.toml \
      --replace-fail 'lto = "thin"' "" \
      --replace-fail 'codegen-units = 4' ""
    ${lib.concatMapStrings applyDependencyPatch dependencyPatches}
    # Clamp vendored source mtimes to epoch+1 in both stages so Stage 2's
    # freshly unpacked vendor copy never looks newer than Stage 1's prebuilt
    # target/ build-script outputs and fingerprints.
    find "$cargoDepsCopy" -exec touch -h -d '@1' {} +
  '';
  baseCodex = prev.codex.override { rustPlatform = codexRustPlatform; };
  codexCargoDeps = baseCodex.overrideAttrs (old: {
    __intentionallyOverridingVersion = true;
    pname = "codex-cargo-deps";
    version = upstreamVersion;
    src = upstreamSrc;
    cargoDeps = vendoredCargoDeps;
    patches = manifestPatches;
    patchFlags = [ "-p2" ];
    cargoBuildFlags = (old.cargoBuildFlags or [ ]) ++ [
      "--package"
      "codex-responses-api-proxy"
      "--package"
      "codex-exec-server-cli"
    ];
    nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [
      final.python3
      final.zstd
    ];
    __structuredAttrs = false;
    doCheck = false;
    doInstallCheck = false;
    dontCargoInstall = true;
    env =
      (old.env or { })
      // lib.optionalAttrs (lib.versionAtLeast upstreamVersion "0.147.0") {
        RUSTY_V8_ARCHIVE = rustyV8Archive;
        RUSTY_V8_SRC_BINDING_PATH = rustyV8Binding;
      };
    postPatch = commonPostPatch;
    preBuild = (old.preBuild or "") + ''
      python3 ${stubWorkspaceScript} stub \
        --workspace . \
        --metadata-out "$NIX_BUILD_TOP/codex-local-packages.json"
    '';
    installPhase = ''
      runHook preInstall
      python3 ${stubWorkspaceScript} clean-target \
        --target-dir target \
        --metadata "$NIX_BUILD_TOP/codex-local-packages.json"
      mkdir -p "$out"
      printf '%s\n' "$NIX_BUILD_TOP" > "$out/build-top"
      # Preserve full nanosecond causal mtimes across .fingerprint/, build/, and deps/.
      tar --format=posix --sort=name -cf - target | zstd -T"$NIX_BUILD_CORES" -3 -o "$out/target.tar.zst"
      runHook postInstall
    '';
    preInstall = "";
    postInstall = "";
    postFixup = "";
  });
in
{
  codex-rust-toolchain = final.rust-bin.stable.latest.default.override {
    extensions = [ "rust-src" ];
  };
  codex-cargo-deps = codexCargoDeps;
  codex-patched = baseCodex.overrideAttrs (
    old:
    let
      packageMetadata = final.writeText "codex-package.json" (
        builtins.toJSON {
          layoutVersion = 1;
          version = upstreamVersion;
          target = final.stdenv.hostPlatform.rust.rustcTarget;
          variant = "codex";
          entrypoint = "bin/codex";
          execServer = "bin/codex-exec-server";
          resourcesDir = "codex-resources";
          pathDir = "codex-path";
        }
      );
    in
    {
      __intentionallyOverridingVersion = true;
      version = "${upstreamVersion}-${patchSuffix}";
      src = upstreamSrc;
      cargoDeps = vendoredCargoDeps;
      # Match release tarballs: the manifest owns patches for this upstream pin.
      patches = patchPaths;
      patchFlags = [ "-p2" ];
      cargoBuildFlags = (old.cargoBuildFlags or [ ]) ++ [
        "--package"
        "codex-responses-api-proxy"
        "--package"
        "codex-exec-server-cli"
      ];
      nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [
        final.python3
        final.zstd
      ];
      preVersionCheck = ''
        version=${upstreamVersion}
      '';
      postFixup = "";
      versionCheckKeepEnvironment = (old.versionCheckKeepEnvironment or [ ]) ++ [
        "CODEX_HOME"
        "TMPDIR"
      ];

      __structuredAttrs = false;
      env =
        (old.env or { })
        // lib.optionalAttrs (lib.versionAtLeast upstreamVersion "0.147.0") {
          RUSTY_V8_ARCHIVE = rustyV8Archive;
          RUSTY_V8_SRC_BINDING_PATH = rustyV8Binding;
        };
      postPatch = commonPostPatch + ''
        ${lib.optionalString hasEditableEnterQueue ''
          # Nix's patch hook cannot consume git binary diffs. Install the
          # generated app-server export payloads alongside the text patch.
          install -Dm644 ${editableEnterStableSchema} \
            app-server-protocol/schema/precomputed/app-server-exports-stable.json.zst
          install -Dm644 ${editableEnterExperimentalSchema} \
            app-server-protocol/schema/precomputed/app-server-exports-experimental.json.zst
        ''}
      '';

      preBuild =
        (old.preBuild or "")
        + lib.optionalString useTwoStageDeps ''
          stage1_build_top="$(tr -d '\n' < ${codexCargoDeps}/build-top)"
          if [ "$stage1_build_top" = "$NIX_BUILD_TOP" ]; then
            echo "Restoring prebuilt third-party Cargo artifacts from ${codexCargoDeps} (build root $NIX_BUILD_TOP)"
            zstd -dc ${codexCargoDeps}/target.tar.zst | tar -xf - --no-same-owner
          else
            echo "Skipping prebuilt Cargo artifacts: Stage 1 built under $stage1_build_top, Stage 2 under $NIX_BUILD_TOP" >&2
          fi
        '';

      preInstall = (old.preInstall or "") + ''
        # Completion generation and version checks create temporary PATH aliases.
        # Release builds require CODEX_HOME outside TMPDIR, so use sibling dirs.
        export CODEX_HOME="$NIX_BUILD_TOP/codex-install-home"
        export TMPDIR="$NIX_BUILD_TOP/codex-install-tmp"
        mkdir -p "$CODEX_HOME" "$TMPDIR"
      '';

      postInstall = (old.postInstall or "") + ''
        install -m644 ${packageMetadata} "$out/codex-package.json"
        mkdir -p "$out/codex-resources" "$out/codex-path"
        install -m755 ${lib.getExe final.ripgrep} "$out/codex-path/rg"
        ${lib.optionalString final.stdenv.hostPlatform.isLinux ''
          install -m755 ${lib.getExe final.bubblewrap} "$out/codex-resources/bwrap"
        ''}
        for binary in codex codex-responses-api-proxy codex-code-mode-host codex-exec-server; do
          test -x "$out/bin/$binary"
        done
      '';

      passthru = (old.passthru or { }) // {
        cargoArtifacts = codexCargoDeps;
        patchManifest = patchManifest;
        patchNames = map (patch: patch.name) enabledPatches;
        dependencyPatchNames = map (patch: patch.name) dependencyPatches;
      };
    }
  );
}
