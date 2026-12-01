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
    # The real key lives only in the host-side proxy. This is a dummy value;
    # the proxy replaces the Authorization header before calling OpenRouter.
    providers.openrouter.settings = {
      apiKey = "proxy";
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

    # The real repository is read-only reference. The agent works on a copy
    # exported from the host at /home/fkngoose/Opencode/vm-work, mounted at
    # the same absolute path as on the host so TUI project paths match.
    shares = [
      {
        tag = "src";
        source = "/home/fkngoose/nixos-config";
        mountPoint = "/src/nixos-config";
        proto = "9p";
        readOnly = true;
      }
      {
        tag = "work";
        source = "/home/fkngoose/Opencode/vm-work";
        mountPoint = "/home/fkngoose/nixos-config";
        proto = "9p";
        readOnly = false;
      }
      # Persistent hand-off folder: session artifacts live here, one
      # directory per OpenCode session.
      {
        tag = "handoff";
        source = "/home/fkngoose/Opencode/handoff";
        mountPoint = "/handoff";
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

    # The password file is read by the host at VM launch time and handed to
    # systemd via fw_cfg, so it never ends up in the Nix store.
    extraArgsScript = toString (pkgs.writeShellScript "opencode-vm-credentials" ''
      printf '%s\n' "-fw_cfg name=opt/io.systemd.credentials/OPENCODE_SERVER_PASSWORD,file=/home/fkngoose/.local/state/opencode/vm-password"
    '');
  };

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
    - `/home/fkngoose/nixos-config` is a writable 9p share of the host's
      `~/Opencode/vm-work`. Edits land on the host immediately.
    - `/handoff` is a writable 9p share of the host's `~/Opencode/handoff`. It
      is the persistent hand-off folder for artifacts, not scratch space; see
      "Deliverables" below.
    - `/src/nixos-config` is a read-only view of the host's real repository.
      Writes fail with EROFS; use it as the source of truth.

    ## Deliverables

    Every artifact belongs to one session folder under `/handoff/sessions/`.
    The folder name and the TUI session title are the same string, and both are
    managed by the `handoff` skill:

        S=/etc/opencode/skills/handoff/scripts/handoff.sh
        bash "$S" init --title "short title"
        bash "$S" path

    Run `init` once at the start of a session, before writing files, and use
    the path it prints for every deliverable. If files arrive later, run
    `inbox`. Do not create session folders by hand, do not pick your own
    folder name, and do not write directly into `/handoff`.

    Input files live in the session's `inputs/`. Keep related files together: a
    patch and its checklist, a `.typ` source and its figures, a log and the
    report it supports. Use subdirectories for independent deliverables. Never
    edit or move another session's folder. Subagents write into the parent
    session's folder when the parent passes one; otherwise they run `init` with
    their own `OPENCODE_SESSION_ID`.

    At the end, list the paths you created in the final answer.

    Do not create README, NOTES, or similar summary files unless the user
    explicitly asks for them. The deliverable is the artifact the user
    requested; the explanation belongs in the final answer, not in an extra
    file.

    ## Apply sequences

    The user runs commands on the host, which does not see `/handoff`, `/src`
    or the VM home, so translate every path:

    | In the VM | On the host |
    |---|---|
    | `/handoff/...` | `~/Opencode/handoff/...` |
    | `/src/nixos-config/...` | `~/nixos-config/...` |
    | `/home/fkngoose/nixos-config/...` | `~/Opencode/vm-work/...` |

    Apply patches to the real repository, not to the work copy:

        cd ~/nixos-config
        git apply --check ~/Opencode/handoff/sessions/<title>/<patch>.patch
        git apply ~/Opencode/handoff/sessions/<title>/<patch>.patch

    Never put a VM path (`/handoff/...`, `/src/...`, `/home/fkngoose/...`) into
    a command that the user is supposed to run on the host. Add
    `sudo nixos-rebuild switch` only when the user asks to deploy; do not add
    backups, commits, pushes, or service restarts on your own.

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

    ## Getting current sources

    - The work copy can lag behind the host. Before relying on file contents,
      compare against `/src/nixos-config` and sync from it when they differ.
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
    "d /src 0755 root root -"
  ];

  # The volume mounts with a root-owned root directory. Hand it to the
  # unprivileged user before the server starts.
  systemd.services.opencode-state = {
    description = "Prepare persistent OpenCode data";
    wantedBy = [ "opencode.service" ];
    before = [ "opencode.service" ];
    unitConfig.RequiresMountsFor = [ "/home/fkngoose/.local/share/opencode" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      ${pkgs.coreutils}/bin/install -d -o fkngoose -g users -m 700 \
        /home/fkngoose/.local/share/opencode
    '';
  };

  systemd.services.opencode = {
    description = "OpenCode server";
    wantedBy = [ "multi-user.target" ];
    after = [
      "local-fs.target"
      "network.target"
    ];
    serviceConfig = {
      User = "fkngoose";
      WorkingDirectory = "/home/fkngoose/nixos-config";
      LoadCredential = "OPENCODE_SERVER_PASSWORD";
      ExecStart = "${pkgs.writeShellScript "opencode-serve" ''
        set -euo pipefail
        export OPENCODE_SERVER_PASSWORD="$(${pkgs.coreutils}/bin/cat "$CREDENTIALS_DIRECTORY/OPENCODE_SERVER_PASSWORD")"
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
