#!/bin/sh
# Lance shellcheck (mode POSIX sh) sur vaultsync et les scripts de test.
# -x suit les modules chargés par bin/vaultsync : ils sont vérifiés ensemble,
# comme un seul programme (les variables définies dans core.sh sont connues).
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SC=${SHELLCHECK:-shellcheck}
cd "$ROOT"
"$SC" -x -s sh bin/vaultsync
"$SC" -s sh install.sh tests/*.sh tests/fake-ssh tests/fake-ssh-copy-id
echo 'shellcheck : aucun problème'
