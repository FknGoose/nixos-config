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
  vmRunner = self.nixosConfigurations.opencode-vm.config.microvm.declaredRunner;

  # Host-side egress proxy. The VM never sees the real OpenRouter key: it
  # authenticates with a per-session token, and this proxy replaces the
  # Authorization header with the real key before forwarding to openrouter.ai.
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
      http-request set-var(txn.expected) env(OPENROUTER_PROXY_AUTH)
      http-request deny unless { req.hdr(Authorization) -m found } { req.hdr(Authorization),strcmp(txn.expected) eq 0 }
      http-request set-var(txn.key) env(OPENROUTER_API_KEY)
      http-request set-header Authorization "Bearer %[var(txn.key)]"
      http-request set-header Host openrouter.ai
      default_backend openrouter

    backend openrouter
      server openrouter openrouter.ai:443 ssl verify required ca-file ${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
  '';

  # Create a per-session secret if it does not exist yet. Both the server
  # password and the proxy token are kept for the whole session so a running
  # TUI can reconnect after a VM restart.
  ensureSecret = pkgs.writeShellApplication {
    name = "opencode-ensure-secret";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      set -euo pipefail
      target="$1"
      if [ ! -s "$target" ]; then
        umask 077
        head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$target"
      fi
      chmod 600 "$target"
    '';
  };

  opencodeUi = pkgs.writeShellApplication {
    name = "opencode-ui";
    runtimeInputs = [
      pkgs.systemd
      pkgs.curl
      pkgs.coreutils
    ];
    text = ''
      set -euo pipefail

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

      runtime_dir="''${XDG_RUNTIME_DIR:-/run/user/1000}"
      password="$(${pkgs.coreutils}/bin/cat "$runtime_dir/opencode-vm-password")"
      export OPENCODE_PASSWORD="$password"
      ${lib.escapeShellArg "${opencodePackage}/bin/opencode"} \
        --server "http://127.0.0.1:${toString port}" "$@"

      echo "opencode-vm is still running; stop it with: systemctl --user stop opencode-vm"
    '';
  };

  # nixpkgs installs mergerfs's own mergerfs-fusermount helper in $out/bin,
  # but it cannot be setuid there and mergerfs tries it first. The vendored
  # libfuse tries FUSERMOUNT_PROG's own binary first and then the same name on
  # PATH; renaming it to fusermount3 makes both $out paths miss and fall
  # through to the setuid /run/wrappers/bin/fusermount3. Note this rebuilds
  # mergerfs locally: overrideAttrs defeats the binary cache.
  mergerfsRo = pkgs.mergerfs.overrideAttrs (old: {
    postPatch = (old.postPatch or "") + ''
      substituteInPlace vendored/libfuse/lib/mount_generic.h \
        --replace-fail '#define FUSERMOUNT_PROG "fusermount"' '#define FUSERMOUNT_PROG "fusermount3"'
    '';
  });

  # Foreground mergerfs over a directory of symlinks. New repositories are
  # added by creating a symlink, so the mount tree never changes and virtiofsd
  # does not need a restart. Running in the foreground lets systemd own the
  # process: on stop the mount is released only after virtiofsd closed it.
  #
  # mergerfs rather than bindfs: virtiofsd deduplicates inodes by (st_ino,
  # st_dev) and an O_PATH fd on a FUSE mount does not pin the source inode.
  # bindfs passes the source inode numbers through, so when a file is replaced
  # on the host and its inode number is reused, virtiofsd maps the new path to
  # the stale entry and serves the contents of the old file. mergerfs computes
  # inodes from the path (inodecalc=path-hash), so a given path always has the
  # same identity and no other path can collide with it.
  roMount = pkgs.writeShellApplication {
    name = "opencode-ro-mount";
    runtimeInputs = [
      mergerfsRo
      pkgs.coreutils
    ];
    text = ''
      set -euo pipefail
      # The setuid fusermount3 wrapper lives in /run/wrappers/bin.
      PATH="/run/wrappers/bin:$PATH"
      links=${lib.escapeShellArg "${home}/Opencode/links"}
      view=${lib.escapeShellArg "${home}/Opencode/ro"}
      mkdir -p "$links"
      # A previous crash can leave a disconnected FUSE mount behind, and
      # mountpoint(1) reports false for an ENOTCONN mount, so try the unmount
      # unconditionally.
      fusermount3 -u "$view" 2>/dev/null || fusermount3 -uz "$view" 2>/dev/null || true
      mkdir -p "$view"
      # follow-symlinks=directory resolves the top-level repo links while
      # keeping file symlinks inside repositories as symlinks.
      exec mergerfs -f \
        -o ro,no-allow-other,follow-symlinks=directory,inodecalc=path-hash \
        "$links" "$view"
    '';
  };

  # The mount unit's ExecStartPost waits for the mount to actually appear, so
  # that After= on it means "mounted", not just "mergerfs was exec'd".
  waitView = pkgs.writeShellApplication {
    name = "opencode-ro-wait-view";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.util-linux
    ];
    text = ''
      set -euo pipefail
      view=${lib.escapeShellArg "${home}/Opencode/ro"}
      for ((i = 0; i < 100; i++)); do
        if [ -e "$view/.mergerfs" ] && mountpoint -q "$view"; then
          exit 0
        fi
        sleep 0.1
      done
      echo "opencode-ro: read-only view is not mounted: $view" >&2
      exit 1
    '';
  };

  # Wait for virtiofsd's socket before starting qemu, then make sure the
  # session credentials exist. The password is deliberately created only once
  # per user session: the host TUI keeps using it when the VM is restarted.
  vmPrep = pkgs.writeShellApplication {
    name = "opencode-vm-prep";
    runtimeInputs = [
      pkgs.coreutils
      ensureSecret
    ];
    text = ''
      set -euo pipefail
      runtime_dir="''${XDG_RUNTIME_DIR:-/run/user/1000}"
      mkdir -p ${home}/Opencode/handoff ${home}/Opencode/vm-state
      rm -f "$runtime_dir/opencode-vm.sock"

      sock="$runtime_dir/opencode-vm-ro.sock"
      for _ in $(seq 1 100); do
        if [ -S "$sock" ]; then break; fi
        sleep 0.1
      done
      if [ ! -S "$sock" ]; then
        echo "opencode-vm: virtiofsd socket not ready: $sock" >&2
        exit 1
      fi

      # The VM images are sparse but the root and store images grow with use.
      # Refuse to start when the host cannot hold a reasonable amount of new
      # data instead of failing later inside the guest.
      avail="$(df -m --output=avail ${home}/Opencode/vm-state | tail -n 1 | tr -d ' ')"
      if [ "$avail" -lt 10240 ]; then
        echo "opencode-vm: only ''${avail} MiB free in ${home}/Opencode/vm-state, need at least 10240 MiB" >&2
        exit 1
      fi

      opencode-ensure-secret "$runtime_dir/opencode-vm-password"
    '';
  };

  # Register a host repository in the read-only view. It is a symlink into
  # the mergerfs source, so it appears in the VM immediately.
  opencodeRo = pkgs.writeShellApplication {
    name = "opencode-ro";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.git
    ];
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
  home.packages = [
    opencodeUi
    opencodeRo
  ];

  programs.zsh.shellAliases.opencode = "opencode-ui";

  systemd.user.services.opencode-vm = {
    Unit = {
      Description = "OpenCode microVM";
      BindsTo = [
        "opencode-ro-mount.service"
        "opencode-vm-virtiofsd.service"
      ];
      Requires = [ "openrouter-proxy.service" ];
      After = [
        "opencode-ro-mount.service"
        "opencode-vm-virtiofsd.service"
        "openrouter-proxy.service"
      ];
    };
    Service = {
      ExecStartPre = "${vmPrep}/bin/opencode-vm-prep";
      ExecStart = "${vmRunner}/bin/microvm-run";
      ExecStopPost = "${pkgs.coreutils}/bin/rm -f %t/opencode-vm.sock";
      # BindsTo stops this unit when virtiofsd exits, which would cancel an
      # auto-restart anyway. Fail fast and let the user restart the chain.
      Restart = "no";
      KillMode = "control-group";
    };
  };

  # The mergerfs view lives in its own unit so its lifecycle is ordered
  # relative to virtiofsd: on stop virtiofsd releases the view first, then the
  # view unmounts cleanly. mergerfs runs in the foreground so systemd tracks
  # it.
  systemd.user.services.opencode-ro-mount = {
    Unit = {
      Description = "mergerfs read-only view of host repositories for the opencode VM";
      PartOf = [ "opencode-vm.service" ];
      Before = [ "opencode-vm-virtiofsd.service" ];
    };
    Service = {
      ExecStart = "${roMount}/bin/opencode-ro-mount";
      ExecStartPost = "${waitView}/bin/opencode-ro-wait-view";
      ExecStopPost = "-/run/wrappers/bin/fusermount3 -u ${home}/Opencode/ro";
      Restart = "no";
      TimeoutStopSec = 10;
    };
  };

  # virtiofsd serves the mergerfs view to the VM. It must start after the
  # mount exists: virtiofsd clones the mount tree at startup and never sees
  # mounts added later. It is not restarted automatically: a fresh virtiofsd
  # cannot reconnect to the running QEMU, so the VM is stopped instead.
  systemd.user.services.opencode-vm-virtiofsd = {
    Unit = {
      Description = "virtiofsd for the opencode read-only repository view";
      BindsTo = [ "opencode-ro-mount.service" ];
      After = [ "opencode-ro-mount.service" ];
      PartOf = [ "opencode-vm.service" ];
      Before = [ "opencode-vm.service" ];
    };
    Service = {
      ExecStartPre = [ "${pkgs.coreutils}/bin/rm -f %t/opencode-vm-ro.sock" ];
      ExecStart = "${pkgs.virtiofsd}/bin/virtiofsd --socket-path=%t/opencode-vm-ro.sock --shared-dir=${home}/Opencode/ro --cache=auto --sandbox=namespace --inode-file-handles=never --readonly";
      ExecStopPost = "${pkgs.coreutils}/bin/rm -f %t/opencode-vm-ro.sock";
      Restart = "no";
    };
  };

  systemd.user.services.openrouter-proxy = {
    Unit = {
      Description = "OpenRouter egress proxy for the opencode VM";
      After = [ "agenix.service" ];
      PartOf = [ "opencode-vm.service" ];
    };
    Service = {
      ExecStartPre = "${ensureSecret}/bin/opencode-ensure-secret %t/opencode-proxy-token";
      ExecStart = "${pkgs.writeShellScript "openrouter-proxy" ''
        set -euo pipefail
        key="$(${pkgs.coreutils}/bin/cat ${lib.escapeShellArg config.age.secrets.openrouter-api-key.path})"
        if [ -z "$key" ]; then
          echo "openrouter-proxy: empty OpenRouter API key" >&2
          exit 1
        fi
        runtime_dir="''${XDG_RUNTIME_DIR:-/run/user/1000}"
        token="$(${pkgs.coreutils}/bin/cat "$runtime_dir/opencode-proxy-token")"
        if [ -z "$token" ]; then
          echo "openrouter-proxy: empty proxy token" >&2
          exit 1
        fi
        export OPENROUTER_API_KEY="$key"
        export OPENROUTER_PROXY_AUTH="Bearer $token"
        exec ${pkgs.haproxy}/bin/haproxy -db -f ${proxyConfig}
      ''}";
      Restart = "always";
      RestartSec = 2;
    };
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
