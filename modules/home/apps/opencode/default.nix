{
  config,
  lib,
  pkgs,
  inputs,
  self,
  ...
}:

let

  home = config.home.homeDirectory;
  port = 13421;

  opencodePackage = inputs.opencode.packages.${pkgs.stdenv.hostPlatform.system}.opencode;
  vmPackage = self.packages.${pkgs.stdenv.hostPlatform.system}.opencode-vm;

  # Host-side egress proxy. The VM never sees the real OpenRouter key: it
  # connects with a dummy key, and this proxy replaces the Authorization
  # header before forwarding to openrouter.ai.
  proxyConfig = pkgs.writeText "openrouter-proxy.cfg" ''
    global
      log stdout format raw local0
      maxconn 512

    defaults
      log global
      mode http
      option httplog
      timeout connect 10s
      timeout client 1h
      timeout server 1h
      timeout tunnel 1h

    frontend openrouter_proxy
      bind 127.0.0.1:18080
      http-request deny unless { path_beg /api/v1/ }
      http-request deny if !{ method POST } !{ method GET }
      http-request set-var(txn.key) env(OPENROUTER_API_KEY)
      http-request set-header Authorization "Bearer %[var(txn.key)]"
      http-request set-header Host openrouter.ai
      default_backend openrouter

    backend openrouter
      server openrouter openrouter.ai:443 ssl verify required ca-file ${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
  '';

  opencodeUi = pkgs.writeShellApplication {
    name = "opencode-ui";
    runtimeInputs = [
      pkgs.systemd
      pkgs.curl
      pkgs.coreutils
    ];
    text = ''
      set -euo pipefail

      systemctl --user start openrouter-proxy.service
      systemctl --user start opencode-vm.service

      ready=0
      for _ in $(seq 1 120); do
        if curl -sS -m 1 -o /dev/null "http://127.0.0.1:${toString port}/api/info" 2>/dev/null; then
          ready=1
          break
        fi
        sleep 0.5
      done

      if [ "$ready" -ne 1 ]; then
        echo "opencode-ui: VM did not become ready; see: journalctl --user -u opencode-vm" >&2
        exit 1
      fi

      password="$(${pkgs.coreutils}/bin/cat ${lib.escapeShellArg "${home}/.local/state/opencode/vm-password"})"
      export OPENCODE_PASSWORD="$password"
      ${lib.escapeShellArg "${opencodePackage}/bin/opencode"} \
        --server "http://127.0.0.1:${toString port}" "$@"

      echo "opencode-vm is still running; stop it with: systemctl --user stop opencode-vm"
    '';
  };

in
{
  home.packages = [ opencodeUi ];

  systemd.user.services.opencode-vm = {
    Unit = {
      Description = "OpenCode microVM";
      After = [ "openrouter-proxy.service" ];
      Wants = [ "openrouter-proxy.service" ];
    };
    Service = {
      ExecStartPre = "${pkgs.coreutils}/bin/mkdir -p ${lib.escapeShellArg "${home}/Opencode/handoff"} ${lib.escapeShellArg "${home}/Opencode/vm-work"} ${lib.escapeShellArg "${home}/Opencode/vm-state"}";
      ExecStart = "${vmPackage}/bin/opencode-vm";
      Restart = "on-failure";
      RestartSec = 2;
      KillMode = "control-group";
    };
  };

  systemd.user.services.openrouter-proxy = {
    Unit = {
      Description = "OpenRouter egress proxy for the opencode VM";
      After = [ "agenix.service" ];
    };
    Service = {
      ExecStart = "${pkgs.writeShellScript "openrouter-proxy" ''
        set -euo pipefail
        key="$(${pkgs.coreutils}/bin/cat ${lib.escapeShellArg config.age.secrets.openrouter-api-key.path})"
        if [ -z "$key" ]; then
          echo "openrouter-proxy: empty OpenRouter API key" >&2
          exit 1
        fi
        export OPENROUTER_API_KEY="$key"
        exec ${pkgs.haproxy}/bin/haproxy -db -f ${proxyConfig}
      ''}";
      Restart = "always";
      RestartSec = 2;
    };
    Install.WantedBy = [ "default.target" ];
  };

  # The host TUI only talks to the VM server. It must not have a provider
  # key, MCP servers, or permission rules of its own.
  programs.opencode = {
    enable = true;
    package = opencodePackage;
    mutableSettings = false;
    settings = { };
    cli.terminal.copy = "manual";
  };

  age.secrets.openrouter-api-key = {
    file = ../../../../secrets/openrouter-api-key.age;
    mode = "600";
    path = "${home}/.local/share/agenix/openrouter-api-key";
  };
}
