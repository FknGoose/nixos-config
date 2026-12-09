{
  config,
  lib,
  pkgs,
  self,
  ...
}:

let

  home = config.home.homeDirectory;
  port = 13421;

  opencodePackage = self.packages.${pkgs.stdenv.hostPlatform.system}.opencode;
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

  # Foreground bindfs over a directory of symlinks. New repositories are added
  # by creating a symlink, so the mount tree never changes and virtiofsd does
  # not need a restart. Running in the foreground lets systemd own the
  # process: on stop the mount is released only after virtiofsd closed it.
  roMount = pkgs.writeShellApplication {
    name = "opencode-ro-mount";
    runtimeInputs = [
      pkgs.bindfs
      pkgs.coreutils
      pkgs.fuse3
      pkgs.util-linux
    ];
    text = ''
      set -euo pipefail
      # The setuid fusermount3 wrapper lives in /run/wrappers/bin and must
      # come before the non-setuid copy from runtimeInputs.
      PATH="/run/wrappers/bin:$PATH"
      links=${lib.escapeShellArg "${home}/Opencode/links"}
      view=${lib.escapeShellArg "${home}/Opencode/ro"}
      mkdir -p "$links" "$view"
      # A previous crash can leave a disconnected FUSE mount behind.
      if mountpoint -q "$view"; then
        fusermount3 -uz "$view" 2>/dev/null || fusermount3 -u "$view" 2>/dev/null || true
      fi
      exec bindfs -f -r --no-allow-other --resolve-symlinks "$links" "$view"
    '';
  };

  # Wait for virtiofsd's socket before starting qemu. The directory set is
  # smaller than before: bindfs creates links/ and ro/, handoff and state are
  # created here.
  vmPrep = pkgs.writeShellScript "opencode-vm-prep" ''
    set -euo pipefail
    runtime_dir="''${XDG_RUNTIME_DIR:-/run/user/1000}"
    ${pkgs.coreutils}/bin/mkdir -p ${home}/Opencode/handoff ${home}/Opencode/vm-state
    sock="$runtime_dir/opencode-vm-ro.sock"
    for _ in $(${pkgs.coreutils}/bin/seq 1 100); do
      if [ -S "$sock" ]; then break; fi
      ${pkgs.coreutils}/bin/sleep 0.1
    done
    if [ ! -S "$sock" ]; then
      echo "opencode-vm: virtiofsd socket not ready: $sock" >&2
      exit 1
    fi
  '';

  # Register a host repository in the read-only view. It is a symlink into
  # the bindfs source, so it appears in the VM immediately.
  opencodeRo = pkgs.writeShellApplication {
    name = "opencode-ro";
    runtimeInputs = [ pkgs.coreutils pkgs.git ];
    text = ''
      set -euo pipefail
      if [ "$(id -u)" -eq 0 ]; then
        echo "opencode-ro: run as your user, not root" >&2
        exit 1
      fi
      repo="$(git -C "''${1:-.}" rev-parse --show-toplevel)"
      name="$(basename "$repo")"
      links=${lib.escapeShellArg "${home}/Opencode/links"}
      mkdir -p "$links"
      if [ -L "$links/$name" ] && [ "$(readlink "$links/$name")" != "$repo" ]; then
        name="$name-$(printf '%s' "$repo" | sha256sum | cut -c1-8)"
      fi
      ln -sfn "$repo" "$links/$name"
      echo "read-only view: ${home}/Opencode/ro/$name"
    '';
  };

in
{
  home.packages = [ opencodeUi opencodeRo ];

  systemd.user.services.opencode-vm = {
    Unit = {
      Description = "OpenCode microVM";
      After = [
        "openrouter-proxy.service"
        "opencode-vm-virtiofsd.service"
      ];
      Wants = [
        "openrouter-proxy.service"
        "opencode-vm-virtiofsd.service"
      ];
    };
    Service = {
      ExecStartPre = "${vmPrep}";
      ExecStart = "${vmPackage}/bin/opencode-vm";
      Restart = "on-failure";
      RestartSec = 2;
      KillMode = "control-group";
    };
  };

  # The bindfs view lives in its own unit so its lifecycle is ordered relative
  # to virtiofsd: on stop virtiofsd releases the view first, then bindfs
  # unmounts cleanly. bindfs runs in the foreground so systemd tracks it.
  systemd.user.services.opencode-ro-mount = {
    Unit = {
      Description = "bindfs read-only view of host repositories for the opencode VM";
      PartOf = [ "opencode-vm.service" ];
      Before = [ "opencode-vm-virtiofsd.service" ];
    };
    Service = {
      ExecStart = "${roMount}/bin/opencode-ro-mount";
      ExecStopPost = "-/run/wrappers/bin/fusermount3 -u ${home}/Opencode/ro";
      Restart = "no";
      TimeoutStopSec = 10;
    };
  };

  # virtiofsd serves the bindfs view to the VM. It must start after the bindfs
  # mount exists: virtiofsd clones the mount tree at startup and never sees
  # mounts added later.
  systemd.user.services.opencode-vm-virtiofsd = {
    Unit = {
      Description = "virtiofsd for the opencode read-only repository view";
      Requires = [ "opencode-ro-mount.service" ];
      After = [ "opencode-ro-mount.service" ];
      PartOf = [ "opencode-vm.service" ];
      Before = [ "opencode-vm.service" ];
    };
    Service = {
      ExecStartPre = [ "${pkgs.coreutils}/bin/rm -f %t/opencode-vm-ro.sock" ];
      ExecStart = "${pkgs.virtiofsd}/bin/virtiofsd --socket-path=%t/opencode-vm-ro.sock --shared-dir=${home}/Opencode/ro --cache=auto --sandbox=namespace --inode-file-handles=never --readonly";
      ExecStopPost = "${pkgs.coreutils}/bin/rm -f %t/opencode-vm-ro.sock";
      Restart = "always";
      RestartSec = 2;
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
