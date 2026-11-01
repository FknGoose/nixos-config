{ writeShellScriptBin, runner }:

writeShellScriptBin "opencode-vm" ''
  set -euo pipefail

  password="''${HOME}/.local/state/opencode/vm-password"
  if [ ! -s "$password" ]; then
    echo "opencode-vm: missing or empty $password" >&2
    exit 1
  fi

  # A previous crash can leave the QMP socket behind.
  rm -f /run/user/1000/opencode-vm.sock

  exec "${runner}/bin/microvm-run" "$@"
''
