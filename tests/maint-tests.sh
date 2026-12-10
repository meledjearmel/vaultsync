#!/bin/sh
# Maintenance : export/import de la configuration, mise à jour depuis git.
# Usage : tests/maint-tests.sh [shell]
# shellcheck disable=SC2016 # sh -c '...' : expansion voulue côté sous-shell
set -u

SHELL_UNDER_TEST=${1:-sh}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=$ROOT/bin/vaultsync
TMP=$(mktemp -d)
trap 'crontab -r 2>/dev/null; rm -rf "$TMP"' EXIT

export VAULTSYNC_CONFIG="$TMP/conf/vaultsync.conf"
export VAULTSYNC_LOG_DIR="$TMP/log"
export VAULTSYNC_STATE_DIR="$TMP/state"
mkdir -p "$TMP/conf/secrets" "$TMP/src"
chmod 700 "$TMP/conf"
echo x >"$TMP/src/f"

PASS=0
FAIL=0
vs() { "$SHELL_UNDER_TEST" "$SCRIPT" "$@"; }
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

cat >"$VAULTSYNC_CONFIG" <<EOF
[global]
max_parallel=1

[dest:nas]
protocol=smb
host=127.0.0.1
user=tester
smb_share=backup
secrets_file=$TMP/conf/secrets/nas

[docs]
source=$TMP/src
destinations=nas:/docs
mode=archive
schedule=daily 03:00
EOF
chmod 600 "$VAULTSYNC_CONFIG"
printf 'password=motdepasse-secret\n' >"$TMP/conf/secrets/nas"
chmod 600 "$TMP/conf/secrets/nas"

# --- export ---
code 'export sur la sortie' 0 vs config export
ok 'jobs et destinations exportés' grep -q '^\[docs\]' "$TMP/out"
ok 'aucun mot de passe' sh -c '! grep -q motdepasse-secret "$1"' _ "$TMP/out"
ok 'secrets à recréer listés' grep -q "^#   $TMP/conf/secrets/nas$" "$TMP/out"
code 'export dans un fichier' 0 vs config export "$TMP/export.conf"
ok 'fichier exporté en 600' sh -c 'ls -l "$1" | grep -q "^-rw-------"' _ "$TMP/export.conf"
code 'fichier existant refusé' 2 vs config export "$TMP/export.conf"
vs config export >"$TMP/re1.conf"
cp "$TMP/export.conf" "$TMP/conf2.conf"; chmod 600 "$TMP/conf2.conf"
VAULTSYNC_CONFIG=$TMP/conf2.conf vs config export >"$TMP/re2.conf"
ok 'pas d en-tête répété après un aller-retour' test "$(grep -c 'configuration exportée' "$TMP/re2.conf")" -eq 1

# --- import ---
if command -v crontab >/dev/null 2>&1; then
	crontab -r 2>/dev/null
	vs -y install docs >/dev/null 2>&1
fi
cp "$VAULTSYNC_CONFIG" "$TMP/avant.conf"
printf '[global]\nmax_parallel=zero\n' >"$TMP/bad.conf"
code 'import invalide refusé' 3 vs config import "$TMP/bad.conf"
ok 'configuration inchangée' cmp -s "$VAULTSYNC_CONFIG" "$TMP/avant.conf"
code 'fichier absent' 2 vs config import "$TMP/nulle-part.conf"

sed -e 's/^\[docs\]/[photos]/' -e "s|secrets/nas|secrets/nas2|" "$TMP/export.conf" >"$TMP/new.conf"
code 'import valide' 0 vs config import "$TMP/new.conf"
ok 'nombre de jobs annoncé' grep -q 'configuration importée : 1 job(s)' "$TMP/out"
ok 'mot de passe manquant signalé' grep -q "^  $TMP/conf/secrets/nas2$" "$TMP/out"
ok 'ancienne configuration gardée' sh -c 'ls "$1".bak-* >/dev/null 2>&1' _ "$VAULTSYNC_CONFIG"
ok 'nouvelle configuration en place' grep -q '^\[photos\]' "$VAULTSYNC_CONFIG"
ok 'configuration en 600' sh -c 'ls -l "$1" | grep -q "^-rw-------"' _ "$VAULTSYNC_CONFIG"
if command -v crontab >/dev/null 2>&1; then
	crontab -l >"$TMP/out" 2>&1
	ok 'ligne cron du job disparu retirée' sh -c '! grep -q "vaultsync:job=docs" "$1"' _ "$TMP/out"
fi

# --- mise à jour depuis git ---
if command -v git >/dev/null 2>&1; then
	export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
	mkdir -p "$TMP/origin"
	cp -R "$ROOT/bin" "$ROOT/lib" "$ROOT/share" "$ROOT/install.sh" "$ROOT/vaultsync.conf.example" "$TMP/origin/"
	(cd "$TMP/origin" && git init -q -b main && git add -A && git commit -q -m v1)
	git clone -q "$TMP/origin" "$TMP/work"
	sh "$TMP/work/install.sh" --prefix "$TMP/p" >/dev/null
	P_SH=$SHELL_UNDER_TEST; P_BIN=$TMP/p/bin/vaultsync
	ok 'origine notée à l installation' grep -q "^$TMP/work	" "$TMP/p/share/vaultsync/source"
	code 'vérification : à jour' 0 "$P_SH" "$P_BIN" self-update --check
	ok 'à jour annoncé' grep -q '^à jour' "$TMP/out"
	(cd "$TMP/origin" && sed -i "s/^VERSION=.*/VERSION='9.9.9'/" lib/vaultsync/core.sh && git commit -q -am 'version 9.9.9')
	code 'vérification : mise à jour disponible' 0 "$P_SH" "$P_BIN" self-update --check
	ok 'détail des changements' grep -q 'version 9.9.9' "$TMP/out"
	ok 'rien installé par --check' sh -c '! "$1" -V | grep -q 9.9.9' _ "$TMP/p/bin/vaultsync"
	echo modif >>"$TMP/work/install.sh"
	code 'modifications locales : refus' 8 "$P_SH" "$P_BIN" self-update
	(cd "$TMP/work" && git checkout -q -- install.sh)
	code 'mise à jour' 0 "$P_SH" "$P_BIN" self-update
	ok 'nouvelle version installée' sh -c '"$1" -V | grep -q 9.9.9' _ "$TMP/p/bin/vaultsync"
	ok 'commit installé noté' grep -q "	$(git -C "$TMP/work" rev-parse --short HEAD)$" "$TMP/p/share/vaultsync/source"
	rm -f "$TMP/p/share/vaultsync/source"
	code 'origine inconnue expliquée' 3 "$P_SH" "$P_BIN" self-update --check
fi

# --- duplication d'un job ---
export VAULTSYNC_CONFIG="$TMP/dup.conf"
cat >"$VAULTSYNC_CONFIG" <<EOF
[dest:nas]
protocol=smb
host=127.0.0.1
user=tester
smb_share=backup
secrets_file=$TMP/conf/secrets/nas

[dest:off]
protocol=smb
host=127.0.0.2
user=tester
smb_share=backup
secrets_file=$TMP/conf/secrets/nas

[docs]
source=$TMP/src
destinations=nas:/srv/docs,off:/web:full@mon+thu+archive@sun
mode=archive
schedule=daily 03:00
exclude=*.tmp

[own]
protocol=smb
host=127.0.0.1
user=tester
smb_share=backup
secrets_file=$TMP/conf/secrets/nas
source=$TMP/src
destination=sauvegardes/own
mode=archive

[base]
db_type=mysql
db_user=root
db_secrets_file=$TMP/conf/secrets/db-base
source=$TMP/dumps/base
destinations=nas:/bases
mode=archive
EOF
chmod 600 "$VAULTSYNC_CONFIG"
printf 'password=db-secret\n' >"$TMP/conf/secrets/db-base"; chmod 600 "$TMP/conf/secrets/db-base"
sec() { awk -v s="[$1]" '$0 == s { f = 1; next } /^\[/ { f = 0 } f' "$VAULTSYNC_CONFIG"; }
code 'job copy' 0 vs job copy docs docs2
ok 'copie : message' grep -q 'désactivé' "$TMP/out"
sec docs2 >"$TMP/out"
ok 'copie : dossiers changés, modes gardés' grep -qx 'destinations=nas:/srv/docs2,off:/web-docs2:full@mon+thu+archive@sun' "$TMP/out"
sec docs2 >"$TMP/out"
ok 'copie : désactivée' grep -qx 'enabled=no' "$TMP/out"
ok 'copie : réglages repris' grep -qx 'exclude=\*.tmp' "$TMP/out"
ok 'copie : planification reprise' grep -qx 'schedule=daily 03:00' "$TMP/out"
sec docs >"$TMP/out"
ok 'copie : original intact' grep -qx 'destinations=nas:/srv/docs,off:/web:full@mon+thu+archive@sun' "$TMP/out"
code 'copie : configuration valide' 0 vs check
code 'job copy : connexion propre' 0 vs job copy own own2
sec own2 >"$TMP/out"
ok 'copie : dossier propre changé' grep -qx 'destination=sauvegardes/own2' "$TMP/out"
code 'job copy : base de données' 0 vs job copy base base2
sec base2 >"$TMP/out"
ok 'copie : dossier des exports propre' grep -qx "source=$TMP/dumps/base2" "$TMP/out"
ok 'copie : secrets de la base copiés' grep -qx "db_secrets_file=$TMP/secrets/db-base2" "$TMP/out"
ok 'copie : fichier de secrets en 600' sh -c 'ls -l "$1" | grep -q "^-rw-------"' _ "$TMP/secrets/db-base2"
code 'job copy : nom déjà pris' 3 vs job copy docs own
code 'job copy : job inconnu' 4 vs job copy absent x
code 'job copy : nom invalide' 2 vs job copy docs '../x'

printf '%s : %d réussi(s), %d échec(s)\n' "$SHELL_UNDER_TEST (maintenance)" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
