#!/bin/sh
# Tests des transferts SSH/rsync (étape 2), avec un faux ssh local.
# Nécessite rsync, tar, gpg : à lancer via tests/docker-test.sh.
# shellcheck disable=SC2016 # sh -c '...' "$1" : expansion voulue côté sous-shell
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
export GNUPGHOME="$TMP/gnupg"

SRC=$TMP/src
DST=$TMP/remote/web
PASS=0
FAIL=0

vs() { "$SHELL_UNDER_TEST" "$SCRIPT" "$@"; }
last_inc() { ls -1 "$1/incremental" 2>/dev/null | grep -x "[0-9]\{8\}-[0-9]\{6\}" | tail -n 1; }

ok() { # description commande...
	_d=$1; shift
	if "$@"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'ÉCHEC : %s\n' "$_d"; fi
}

code() { # description code_attendu commande...
	_d=$1; _w=$2; shift 2
	"$@" >"$TMP/out" 2>&1
	_g=$?
	if [ "$_g" -eq "$_w" ]; then PASS=$((PASS + 1)); else
		FAIL=$((FAIL + 1)); printf 'ÉCHEC : %s (attendu %s, obtenu %s)\n' "$_d" "$_w" "$_g"
		sed 's/^/    | /' "$TMP/out"
	fi
}

conf() { # mode [options supplémentaires...]
	_m=$1; shift
	{
		printf '[web]\nprotocol=ssh\nhost=backup.lan\nuser=bk\n'
		printf 'source=%s\ndestination=%s\nmode=%s\n' "$SRC" "$DST" "$_m"
		printf 'retries=0\n'
		for _o in "$@"; do printf '%s\n' "$_o"; done
	} >"$VAULTSYNC_CONFIG"
	chmod 600 "$VAULTSYNC_CONFIG"
}

reset() {
	rm -rf "$SRC" "$TMP/remote"
	mkdir -p "$SRC/sub" "$TMP/remote"
	echo v1 >"$SRC/a.txt"
	echo b >"$SRC/sub/b.txt"
	echo tmp >"$SRC/x.tmp"
}

# --- epoch_to_stamp contre date -u ---
for t in 0 951782400 1700000000 4102444799; do
	got=$(VAULTSYNC_LIB=1 VAULTSYNC_LIBDIR="$ROOT/lib/vaultsync" "$SHELL_UNDER_TEST" -c ". '$SCRIPT'; epoch_to_stamp $t")
	ok "epoch_to_stamp $t" test "$got" = "$(date -u -d "@$t" '+%Y%m%d-%H%M%S')"
done

# --- incrémental ---
reset
conf incremental 'exclude=*.tmp, cache/'
code 'dry-run incrémental' 0 vs dry-run web
ok 'dry-run : rien copié' test ! -e "$DST"
ok 'dry-run : affiche a.txt' grep -q 'a.txt' "$TMP/out"
code 'run incrémental' 0 vs run web
I1=$(last_inc "$DST")
ok 'dossier du jour incremental/STAMP' test -n "$I1"
ok 'a.txt copié' test "$(cat "$DST/incremental/$I1/a.txt")" = v1
ok 'sous-dossier copié' test -f "$DST/incremental/$I1/sub/b.txt"
ok 'exclusion *.tmp' test ! -e "$DST/incremental/$I1/x.tmp"
ok 'stats journalisées' grep -q 'fichiers transférés' "$VAULTSYNC_LOG_DIR/vaultsync.log"
ok 'pas de current ni history' test ! -e "$DST/current" -a ! -e "$DST/history"
sleep 1
echo v2 >"$SRC/a.txt"
rm "$SRC/sub/b.txt"
code 'dry-run incrémental 2' 0 vs dry-run web
ok 'dry-run 2 : seul le modifié annoncé' sh -c 'grep -q "a.txt" "$1" && ! grep -q "sub/b.txt" "$1"' _ "$TMP/out"
code 'run incrémental 2' 0 vs run web
I2=$(last_inc "$DST")
ok 'un nouveau dossier par exécution' test "$I2" != "$I1"
ok 'a.txt à jour dans le nouveau dossier' test "$(cat "$DST/incremental/$I2/a.txt")" = v2
ok 'ancienne version dans le dossier précédent' test "$(cat "$DST/incremental/$I1/a.txt")" = v1
ok 'b.txt supprimé : absent du nouveau dossier' test ! -e "$DST/incremental/$I2/sub/b.txt"
ok 'b.txt gardé dans le dossier précédent' test -f "$DST/incremental/$I1/sub/b.txt"
echo c >"$SRC/sub/c.txt"
sleep 1
code 'run incrémental 3' 0 vs run web
I3=$(last_inc "$DST")
ok 'inchangé en lien dur (pas de place en plus)' test "$(stat -c %i "$DST/incremental/$I2/a.txt")" = "$(stat -c %i "$DST/incremental/$I3/a.txt")"
ok 'aucun .partial restant' test -z "$(find "$DST/incremental" -name '*.partial')"

# ancienne organisation (current/) : reprise comme base, liens durs vers elle
reset
mkdir -p "$DST/current/sub"
cp "$SRC/a.txt" "$DST/current/a.txt"
touch -r "$SRC/a.txt" "$DST/current/a.txt"
conf incremental
code 'migration depuis current/' 0 vs run web
ok 'migration : lien dur vers current' test "$(stat -c %i "$DST/current/a.txt")" = "$(stat -c %i "$DST/incremental/$(last_inc "$DST")/a.txt")"
ok 'migration : current listé pour la restauration' sh -c '"$@" restore list web | grep -q current' _ "$SHELL_UNDER_TEST" "$SCRIPT"

# --- full ---
reset
conf full
code 'run full 1' 0 vs run web
sleep 1
code 'run full 2' 0 vs run web
ok 'deux copies complètes' test "$(find "$DST/full" -mindepth 1 -maxdepth 1 | wc -l)" -eq 2
ok 'aucun .partial restant' test -z "$(find "$DST/full" -name '*.partial')"
set -- "$DST"/full/*/a.txt
ok 'liens durs entre copies' test "$(stat -c %i "$1")" = "$(stat -c %i "$2")"

# --- archive ---
reset
conf archive 'exclude=*.tmp'
code 'dry-run archive' 0 vs dry-run web
ok 'dry-run archive : rien créé' test ! -e "$DST"
code 'run archive' 0 vs run web
set -- "$DST"/archives/web-*.tar.gz
ok 'archive créée' test -f "$1"
ok 'checksum envoyé' test -f "$1.sha256"
ok 'archive lisible et contient a.txt' sh -c 'tar -tzf "$1" | grep -q "src/a.txt"' _ "$1"
ok 'exclusion dans l archive' sh -c '! tar -tzf "$1" | grep -q "x.tmp"' _ "$1"
ok 'intégrité vérifiée' grep -q 'intégrité vérifiée (sha256)' "$VAULTSYNC_LOG_DIR/vaultsync.log"

# --- archive chiffrée ---
mkdir -p "$GNUPGHOME"; chmod 700 "$GNUPGHOME"
gpg --batch --passphrase '' --quick-gen-key test@vaultsync.invalid default default never >/dev/null 2>&1
reset
conf archive 'gpg=yes' 'gpg_recipient=test@vaultsync.invalid'
code 'run archive gpg' 0 vs run web
set -- "$DST"/archives/web-*.tar.gz.gpg
ok 'archive chiffrée créée' test -f "$1"
ok 'archive déchiffrable' sh -c 'gpg --batch -d "$1" 2>/dev/null | tar -tz | grep -q a.txt' _ "$1"
ok 'pas d archive en clair' test -z "$(find "$DST/archives" -name '*.tar.gz')"

# --- modes combinés ---
reset
conf 'incremental,archive'
code 'run incrémental+archive' 0 vs run web
ok 'combiné : incrémental' test -f "$DST/incremental/$(last_inc "$DST")/a.txt"
ok 'combiné : archive' test -n "$(find "$DST/archives" -name 'web-*.tar.gz')"

# --- rétention ---
reset
conf incremental 'retention_days=7'
code 'run avant rétention' 0 vs run web
mkdir -p "$DST/history/20200101-000000" "$DST/full/20200101-000000" "$DST/full/20200102-000000" \
	"$DST/full/20200103-000000.partial" "$DST/archives" "$DST/incremental/20200101-000000" "$DST/incremental/20200103-000000.partial"
for f in web-20200101-000000.tar.gz web-20200101-000000.tar.gz.sha256 web-20200105-000000.tar.gz \
	web2-20200101-000000.tar.gz notes.txt; do
	: >"$DST/archives/$f"
done
: >"$DST/foreign.txt"
code 'dry-run rétention' 0 vs dry-run web
ok 'dry-run annonce history' grep -q 'supprimerait.*history/20200101-000000' "$TMP/out"
ok 'dry-run ne supprime rien' test -d "$DST/history/20200101-000000"
code 'run rétention' 0 vs run web
ok 'vieil history supprimé' test ! -e "$DST/history/20200101-000000"
ok 'vieille copie complète supprimée' test ! -e "$DST/full/20200101-000000"
ok 'copie complète la plus récente gardée' test -d "$DST/full/20200102-000000"
ok '.partial orphelin supprimé' test ! -e "$DST/full/20200103-000000.partial"
ok 'vieille archive supprimée' test ! -e "$DST/archives/web-20200101-000000.tar.gz"
ok 'son checksum aussi' test ! -e "$DST/archives/web-20200101-000000.tar.gz.sha256"
ok 'archive la plus récente gardée' test -e "$DST/archives/web-20200105-000000.tar.gz"
ok 'archive d un autre job intacte' test -e "$DST/archives/web2-20200101-000000.tar.gz"
ok 'fichier étranger intact' test -e "$DST/archives/notes.txt"
ok 'fichier hors périmètre intact' test -e "$DST/foreign.txt"
ok 'incrémental du jour intact' test -f "$DST/incremental/$(last_inc "$DST")/a.txt"
ok 'vieux incrémental supprimé' test ! -e "$DST/incremental/20200101-000000"
ok '.partial incrémental orphelin supprimé' test ! -e "$DST/incremental/20200103-000000.partial"

# --- erreurs ---
reset
conf incremental
code 'connexion refusée -> 9' 9 env FAKESSH_ERR='ssh: connect to host backup.lan port 22: Connection refused' \
	"$SHELL_UNDER_TEST" "$SCRIPT" run web
code 'authentification refusée -> 10' 10 env FAKESSH_ERR='bk@backup.lan: Permission denied (publickey).' \
	"$SHELL_UNDER_TEST" "$SCRIPT" run web
ok 'statut failure enregistré' grep -q 'last_status=failure' "$VAULTSYNC_STATE_DIR/status/web"
conf incremental
sed -i "s|^source=.*|source=$TMP/absent|" "$VAULTSYNC_CONFIG"
code 'source absente -> 8' 8 vs run web
conf incremental
sed -i 's/^protocol=ssh/protocol=smb/' "$VAULTSYNC_CONFIG"
code 'smb sans smb_share ni smb_mount -> 3' 3 vs run web
ok 'aucun répertoire temporaire laissé' test -z "$(find "${TMPDIR:-/tmp}" -maxdepth 1 -name 'vaultsync.*' -user "$(id -u)" 2>/dev/null)"
reset; conf incremental delete=yes
code 'run avant source vide' 0 vs run web
rm -rf "$SRC"; mkdir -p "$SRC"
code 'source vide (disque non monté) -> 8' 8 vs run web
ok 'source vide : sauvegarde conservée' test -f "$DST/incremental/$(last_inc "$DST")/a.txt"
reset; conf incremental "on_failure=echo alerte >$TMP/alerte"
printf '\n[casse]\nsource=relatif\nprotocol=ssh\nhost=h\nuser=u\ndestination=x\n' >>"$VAULTSYNC_CONFIG"
code 'job voisin invalide : le job tourne quand même' 0 vs run web
sed -i 's/^retries=0/retries=abc/' "$VAULTSYNC_CONFIG"
code 'job invalide -> 3' 3 vs run web
ok 'job invalide : alerte envoyée' test -f "$TMP/alerte"
ok 'job invalide : statut failure' grep -q 'last_status=failure' "$VAULTSYNC_STATE_DIR/status/web"
conf incremental
sed 's/^\[web\]/[web2]/' "$VAULTSYNC_CONFIG" >"$TMP/w2"; { echo; cat "$TMP/w2"; } >>"$VAULTSYNC_CONFIG"
code 'deux jobs dans le même dossier -> 3' 3 vs check
reset; conf archive
mkdir -p "$TMP/bin"
printf '#!/bin/sh\n/usr/bin/tar "$@" || exit\ncase $* in *czf*) echo "tar: x: file changed as we read it" >&2; exit 1 ;; esac\n' >"$TMP/bin/tar"; chmod +x "$TMP/bin/tar"
code 'archive : fichier modifié pendant la lecture' 0 env PATH="$TMP/bin:$PATH" "$SHELL_UNDER_TEST" "$SCRIPT" run web
mkdir -p "$TMP/partage"; chmod 755 "$TMP/partage"
printf 'smb\n2\n/mnt\nn\no\nn\n' | VAULTSYNC_CONFIG=$TMP/partage/vs.conf vs dest add zz >/dev/null 2>&1
ok 'droits du dossier de configuration inchangés' test "$(stat -c %a "$TMP/partage")" = 755
ok 'destination écrite' test -s "$TMP/partage/vs.conf"


printf '%s (transferts) : %d réussi(s), %d échec(s)\n' "$SHELL_UNDER_TEST" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
