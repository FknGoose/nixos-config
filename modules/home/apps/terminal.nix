{ config, lib, pkgs, inputs, ... }:
let

  yazi-chooser = pkgs.writeShellScriptBin "yazi-chooser" ''
    set -e

    multiple="$1"
    directory="$2"
    save="$3"
    path="$4"
    out="$5"

    cmd="${pkgs.yazi}/bin/yazi"
    termcmd="${pkgs.kitty}/bin/kitty --class=yazi-filechooser -e"

    if [ "$save" = "1" ]; then
      exec $termcmd $cmd "$path" --chooser-file="$out"
    elif [ "$directory" = "1" ]; then
      exec $termcmd $cmd "$path" --chooser-file="$out" --cwd-file="$out"
    else
      exec $termcmd $cmd "$path" --chooser-file="$out"
    fi
  '';

  mcp-nixos = inputs.mcp-nixos.packages.${pkgs.stdenv.hostPlatform.system}.default;

in
{
  home = {
    packages = [
      yazi-chooser
      pkgs.brightnessctl
      pkgs.btop
      pkgs.psmisc
    ];
    sessionVariables = {
      EDITOR = "nvim";
      VISUAL = "nvim";
      SUDO_EDITOR = "nvim";
      TERMINAL = "kitty";
    };
  };
  programs = {
    zsh = {
      enable = true;
      autocd = true;
      autosuggestion.enable = true;
      syntaxHighlighting.enable = true;
      history = {
        size = 50000;
        share = true;
      };
      initContent = ''
    zstyle ':completion:*' menu select
    PROMPT='[%n@%m:%F{blue}%~%f]
%(?.%F{green}.%F{red})%(#.#.$)%f '
      '';
    };
    kitty = {
      enable = true;
      settings = {
        tab_bar_style = "hidden";
        hide_window_decorations = "yes";
        window_padding_width = 4;
        enable_audio_bell = false;
        confirm_os_window_close = 0;
      };
      keybindings = {
        "ctrl+shift+enter" = "no_op";
        "ctrl+shift+t" = "no_op";
        "ctrl+shift+w" = "no_op";
        "ctrl+shift+n" = "no_op";
        "ctrl+shift+]" = "no_op";
        "ctrl+shift+[" = "no_op";
      };
    };

    opencode = {
      enable = true;
      package = inputs.opencode.packages.${pkgs.stdenv.hostPlatform.system}.opencode;
      mutableSettings = false;
      settings = {
        providers.openrouter.settings.apiKey =
          "{file:${config.age.secrets.openrouter-api-key.path}}";
        mcp.servers.nixos = {
          type = "local";
          command = [ "${mcp-nixos}/bin/mcp-nixos" ];
        };
      };
    };

    yazi = {
      enable = true;
      enableZshIntegration = true;
      shellWrapperName = "y";
      settings = {
        mgr = {
          show_hidden = true;
          sort_by = "natural";
          sort_dir_first = true;
        };
      };
      keymap = {
        mgr.prepend_keymap = [
          {
            on = [ "р" ];
            run = "leave";
            desc = "Left (h)";
          }
          {
            on = [ "о" ];
            run = "arrow 1";
            desc = "Down (j)";
          }
          {
            on = [ "л" ];
            run = "arrow -1";
            desc = "Up (k)";
          }
          {
            on = [ "д" ];
            run = "enter";
            desc = "Right (l)";
          }
        ];
      };
    };
  };

  age.secrets.openrouter-api-key = {
    file = ../../../secrets/openrouter-api-key.age;
    mode = "600";
    path = "${config.home.homeDirectory}/.local/share/agenix/openrouter-api-key";
  };
}
