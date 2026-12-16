{
  description = "Versioned content-addressed filesystem in a single SQLite file";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-parts.url = "github:hercules-ci/flake-parts";
    crane.url = "github:ipetkov/crane";
    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # House Rust and Emacs build parts: crane wiring, workspace-member guard,
    # the melpaBuild/ERT/lint harness and the formatter settings live there.
    common.url = "github:nagy/common";
  };

  outputs =
    inputs@{
      flake-parts,
      crane,
      common,
      treefmt-nix,
      ...
    }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      imports = [
        treefmt-nix.flakeModule
        common.flakeModules.treefmt
        common.flakeModules.rust
        common.flakeModules.emacs
      ];
      systems = [ "x86_64-linux" ];

      perSystem =
        {
          pkgs,
          lib,
          config,
          ...
        }:
        let
          craneLib = crane.mkLib pkgs;
          crateInfo = craneLib.crateNameFromCargoToml { cargoToml = ./Cargo.toml; };

          # System libraries the binary links against at build and runtime.
          # fuse3 comes from fuser's `libfuse` default feature; sqlite from
          # rusqlite's libsqlite3-sys. Both are linked to the final binary.
          libInputs = [
            pkgs.fuse3
            pkgs.sqlite
          ];

          # Native tools needed by the bindgen/pkg-config build scripts, plus
          # installShellFiles for the shell-completion install below.
          nativeBuildInputs = [
            pkgs.pkg-config
            pkgs.installShellFiles
          ];

          # Source as seen by cargo: everything tracked by git.
          src = craneLib.cleanCargoSource ./.;

          commonArgs = {
            inherit src nativeBuildInputs;
            buildInputs = libInputs;
          };

          completionInstall = ''
            installShellCompletion --cmd sqlitefs \
              --bash <($out/bin/sqlitefs completions bash) \
              --zsh <($out/bin/sqlitefs completions zsh) \
              --fish <($out/bin/sqlitefs completions fish)
          '';

          # Debug builds (the VM test) need the deps compiled in dev profile.
          cargoArtifactsDebug = craneLib.buildDepsOnly (
            commonArgs
            // {
              env.CARGO_PROFILE = "dev";
            }
          );

          # Debug build: only CARGO_PROFILE flips, so debug_assert!s are
          # exercised in the NixOS VM test while the main package stays release.
          sqlitefsDebug = craneLib.buildPackage (
            commonArgs
            // {
              inherit cargoArtifactsDebug;
              postInstall = completionInstall;
              env.CARGO_PROFILE = "dev";
              meta.description = "sqlitefs debug build (debug_assert!s live, used by the VM test)";
            }
          );

          # Emacs module build: same crate with the `emacs` feature on — the
          # cdylib (libsqlitefs.so) is the loadable dynamic module. The feature
          # adds the `emacs` crate to the dep graph, so this build carries its
          # own cargoArtifacts (a superset of the default set).
          cargoArtifactsEmacs = craneLib.buildDepsOnly (
            commonArgs
            // {
              cargoExtraArgs = "--features emacs";
            }
          );

          sqlitefs-emacs = craneLib.buildPackage (
            commonArgs
            // {
              inherit cargoArtifactsEmacs;
              pname = "sqlitefs-emacs";
              version = crateInfo.version;
              cargoExtraArgs = "--features emacs";
              meta = {
                description = "Emacs dynamic module exposing the sqlitefs library";
                platforms = lib.platforms.linux;
              };
            }
          );

          # The VM test needs a debug build of the *installed* binary.
          # runTest's `meta` submodule has no `description` option, so the
          # description is overlaid onto the test derivation here instead.
          vmTestRaw = import ./test/default.nix {
            inherit pkgs lib;
            sqlitefs = sqlitefsDebug;
          };
          vmTest = vmTestRaw // {
            meta = (vmTestRaw.meta or { }) // {
              description = "sqlitefs NixOS VM test (FUSE mount, snapshots, CLI interop)";
            };
          };
        in
        {
          nagy.rust = {
            enable = true;
            src = ./.;
            inherit craneLib;
            inherit nativeBuildInputs;
            buildInputs = libInputs;
            postInstall = completionInstall;
            # fuser's build.sh shells out to `pkg-config` for fuse3 and needs the
            # `fuse3.pc` on PKG_CONFIG_PATH. The devShell must expose both, else
            # `cargo build`/`cargo doc` fail with "pkg-config command could not be found".
            env.PKG_CONFIG_PATH = "${lib.makeSearchPath "lib/pkgconfig" libInputs}";
            devShell.extraPackages = [
              pkgs.emacs
              pkgs.pkg-config
              pkgs.installShellFiles
              pkgs.rustfmt
              pkgs.clippy
            ];
          };

          # The elisp package and its dynamic module in one MELPA package.
          # melpaBuild runs package-build, byte-compiles through elpa2nix with
          # warnings as errors and generates the autoloads from the
          # ;;;###autoload cookies. The module is a separate cargo build, so
          # postPatch pins its store path in `sqlitefs-module-path`.
          nagy.emacs = {
            enable = true;
            src = ./emacs;
            name = "sqlitefs";
            attributeName = "emacs-sqlitefs";
            tests.dir = ./test;
            checkInputs = [
              config.packages.sqlitefs
              pkgs.writableTmpDirAsHomeHook
            ];
            postPatch = ''
              substituteInPlace sqlitefs.el \
                --replace-fail '(defcustom sqlitefs-module-path nil' \
                  '(defcustom sqlitefs-module-path "${sqlitefs-emacs}/lib/libsqlitefs.so"'
            '';
            meta.longDescription = ''
              Read-only browsing of sqlitefs repositories from Emacs.  A
              Dired-like tree browser, read-only file buffers and a ref list,
              backed by a dynamic module that needs no FUSE mount.
            '';
          };

          packages.sqlitefs-emacs = sqlitefs-emacs;
          packages.default = config.packages.sqlitefs;

          checks.sqlitefs = vmTest;

          devShells.default = config.devShells.rust;
        };
    };
}
