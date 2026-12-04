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

  outputs =
    {
      self,
      nixpkgs,
      zig,
    }:
    let
      # ct_lib/context.s is x86-64 System V assembly, so x86_64-linux only.
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      zigPkg = zig.packages.${system}.master;

      mkFibrewatch =
        {
          sdbus ? false,
        }:
        pkgs.stdenvNoCC.mkDerivation {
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
          pkgs.gdb # step through context switches: `layout regs`
          pkgs.pkg-config
          pkgs.systemd.dev # only needed for -Dsdbus=true
          pkgs.gnumake # Makefile fallback
        ];
        shellHook = ''
          echo "zig $(zig version)  |  zig build test  |  zig build run -- --once"
        '';
      };

      formatter.${system} = pkgs.nixfmt;

      nixosModules.default = import ./nix/module.nix self;
      nixosModules.fibrewatch = self.nixosModules.default;

      checks.${system} = {
        # The unit file and its ExecStart, without starting a VM.
        module-eval =
          let
            eval = nixpkgs.lib.nixosSystem {
              inherit system;
              modules = [
                self.nixosModules.default
                {
                  boot.loader.grub.enable = false;
                  fileSystems."/" = {
                    device = "none";
                    fsType = "tmpfs";
                  };
                  system.stateVersion = "26.05";
                  services.fibrewatch = {
                    enable = true;
                    targets = [
                      "github.com"
                      "systemd:sshd"
                    ];
                    port = 9090;
                    openFirewall = true;
                  };
                }
              ];
            };
            svc = eval.config.systemd.services.fibrewatch;
            ok =
              nixpkgs.lib.hasInfix "--port 9090" svc.serviceConfig.ExecStart
              && svc.serviceConfig.DynamicUser
              && builtins.elem 9090 eval.config.networking.firewall.allowedTCPPorts;
          in
          pkgs.runCommand "fibrewatch-module-eval" { } ''
            ${if ok then "" else "echo 'unexpected unit: ${svc.serviceConfig.ExecStart}'; exit 1"}
            echo ${nixpkgs.lib.escapeShellArg svc.serviceConfig.ExecStart} > $out
          '';

        # A VM running the service: a systemd unit that exists, one that doesn't, and the status
        # page checking itself over HTTP, all read back from /api/status.
        module-vm = pkgs.testers.runNixOSTest {
          name = "fibrewatch";
          nodes.machine = {
            imports = [ self.nixosModules.default ];
            services.fibrewatch = {
              enable = true;
              interval = 2;
              targets = [
                "systemd:dbus"
                "systemd:fibrewatch-does-not-exist"
                "http://127.0.0.1:8080/api/status"
              ];
            };
            environment.systemPackages = [
              pkgs.curl
              pkgs.jq
            ];
          };
          testScript = ''
            machine.wait_for_unit("fibrewatch.service")
            machine.wait_for_open_port(8080)
            status = "curl -sf http://127.0.0.1:8080/api/status | jq -e "
            machine.wait_until_succeeds(status + "'.targets[0].up == true'")
            machine.wait_until_succeeds(status + "'.targets[1].up == false and .targets[1].reason == \"not found\"'")
            machine.wait_until_succeeds(status + "'.targets[2].up == true'")
            machine.succeed("curl -sf http://127.0.0.1:8080/ | grep -q fibrewatch")
            print(machine.succeed("curl -s http://127.0.0.1:8080/api/status | jq -c '.targets[] | {name, up, reason}'"))
            print(machine.succeed("systemd-analyze security fibrewatch.service | tail -1"))
          '';
        };
      };
    };
}
