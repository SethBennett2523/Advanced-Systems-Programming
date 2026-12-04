{
  description = "fibrewatch: a cooperative fiber runtime and uptime monitor in Zig (ASP Task B)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    # Nightly Zig builds. csctcloud runs 0.18.0-dev.738+ae9a8acc7; `master` here
    # is pinned by flake.lock, so bump it with `nix flake update zig` and
    # check `zig version` stays close to csctcloud's.
    zig.url = "github:mitchellh/zig-overlay";
    zig.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs = { self, nixpkgs, zig }:
    let
      # ct_lib/context.s is x86-64 System V assembly, so x86_64-linux only.
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      zigPkg = zig.packages.${system}.master;

      mkFibrewatch = { sdbus ? false }: pkgs.stdenvNoCC.mkDerivation {
        pname = "fibrewatch" + pkgs.lib.optionalString sdbus "-sdbus";
        version = "0.1.0";
        src = self;

        nativeBuildInputs = [ zigPkg ] ++ pkgs.lib.optionals sdbus [ pkgs.pkg-config ];
        buildInputs = pkgs.lib.optionals sdbus [ pkgs.systemd.dev ];

        dontConfigure = true;
        dontInstall = true;
        doCheck = true;

        buildPhase = ''
          runHook preBuild
          export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global-cache"
          zig build -Doptimize=ReleaseSafe -Dsdbus=${pkgs.lib.boolToString sdbus} --prefix "$out"
          runHook postBuild
        '';

        checkPhase = ''
          runHook preCheck
          zig build test -Dsdbus=${pkgs.lib.boolToString sdbus}
          runHook postCheck
        '';

        meta.mainProgram = "uptime";
      };
    in
    {
      packages.${system} = {
        default = mkFibrewatch { };
        sdbus = mkFibrewatch { sdbus = true; };
      };

      apps.${system}.default = {
        type = "app";
        program = "${self.packages.${system}.default}/bin/uptime";
      };

      devShells.${system}.default = pkgs.mkShell {
        packages = [
          zigPkg
          pkgs.gdb          # step through context switches: `layout regs`
          pkgs.pkg-config
          pkgs.systemd.dev  # only needed for -Dsdbus=true
          pkgs.gnumake      # Makefile fallback
        ];
        shellHook = ''
          echo "zig $(zig version)  |  zig build test  |  zig build run -- --once"
        '';
      };

      formatter.${system} = pkgs.nixfmt-rfc-style;
    };
}
