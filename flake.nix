{
  description = "Paperi — a single-file text editor";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs = { self, nixpkgs }:
    let
      forAllSystems = nixpkgs.lib.genAttrs [ "x86_64-linux" "aarch64-linux" ];
    in {
      packages = forAllSystems (system:
        let pkgs = nixpkgs.legacyPackages.${system};
        in {
          default = pkgs.stdenv.mkDerivation {
            pname = "paperi";
            version = "0.1.0-dev";
            src = pkgs.lib.fileset.toSource {
              root = ./.;
              fileset = pkgs.lib.fileset.unions [ ./build.zig ./build.zig.zon ./src ];
            };

            nativeBuildInputs = [ pkgs.zig_0_17 pkgs.pkg-config pkgs.wrapGAppsHook4 ];
            buildInputs = [ pkgs.utf8proc pkgs.gtk4 pkgs.pango pkgs.cairo pkgs.cmark-gfm ];

            # The Zig setup hook sets the global cache and runs build, test and install.
            postConfigure = ''
              export ZIG_LOCAL_CACHE_DIR="$NIX_BUILD_TOP/.zig-local-cache"
            '';
            doCheck = true;
            zigCheckFlags = [ "--seed=1845" "--summary" "all" ];
            preCheck = ''
              export XDG_CACHE_HOME="$NIX_BUILD_TOP/.cache"
              mkdir -p "$XDG_CACHE_HOME"
              export FONTCONFIG_FILE=${pkgs.makeFontsConf { fontDirectories = [ pkgs.dejavu_fonts ]; }}
            '';

            doInstallCheck = true;
            installCheckPhase = ''
              runHook preInstallCheck
              "$out/bin/paperi" --version
              "$out/bin/paperi" --help
              status=0
              "$out/bin/paperi" first.md second.md 2>/dev/null || status=$?
              [[ "$status" == 2 ]]
              runHook postInstallCheck
            '';
            meta.mainProgram = "paperi";
          };
        });

      checks = forAllSystems (system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          paperi = self.packages.${system}.default;
        in {
          inherit paperi;
          desktop = pkgs.runCommand "paperi-desktop-smoke" {
            nativeBuildInputs = [ pkgs.xvfb-run pkgs.xdotool pkgs.dbus ];
            FONTCONFIG_FILE = pkgs.makeFontsConf { fontDirectories = [ pkgs.dejavu_fonts ]; };
            GDK_BACKEND = "x11";
            GSK_RENDERER = "cairo";
            GTK_A11Y = "none";
          } ''
            export HOME="$TMPDIR"
            timeout 30s xvfb-run -a -s '-screen 0 1200x900x24' \
              dbus-run-session --config-file=${pkgs.dbus}/share/dbus-1/session.conf \
              -- bash ${./tests/desktop.sh} ${paperi}/bin/paperi
            touch "$out"
          '';
        });

      devShells = forAllSystems (system:
        let pkgs = nixpkgs.legacyPackages.${system};
        in {
          default = pkgs.mkShell {
            inputsFrom = [ self.packages.${system}.default ];
            packages = [ pkgs.just ];
          };
        });
    };
}
