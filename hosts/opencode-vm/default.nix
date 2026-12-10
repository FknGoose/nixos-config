{ config, lib, pkgs, inputs, self, ... }:

let
  system = pkgs.stdenv.hostPlatform.system;
  opencodePackage = self.packages.${system}.opencode;
  mcp-nixos = inputs.mcp-nixos.packages.${system}.default;
  port = 13421;

  opencodeConfig = {
    # Describes the VM to the agent. Appended after the built-in system
    # prompt, so it does not replace any of OpenCode's own guidance.
    instructions = [ "/etc/opencode/AGENTS.md" ];
    # Skills live in the store and are linked into /etc read-only. Each
    # subdirectory with a SKILL.md becomes one skill, named after it.
    skills = [ "/etc/opencode/skills" ];
    # The real key lives only in the host-side proxy. The VM authenticates to
    # the proxy with a per-session token; the proxy replaces the Authorization
    # header before calling OpenRouter.
    providers.openrouter.settings = {
      apiKey = "{env:OPENROUTER_PROXY_TOKEN}";
      baseURL = "http://10.0.2.2:18080/api/v1";
    };
    # The VM is the security boundary. Inside it the agent may use any tool.
    permissions = [
      {
        action = "*";
        resource = "*";
        effect = "allow";
      }
    ];
    mcp.servers.nixos = {
      type = "local";
      command = [ "${mcp-nixos}/bin/mcp-nixos" ];
      protocol = "legacy";
    };
  };
in
{
  system.stateVersion = "25.11";
  nixpkgs.hostPlatform = "x86_64-linux";
  nixpkgs.config.allowUnfree = true;
  networking.hostName = "opencode-vm";

  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    # Required by microvm's writable-store overlay.
    auto-optimise-store = false;
  };

  microvm = {
    hypervisor = "qemu";
    mem = 4096;
    vcpu = 4;
    socket = "/run/user/1000/opencode-vm.sock";

    interfaces = [
      {
        type = "user";
        id = "net0";
        mac = "02:00:00:00:00:01";
      }
    ];

    forwardPorts = [
      {
        from = "host";
        host.address = "127.0.0.1";
        host.port = port;
        guest.port = port;
      }
    ];

    # The host exposes repositories read-only through a single mergerfs view,
    # exported here with virtiofs. Repos are added on the host by symlink, so
    # this share is static and the VM does not need a restart.
    shares = [
      {
        tag = "ro";
        source = "/home/fkngoose/Opencode/ro";
        mountPoint = "/home/fkngoose/Opencode/ro";
        proto = "virtiofs";
        readOnly = true;
        socket = "/run/user/1000/opencode-vm-ro.sock";
      }
      # Persistent hand-off folder: session artifacts live here, one
      # directory per OpenCode session.
      {
        tag = "handoff";
        source = "/home/fkngoose/Opencode/handoff";
        mountPoint = "/home/fkngoose/Opencode/handoff";
        proto = "9p";
        readOnly = false;
      }
    ];

    writableStoreOverlay = "/nix/.rw-store";

    # Sessions and tool output survive VM restarts. The image lives on the
    # host and is attached as a normal ext4 block device, so SQLite/WAL works.
    volumes = [
      {
        image = "/home/fkngoose/Opencode/vm-state/opencode-data.img";
        mountPoint = "/home/fkngoose/.local/share/opencode";
        size = 2048;
        fsType = "ext4";
        autoCreate = true;
      }
    ];

    # The per-session credentials are read by the host at VM launch time and
    # handed to systemd via fw_cfg, so they never end up in the Nix store.
    extraArgsScript = toString (pkgs.writeShellScript "opencode-vm-credentials" ''
      set -euo pipefail
      runtime_dir="''${XDG_RUNTIME_DIR:-/run/user/1000}"
      printf '%s\n' \
        "-fw_cfg name=opt/io.systemd.credentials/OPENCODE_SERVER_PASSWORD,file=$runtime_dir/opencode-vm-password" \
        "-fw_cfg name=opt/io.systemd.credentials/OPENROUTER_PROXY_TOKEN,file=$runtime_dir/opencode-proxy-token"
    '');
  };

  # microvm.nix mounts virtiofs shares without the ro flag. virtiofsd already
  # runs with --readonly, but mounting the share read-only as well keeps the
  # guest from even attempting writes and makes `mount` show the truth.
  fileSystems."/home/fkngoose/Opencode/ro".options = lib.mkAfter [ "ro" ];

  fileSystems."/nix/.rw-store" = {
    device = "tmpfs";
    fsType = "tmpfs";
    options = [
      "size=4096M"
      "mode=0755"
    ];
    neededForBoot = true;
  };

  networking = {
    useDHCP = true;
    enableIPv6 = false;
    firewall = {
      allowedTCPPorts = [ port ];

      # The agent is unprivileged (uid 1000, no caps), so it cannot flush
      # these rules. Internet stays available, but the host's loopback/LAN
      # is only reachable through the OpenRouter proxy.
      extraCommands = ''
        iptables -N OPENCODE_EGRESS 2>/dev/null || true
        iptables -F OPENCODE_EGRESS
        iptables -A OPENCODE_EGRESS -o lo -j RETURN
        iptables -A OPENCODE_EGRESS -d 10.0.2.2 -p tcp --dport 18080 -j RETURN
        iptables -A OPENCODE_EGRESS -d 10.0.2.3 -p udp --dport 53 -j RETURN
        iptables -A OPENCODE_EGRESS -d 10.0.2.3 -p tcp --dport 53 -j RETURN
        iptables -A OPENCODE_EGRESS -d 10.0.2.2 -p udp --dport 67:68 -j RETURN
        iptables -A OPENCODE_EGRESS -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
        iptables -A OPENCODE_EGRESS -d 10.0.0.0/8 -j DROP
        iptables -A OPENCODE_EGRESS -d 172.16.0.0/12 -j DROP
        iptables -A OPENCODE_EGRESS -d 192.168.0.0/16 -j DROP
        iptables -A OPENCODE_EGRESS -d 127.0.0.0/8 -j DROP
        iptables -A OPENCODE_EGRESS -d 169.254.0.0/16 -j DROP
        iptables -A OPENCODE_EGRESS -d 100.64.0.0/10 -j DROP
        iptables -A OPENCODE_EGRESS -d 224.0.0.0/4 -j DROP
        iptables -A OPENCODE_EGRESS -d 240.0.0.0/4 -j DROP
        iptables -A OPENCODE_EGRESS -j RETURN
        iptables -C OUTPUT -j OPENCODE_EGRESS 2>/dev/null || iptables -I OUTPUT 1 -j OPENCODE_EGRESS
      '';
    };
  };

  users.users.fkngoose = {
    isNormalUser = true;
    uid = 1000;
    home = "/home/fkngoose";
    createHome = true;
    shell = pkgs.bash;
  };

  environment.systemPackages = [
    opencodePackage
    mcp-nixos
    pkgs.git
    pkgs.ripgrep
    pkgs.curl
    pkgs.jq
    pkgs.openssh
  ];

  environment.etc."opencode/opencode.json".text = builtins.toJSON opencodeConfig;

  # The handoff skill keeps session artifacts in one folder per OpenCode
  # session. Stored in the repo so the agent gets the same workflow on every
  # boot instead of relying on files in the tmpfs home directory.
  environment.etc."opencode/skills/handoff".source = ./skills/handoff;

  # Machine facts for the agent. Generated here so the file is immutable and
  # lives in the store instead of the tmpfs home directory. Referenced from
  # opencodeConfig.instructions above.
  environment.etc."opencode/AGENTS.md".text = ''
    # Environment

    You run inside a QEMU microVM, not on the user's host. The facts below are
    fixed by the machine configuration; do not try to change them.

    ## Resources

    - 4 vCPU, 4096 MiB RAM.
    - The root filesystem and the nix writable store are tmpfs. Anything
      written outside the paths listed under "Persistence" is lost when the
      VM restarts.

    ## Persistence

    - `/home/fkngoose/.local/share/opencode` is a 2 GiB ext4 volume mounted
      from the host. Sessions, logs and shell snapshots survive restarts.
    - `/home/fkngoose/Opencode/ro` is a live, read-only view of host
      repositories, one directory per repo. It is the same absolute path on
      the host and in the VM. Writes fail with EROFS.
    - `/home/fkngoose/Opencode/handoff` is a writable 9p share of the host's
      `~/Opencode/handoff`. It is the same absolute path on both sides and is
      the persistent hand-off folder for artifacts, not scratch space.

    ## Deliverables

    Every artifact belongs to one session folder under
    `/home/fkngoose/Opencode/handoff/sessions/`. The folder name and the TUI
    session title are the same string, and both are managed by the `handoff`
    skill:

        S=/etc/opencode/skills/handoff/scripts/handoff.sh
        bash "$S" init --title "short title"
        bash "$S" path

    Run `init` once at the start of a session, before writing files, and use
    the path it prints for every deliverable. If files arrive later, run
    `inbox`. Do not create session folders by hand, do not pick your own
    folder name, and do not write directly into the handoff root.

    Input files live in the session's `inputs/`. Use subdirectories for
    independent deliverables. Never edit or move another session's folder.
    Subagents write into the parent session's folder when the parent passes
    one; otherwise they run `init` with their own `OPENCODE_SESSION_ID`.

    At the end, list the paths you created in the final answer.

    Do not create README, NOTES, or similar summary files unless the user
    explicitly asks for them. The deliverable is the artifact the user
    requested.

    ## Apply sequences

    `~/Opencode/handoff` and `~/Opencode/ro` use the same absolute paths in the
    VM and on the host. Apply patches in the real repository on the host; the
    path is the one the user registered with `opencode-ro`, `~/nixos-config`
    is only the common case:

        cd ~/nixos-config
        git apply --check ~/Opencode/handoff/sessions/<title>/<patch>.patch
        git apply ~/Opencode/handoff/sessions/<title>/<patch>.patch

    Add `sudo nixos-rebuild switch` only when the user asks to deploy; do not
    add backups, commits, pushes, or service restarts on your own.

    ## Network

    - Public internet is reachable. The LAN, the host loopback and private
      ranges (10/8, 172.16/12, 192.168/16, 127/8, 169.254/16, 100.64/10) are
      dropped by iptables.
    - Allowed exceptions: the OpenRouter proxy at 10.0.2.2:18080 and DNS at
      10.0.2.3.

    ## Privileges

    - Running as uid 1000 with no capabilities; you cannot modify iptables.
    - There are no SSH keys, API keys or Git credentials here, so `git push`
      cannot work. Deliver changes as patches instead.
    - Never print the contents of `/run/credentials/` or of any file inside it.

    ## Repositories

    - Host repositories are visible read-only under
      `/home/fkngoose/Opencode/ro/<name>`, at the same absolute path as on the
      host. The view is live: changes made on the host appear immediately.
    - Work on a copy in `/tmp`:
      `git clone /home/fkngoose/Opencode/ro/<name> /tmp/<name>`. A clone
      contains committed state and preserves symlinks; it does not include
      uncommitted host changes. Read those from the live view directly, or
      copy the changed files explicitly.
    - Do not copy repositories into the VM home and do not create copies
      elsewhere. Deliver changes as patches in the session handoff folder.
    - The view expands symlinks to directories, including ones inside
      repositories. Symlinks to files are left as symlinks. Do not search the
      view recursively; work in the `/tmp` copy.
  '';

  systemd.tmpfiles.rules = [
    "d /home/fkngoose/.config 0755 fkngoose users -"
    "d /home/fkngoose/.config/opencode 0755 fkngoose users -"
    "d /home/fkngoose/.local 0755 fkngoose users -"
    "d /home/fkngoose/.local/share 0755 fkngoose users -"
    "d /home/fkngoose/.local/state 0755 fkngoose users -"
    "d /home/fkngoose/.local/state/opencode 0755 fkngoose users -"
    "d /home/fkngoose/.cache 0755 fkngoose users -"
    "d /home/fkngoose/.cache/opencode 0755 fkngoose users -"
  ];

  systemd.services.opencode = {
    description = "OpenCode server";
    wantedBy = [ "multi-user.target" ];
    after = [
      "local-fs.target"
      "network.target"
    ];
    unitConfig.RequiresMountsFor = [ "/home/fkngoose/.local/share/opencode" ];
    serviceConfig = {
      User = "fkngoose";
      # systemd-tmpfiles refuses to cross from a user-owned parent into a
      # root-owned mount point (CHASE_SAFE), so hand the mounted volume root to
      # the user as root before dropping privileges with User=.
      ExecStartPre = "+${pkgs.coreutils}/bin/install -d -o fkngoose -g users -m 700 /home/fkngoose/.local/share/opencode";
      # The repository view is read-only, so the server's working directory
      # must stay writable. Sessions open the view explicitly.
      WorkingDirectory = "/home/fkngoose";
      LoadCredential = [
        "OPENCODE_SERVER_PASSWORD"
        "OPENROUTER_PROXY_TOKEN"
      ];
      ExecStart = "${pkgs.writeShellScript "opencode-serve" ''
        set -euo pipefail
        export OPENCODE_SERVER_PASSWORD="$(${pkgs.coreutils}/bin/cat "$CREDENTIALS_DIRECTORY/OPENCODE_SERVER_PASSWORD")"
        export OPENROUTER_PROXY_TOKEN="$(${pkgs.coreutils}/bin/cat "$CREDENTIALS_DIRECTORY/OPENROUTER_PROXY_TOKEN")"
        exec ${opencodePackage}/bin/opencode serve --hostname 0.0.0.0 --port ${toString port}
      ''}";
      Restart = "always";
      RestartSec = 2;
      KillMode = "control-group";
    };
    environment = {
      HOME = "/home/fkngoose";
      PATH = lib.mkForce "/run/current-system/sw/bin";
      XDG_CONFIG_HOME = "/home/fkngoose/.config";
      XDG_DATA_HOME = "/home/fkngoose/.local/share";
      XDG_STATE_HOME = "/home/fkngoose/.local/state";
      XDG_CACHE_HOME = "/home/fkngoose/.cache";
    };
  };
}
