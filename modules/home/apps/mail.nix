{ config, pkgs, lib, ... }:
let
  # Path of the decrypted account list. It is a symlink into agenix's tmpfs, so
  # no address, host or password is ever copied into the Nix store or this repo.
  mailJson = config.age.secrets.mail-json.path;

  mail-gen = pkgs.writeShellApplication {
    name = "mail-gen";
    # The jq program keeps `$n` inside single quotes on purpose.
    excludeShellChecks = [ "SC2016" ];
    runtimeInputs = with pkgs; [
      bash
      coreutils
      jq
      util-linux
    ];
    text = ''
      mail_json=${lib.escapeShellArg mailJson}
      maildir_base="$HOME/Mail"
      aerc_dir="''${XDG_CONFIG_HOME:-$HOME/.config}/aerc"
      mbsyncrc="$HOME/.mbsyncrc"
      cache_dir="''${XDG_CACHE_HOME:-$HOME/.cache}"
      jq_bin=${pkgs.jq}/bin/jq
      filter='.[] | select(.name == $n) | .pass'

      if [ ! -r "$mail_json" ]; then
        echo "mail-gen: cannot read $mail_json (is the agenix secret mounted?)" >&2
        exit 0
      fi
      if ! jq -e 'type == "array" and length > 0' "$mail_json" >/dev/null 2>&1; then
        echo "mail-gen: account list is not a non-empty JSON array; keeping the previous config" >&2
        exit 0
      fi

      # The timer and an aerc start can race; serialize generation.
      mkdir -p "$cache_dir"
      exec 9>"$cache_dir/mail-gen.lock"
      flock -x 9

      umask 077
      mkdir -p "$aerc_dir" "$maildir_base"

      tmp_mbsync=""
      tmp_aerc=""
      cleanup() {
        [ -z "$tmp_mbsync" ] || rm -f "$tmp_mbsync"
        [ -z "$tmp_aerc" ] || rm -f "$tmp_aerc"
      }
      trap cleanup EXIT INT TERM

      # Same-directory temp files keep the final mv atomic and permission-preserving.
      tmp_mbsync=$(mktemp "$HOME/.mbsyncrc.XXXXXX")
      tmp_aerc=$(mktemp "$aerc_dir/.accounts.conf.XXXXXX")
      chmod 600 "$tmp_mbsync" "$tmp_aerc"

      declare -A probe_cache=()

      # Only a reachability check; no credentials are sent.
      probe() {
        local host=$1 port=$2 key="$1:$2" ok=no
        if [ -n "''${probe_cache[$key]:-}" ]; then
          printf '%s' "''${probe_cache[$key]}"
          return
        fi
        if timeout 3 bash -c "exec 3<>/dev/tcp/$host/$port" 2>/dev/null; then
          ok=yes
        fi
        probe_cache[$key]=$ok
        printf '%s' "$ok"
      }

      # jq reads the password itself; it never reaches argv, the environment or a file.
      pass_cmd() {
        printf "%s -r --arg n '%s' '%s' '%s'" "$jq_bin" "$1" "$filter" "$mail_json"
      }

      count=0
      while IFS=$'\t' read -r b_name b_address b_user b_imap b_smtp p_imap p_smtp; do
        [ -n "$b_name" ] || continue
        name=$(printf '%s' "$b_name" | base64 -d)
        address=$(printf '%s' "$b_address" | base64 -d)
        user=$(printf '%s' "$b_user" | base64 -d)
        imap_host=$(printf '%s' "$b_imap" | base64 -d)
        smtp_host=$(printf '%s' "$b_smtp" | base64 -d)
        imap_port=$(printf '%s' "$p_imap" | base64 -d)
        smtp_port=$(printf '%s' "$p_smtp" | base64 -d)
        [ "$imap_port" = 0 ] && imap_port=""
        [ "$smtp_port" = 0 ] && smtp_port=""

        if [ -z "$name" ] || [ -z "$address" ] || [ -z "$user" ] ||
          [ -z "$imap_host" ] || [ -z "$smtp_host" ]; then
          echo "mail-gen: skipping an account with missing fields" >&2
          continue
        fi
        # Keep the values shell- and INI-safe instead of trying to quote them later.
        if [[ $name == *"'"* || $name == *$'\n'* ]]; then
          echo "mail-gen: skipping an account whose name contains a quote or newline" >&2
          continue
        fi
        if ! [[ $imap_host =~ ^[A-Za-z0-9.-]+$ && $smtp_host =~ ^[A-Za-z0-9.-]+$ ]]; then
          echo "mail-gen: skipping $name: invalid host" >&2
          continue
        fi

        id=$(printf '%s' "$name" | tr -c 'A-Za-z0-9._-' '_' | sed 's/_*$//')
        [ -n "$id" ] || id="account$count"

        if [ -z "$imap_port" ]; then
          if [ "$(probe "$imap_host" 993)" = yes ]; then
            imap_port=993
          elif [ "$(probe "$imap_host" 143)" = yes ]; then
            imap_port=143
          else
            imap_port=993
          fi
        fi
        case $imap_port in
          143) imap_scheme=imap; imap_tls=STARTTLS ;;
          *) imap_scheme=imaps; imap_tls=IMAPS ;;
        esac

        if [ -z "$smtp_port" ]; then
          if [ "$(probe "$smtp_host" 465)" = yes ]; then
            smtp_port=465
          elif [ "$(probe "$smtp_host" 587)" = yes ]; then
            smtp_port=587
          else
            smtp_port=465
          fi
        fi
        case $smtp_port in
          587) smtp_scheme=smtp ;;
          *) smtp_scheme=smtps ;;
        esac

        case $imap_host in
          *gmail*)
            sent='[Gmail]/Sent Mail'
            drafts='[Gmail]/Drafts'
            patterns='* !"[Gmail]/All Mail" !"[Gmail]/Important"'
            ;;
          *)
            sent=Sent
            drafts=Drafts
            patterns='*'
            ;;
        esac

        mkdir -p "$maildir_base/$id/INBOX"

        {
          printf 'IMAPAccount %s\n' "$id"
          printf 'Host %s\n' "$imap_host"
          printf 'Port %s\n' "$imap_port"
          printf 'User %s\n' "$user"
          printf 'PassCmd "%s"\n' "$(pass_cmd "$name")"
          printf 'TLSType %s\n\n' "$imap_tls"
          printf 'IMAPStore %s-remote\n' "$id"
          printf 'Account %s\n\n' "$id"
          printf 'MaildirStore %s-local\n' "$id"
          printf 'Subfolders Verbatim\n'
          printf 'Path %s/%s/\n' "$maildir_base" "$id"
          printf 'Inbox %s/%s/INBOX\n\n' "$maildir_base" "$id"
          printf 'Channel %s\n' "$id"
          printf 'Far :%s-remote:\n' "$id"
          printf 'Near :%s-local:\n' "$id"
          printf 'Patterns %s\n' "$patterns"
          printf 'Create Both\nExpunge Both\nSyncState *\n\n'
        } >>"$tmp_mbsync"

        {
          printf '[%s]\n' "$id"
          printf 'from = %s <%s>\n' "$name" "$address"
          printf 'source = %s://%s@%s:%s\n' "$imap_scheme" "$user" "$imap_host" "$imap_port"
          printf 'source-cred-cmd = %s\n' "$(pass_cmd "$name")"
          printf 'outgoing = %s://%s@%s:%s\n' "$smtp_scheme" "$user" "$smtp_host" "$smtp_port"
          printf 'outgoing-cred-cmd = %s\n' "$(pass_cmd "$name")"
          printf 'default = INBOX\n'
          printf 'postpone = %s\n' "$drafts"
          printf 'copy-to = %s\n\n' "$sent"
        } >>"$tmp_aerc"

        count=$((count + 1))
      done < <(jq -r '
        .[]
        | select((.pass // "") != "")
        | [ .name, .address, .user, .imap_host, .smtp_host,
            ((.imap_port // 0) | tostring), ((.smtp_port // 0) | tostring) ]
        | map(@base64)
        | @tsv' "$mail_json")

      if [ "$count" -eq 0 ]; then
        echo "mail-gen: no usable accounts found; keeping the previous config" >&2
        exit 0
      fi

      mv -f "$tmp_mbsync" "$mbsyncrc"
      mv -f "$tmp_aerc" "$aerc_dir/accounts.conf"
      tmp_mbsync=""
      tmp_aerc=""
      echo "mail-gen: wrote $count account(s)"
    '';
  };

  # Refresh the generated config before opening the client.
  aerc-wrapped = pkgs.writeShellScriptBin "aerc" ''
    ${mail-gen}/bin/mail-gen >/dev/null 2>&1 || true
    exec ${pkgs.aerc}/bin/aerc "$@"
  '';
in
{
  age.secrets.mail-json = {
    file = ../../../secrets/mail.json.age;
    mode = "600";
    path = "${config.home.homeDirectory}/.local/share/agenix/mail.json";
  };

  home.packages = [
    aerc-wrapped
    pkgs.isync
    pkgs.jq
  ];

  services.mbsync = {
    enable = true;
    frequency = "*:0/15";
    verbose = false;
    preExec = "${mail-gen}/bin/mail-gen";
  };
}
