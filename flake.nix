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
            src = self;

            nativeBuildInputs = [ pkgs.zig_0_17 pkgs.pkg-config ];
            buildInputs = [ pkgs.utf8proc ];

            # The Zig setup hook sets the global cache and runs build, test and install.
            postConfigure = ''
              export ZIG_LOCAL_CACHE_DIR="$NIX_BUILD_TOP/.zig-local-cache"
            '';
            doCheck = true;
            meta.mainProgram = "paperi";
          };
        });

      checks = forAllSystems (system: {
        paperi = self.packages.${system}.default;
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
