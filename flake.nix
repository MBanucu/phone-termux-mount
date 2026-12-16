{
  description = "Mount an adb-connected Android phone's Termux home on NixOS, over sshfs";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      # The release number is written once, in ./version; a check below keeps it
      # from drifting away from the section CHANGELOG.md announces.
      version = builtins.replaceStrings [ "\n" ] [ "" ] (builtins.readFile ./version);
    in
    {
      inherit version;

      nixosModules.default = ./module.nix;
      nixosModules.phone-termux-mount = ./module.nix;

      # The pre-mount helper on its own, for running by hand:
      #   nix run .#phone-termux-link
      # Override with PHONE_PORT / PHONE_HOST / PHONE_USER / PHONE_KEY.
      packages = forAllSystems (pkgs: {
        phone-termux-link = import ./lib/resolve.nix { inherit pkgs version; };
        phone-termux-resolve = import ./lib/resolve.nix { inherit pkgs version; };
        # The same resolver, named for the job it does by hand: probe every
        # configured route and print why none of them answered.
        phone-termux-probe = import ./lib/resolve.nix { inherit pkgs version; };
        # Establishes the Wi-Fi transport on its own:
        #   PHONE_HOST=10.223.158.226 nix run .#phone-connect
        phone-connect = import ./lib/connect.nix { inherit pkgs; };
        default = self.packages.${pkgs.stdenv.hostPlatform.system}.phone-termux-link;
      });

      apps = forAllSystems (
        pkgs:
        let
          p = self.packages.${pkgs.stdenv.hostPlatform.system};
          # writeShellScript makes the store path a file, and `nix run` looks for
          # $out/bin/<name>: naming the file as the program is what makes these
          # runnable, including the probe the troubleshooting section gives.
          helper = name: {
            type = "app";
            program = "${p.${name}}";
          };
        in
        {
          default = self.apps.${pkgs.stdenv.hostPlatform.system}.phone-connect;
          phone-connect = helper "phone-connect";
          phone-termux-link = helper "phone-termux-link";
          phone-termux-resolve = helper "phone-termux-resolve";
          phone-termux-probe = helper "phone-termux-probe";
        }
      );

      # The self-heal logic, exercised with stubbed commands so it needs no
      # phone, FUSE mount, systemd or root: nix flake check
      checks = forAllSystems (pkgs: {
        self-heal = import ./checks.nix { inherit pkgs; };

        # The changelog is what someone reads at a release, so the number it
        # announces and the one the flake reports have to be the same.
        version = pkgs.runCommand "phone-termux-version-check" { } ''
          grep -qE '^## \[${version}\]' ${./CHANGELOG.md} \
            || {
              echo "CHANGELOG.md announces no '## [${version}]' section" >&2
              exit 1
            }
          touch $out
        '';

        # The module still evaluates, derives the route list from the old
        # options, and gives the unit one pre-start per responsibility.
        module =
          let
            evalWith =
              extra:
              import (pkgs.path + "/nixos/lib/eval-config.nix") {
                system = pkgs.stdenv.hostPlatform.system;
                modules = [
                  ./module.nix
                  {
                    services.phoneTermuxMount = {
                      enable = true;
                      user = "tester";
                      remoteUser = "u0_a1";
                      stateDir = "/run/phone-termux";
                    }
                    // extra;
                  }
                ];
              };
            eval = evalWith {
              routes = [
                "wifi"
                "tether"
                "adb"
              ];
              wifi.hosts = [ "192.0.2.1" ];
            };
            svc = eval.config.systemd.services.phone-termux-mount;
            opts = eval.config.services.phoneTermuxMount;
            resolverOf =
              extra:
              builtins.elemAt (evalWith extra).config.systemd.services.phone-termux-mount.serviceConfig.ExecStartPre 1;
            usbResolver = resolverOf { connection = "usb"; };
            directResolver = resolverOf {
              transport = "direct";
              wifi.hosts = [ "192.0.2.1" ];
            };
            proxyEval = evalWith {
              routes = [
                "wifi"
                "adb"
              ];
              wifi.hosts = [ "192.0.2.1" ];
              sshProxy.enable = true;
            };
            proxySvc = proxyEval.config.systemd.services.phone-termux-ssh-proxy;
            proxyOpts = proxyEval.config.services.phoneTermuxMount;
            proxyResolver = builtins.elemAt proxyEval.config.systemd.services.phone-termux-mount.serviceConfig.ExecStartPre 1;
          in
          pkgs.runCommand "phone-termux-module-check" { } ''
            test "${svc.description}" = "Termux home from the phone (sshfs over wifi/tether/adb)"
            test "${toString (builtins.length svc.serviceConfig.ExecStartPre)}" = "2"
            test "${opts.mountpoint}" = "/home/tester/phone-termux"
            test "${toString opts.adbForwardPort}" = "8022"
            case "${svc.serviceConfig.ExecStart}" in
              *phone-termux-mount*) ;;
              *) echo "unexpected ExecStart: ${svc.serviceConfig.ExecStart}" >&2; exit 1 ;;
            esac
            # The unit and the resolver name the module that produced them, so a
            # stale generation is recognisable instead of looking like a live failure.
            case "${toString svc.serviceConfig.Environment}" in
              *PHONE_TERMUX_MODULE_VERSION=${version}*) ;;
              *) echo "unit does not record the module version: ${toString svc.serviceConfig.Environment}" >&2; exit 1 ;;
            esac
            grep -q 'PHONE_VERSION:-${version}' ${builtins.elemAt svc.serviceConfig.ExecStartPre 1}
            # Reading the generated pre-start forces it to build, which is what
            # evaluates the option plumbing: a nested option passed where a
            # scalar is expected only fails once the script is substituted.
            grep -q '^do_discovery="1"' ${builtins.elemAt svc.serviceConfig.ExecStartPre 1}
            # The deprecated aliases keep their old meaning: usb is the adb
            # forward, direct is the network routes with no forward.
            grep -q 'routes="''${PHONE_ROUTES:-adb}"' ${usbResolver}
            grep -q 'routes="''${PHONE_ROUTES:-wifi tether}"' ${directResolver}
            # With the proxy on, adb moves to its own loopback port and the
            # proxy service owns the stable local endpoint.
            test "${toString proxyOpts.adbForwardPort}" = "8023"
            grep -q 'adb_port="''${PHONE_ADB_PORT:-8023}"' ${proxyResolver}
            case "${proxySvc.serviceConfig.ExecStart}" in
              *phone-termux-ssh-proxy*) ;;
              *) echo "unexpected proxy ExecStart: ${proxySvc.serviceConfig.ExecStart}" >&2; exit 1 ;;
            esac
            grep -q 'TCP-LISTEN:8022,bind=127.0.0.1,reuseaddr,fork' ${proxySvc.serviceConfig.ExecStart}
            touch $out
          '';
      });

      formatter = forAllSystems (pkgs: pkgs.nixfmt);
    };
}
