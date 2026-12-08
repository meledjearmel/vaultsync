#!/bin/sh
# Tests cron (étape 3) : utilise le vrai crontab de l'utilisateur courant.
# À lancer dans le conteneur de test (tests/docker-test.sh) : le crontab
# existant est sauvegardé puis restauré, mais évitez de le lancer sur un poste.
# shellcheck disable=SC2016 # sh -c '...' : expansion voulue côté sous-shell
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
ok 'ligne web présente' sh -c 'crontab -l | grep -q "^30 2 \* \* \* .* run --auto web >/dev/null # vaultsync:job=web$"'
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

# --- rattrapage au démarrage ---
sed -i "s|^source=.*|source=$TMP/src|" "$VAULTSYNC_CONFIG"
vs -y uninstall >/dev/null 2>&1
code 'install pour rattrapage' 0 vs -y install
ok 'ligne @reboot de rattrapage' sh -c 'crontab -l | grep -q "^@reboot sleep 120; .* catchup >/dev/null # vaultsync:catchup$"'
code 'run web' 0 vs run web
ok 'heure de début enregistrée' grep -q '^last_start_epoch=[0-9]' "$VAULTSYNC_STATE_DIR/status/web"
code 'rien à rattraper juste après un passage' 0 vs catchup
ok 'message rien à rattraper' grep -q 'rien à rattraper' "$TMP/out"
OLD=$(($(date +%s) - 3 * 86400))
sed -i "s/^last_start_epoch=.*/last_start_epoch=$OLD/" "$VAULTSYNC_STATE_DIR/status/web"
code 'rattrapage après 3 jours éteint' 0 vs catchup
ok 'web rattrapé' grep -qx 'rattrapage : web' "$TMP/out"
ok 'expression cron non rattrapée' sh -c '! grep -q "rattrapage : db" "$1"' _ "$TMP/out"
ok 'nouveau passage enregistré' test "$(sed -n 's/^last_start_epoch=//p' "$VAULTSYNC_STATE_DIR/status/web")" -gt "$OLD"
code 'une seule fois' 0 vs catchup
ok 'plus rien à rattraper' grep -q 'rien à rattraper' "$TMP/out"
sed -i '/^last_start_epoch=/d' "$VAULTSYNC_STATE_DIR/status/web"
code 'statut ancien format : pas de rattrapage' 0 vs catchup
ok 'ancien format ignoré' grep -q 'rien à rattraper' "$TMP/out"
sched() { TZ=UTC VAULTSYNC_LIB=1 sh -c 'VAULTSYNC_LIBDIR=${1%/bin/vaultsync}/lib/vaultsync; . "$1"; schedule_prev "$2" "$(date -d "$3" +%s)"' _ "$SCRIPT" "$1" "$2"; }
exp() { TZ=UTC date -d "$1" +%s; }
ok 'précédent : daily' test "$(sched 'daily 02:00' '2026-12-08 01:00')" = "$(exp '2026-12-07 02:00')"
ok 'précédent : daily même jour' test "$(sched 'daily 02:00' '2026-12-08 05:00')" = "$(exp '2026-12-08 02:00')"
ok 'précédent : weekly' test "$(sched 'weekly mon 03:00' '2026-12-08 01:00')" = "$(exp '2026-12-07 03:00')"
ok 'précédent : weekly semaine d avant' test "$(sched 'weekly tue 03:00' '2026-12-08 01:00')" = "$(exp '2026-12-01 03:00')"
ok 'précédent : monthly' test "$(sched 'monthly 8 05:00' '2026-12-08 01:00')" = "$(exp '2026-11-08 05:00')"
ok 'précédent : hourly' test "$(sched 'hourly 15' '2026-12-08 01:00')" = "$(exp '2026-12-08 00:15')"
ok 'précédent : hourly sans minute' test "$(sched 'hourly' '2026-12-08 01:30')" = "$(exp '2026-12-08 01:00')"
ok 'précédent : cron libre non calculé' sh -c '! [ -n "$1" ]' _ "$(sched 'cron 0 2 * * *' '2026-12-08 01:00')"
code 'catchup=no' 0 sh -c 'echo catchup=no | "$1" "$2" global put' _ "$SHELL_UNDER_TEST" "$SCRIPT"
ok 'ligne de rattrapage retirée' sh -c '! crontab -l | grep -q vaultsync:catchup'
code 'catchup=peut-être refusé' 3 sh -c 'echo catchup=oui | "$1" "$2" global put' _ "$SHELL_UNDER_TEST" "$SCRIPT"
code 'catchup=yes' 0 sh -c 'echo catchup=yes | "$1" "$2" global put' _ "$SHELL_UNDER_TEST" "$SCRIPT"
ok 'ligne de rattrapage remise' sh -c 'crontab -l | grep -q vaultsync:catchup'
code 'uninstall de tous les jobs' 0 vs -y uninstall
ok 'rattrapage retiré avec le dernier job' sh -c '! crontab -l 2>/dev/null | grep -q vaultsync'

# --- heures calmes et débit ---
sed -i "s|^source=.*|source=$TMP/src|" "$VAULTSYNC_CONFIG"
code 'install (lignes --auto)' 0 vs -y install
ok 'cron lance run --auto' sh -c 'crontab -l | grep -q " run --auto web >/dev/null # vaultsync:job=web$"'
hm() { date -d "@$(($(date +%s) + $1 * 60))" '+%H:%M'; }
Q="$(hm -1)-$(hm 3)"
code 'heures calmes enregistrées' 0 sh -c 'echo "quiet_hours=$3" | "$1" "$2" global put' _ "$SHELL_UNDER_TEST" "$SCRIPT" "$Q"
code 'run web (référence)' 0 vs run web
E1=$(sed -n 's/^last_start_epoch=//p' "$VAULTSYNC_STATE_DIR/status/web")
sleep 1
code 'lancement automatique pendant les heures calmes' 0 vs run --auto web
ok 'reporté, pas exécuté' test "$(sed -n 's/^last_start_epoch=//p' "$VAULTSYNC_STATE_DIR/status/web")" = "$E1"
ok 'report journalisé' grep -q 'heures calmes' "$VAULTSYNC_LOG_DIR/vaultsync.log"
code 'lancement manuel autorisé' 0 vs run web
ok 'exécuté' test "$(sed -n 's/^last_start_epoch=//p' "$VAULTSYNC_STATE_DIR/status/web")" != "$E1"
code 'heures calmes sur l horaire d un job refusées' 3 sh -c 'echo quiet_hours=02:00-03:00 | "$1" "$2" global put' _ "$SHELL_UNDER_TEST" "$SCRIPT"
ok 'job en cause nommé' grep -q 'schedule à 02:30 : pendant les heures calmes' "$TMP/out"
ok 'configuration inchangée' grep -qx "quiet_hours=$Q" "$VAULTSYNC_CONFIG"
code 'plage invalide refusée' 3 sh -c 'echo quiet_hours=8-18 | "$1" "$2" global put' _ "$SHELL_UNDER_TEST" "$SCRIPT"
code 'plage passant minuit acceptée' 0 sh -c 'echo quiet_hours=22:00-01:00 | "$1" "$2" global put' _ "$SHELL_UNDER_TEST" "$SCRIPT"
code 'heures calmes retirées' 0 sh -c 'echo quiet_hours= | "$1" "$2" global put' _ "$SHELL_UNDER_TEST" "$SCRIPT"
printf '#!/bin/sh\nprintf "%%s\n" "$*" >>"%s"\nexec rsync "$@"\n' "$TMP/rsync-args" >"$TMP/rsync-spy"
chmod +x "$TMP/rsync-spy"
code 'bwlimit enregistré' 0 sh -c 'echo bwlimit=300 | "$1" "$2" global put' _ "$SHELL_UNDER_TEST" "$SCRIPT"
code 'run avec débit limité' 0 env VAULTSYNC_RSYNC="$TMP/rsync-spy" "$SHELL_UNDER_TEST" "$SCRIPT" run web
ok 'rsync reçoit --bwlimit=300' grep -q -- '--bwlimit=300' "$TMP/rsync-args"
ok 'limite journalisée' grep -q 'débit limité à 300 Ko/s' "$VAULTSYNC_LOG_DIR/vaultsync.log"
code 'bwlimit invalide refusé' 3 sh -c 'echo bwlimit=vite | "$1" "$2" global put' _ "$SHELL_UNDER_TEST" "$SCRIPT"
code 'bwlimit=0' 0 sh -c 'echo bwlimit=0 | "$1" "$2" global put' _ "$SHELL_UNDER_TEST" "$SCRIPT"
vs -y uninstall >/dev/null 2>&1

printf '%s (cron) : %d réussi(s), %d échec(s)\n' "$SHELL_UNDER_TEST" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
