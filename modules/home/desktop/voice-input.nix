{ config, lib, pkgs, ... }:

let
  local = import ../../../pkgs { inherit pkgs; };

  # Fuzzel-like theming comes from the same Stylix/fuzzel config instead of
  # being duplicated in the overlay binary.
  overlayCss = pkgs.writeText "voice-overlay.css" ''
    #voice-overlay {
      background-color: #${config.lib.stylix.colors.base00};
      border: ${toString config.programs.fuzzel.settings.border.width}px solid #${config.lib.stylix.colors.base0D};
      border-radius: ${toString config.programs.fuzzel.settings.border.radius}px;
    }
    #voice-overlay label {
      color: #${config.lib.stylix.colors.base0D};
      font-family: "${config.stylix.fonts.monospace.name}";
      font-size: ${toString config.stylix.fonts.sizes.applications}pt;
    }
    #voice-overlay textview,
    #voice-overlay textview text {
      background-color: transparent;
      color: #${config.lib.stylix.colors.base05};
      font-family: "${config.stylix.fonts.monospace.name}";
      font-size: ${toString config.stylix.fonts.sizes.applications}pt;
    }
  '';
in
{
  home.packages = [
    local.voice-input
  ];

  systemd.user.services.voice-input = {
    Unit = {
      Description = "Local voice input daemon (tinyasr + wtype)";
      PartOf = [ "graphical-session.target" ];
      After = [
        "graphical-session.target"
        "pipewire.service"
      ];
    };
    Service = {
      ExecStart = "${lib.getExe local.voice-input} daemon";
      Restart = "on-failure";
      RestartSec = 2;
      Environment = [
        "ALSA_CONFIG_UCM2=/dev/null"
        "VOICE_OVERLAY_CSS=${overlayCss}"
      ];
      # Namespace-based hardening can be rejected by an unprivileged
      # systemd --user with 226/NAMESPACE. If that happens, drop
      # PrivateNetwork and the Protect* lines, keeping NoNewPrivileges and
      # RestrictAddressFamilies.
      NoNewPrivileges = true;
      PrivateNetwork = true;
      RestrictAddressFamilies = [ "AF_UNIX" ];
      # Models (~46 MB), inference buffers and the recording buffer.
      MemoryMax = "512M";
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
    };
    Install.WantedBy = [ "graphical-session.target" ];
  };
}
