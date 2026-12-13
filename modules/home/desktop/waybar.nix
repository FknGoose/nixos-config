{ config, lib, pkgs, inputs, ... }:
{
 programs.waybar = {
    enable = true;
    systemd.enable = true;
    style = ''
      #custom-recorder {
        color: #${config.lib.stylix.colors.base08};
      }
      #custom-voice.recording {
        color: #${config.lib.stylix.colors.base08};
      }
      #custom-voice.processing {
        color: #${config.lib.stylix.colors.base0A};
      }
      #custom-voice.preview {
        color: #${config.lib.stylix.colors.base0B};
      }
    '';
    settings = {
      mainBar = {
        layer = "top";
        position = "top";
        height = 16;
        modules-left = [
          "niri/workspaces"
        ];
        modules-center = [
          "clock"
        ];
        modules-right = [
          "niri/language"
          "pulseaudio"
          "battery"
          "custom/recorder"
          "custom/voice"
        ];
        "niri/workspaces" = {
          format = "{index}";
        };
        clock = {
          format = "{:%H:%M | %A, %d.%m.%y}";
          on-click = "gsimplecal";
          tooltip-format = "<big>{:%Y %B}</big>\n<tt><small>{calendar}</small></tt>";
        };
        "niri/language" = {
          format = "{}";
          format-en = "US";
          format-ru = "RU";
        };
        "custom/recorder" = {
          exec = "test -e $XDG_RUNTIME_DIR/recording && printf ' REC'";
          interval = "once";
          signal = 8;
          hide-empty-text = true;
          on-click = "screen-record-toggle";
        };
        "custom/voice" = {
          exec = "voice-input waybar";
          interval = "once";
          signal = 9;
          hide-empty-text = true;
          return-type = "json";
          on-click = "voice-input toggle";
          on-click-right = "voice-input cancel";
        };
        pulseaudio = {
          format = "{icon} {volume}%";
          format-muted = "󰝟 Muted";
          format-icons = {
            default = [
              "󰕿"
              "󰖀"
              "󰕾"
            ];
          };
          on-click = "kitty --class sysmenu -e pulsemixer";
        };

        battery = {
          states = {
            warning = 20;
            critical = 10;
          };
          format = "{icon} {capacity}%";
          format-charging = "󱐥 {capacity}%";
          format-plugged = "󰚥 {capacity}%";
          format-icons = [
            "󰂎"
            "󰁺"
            "󰁻"
            "󰁼"
            "󰁽"
            "󰁾"
            "󰁿"
            "󰂀"
            "󰂁"
            "󰂂"
            "󰁹"
          ];
        };

        tray = {
          icon-size = 16;
          spacing = 10;
        };
      };
    };
  };
}
