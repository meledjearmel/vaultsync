#!/bin/sh
# Tests de l'étape 7 : page web (python3), comptes, pilotage, repli statique.
# À lancer via tests/docker-test.sh.
# shellcheck disable=SC2016 # sh -c '...' : expansion voulue côté sous-shell
set -u

SHELL_UNDER_TEST=${1:-sh}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=$ROOT/bin/vaultsync
TMP=$(mktemp -d)
cleanup_web() {
	"$SHELL_UNDER_TEST" "$SCRIPT" web stop >/dev/null 2>&1
	crontab -r 2>/dev/null
	rm -rf "$TMP"
}
trap cleanup_web EXIT

export VAULTSYNC_CONFIG="$TMP/cfg/vaultsync.conf"
export VAULTSYNC_LOG_DIR="$TMP/log"
export VAULTSYNC_STATE_DIR="$TMP/state"
export VAULTSYNC_SSH="$ROOT/tests/fake-ssh"
PORT=18765
mkdir -p "$TMP/src" "$TMP/cfg"
echo a >"$TMP/src/a"
cat >"$VAULTSYNC_CONFIG" <<EOF
[global]
web_bind=127.0.0.1
web_port=$PORT

[web]
protocol=ssh
host=backup.lan
user=bk
source=$TMP/src
destination=$TMP/remote/web
schedule=daily 02:00
retries=0
on_success=echo "<b>sauvegarde</b> ok"
on_failure=curl -s https://alerte.example/hook?token=abc123

[dest:nas]
protocol=ssh
host=nas.lan
user=bk
host_key=ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl

[multi]
source=$TMP/src
destinations=nas:$TMP/remote/multi
retries=0
EOF
chmod 600 "$VAULTSYNC_CONFIG"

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
		tail -n 15 "$TMP/out" | sed 's/^/    | /'
	fi
}

# --- sous-commandes utilisées par la page ---
code 'list --porcelain' 0 vs list --porcelain
ok 'porcelain : 11 champs' test "$(awk -F '\t' '{ print NF }' "$TMP/out" | sort -u)" -eq 11
code 'status --porcelain (destinations)' 0 vs status multi --porcelain
ok 'status porcelain : 8 champs' test "$(awk -F '\t' '{ print NF }' "$TMP/out")" -eq 8
code 'dest list --porcelain' 0 vs dest list --porcelain
ok 'dest list porcelain : empreinte' grep -q 'SHA256:' "$TMP/out"
code 'show' 0 vs show web
ok 'show : paramètres' grep -q '^protocol=ssh$' "$TMP/out"
code 'disable' 0 vs disable web
ok 'disable écrit enabled=no' grep -q '^enabled=no$' "$VAULTSYNC_CONFIG"
code 'enable' 0 vs enable web
ok 'enable écrit enabled=yes' grep -q '^enabled=yes$' "$VAULTSYNC_CONFIG"
code 'enable job inconnu' 4 vs enable nope

# --- comptes ---
code 'web start sans compte -> 3' 3 vs web start
printf 'court\ncorrect-horse-1\nautre-chose-xyz\ncorrect-horse-1\ncorrect-horse-1\n' >"$TMP/pw"
"$SHELL_UNDER_TEST" "$SCRIPT" web passwd admin <"$TMP/pw" >"$TMP/out" 2>&1
ok 'web passwd' grep -q 'compte admin (admin) enregistré' "$TMP/out"
ok 'mot de passe trop court refusé' grep -q 'trop court' "$TMP/out"
ok 'confirmation différente refusée' grep -q 'diffèrent' "$TMP/out"
ok 'fichier des comptes en 600' sh -c 'ls -l "$1" | grep -q "^-rw-------"' _ "$TMP/cfg/web.passwd"
ok 'mot de passe haché (PBKDF2)' grep -q '^admin:pbkdf2_sha256\$600000\$' "$TMP/cfg/web.passwd"
ok 'mot de passe absent en clair' sh -c '! grep -rq correct-horse "$1" "$2"' _ "$TMP/cfg" "$TMP/log"
ok 'premier compte : admin' grep -q '^admin:pbkdf2_sha256.*:admin$' "$TMP/cfg/web.passwd"
# ancien format (sans rôle) : reste admin
sed -i 's/:admin$//' "$TMP/cfg/web.passwd"
code 'web users' 0 vs web users
ok 'ancien compte sans rôle = admin' grep -qx 'admin admin' "$TMP/out"
printf 'lecture-seule-12\nlecture-seule-12\n' | vs web passwd lea >"$TMP/out" 2>&1
ok 'nouveau compte : lecture par défaut' grep -q 'compte lea (lecture)' "$TMP/out"
code 'rôle inconnu refusé' 2 vs web role lea chef
code 'rôle changé' 0 vs web role lea operateur
vs web users >"$TMP/out"
ok 'rôle opérateur enregistré' grep -qx 'lea operateur' "$TMP/out"
code 'dernier admin non rétrogradable' 3 vs web role admin lecture
code 'dernier admin non supprimable' 3 vs -y web rm admin
code 'compte inconnu' 4 vs web role personne admin
code 'compte supprimé' 0 vs -y web rm lea
ok 'compte retiré du fichier' sh -c '! grep -q "^lea:" "$1"' _ "$TMP/cfg/web.passwd"
ok 'hachage admin conservé' grep -q '^admin:pbkdf2_sha256' "$TMP/cfg/web.passwd"

# --- serveur ---
code 'web start' 0 vs web start
ok 'URL affichée' grep -q "http://127.0.0.1:$PORT/" "$TMP/out"
code 'web status' 0 vs web status
code 'web start déjà démarré' 0 vs web start
ok 'message déjà démarré' grep -q 'déjà démarré' "$TMP/out"
ok 'écoute sur 127.0.0.1 uniquement' sh -c '! grep -q "0.0.0.0" "$1"' _ "$TMP/log/web.log"
ok 'code serveur en 600' sh -c 'ls -l "$1" | grep -q "^-rw-------"' _ "$TMP/state/web/server.py"

vs run multi >/dev/null 2>&1
python3 "$ROOT/tests/webclient.py" "$PORT" admin correct-horse-1 web multi nas >"$TMP/client.out" 2>&1
_wc=$?
grep 'ÉCHEC' "$TMP/client.out"
tail -n 1 "$TMP/client.out"
ok 'scénario HTTP complet' test "$_wc" -eq 0
ok 'actions journalisées par le serveur' grep -q 'action dry-run sur web par' "$TMP/log/web.log"
ok 'aucun mot de passe dans le log web' sh -c '! grep -q correct-horse "$1"' _ "$TMP/log/web.log"

# --- démarrage au boot (@reboot) ---
crontab -r 2>/dev/null
code 'web enable sans -y ni terminal -> refus' 1 vs web enable
ok 'crontab inchangé après refus' sh -c '! crontab -l 2>/dev/null | grep -q vaultsync:web'
code 'web enable' 0 vs -y web enable
ok 'ligne @reboot marquée' sh -c 'crontab -l | grep -q "^@reboot .* web start --boot .*# vaultsync:web$"'
code 'web enable idempotent' 0 vs -y web enable
ok 'une seule ligne @reboot' test "$(crontab -l | grep -c 'vaultsync:web$')" -eq 1
code 'web status signale le boot' 0 vs web status
ok 'boot affiché' grep -q 'démarrage au boot : actif' "$TMP/out"
code 'uninstall des jobs garde le boot web' 0 vs -y uninstall
ok 'ligne @reboot conservée' sh -c 'crontab -l | grep -q "vaultsync:web$"'
# redémarrage simulé : arrêt brutal (PID périmé), puis la commande @reboot
kill -9 "$(cat "$TMP/state/web/server.pid")"
sleep 1
code 'serveur tué -> status 1' 1 vs web status
crontab -l | grep 'vaultsync:web$' | sed 's/^@reboot //; s/ # vaultsync:web$//' >"$TMP/boot.sh"
code 'commande @reboot' 0 sh "$TMP/boot.sh"
code 'serveur relancé après reboot' 0 vs web status
ok 'page servie après reboot' python3 -c "import urllib.request,sys; urllib.request.urlopen('http://127.0.0.1:$PORT/login', timeout=5)"
code 'web disable' 0 vs -y web disable
ok 'ligne @reboot retirée' sh -c '! crontab -l 2>/dev/null | grep -q vaultsync:web'
code 'web disable déjà inactif' 0 vs -y web disable

code 'web stop' 0 vs web stop
code 'web status arrêté -> 1' 1 vs web status
ok 'port libéré' sh -c '! python3 -c "import socket; socket.create_connection((\"127.0.0.1\", $1), 1)" 2>/dev/null' _ "$PORT"

# --- repli statique sans python3 ---
code 'web start sans python3 -> 12' 12 env VAULTSYNC_PYTHON=python-absent "$SHELL_UNDER_TEST" "$SCRIPT" web start
ok 'page statique générée' test -f "$TMP/state/web/index.html"
ok 'page statique en 600' sh -c 'ls -l "$1" | grep -q "^-rw-------"' _ "$TMP/state/web/index.html"
rm -f "$TMP/state/web/index.html"
code 'run sans python3' 0 env VAULTSYNC_PYTHON=python-absent "$SHELL_UNDER_TEST" "$SCRIPT" run web
ok 'page statique régénérée après le job' grep -q '<td>web</td>' "$TMP/state/web/index.html"
ok 'résultat affiché' grep -q 'class="success">success' "$TMP/state/web/index.html"
ok 'contenu du log échappé' grep -q '&lt;b&gt;sauvegarde&lt;/b&gt;' "$TMP/state/web/index.html"
ok 'aucune balise injectée' sh -c '! grep -q "<b>sauvegarde" "$1"' _ "$TMP/state/web/index.html"
code 'web static' 0 vs web static


# --- création depuis la page, ouverte au réseau en HTTPS, sans configuration au départ ---
vs web stop >/dev/null 2>&1
crontab -r 2>/dev/null
IP=$(hostname -i | cut -d' ' -f1)
export VAULTSYNC_CONFIG="$TMP/neuf/vaultsync.conf" VAULTSYNC_STATE_DIR="$TMP/state2" VAULTSYNC_LOG_DIR="$TMP/log2"
unset VAULTSYNC_SSH
printf 'correct-horse-1\ncorrect-horse-1\n' | vs web passwd admin >/dev/null 2>&1
printf 'web_bind=127.0.0.1\n' | vs global put
printf 'web_port=%s\n' "$PORT" >>"$VAULTSYNC_CONFIG"
code 'web start sans job' 0 vs web start
ok 'accès réseau expliqué' grep -q 'web bind' "$TMP/out"
code 'web bind refuse toutes les interfaces' 3 vs web bind 0.0.0.0
code 'web bind' 0 vs web bind "$IP"
ok 'HTTPS sur le réseau' grep -q "https://$IP:$PORT/" "$TMP/out"
ok 'clé TLS en 600' sh -c 'ls -l "$1"/web/tls-*.pem | grep -q "^-rw-------"' _ "$TMP/state2"
ok 'http renvoyé vers https' python3 -c "
import http.client
c = http.client.HTTPConnection('$IP', $PORT, timeout=5); c.request('GET', '/'); r = c.getresponse()
assert r.status == 302 and r.getheader('Location') == 'https://$IP:$PORT/'"
python3 "$ROOT/tests/webedit.py" "https://$IP:$PORT" admin correct-horse-1 "$VAULTSYNC_CONFIG" "$TMP/src" >"$TMP/edit.out" 2>&1
_we=$?
cat "$TMP/edit.out"
ok 'création et modification depuis la page' test "$_we" -eq 0
ok 'aucun mot de passe dans les logs' sh -c '! grep -rqE "testpass|nouveau-mot" "$1"' _ "$TMP/log2"

# --- sessions conservées au redémarrage de la page ---
wget_page() { # cookie chemin -> code HTTP
	python3 -c "
import http.client, ssl, sys
c = http.client.HTTPSConnection('$IP', $PORT, context=ssl._create_unverified_context(), timeout=10)
c.request('GET', sys.argv[2], headers={'Cookie': 'vs_session=' + sys.argv[1]}); print(c.getresponse().status)" "$@"
}
COOKIE=$(python3 -c "
import http.client, ssl, urllib.parse
c = http.client.HTTPSConnection('$IP', $PORT, context=ssl._create_unverified_context(), timeout=10)
c.request('POST', '/login', urllib.parse.urlencode({'user': 'admin', 'password': 'nouveau-mot-de-passe'}),
          {'Content-Type': 'application/x-www-form-urlencoded', 'Origin': 'https://$IP:$PORT', 'Host': '$IP:$PORT'})
print(c.getresponse().getheader('Set-Cookie', '').split(';')[0].partition('=')[2])")
ok 'connexion obtenue' test -n "$COOKIE"
ok 'session valide' test "$(wget_page "$COOKIE" /)" = 200
SF=$TMP/state2/web/sessions.json
ok 'fichier des sessions en 600' sh -c 'ls -l "$1" | grep -q "^-rw-------"' _ "$SF"
ok 'jeton absent du fichier' sh -c '! grep -q "$1" "$2"' _ "$COOKIE" "$SF"
vs web stop >/dev/null 2>&1
code 'redémarrage de la page' 0 vs web start
ok 'toujours connecté après redémarrage' test "$(wget_page "$COOKIE" /)" = 200
printf 'autre-mot-de-passe-9\nautre-mot-de-passe-9\n' | vs web passwd admin >/dev/null 2>&1
ok 'mot de passe changé en ligne de commande : session fermée' test "$(wget_page "$COOKIE" /)" = 303
ok 'faux jeton refusé' test "$(wget_page 'abc' /)" = 303
vs web stop >/dev/null 2>&1

printf '%s (web) : %d réussi(s), %d échec(s)\n' "$SHELL_UNDER_TEST" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
