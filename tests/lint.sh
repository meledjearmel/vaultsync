#!/bin/sh
# Lance shellcheck (mode POSIX sh) sur le script et les scripts de test.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SC=${SHELLCHECK:-shellcheck}
"$SC" -s sh "$ROOT/vaultsync.sh" "$ROOT"/tests/*.sh "$ROOT/tests/fake-ssh" "$ROOT/tests/fake-ssh-copy-id"
echo 'shellcheck : aucun problème'
