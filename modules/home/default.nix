{
  config,
  pkgs,
  lib,
  inputs,
  ...
}:
let

  rdp-connect = pkgs.writeShellScriptBin "rdp-connect" ''
        set -e

        export PATH="${pkgs.coreutils}/bin:${pkgs.freerdp}/bin:$PATH"

        RDP_PASS_FILE="${config.age.secrets.rdp-pass.path}"
        LOCAL_SHARE="${config.home.homeDirectory}/Windows"
        RDP_SERVER="192.168.49.2:3389"

        mkdir -p "$LOCAL_SHARE"

        ARGS_FILE=$(mktemp -p /dev/shm rdp-args.XXXXXX)
        chmod 600 "$ARGS_FILE"

        cleanup() {
          rm -f "$ARGS_FILE"
        }
        trap cleanup EXIT INT TERM

        cat << EOF > "$ARGS_FILE"
    /v:$RDP_SERVER
    /u:v_perminov
    /d:BRT
    /p:$(cat "$RDP_PASS_FILE")
    /drive:Windows,$LOCAL_SHARE
    /scale-desktop:125
    +dynamic-resolution
    -grab-keyboard
    +clipboard
    /cert:tofu
    /network:auto
    +auto-reconnect
    +multitransport
    /gfx:AVC444
    /log-level:WARN
    /log-filters:com.freerdp.client.x11:ERROR,com.freerdp.core.rdp:ERROR,com.winpr.sspi.Kerberos:OFF
    EOF

        echo "Connecting directly to $RDP_SERVER..."
        xfreerdp /args-from:file:"$ARGS_FILE"
  '';

in
{
  imports = [
    inputs.agenix.homeManagerModules.default
    ./styling.nix
    ./desktop
    ./apps/terminal.nix
    ./apps/mail.nix
    ./apps/nixvim.nix
    ./apps/opencode
    ./apps/sandboxes.nix
    ./apps/mime.nix
  ];
  home = {
    stateVersion = "25.11";
    username = "fkngoose";
    homeDirectory = "/home/fkngoose";
    sessionVariables.TZ = "Europe/Moscow";
    language = {
      base = "en_US.UTF-8";
      time = "en_IE.UTF-8";
    };
    packages = [
      rdp-connect
      (pkgs.symlinkJoin {
        name = "onlyoffice-desktopeditors-wrapped";
        paths = [ pkgs.onlyoffice-desktopeditors ];
        nativeBuildInputs = [ pkgs.makeBinaryWrapper ];
        postBuild = ''
          wrapProgram $out/bin/onlyoffice-desktopeditors \
            --add-flags "--xdg-desktop-portal=default"
        '';
      })
      pkgs.nixfmt
      pkgs.freerdp
      (pkgs.tauon.overrideAttrs (oldAttrs: {
        makeWrapperArgs = oldAttrs.makeWrapperArgs ++ [
          "--prefix"
          "PYTHONPATH"
          ":"
          "${placeholder "out"}/share/tauon"
        ];

        preFixup = ''
          makeWrapperArgs+=(--set GI_TYPELIB_PATH "$GI_TYPELIB_PATH")
        '';
      })) # NixOS/nixpkgs#577587
    ];
  };

  programs = {
    git = {
      enable = true;
      settings.user = {
        name = "FknGoose";
        email = "busygose@gmail.com";
      };
    };
    ssh = {
      enable = true;
      enableDefaultConfig = false;
      settings = {
        "github.com" = {
          HostName = "github.com";
          User = "git";
          IdentityFile = "${config.home.homeDirectory}/.ssh/id_ed25519";
        };
        "vps" = {
          HostName = "185.185.70.70";
          User = "root";
          IdentityFile = "${config.home.homeDirectory}/.ssh/id_ed25519";
          IdentitiesOnly = true;
          ServerAliveInterval = 60;
          ServerAliveCountMax = 3;
        };
      };
    };
    nh = {
      enable = true;
      flake = "${config.home.homeDirectory}/nixos-config";
      clean = {
        enable = true;
        extraArgs = "--keep-since 4d --keep 3";
      };
    };
    rbw = {
      enable = true;
      settings = {
        email = "busygose@gmail.com";
        pinentry = pkgs.pinentry-gnome3;
      };
    };
    vesktop.enable = true;
  };
  age = {
    identityPaths = [ "${config.home.homeDirectory}/.ssh/id_ed25519" ];
    secrets = {
      rdp-pass = {
        file = ../../secrets/rdp-pass.age;
        mode = "600";
      };
    };
  };
}
