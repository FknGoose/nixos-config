{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
{
  security.pam.services.swaylock = { };

  # The battery guard runs as a systemd user service, outside the logind
  # session, so polkit would otherwise require a password it cannot ask for.
  security.polkit = {
    enable = true;
    extraConfig = ''
      polkit.addRule(function(action, subject) {
        if ((action.id == "org.freedesktop.login1.power-off" ||
             action.id == "org.freedesktop.login1.power-off-multiple-sessions") &&
            subject.isInGroup("wheel")) {
          return polkit.Result.YES;
        }
      });
    '';
  };

  fonts = {
    packages = with pkgs; [
      inter
      nerd-fonts.jetbrains-mono
      noto-fonts-color-emoji
      noto-fonts
      corefonts
    ];
  };

  services = {
    printing.enable = true;
    elephant.enable = true;
    greetd = {
      enable = true;
      settings = {
        default_session = {
          command = lib.concatStringsSep " " [
            "${pkgs.tuigreet}/bin/tuigreet"
            "--time"
            "--time-format '%H:%M | %A, %d.%m.%y'"
            "--greeting 'Access restricted to authorised personnel only'"
            "--remember"
            "--remember-session"
            "--sessions ${config.services.displayManager.sessionData.desktops}/share/wayland-sessions"
            "--cmd niri-session"
          ];
          user = "greeter";
        };
      };
    };
  };
  programs = {
    gpu-screen-recorder.enable = true;
    niri.enable = true;
    steam.enable = true;
  };
  xdg.portal.extraPortals = [ pkgs.xdg-desktop-portal-termfilechooser ];
  systemd.user.services.xdg-document-portal.wantedBy = [ "default.target" ];
}
