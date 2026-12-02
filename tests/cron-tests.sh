#!/bin/sh
# Tests cron (étape 3) : utilise le vrai crontab de l'utilisateur courant.
# À lancer dans le conteneur de test (tests/docker-test.sh) : le crontab
# existant est sauvegardé puis restauré, mais évitez de le lancer sur un poste.
set -u

SHELL_UNDER_TEST=${1:-sh}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=$ROOT/bin/vaultsync
TMP=$(mktemp -d)
crontab -l >"$TMP/saved" 2>/dev/null || : >"$TMP/saved"
restore() {
	if [ -s "$TMP/saved" ]; then crontab "$TMP/saved"; else crontab -r 2>/dev/null; fi
	rm -rf "$TMP"
}
trap restore EXIT

export VAULTSYNC_CONFIG="$TMP/vaultsync.conf"
export VAULTSYNC_LOG_DIR="$TMP/log"
export VAULTSYNC_STATE_DIR="$TMP/state"
export VAULTSYNC_SSH="$ROOT/tests/fake-ssh"
mkdir -p "$TMP/src"
echo x >"$TMP/src/f"

PASS=0
FAIL=0
vs() { "$SHELL_UNDER_TEST" "$SCRIPT" "$@"; }
ok() {
	_d=$1; shift
	if "$@"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'ÉCHEC : %s\n' "$_d"; fi
}
code() {
	_d=$1; _w=$2; shift 2
	"$@" >"$TMP/out" 2>&1 </dev/null
	_g=$?
	if [ "$_g" -eq "$_w" ]; then PASS=$((PASS + 1)); else
		FAIL=$((FAIL + 1)); printf 'ÉCHEC : %s (attendu %s, obtenu %s)\n' "$_d" "$_w" "$_g"
		sed 's/^/    | /' "$TMP/out"
	fi
}

cat >"$VAULTSYNC_CONFIG" <<EOF
[web]
protocol=ssh
host=h
user=u
source=$TMP/src
destination=$TMP/remote/web
schedule=daily 02:30

[db]
protocol=ssh
host=h
user=u
source=$TMP/src
destination=$TMP/remote/db
schedule=cron */15 * * * *

[off]
enabled=no
protocol=ssh
host=h
user=u
source=$TMP/src
destination=$TMP/remote/off
schedule=daily 01:00

[nosched]
protocol=ssh
host=h
user=u
source=$TMP/src
destination=$TMP/remote/n
EOF
chmod 600 "$VAULTSYNC_CONFIG"

# crontab préexistant d'un autre usage : ne doit jamais être touché
printf '%s\n' '# mon commentaire' 'MAILTO=""' '5 4 * * * /usr/bin/true # autre outil' | crontab -

code 'install sans terminal ni -y : refus' 1 vs install web
ok 'crontab inchangé après refus' test "$(crontab -l | grep -c vaultsync)" -eq 0
ok 'dry-run exécuté avant install' grep -q 'dry-run de web' "$TMP/out"

code 'install web -y' 0 vs -y install web
ok 'ligne web présente' sh -c 'crontab -l | grep -q "^30 2 \* \* \* .* run web >/dev/null # vaultsync:job=web$"'
ok 'lignes existantes conservées' sh -c 'crontab -l | grep -q "^5 4 \* \* \* /usr/bin/true # autre outil$"'
ok 'MAILTO conservé' sh -c 'crontab -l | grep -qx "MAILTO=\"\""'
ok 'sauvegarde du crontab' test -n "$(ls "$VAULTSYNC_STATE_DIR/crontab-backups")"
ok 'statut dry-run enregistré' grep -q 'last_dry_status=success' "$VAULTSYNC_STATE_DIR/status/web"

code 'install web idempotent' 0 vs -y install web
ok 'message déjà à jour' grep -q 'déjà à jour' "$TMP/out"
ok 'une seule ligne web' test "$(crontab -l | grep -c 'job=web$')" -eq 1

code 'install de tous les jobs' 0 vs -y install
ok 'db installé (cron libre)' sh -c 'crontab -l | grep -q "^\*/15 \* \* \* \* .*job=db$"'
ok 'off ignoré' grep -q 'ignoré : off' "$TMP/out"
ok 'nosched ignoré' grep -q 'ignoré : nosched' "$TMP/out"
code 'list affiche cron actif' 0 vs list
ok 'web cron oui' grep -q '^web .* oui ' "$TMP/out"

code 'install job désactivé refusé' 5 vs -y install off
code 'install job inconnu' 4 vs -y install nope

# la ligne cron s'exécute réellement
LINE_CMD=$(crontab -l | grep 'job=web$' | cut -d' ' -f6-)
code 'commande de la ligne cron exécutable' 0 sh -c "$LINE_CMD"
ok 'run lancé par la ligne cron' grep -q 'last_status=success' "$VAULTSYNC_STATE_DIR/status/web"

# dry-run en échec : refus, sauf -f
sed -i "s|^source=$TMP/src\$|source=$TMP/absent|" "$VAULTSYNC_CONFIG"
crontab -l | grep -v 'job=' | crontab -
code 'install refusé si dry-run échoue' 8 vs -y install web
ok 'rien installé' test "$(crontab -l | grep -c 'job=web$')" -eq 0
code 'install -f force' 0 vs -y install -f web
ok 'installé avec -f' test "$(crontab -l | grep -c 'job=web$')" -eq 1

code 'uninstall web' 0 vs -y uninstall web
ok 'web retiré' test "$(crontab -l | grep -c 'job=web$')" -eq 0
code 'uninstall web déjà absent' 0 vs -y uninstall web
ok 'message rien à retirer' grep -q 'aucune ligne' "$TMP/out"

vs -y install -f db >/dev/null 2>&1
code 'uninstall sans terminal ni -y : refus' 1 vs uninstall
ok 'db toujours là' test "$(crontab -l | grep -c 'job=db$')" -eq 1
code 'uninstall de tout' 0 vs -y uninstall
ok 'plus aucune ligne vaultsync' test "$(crontab -l | grep -c 'vaultsync:job=')" -eq 0
ok 'autre outil intact' sh -c 'crontab -l | grep -q "autre outil"'
ok 'commentaire intact' sh -c 'crontab -l | grep -qx "# mon commentaire"'
code 'uninstall nom invalide' 2 vs -y uninstall '../x'

printf '%s (cron) : %d réussi(s), %d échec(s)\n' "$SHELL_UNDER_TEST" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
