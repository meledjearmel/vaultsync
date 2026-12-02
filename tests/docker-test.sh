#!/bin/sh
# Lance toutes les suites de tests dans un conteneur Debian, sous dash et bash.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
docker build -q -t vaultsync-test "$ROOT/tests" >/dev/null
# MSYS_NO_PATHCONV : évite la conversion des chemins sous Git Bash (Windows)
MSYS_NO_PATHCONV=1 docker run --rm -v "$ROOT:/src:ro" vaultsync-test sh -c '
	rc=0
	for s in dash bash; do
		sh /src/tests/run-tests.sh "$s" || rc=1
		sh /src/tests/transfer-tests.sh "$s" || rc=1
		sh /src/tests/cron-tests.sh "$s" || rc=1
		sh /src/tests/retry-tests.sh "$s" || rc=1
	done
	exit $rc'
