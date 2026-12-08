#!/bin/sh
# Tests de l'étape 4 : réessais, job_timeout, hooks, pré-contrôles.
# À lancer via tests/docker-test.sh.
# shellcheck disable=SC2016 # sh -c '...' : expansion voulue côté sous-shell
set -u

SHELL_UNDER_TEST=${1:-sh}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=$ROOT/bin/vaultsync
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

export VAULTSYNC_CONFIG="$TMP/vaultsync.conf"
export VAULTSYNC_LOG_DIR="$TMP/log"
export VAULTSYNC_STATE_DIR="$TMP/state"
export VAULTSYNC_SSH="$ROOT/tests/fake-ssh"
export VAULTSYNC_POLL=1
export FAKESSH_FAILS_FILE="$TMP/fails"
SRC=$TMP/src
DST=$TMP/remote/web
HOOKOUT=$TMP/hook.out
mkdir -p "$SRC"
echo a >"$SRC/a"

PASS=0
FAIL=0
vs() { "$SHELL_UNDER_TEST" "$SCRIPT" "$@"; }
ok() {
	_d=$1; shift
	if "$@"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'ÉCHEC : %s\n' "$_d"; fi
}
code() {
	_d=$1; _w=$2; shift 2
	"$@" >"$TMP/out" 2>&1
	_g=$?
	if [ "$_g" -eq "$_w" ]; then PASS=$((PASS + 1)); else
		FAIL=$((FAIL + 1)); printf 'ÉCHEC : %s (attendu %s, obtenu %s)\n' "$_d" "$_w" "$_g"
		sed 's/^/    | /' "$TMP/out"
	fi
}

HOOK='printf "%s|%s|%s|%s|%s|%s|%s|%s\n" "$VAULTSYNC_JOB" "$VAULTSYNC_STATUS" "$VAULTSYNC_EXIT_CODE" "$VAULTSYNC_LOG" "$VAULTSYNC_DURATION" "$VAULTSYNC_ATTEMPTS" "$VAULTSYNC_TEST" "$(ls '"$TMP"'/state/locks)" >>'"$HOOKOUT"

conf() { # options supplémentaires...
	_ov=" "
	for _o in "$@"; do _ov="$_ov${_o%%=*} "; done
	{
		printf '[web]\nprotocol=ssh\nhost=backup.lan\nuser=bk\n'
		printf 'source=%s\ndestination=%s\nmode=incremental\n' "$SRC" "$DST"
		for _kv in retry_delay=1 min_free_mb=0 "on_success=$HOOK" "on_failure=$HOOK"; do
			case $_ov in *" ${_kv%%=*} "*) ;; *) printf '%s\n' "$_kv" ;; esac
		done
		for _o in "$@"; do printf '%s\n' "$_o"; done
	} >"$VAULTSYNC_CONFIG"
	chmod 600 "$VAULTSYNC_CONFIG"
	rm -f "$HOOKOUT"
	echo 0 >"$FAKESSH_FAILS_FILE"
}
hook_field() { cut -d'|' -f"$1" "$HOOKOUT"; }
glog() { grep -c -- "$1" "$VAULTSYNC_LOG_DIR/vaultsync.log"; }

# --- succès et hook on_success ---
conf
code 'run réussi' 0 vs run web
ok 'hook appelé une fois' test "$(wc -l <"$HOOKOUT")" -eq 1
ok 'VAULTSYNC_JOB' test "$(hook_field 1)" = web
ok 'VAULTSYNC_STATUS=success' test "$(hook_field 2)" = success
ok 'VAULTSYNC_EXIT_CODE=0' test "$(hook_field 3)" = 0
ok 'VAULTSYNC_LOG existe' test -f "$(hook_field 4)"
ok 'VAULTSYNC_DURATION entier' sh -c 'case $1 in ""|*[!0-9]*) exit 1;; esac' _ "$(hook_field 5)"
ok 'VAULTSYNC_ATTEMPTS=1' test "$(hook_field 6)" = 1
ok 'VAULTSYNC_TEST=0' test "$(hook_field 7)" = 0
ok 'verrous libérés avant le hook' test -z "$(hook_field 8)"
ok 'sortie du hook dans le log du run' grep -q 'hook on_success : terminé' "$(hook_field 4)"

# --- réessai puis succès ---
conf retries=3
echo 2 >"$FAKESSH_FAILS_FILE"
code 'deux échecs transitoires puis succès' 0 vs run web
ok '3 tentatives' test "$(hook_field 6)" = 3
ok 'tentative 3/4 journalisée' grep -q 'tentative 3/4' "$(hook_field 4)"
ok 'statut : 3 tentatives' grep -q 'last_attempts=3' "$VAULTSYNC_STATE_DIR/status/web"
ok 'hook succès seulement' test "$(hook_field 2)" = success

# --- réessais épuisés ---
conf retries=2
echo 99 >"$FAKESSH_FAILS_FILE"
code 'réessais épuisés -> 9' 9 vs run web
ok 'on_failure appelé une seule fois' test "$(wc -l <"$HOOKOUT")" -eq 1
ok 'VAULTSYNC_STATUS=failure' test "$(hook_field 2)" = failure
ok 'VAULTSYNC_EXIT_CODE=9' test "$(hook_field 3)" = 9
ok '3 tentatives (1 + 2 réessais)' test "$(hook_field 6)" = 3

# --- backoff ---
conf retries=2 retry_backoff=yes
echo 99 >"$FAKESSH_FAILS_FILE"
vs run web >/dev/null 2>&1
ok 'backoff : 1s puis 2s' sh -c 'grep -q "nouvel essai dans 1s" "$1" && grep -q "nouvel essai dans 2s" "$1"' _ "$(hook_field 4)"

# --- erreur non transitoire : pas de réessai ---
conf retries=3
code 'auth refusée -> 10 sans réessai' 10 env FAKESSH_ERR='bk@h: Permission denied (publickey).' \
	"$SHELL_UNDER_TEST" "$SCRIPT" run web
ok 'une seule tentative' test "$(hook_field 6)" = 1
ok 'pas de réessai journalisé' grep -q 'pas de réessai' "$(hook_field 4)"

# --- job_timeout ---
conf job_timeout=3 retries=0
T0=$(date +%s)
code 'job_timeout -> 13' 13 env FAKESSH_SLEEP=30 "$SHELL_UNDER_TEST" "$SCRIPT" run web
T1=$(date +%s)
ok 'interrompu rapidement' test $((T1 - T0)) -lt 15
ok 'on_failure après timeout' test "$(hook_field 3)" = 13
ok 'aucun processus orphelin (sleep 30)' sh -c '! ps -A -o args= | grep -q "^sleep 30$"'
ok 'verrous libérés après timeout' test -z "$(ls "$VAULTSYNC_STATE_DIR/locks")"

conf job_timeout=5 retries=3 retry_delay=10
echo 99 >"$FAKESSH_FAILS_FILE"
code 'réessai qui dépasserait job_timeout -> 13' 13 vs run web
ok 'message dépassement' grep -q 'dépasserait job_timeout' "$(hook_field 4)"

conf job_timeout=60
code 'job_timeout non atteint' 0 vs run web
ok 'pas de watchdog restant' sh -c '! ps -A -o args= | grep -q "^sleep 60$"'

# --- hooks ---
conf 'on_success=exit 7'
code 'hook en échec ne change pas le code' 0 vs run web
ok 'échec du hook journalisé' test "$(glog 'hook on_success : échec (code 7)')" -ge 1

conf
code 'test-hook failure' 0 vs test-hook web failure
ok 'test-hook : VAULTSYNC_TEST=1' test "$(hook_field 7)" = 1
ok 'test-hook : statut failure' test "$(hook_field 2)" = failure
code 'test-hook success' 0 vs test-hook web success
code 'test-hook type invalide' 2 vs test-hook web maybe
conf 'enabled=yes'
sed -i '/^on_success=/d' "$VAULTSYNC_CONFIG"
code 'test-hook sans hook défini -> 3' 3 vs test-hook web success

conf
rm -f "$HOOKOUT"
code 'dry-run' 0 vs dry-run web
ok 'pas de hook en dry-run' test ! -f "$HOOKOUT"

# --- pré-contrôles ---
conf "secrets_file=$TMP/secrets"
echo 'pw=x' >"$TMP/secrets"
chmod 644 "$TMP/secrets"
code 'secrets lisibles par les autres -> 8' 8 vs run web
ok 'on_failure sur pré-contrôle' test "$(hook_field 3)" = 8
chmod 600 "$TMP/secrets"
code 'secrets en 600 accepté' 0 vs run web

conf 'min_free_mb=999999999'
code 'espace distant insuffisant -> 11' 11 vs run web
ok 'pas de réessai sur disque plein' test "$(hook_field 6)" = 1

conf
sed -i "s|^source=.*|source=$TMP/absent|" "$VAULTSYNC_CONFIG"
code 'source absente -> 8' 8 vs run web
ok 'rien envoyé, on_failure appelé' test "$(hook_field 2)" = failure

# --- file d'attente globale ---
conf
printf '[global]\nqueue_timeout=1\n' | cat - "$VAULTSYNC_CONFIG" >"$TMP/c" && mv "$TMP/c" "$VAULTSYNC_CONFIG"
chmod 600 "$VAULTSYNC_CONFIG"
sleep 30 &
HOLDER=$!
mkdir -p "$VAULTSYNC_STATE_DIR/locks/global.1"
echo "$HOLDER" >"$VAULTSYNC_STATE_DIR/locks/global.1/pid"
code 'attente globale dépassée -> 7' 7 vs run web
ok 'on_failure sur file d attente' test "$(hook_field 3)" = 7
kill "$HOLDER"
rm -rf "$VAULTSYNC_STATE_DIR/locks/global.1"

# --- notifications intégrées (sans commande) ---
NPORT=18911
rm -f "$TMP/notif"
python3 -c "
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        b = self.rfile.read(int(self.headers['Content-Length'])).decode()
        open(sys.argv[2], 'a').write(self.headers.get('Title', '') + '|' + b.replace(chr(10), ' ') + chr(10))
        self.send_response(200); self.end_headers()
    def log_message(self, *a): pass
http.server.HTTPServer(('127.0.0.1', int(sys.argv[1])), H).serve_forever()" "$NPORT" "$TMP/notif" &
NSRV=$!
sleep 1
conf
printf '[global]\nnotify_url=http://127.0.0.1:%s/alerte\n' "$NPORT" | cat - "$VAULTSYNC_CONFIG" >"$TMP/c" && mv "$TMP/c" "$VAULTSYNC_CONFIG"
chmod 600 "$VAULTSYNC_CONFIG"
code 'succès : pas de notification par défaut' 0 vs run web
ok 'rien reçu' test ! -s "$TMP/notif"
sed -i "s|^source=.*|source=$TMP/absent|" "$VAULTSYNC_CONFIG"
code 'échec notifié' 8 vs run web
ok 'message reçu' grep -q 'vaultsync web|vaultsync : web en échec (code 8)' "$TMP/notif"
code 'notify-test' 0 vs notify-test
ok 'test reçu' grep -q '\[test\]' "$TMP/notif"
sed -i 's|^notify_url=.*|notify_url=http://127.0.0.1:1/x|' "$VAULTSYNC_CONFIG"
code 'serveur injoignable expliqué' 1 vs notify-test
sed -i 's|^notify_url=.*|notify_url=http://x/$(touch /tmp/pirate)|' "$VAULTSYNC_CONFIG"
code 'adresse avec caractères spéciaux refusée' 3 vs check
code 'notify_on invalide refusé' 3 sh -c 'printf "notify_on=parfois\n" | "$1" "$2" global put' _ "$SHELL_UNDER_TEST" "$SCRIPT"
code 'e-mail invalide refusé' 3 sh -c 'printf "notify_url=\nnotify_email=-oX@y\n" | "$1" "$2" global put' _ "$SHELL_UNDER_TEST" "$SCRIPT"
ok 'aucune commande exécutée' test ! -e /tmp/pirate
# --- résumé quotidien ---
conf
printf '[global]\nnotify_url=http://127.0.0.1:%s/alerte\n' "$NPORT" | cat - "$VAULTSYNC_CONFIG" >"$TMP/c" && mv "$TMP/c" "$VAULTSYNC_CONFIG"
chmod 600 "$VAULTSYNC_CONFIG"
sed -i 's|^schedule=.*||' "$VAULTSYNC_CONFIG"; printf 'schedule=daily 02:00\n' >>"$VAULTSYNC_CONFIG"
code 'run avant résumé' 0 vs run web
code 'summary affiche' 0 vs summary
ok 'résumé : tout va bien' grep -q 'tout va bien (1 sauvegarde' "$TMP/out"
touch -d '3 days ago' "$VAULTSYNC_STATE_DIR/status/web"
code 'summary retard' 0 vs summary
ok 'résumé : retard signalé' grep -q 'web : EN RETARD' "$TMP/out"
: >"$TMP/notif"
code 'summary --send' 0 vs summary --send
ok 'résumé reçu' grep -q 'vaultsync : résumé|vaultsync sur .* : 1 problème' "$TMP/notif"
crontab -r 2>/dev/null
code 'summary_time enregistré' 0 sh -c 'printf "summary_time=07:45\n" | "$1" "$2" global put' _ "$SHELL_UNDER_TEST" "$SCRIPT"
ok 'ligne cron du résumé' sh -c 'crontab -l | grep -q "^45 7 \* \* \* .*summary --send.*# vaultsync:summary$"'
code 'summary_time déplacé' 0 sh -c 'printf "summary_time=21:05\n" | "$1" "$2" global put' _ "$SHELL_UNDER_TEST" "$SCRIPT"
ok 'une seule ligne, nouvelle heure' test "$(crontab -l | grep -c 'vaultsync:summary')" = 1 -a -n "$(crontab -l | grep '^5 21 ')"
code 'summary_time invalide refusé' 3 sh -c 'printf "summary_time=25:00\n" | "$1" "$2" global put' _ "$SHELL_UNDER_TEST" "$SCRIPT"
code 'summary_time vidé' 0 sh -c 'printf "summary_time=\n" | "$1" "$2" global put' _ "$SHELL_UNDER_TEST" "$SCRIPT"
ok 'ligne cron retirée' sh -c '! crontab -l 2>/dev/null | grep -q vaultsync:summary'
kill "$NSRV"

printf '%s (réessais/hooks) : %d réussi(s), %d échec(s)\n' "$SHELL_UNDER_TEST" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
