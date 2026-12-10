#!/bin/sh
# Lance toutes les suites de tests dans un conteneur Debian (serveurs SFTP,
# FTP/FTPS et SMB démarrés par services.sh), sous dash et bash.
# Usage : tests/docker-test.sh [suite...]   (défaut : toutes)
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SUITES=${*:-run-tests transfer-tests cron-tests retry-tests protocol-tests setup-tests web-tests dest-tests db-tests verify-tests maint-tests reorg-tests}
docker build -q -t vaultsync-test "$ROOT/tests" >/dev/null
# MSYS_NO_PATHCONV : évite la conversion des chemins sous Git Bash (Windows)
MSYS_NO_PATHCONV=1 docker run --rm -v "$ROOT:/src:ro" vaultsync-test "
	rc=0
	for s in dash bash; do
		for t in $SUITES; do sh /src/tests/\$t.sh \$s || rc=1; done
	done
	exit \$rc"
