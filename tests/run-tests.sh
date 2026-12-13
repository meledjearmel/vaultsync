#!/bin/sh
# Tests de vaultsync. Usage : tests/run-tests.sh [shell]   (défaut : sh)
# Exemple : tests/run-tests.sh dash ; tests/run-tests.sh bash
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
export VAULTSYNC_POLL=1
export VAULTSYNC_SSH="$ROOT/tests/fake-ssh"
mkdir -p "$TMP/src" "$TMP/remote"
echo data >"$TMP/src/f.txt"

PASS=0
FAIL=0

vs() { "$SHELL_UNDER_TEST" "$SCRIPT" "$@"; }

check() { # description code_attendu commande...
	_desc=$1; _want=$2; shift 2
	"$@" >"$TMP/out" 2>&1
	_got=$?
	if [ "$_got" -eq "$_want" ]; then
		PASS=$((PASS + 1))
	else
		FAIL=$((FAIL + 1))
		printf 'ÉCHEC : %s (attendu %s, obtenu %s)\n' "$_desc" "$_want" "$_got"
		sed 's/^/    | /' "$TMP/out"
	fi
}

contains() { # description motif
	if grep -q -- "$2" "$TMP/out"; then
		PASS=$((PASS + 1))
	else
		FAIL=$((FAIL + 1))
		printf 'ÉCHEC : %s (motif absent : %s)\n' "$1" "$2"
		sed 's/^/    | /' "$TMP/out"
	fi
}

assert() { # description commande...
	_desc=$1; shift
	if "$@"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'ÉCHEC : %s\n' "$_desc"; fi
}

write_conf() { cat >"$VAULTSYNC_CONFIG"; chmod 600 "$VAULTSYNC_CONFIG"; }

valid_conf() {
	write_conf <<EOF
[global]
max_parallel=1
queue_timeout=2

[web]
protocol=ssh
host=backup.lan
user=bk
source=$TMP/src
destination=$TMP/remote/web
mode=incremental@mon-sat,archive@sun
schedule=daily 02:30

[off]
enabled=no
protocol=ssh
host=10.0.0.2
user=bk
source=$TMP/src
destination=$TMP/remote/off
schedule=weekly sun 03:05
EOF
}

# --- usage ---
check 'sans argument -> usage' 2 vs
check 'aide' 0 vs -h
check 'commande inconnue' 2 vs frobnicate
check 'run sans job' 2 vs run
check 'nom de job invalide' 2 vs run '../x'

# --- configuration ---
check 'config absente' 3 vs list
valid_conf
check 'config valide' 0 vs check
contains 'nombre de jobs' '2 job'
check 'list' 0 vs list
contains 'list affiche web' '^web '
check 'status détaillé' 0 vs status off
contains 'traduction cron weekly' '5 3 \* \* 0'
check 'job inconnu' 4 vs run nope
check 'job désactivé' 5 vs run off
check 'dry-run d un job désactivé autorisé' 0 vs dry-run off

write_conf <<EOF
[web]
protocol=ssh
foo=bar
EOF
check 'clé inconnue' 3 vs check
contains 'message clé inconnue' 'clé inconnue'

write_conf <<EOF
[web]
protocol=gopher
host=h
user=u
source=relative
destination=/
mode=weekly
schedule=daily 25:00
EOF
check 'valeurs invalides' 3 vs check
contains 'protocole' 'protocol inconnu'
contains 'source relative' 'chemin absolu'
contains 'destination racine' 'destination refusée'
contains 'mode' 'mode invalide'
contains 'schedule' 'schedule invalide'

write_conf <<EOF
[web]
protocol=ssh
[web]
protocol=ssh
EOF
check 'section en double' 3 vs check

write_conf <<EOF
[global]
web_bind=0.0.0.0
EOF
check 'web_bind 0.0.0.0 refusé' 3 vs check

valid_conf
chmod 666 "$VAULTSYNC_CONFIG"
# shellcheck disable=SC2012
if ls -l "$VAULTSYNC_CONFIG" | cut -c1-10 | grep -q 'w.$'; then
	check 'config modifiable par tous refusée' 3 vs check
fi
chmod 600 "$VAULTSYNC_CONFIG"

# --- exécution, logs, statut ---
check 'run' 0 vs run web
check 'statut enregistré' 0 vs status web
contains 'last_status success' 'last_status *: success'
assert 'log global présent' test -s "$VAULTSYNC_LOG_DIR/vaultsync.log"
assert 'log du run présent' test -n "$(find "$VAULTSYNC_LOG_DIR/jobs/web" -name '*.log')"
assert 'verrous libérés' test -z "$(ls "$VAULTSYNC_STATE_DIR/locks")"

# --- récapitulatif horodaté et historique ---
RECAP=$(find "$VAULTSYNC_LOG_DIR/jobs/web" -name '*.recap.txt' | head -n 1)
assert 'récapitulatif écrit' test -s "$RECAP"
assert 'récap : en-tête' grep -q "^Job          : web" "$RECAP"
assert 'récap : déclencheur manuel' grep -q '^Déclencheur  : manuel' "$RECAP"
assert 'récap : début horodaté' grep -q '^\[[0-9][0-9]/[0-9][0-9]/[0-9]\{4\} [0-9:]\{8\}\] DÉBUT$' "$RECAP"
assert 'récap : bilan' grep -q 'BILAN : 1 destination(s) réussie(s), 0 en erreur' "$RECAP"
assert 'récap : fin' grep -q 'FIN : RÉUSSI - code 0' "$RECAP"
assert 'index history.tsv' grep -q '	web	success	0	' "$VAULTSYNC_LOG_DIR/history.tsv"
check 'history' 0 vs history
contains 'history : ligne du job' ' web .* réussi '
check 'recap' 0 vs recap web
contains 'recap affiché' 'RÉCAPITULATIF'
check 'recap job inconnu' 4 vs recap nope
check 'dry-run' 0 env VAULTSYNC_TRIGGER='page web (admin)' "$SHELL_UNDER_TEST" "$SCRIPT" dry-run web
assert 'dry-run dans l historique' grep -q '	web	dry-run	0	.*page web (admin)' "$VAULTSYNC_LOG_DIR/history.tsv"

# --- les journaux suivent la sauvegarde sur la destination ---
JD=$TMP/remote/web/journaux
assert 'journaux/ créé sur la destination' test -d "$JD"
assert 'récap copié sur la destination' sh -c 'grep -l "FIN : RÉUSSI" "$1"/*.recap.txt | grep -q .' _ "$JD"
assert 'journal détaillé copié' sh -c 'ls "$1"/*[0-9].log | grep -q .' _ "$JD"
assert 'récap local : copie notée' grep -q 'journaux copiés dans journaux/ sur : web' "$RECAP"
assert 'dry-run : rien copié' sh -c '! ls "$1" | grep -q dry-run' _ "$JD"
assert 'restore list : journaux/ ignoré' sh -c '! "$1" "$2" restore list web 2>/dev/null | grep -q journaux' _ "$SHELL_UNDER_TEST" "$SCRIPT"
# rétention : les journaux suivent retention_days, comme les sauvegardes
write_conf <<EOF
[jr]
protocol=ssh
host=h
user=u
source=$TMP/src
destination=$TMP/remote/jr
retention_days=7
EOF
mkdir -p "$TMP/remote/jr/journaux"
: >"$TMP/remote/jr/journaux/20200101-000000-1.log"
: >"$TMP/remote/jr/journaux/20200101-000000-1.recap.txt"
: >"$TMP/remote/jr/journaux/notes.txt"
check 'run avec rétention' 0 vs run jr
assert 'rétention : vieux journaux supprimés' test ! -e "$TMP/remote/jr/journaux/20200101-000000-1.log" -a ! -e "$TMP/remote/jr/journaux/20200101-000000-1.recap.txt"
assert 'rétention : fichier étranger conservé' test -e "$TMP/remote/jr/journaux/notes.txt"
assert 'rétention : journal du jour présent' sh -c 'ls "$1"/*.recap.txt | grep -q .' _ "$TMP/remote/jr/journaux"
valid_conf
# fichiers que rsync n'a pas pu lire : listés dans le bilan avec la raison
cat >"$TMP/rsync.err" <<'EOF'
rsync: [sender] send_files failed to open "/src/BALANCE 2021.xlsx": Permission denied (13)
rsync: [sender] read errors mapping "/src/video.mp4": Input/output error (5)
file has vanished: "/src/tmp/x.lock"
rsync error: some files/attrs were not transferred (see previous errors) (code 23)
EOF
assert 'échecs rsync analysés' sh -c '
	. "$1/lib/vaultsync/core.sh"; . "$1/lib/vaultsync/recap.sh"
	RECAP_FILE=$2/r.txt RECAP_FAILS=$2/r.fails; : >"$RECAP_FAILS"
	recap_rsync_fails "$2/rsync.err"
	grep -q "^/src/BALANCE 2021.xlsx	Permission denied	" "$RECAP_FAILS" &&
	grep -q "^/src/video.mp4	Input/output error	" "$RECAP_FAILS" &&
	grep -q "^/src/tmp/x.lock	disparu pendant la copie	" "$RECAP_FAILS" &&
	[ "$(wc -l <"$RECAP_FAILS")" -eq 3 ]' _ "$ROOT" "$TMP"

# --- verrous ---
sleep 30 &
HOLDER=$!
mkdir -p "$VAULTSYNC_STATE_DIR/locks/job.web"
echo "$HOLDER" >"$VAULTSYNC_STATE_DIR/locks/job.web/pid"
check 'verrou du job tenu -> code 6' 6 vs run web
rm -rf "$VAULTSYNC_STATE_DIR/locks/job.web"

mkdir -p "$VAULTSYNC_STATE_DIR/locks/global.1"
echo "$HOLDER" >"$VAULTSYNC_STATE_DIR/locks/global.1/pid"
check 'verrou global tenu -> attente puis code 7' 7 vs run web
assert 'attente journalisée' grep -q 'en attente du verrou global' "$VAULTSYNC_LOG_DIR/vaultsync.log"
rm -rf "$VAULTSYNC_STATE_DIR/locks/global.1"
kill "$HOLDER" 2>/dev/null

mkdir -p "$VAULTSYNC_STATE_DIR/locks/job.web"
echo 999999 >"$VAULTSYNC_STATE_DIR/locks/job.web/pid"
check 'verrou orphelin repris' 0 vs run web
# même PID, mais autre processus (redémarrage de la machine)
mkdir -p "$VAULTSYNC_STATE_DIR/locks/job.web"
echo "$HOLDER" >"$VAULTSYNC_STATE_DIR/locks/job.web/pid"
echo 'autre-demarrage 1' >"$VAULTSYNC_STATE_DIR/locks/job.web/id"
check 'verrou : PID réutilisé après redémarrage' 0 vs run web
# fichier pid vidé par une coupure de courant
mkdir -p "$VAULTSYNC_STATE_DIR/locks/job.web"
: >"$VAULTSYNC_STATE_DIR/locks/job.web/pid"
check 'verrou : pid vide récent respecté' 6 vs run web
touch -d '10 minutes ago' "$VAULTSYNC_STATE_DIR/locks/job.web"
check 'verrou : pid vide ancien repris' 0 vs run web

# --- rotation du log global ---
write_conf <<EOF
[global]
log_max_kb=1
log_keep=2
[web]
protocol=ssh
host=h
user=u
source=$TMP/src
destination=$TMP/remote/d
EOF
i=0
while [ $i -lt 15 ]; do vs -q run web >/dev/null 2>&1; i=$((i + 1)); done
assert 'rotation : .1 créé' test -f "$VAULTSYNC_LOG_DIR/vaultsync.log.1"
assert 'rotation : log_keep=2 respecté' test ! -f "$VAULTSYNC_LOG_DIR/vaultsync.log.3"

# --- install.sh : copie installée utilisable hors du dépôt ---
P=$TMP/prefix
check 'install.sh' 0 "$SHELL_UNDER_TEST" "$ROOT/install.sh" --prefix "$P"
assert 'binaire installé' test -x "$P/bin/vaultsync"
assert 'modules installés' test -f "$P/lib/vaultsync/engines/rsync.sh"
assert 'serveur web installé' test -f "$P/share/vaultsync/web/server.py"
assert 'feuille de style installée' test -f "$P/share/vaultsync/web/style.css"
assert 'exemple installé' test -f "$P/share/vaultsync/vaultsync.conf.example"
check 'version depuis la copie installée' 0 "$SHELL_UNDER_TEST" "$P/bin/vaultsync" -V
contains 'version affichée' '^vaultsync '
valid_conf
check 'dry-run depuis la copie installée' 0 "$SHELL_UNDER_TEST" "$P/bin/vaultsync" dry-run web
mkdir -p "$TMP/lnk"
ln -s "$P/bin/vaultsync" "$TMP/lnk/vaultsync"
check 'lancé via un lien symbolique' 0 "$TMP/lnk/vaultsync" -V
check 'lancé via le PATH' 0 env PATH="$TMP/lnk:$PATH" vaultsync -V
check 'modules absents -> 12' 12 env VAULTSYNC_LIBDIR="$TMP/nulle-part" "$SHELL_UNDER_TEST" "$P/bin/vaultsync" -V
contains 'message clair' 'modules introuvables'
check 'réinstallation' 0 "$SHELL_UNDER_TEST" "$ROOT/install.sh" --prefix "$P"
assert 'pas de dossier temporaire laissé' sh -c '! ls -d "$1"/lib/vaultsync.* "$1"/share/vaultsync.* 2>/dev/null | grep -q .' _ "$P"
check 'désinstallation' 0 "$SHELL_UNDER_TEST" "$ROOT/install.sh" --prefix "$P" --uninstall
assert 'fichiers retirés' test ! -e "$P/bin/vaultsync" -a ! -e "$P/lib/vaultsync" -a ! -e "$P/share/vaultsync"
assert 'configuration conservée' test -f "$VAULTSYNC_CONFIG"
check 'préfixe relatif refusé' 2 "$SHELL_UNDER_TEST" "$ROOT/install.sh" --prefix rel

printf '%s : %d réussi(s), %d échec(s)\n' "$SHELL_UNDER_TEST" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
