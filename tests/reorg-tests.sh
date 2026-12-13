#!/bin/sh
# Rangement des sauvegardes sous fichiers/ et bases/ (reorganize).
# Usage : tests/reorg-tests.sh [shell]
# shellcheck disable=SC2016 # sh -c '...' : expansion voulue côté sous-shell
set -u

SHELL_UNDER_TEST=${1:-sh}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=$ROOT/bin/vaultsync
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

export VAULTSYNC_CONFIG="$TMP/conf/vaultsync.conf"
export VAULTSYNC_LOG_DIR="$TMP/log"
export VAULTSYNC_STATE_DIR="$TMP/state"
export VAULTSYNC_SSH="$ROOT/tests/fake-ssh"
mkdir -p "$TMP/conf" "$TMP/r" "$TMP/src"
chmod 700 "$TMP/conf"
echo x >"$TMP/src/f"
R=$TMP/r

PASS=0
FAIL=0
vs() { (cd "$R" && "$SHELL_UNDER_TEST" "$SCRIPT" "$@"); }
code() { # description code_attendu commande...
	_d=$1; _w=$2; shift 2
	"$@" >"$TMP/out" 2>&1 </dev/null
	_g=$?
	if [ "$_g" -eq "$_w" ]; then PASS=$((PASS + 1)); else
		FAIL=$((FAIL + 1)); printf 'ÉCHEC : %s (attendu %s, obtenu %s)\n' "$_d" "$_w" "$_g"
		sed 's/^/    | /' "$TMP/out"
	fi
}
ok() { _d=$1; shift; if "$@"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'ÉCHEC : %s\n' "$_d"; sed 's/^/    | /' "$TMP/out"; fi; }
sec() { awk -v s="[$1]" '$0 == s { f = 1; next } /^\[/ { f = 0 } f' "$VAULTSYNC_CONFIG"; }

KEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl'
cat >"$VAULTSYNC_CONFIG" <<EOF
[dest:loc]
protocol=ssh
host=b
user=bk
host_key=$KEY

[web]
source=$TMP/src
destinations=loc
mode=incremental

[site]
source=$TMP/src
destinations=loc:$R/backup/site:archive@sun+full@mon+thu
mode=incremental

[base]
source=$TMP/dumps
db_type=mysql
destinations=loc
mode=archive

[deja]
source=$TMP/src
destinations=loc:$R/backup/fichiers/deja
mode=incremental

[propre]
protocol=ssh
host=b
user=bk
source=$TMP/src
destination=$R/vieux/propre
mode=incremental
EOF
chmod 600 "$VAULTSYNC_CONFIG"

# sauvegardes existantes, à l'ancien emplacement
mkdir -p "$R/web/current" "$R/backup/site/archives" "$R/base/current" "$R/vieux/propre/current" "$R/backup/fichiers/deja"
echo w >"$R/web/current/a"; echo s >"$R/backup/site/archives/s.tar.gz"; echo b >"$R/base/current/shop.sql.gz"
echo p >"$R/vieux/propre/current/p"

code 'aperçu' 0 vs reorganize
ok 'aperçu : job à chemin implicite' grep -q '^web : loc : web -> fichiers/web$' "$TMP/out"
ok 'aperçu : base sous bases/' grep -q '^base : loc : base -> bases/base$' "$TMP/out"
ok 'aperçu : chemin explicite' grep -q "^site : loc : $R/backup/site -> $R/backup/fichiers/site$" "$TMP/out"
ok 'aperçu : connexion propre' grep -q "^propre : destination du job : $R/vieux/propre -> $R/vieux/fichiers/propre$" "$TMP/out"
ok 'aperçu : déjà rangé ignoré' sh -c '! grep -q "^deja" "$1"' _ "$TMP/out"
ok 'aperçu : rien déplacé' test -d "$R/web/current"
cp "$VAULTSYNC_CONFIG" "$TMP/before.conf"
ok 'aperçu : configuration intacte' cmp -s "$TMP/before.conf" "$VAULTSYNC_CONFIG"

mkdir -p "$VAULTSYNC_STATE_DIR/locks/job.site"; echo $$ >"$VAULTSYNC_STATE_DIR/locks/job.site/pid"
code 'job en cours : signalé' 9 vs reorganize --apply site
ok 'job en cours : rien déplacé' test -d "$R/backup/site/archives"
rm -rf "$VAULTSYNC_STATE_DIR/locks/job.site"

code 'rangement' 0 vs reorganize --apply
ok 'fichiers déplacés' test "$(cat "$R/fichiers/web/current/a" 2>/dev/null)" = w
ok 'ancien dossier parti' test ! -e "$R/web"
ok 'base déplacée' test -s "$R/bases/base/current/shop.sql.gz"
ok 'chemin explicite déplacé' test -s "$R/backup/fichiers/site/archives/s.tar.gz"
ok 'connexion propre déplacée' test -s "$R/vieux/fichiers/propre/current/p"
sec site >"$TMP/out"
ok 'config : nouveau chemin, modes gardés' grep -qx "destinations=loc:$R/backup/fichiers/site:archive@sun+full@mon+thu" "$TMP/out"
sec web >"$TMP/out"
ok 'config : chemin implicite écrit en clair' grep -qx 'destinations=loc:fichiers/web' "$TMP/out"
sec propre >"$TMP/out"
ok 'config : destination propre' grep -qx "destination=$R/vieux/fichiers/propre" "$TMP/out"
code 'configuration valide' 0 vs check
code 'deuxième passage : rien à faire' 0 vs reorganize
ok 'tout est rangé' grep -q 'Tout est déjà rangé' "$TMP/out"

code 'run après rangement' 0 vs run web
ok 'run écrit au nouvel endroit' sh -c 'ls "$1"/fichiers/web/incremental/*/f >/dev/null 2>&1' _ "$R"
ok 'rien recréé à l ancien endroit' test ! -e "$R/web"

# conflit : le nouveau dossier existe déjà
cat >>"$VAULTSYNC_CONFIG" <<EOF

[conflit]
source=$TMP/src
destinations=loc:$R/c/conflit
mode=incremental
EOF
mkdir -p "$R/c/conflit/current" "$R/c/fichiers/conflit"
code 'conflit signalé' 9 vs reorganize --apply conflit
ok 'conflit : message' grep -q 'existe déjà' "$TMP/out"
ok 'conflit : rien déplacé' test -d "$R/c/conflit/current"
sec conflit >"$TMP/out"
ok 'conflit : configuration gardée' grep -qx "destinations=loc:$R/c/conflit" "$TMP/out"

# nouveau job sans dossier : directement au bon endroit
cat >>"$VAULTSYNC_CONFIG" <<EOF

[neuf]
source=$TMP/src
destinations=loc
mode=incremental
EOF
code 'nouveau job' 0 vs run neuf
ok 'nouveau job sous fichiers/' sh -c 'ls "$1"/fichiers/neuf/incremental/*/f >/dev/null 2>&1' _ "$R"
code 'job inconnu' 4 vs reorganize absent

printf '%s : %d réussi(s), %d échec(s)\n' "$SHELL_UNDER_TEST (rangement)" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
