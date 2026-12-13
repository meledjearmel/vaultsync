#!/bin/sh
# Tests de l'étape 5 : SFTP, FTP, FTPS (lftp), SMB (smbclient et partage
# monté) contre les serveurs du conteneur, et la sous-commande deps.
# À lancer via tests/docker-test.sh (serveurs démarrés par services.sh).
# shellcheck disable=SC2016 # sh -c '...' : expansion voulue côté sous-shell
set -u

SHELL_UNDER_TEST=${1:-sh}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=$ROOT/bin/vaultsync
TMP=$(mktemp -d)
trap 'rm -rf "$TMP" "$HOME/rt" "$HOME/smbshare/rt" "$HOME/mnt"' EXIT

export VAULTSYNC_CONFIG="$TMP/vaultsync.conf"
export VAULTSYNC_LOG_DIR="$TMP/log"
export VAULTSYNC_STATE_DIR="$TMP/state"
export VAULTSYNC_NET_TIMEOUT=5
SRC=$TMP/src
SEC=$TMP/secrets
printf 'password=testpass\n' >"$SEC"
chmod 600 "$SEC"
printf 'password=wrong\n' >"$TMP/badsec"
chmod 600 "$TMP/badsec"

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
		sed 's/^/    | /' "$TMP/out" | tail -n 15
	fi
}

reset_src() {
	rm -rf "$SRC"
	mkdir -p "$SRC/sub"
	echo v1 >"$SRC/a.txt"
	echo b >"$SRC/sub/b.txt"
}

conf() { # protocole destination mode [options...]
	_p=$1; _dst=$2; _m=$3; shift 3
	{
		printf '[j]\nprotocol=%s\nsource=%s\ndestination=%s\nmode=%s\nretries=0\n' "$_p" "$SRC" "$_dst" "$_m"
		for _o in "$@"; do printf '%s\n' "$_o"; done
	} >"$VAULTSYNC_CONFIG"
	chmod 600 "$VAULTSYNC_CONFIG"
}

last_inc() { # base -> dernier dossier incremental/STAMP
	ls -1 "$1/incremental" 2>/dev/null | grep -x '[0-9]\{8\}-[0-9]\{6\}' | tail -n 1
}

mk_old() { # base locale de la destination [chaine : vieille chaîne lftp]
	mkdir -p "$1/history/20200101-000000" "$1/full/20200101-000000" "$1/full/20200102-000000" "$1/archives"
	mkdir -p "$1/incremental/20200101-000000" "$1/incremental/20200102-000000"
	if [ "${2:-}" = chaine ]; then
		: >"$1/incremental/20200101-000000.base"
		: >"$1/incremental/20200102-000000.deleted"
	fi
	: >"$1/archives/j-20200101-000000.tar.gz"
	: >"$1/archives/j-20200105-000000.tar.gz"
	: >"$1/archives/notes.txt"
}

check_retention() { # base locale
	ok "$P : vieil history supprimé" test ! -e "$1/history/20200101-000000"
	ok "$P : vieux incrémentaux supprimés" test ! -e "$1/incremental/20200101-000000" -a ! -e "$1/incremental/20200102-000000"
	ok "$P : marqueurs de la vieille chaîne supprimés" test ! -e "$1/incremental/20200101-000000.base" -a ! -e "$1/incremental/20200102-000000.deleted"
	ok "$P : incrémental du jour gardé" test -n "$(last_inc "$1")"
	ok "$P : vieille copie complète supprimée" test ! -e "$1/full/20200101-000000"
	ok "$P : copie complète la plus récente gardée" test -d "$1/full/20200102-000000"
	ok "$P : vieille archive supprimée" test ! -e "$1/archives/j-20200101-000000.tar.gz"
	ok "$P : archive la plus récente gardée" test -e "$1/archives/j-20200105-000000.tar.gz"
	ok "$P : fichier étranger intact" test -e "$1/archives/notes.txt"
}

# ---------------------------------------------------------------- lftp
for P in sftp ftp ftps; do
	BASE=$HOME/rt/$P
	case $P in
	sftp) AUTH="ssh_key=$HOME/.ssh/id_ed25519" ;;
	ftp) AUTH="secrets_file=$SEC" ;;
	ftps) AUTH="secrets_file=$SEC" ;;
	esac
	EXTRA='tls_verify=yes'
	[ "$P" = ftps ] && EXTRA='tls_verify=no'
	common() { conf "$P" "rt/$P" "$@" host=127.0.0.1 user=tester "$AUTH" "$EXTRA"; }

	reset_src
	common incremental 'exclude=*.tmp'
	echo t >"$SRC/x.tmp"
	code "$P : dry-run incrémental" 0 vs dry-run j
	ok "$P : dry-run ne crée rien" test ! -e "$BASE"
	ok "$P : dry-run annonce a.txt" grep -q 'a.txt' "$TMP/out"
	code "$P : run incrémental" 0 vs run j
	I1=$(last_inc "$BASE")
	ok "$P : dossier du jour créé" test -n "$I1"
	ok "$P : a.txt copié" test "$(cat "$BASE/incremental/$I1/a.txt" 2>/dev/null)" = v1
	ok "$P : sous-dossier copié" test -f "$BASE/incremental/$I1/sub/b.txt"
	ok "$P : exclusion" test ! -e "$BASE/incremental/$I1/x.tmp"
	ok "$P : première fois = base" test -f "$BASE/incremental/$I1.base"
	sleep 1
	echo v2 >"$SRC/a.txt"
	echo c >"$SRC/c.txt"
	rm "$SRC/sub/b.txt"
	code "$P : run incrémental 2" 0 vs run j
	I2=$(last_inc "$BASE")
	ok "$P : nouveau dossier du jour" test "$I2" != "$I1"
	ok "$P : modifié envoyé" test "$(cat "$BASE/incremental/$I2/a.txt" 2>/dev/null)" = v2
	ok "$P : nouveau envoyé" test -f "$BASE/incremental/$I2/c.txt"
	ok "$P : inchangé non renvoyé" test ! -e "$BASE/incremental/$I2/sub"
	ok "$P : suppression notée" grep -qx 'sub/b.txt' "$BASE/incremental/$I2.deleted"
	ok "$P : pas de nouvelle base" test ! -e "$BASE/incremental/$I2.base"
	ok "$P : jour précédent intact" test "$(cat "$BASE/incremental/$I1/a.txt")" = v1
	sleep 1
	code "$P : run sans changement" 0 vs run j
	ok "$P : dossier vide si rien n a changé" test -z "$(ls -A "$BASE/incremental/$(last_inc "$BASE")")"
	sleep 1
	common incremental full_every_days=0
	code "$P : full_every_days=0" 0 vs run j
	ok "$P : full_every_days=0 : pas de nouvelle base" test ! -e "$BASE/incremental/$(last_inc "$BASE").base"
	rm "$SRC/c.txt"
	echo b >"$SRC/sub/b.txt"

	common full
	code "$P : full 1" 0 vs run j
	sleep 1
	code "$P : full 2" 0 vs run j
	ok "$P : deux copies complètes" test "$(find "$BASE/full" -mindepth 1 -maxdepth 1 -name '2*' | wc -l)" -eq 2
	ok "$P : aucun .partial" test -z "$(find "$BASE/full" -name '*.partial')"

	common archive
	code "$P : archive" 0 vs run j
	ok "$P : archive présente" test -n "$(find "$BASE/archives" -name 'j-*.tar.gz')"
	ok "$P : taille vérifiée" grep -q 'intégrité vérifiée (taille)' "$VAULTSYNC_LOG_DIR/vaultsync.log"

	rm -rf "$BASE"
	common incremental retention_days=7
	code "$P : run avant rétention" 0 vs run j
	mk_old "$BASE" chaine
	code "$P : dry-run rétention" 0 vs dry-run j
	ok "$P : dry-run annonce la suppression" grep -q 'supprimerait.*history/20200101-000000' "$TMP/out"
	ok "$P : dry-run ne supprime rien" test -d "$BASE/history/20200101-000000"
	code "$P : run rétention" 0 vs run j
	check_retention "$BASE"

	conf "$P" "rt/$P" incremental host=127.0.0.1 user=tester port=2121 "$AUTH" "$EXTRA"
	code "$P : port fermé -> 9" 9 vs run j
done

conf ftp rt/ftp incremental host=127.0.0.1 user=tester "secrets_file=$TMP/badsec"
code 'ftp : mauvais mot de passe -> 10' 10 vs run j
ok 'ftp : pas de réessai sur auth' grep -q 'pas de réessai' "$VAULTSYNC_LOG_DIR/vaultsync.log"
conf ftps rt/ftps incremental host=127.0.0.1 user=tester "secrets_file=$SEC" tls_verify=yes
code 'ftps : certificat auto-signé refusé si tls_verify=yes' 9 vs run j
conf ftp rt/ftp incremental host=127.0.0.1 user=tester
code 'ftp sans secrets_file -> 3' 3 vs check
ok 'mot de passe absent des logs' sh -c '! grep -rq testpass "$1"' _ "$VAULTSYNC_LOG_DIR"

# ---------------------------------------------------------------- smbclient
P=smb
BASE=$HOME/smbshare/rt/smb
smbconf() { conf smb rt/smb "$@" host=127.0.0.1 user=tester smb_share=backup "secrets_file=$SEC"; }
reset_src
smbconf full
code 'smb : dry-run full' 0 vs dry-run j
ok 'smb : dry-run ne crée rien' test ! -e "$BASE"
code 'smb : full 1' 0 vs run j
ok 'smb : a.txt copié' test "$(cat "$BASE"/full/*/a.txt 2>/dev/null)" = v1
ok 'smb : sous-dossier copié' test -n "$(find "$BASE/full" -name b.txt)"
sleep 1
code 'smb : full 2' 0 vs run j
ok 'smb : deux copies complètes' test "$(find "$BASE/full" -mindepth 1 -maxdepth 1 -name '2*' | wc -l)" -eq 2
ok 'smb : aucun .partial' test -z "$(find "$BASE/full" -name '*.partial')"
smbconf archive
code 'smb : archive' 0 vs run j
ok 'smb : archive présente' test -n "$(find "$BASE/archives" -name 'j-*.tar.gz')"
rm -rf "$BASE"
smbconf archive retention_days=7
code 'smb : run avant rétention' 0 vs run j
mk_old "$BASE"
code 'smb : run rétention' 0 vs run j
ok 'smb : vieil history supprimé' test ! -e "$BASE/history/20200101-000000"
ok 'smb : vieille copie complète supprimée' test ! -e "$BASE/full/20200101-000000"
ok 'smb : copie complète la plus récente gardée' test -d "$BASE/full/20200102-000000"
ok 'smb : vieilles archives supprimées (une plus récente existe)' test ! -e "$BASE/archives/j-20200105-000000.tar.gz"
ok 'smb : archive du jour gardée' test -n "$(find "$BASE/archives" -name 'j-2026*.tar.gz' -o -name 'j-20[3-9]*.tar.gz')"
ok 'smb : fichier étranger intact' test -e "$BASE/archives/notes.txt"
smbconf full min_free_mb=999999999
code 'smb : espace insuffisant -> 11' 11 vs run j
conf smb rt/smb full host=127.0.0.1 user=tester smb_share=backup "secrets_file=$TMP/badsec"
code 'smb : mauvais mot de passe -> 10' 10 vs run j
smbconf incremental
code 'smb : incrémental sans smb_mount refusé -> 3' 3 vs check
ok 'smb : message smb_mount' grep -q 'smb_mount' "$TMP/out"
ok 'smb : mot de passe absent des logs' sh -c '! grep -rq testpass "$1"' _ "$VAULTSYNC_LOG_DIR"

# ---------------------------------------------------------------- smb monté
P=smb-mount
mkdir -p "$HOME/mnt"
BASE=$HOME/mnt/rt
reset_src
conf smb rt incremental "smb_mount=$HOME/mnt" retention_days=7
code 'smb monté : non monté -> 8' 8 vs run j
ok 'smb monté : rien écrit' test ! -e "$BASE"
export VAULTSYNC_SKIP_MOUNTCHECK=1
code 'smb monté : run' 0 vs run j
ok 'smb monté : a.txt' test -f "$BASE/incremental/$(last_inc "$BASE")/a.txt"
sleep 1
echo v3 >"$SRC/a.txt"
code 'smb monté : run 2' 0 vs run j
ok 'smb monté : jour précédent intact' grep -qx v1 "$BASE/incremental/$(ls -1 "$BASE/incremental" | head -n 1)/a.txt"
ok 'smb monté : nouveau jour à jour' grep -qx v3 "$BASE/incremental/$(last_inc "$BASE")/a.txt"
ok 'smb monté : inchangé en lien dur' test "$(ls -i "$BASE/incremental/$(ls -1 "$BASE/incremental" | head -n 1)/sub/b.txt" | cut -d' ' -f1)" = "$(ls -i "$BASE/incremental/$(last_inc "$BASE")/sub/b.txt" | cut -d' ' -f1)"
mk_old "$BASE"
code 'smb monté : rétention' 0 vs run j
check_retention "$BASE"
unset VAULTSYNC_SKIP_MOUNTCHECK

# ---------------------------------------------------------------- smb monté par vaultsync
# Faux mount/umount/mountpoint : le « partage » est $TMP/share ; monter copie son
# contenu dans le point de montage, démonter le remet dans le partage.
P=smb-auto
FB=$TMP/fakebin
mkdir -p "$FB" "$TMP/share"
cat >"$FB/mount" <<EOF
#!/bin/sh
o=''; while [ \$# -gt 2 ]; do [ "\$1" = -o ] && o=\$2; shift; done
printf '%s %s %s\n' "\$o" "\$1" "\$2" >>"$TMP/mount.args"
c=\$(printf '%s' "\$o" | tr ',' '\n' | sed -n 's/^credentials=//p')
cp "\$c" "$TMP/mount.cred"
grep -qx 'password=testpass' "\$c" || { echo 'mount error(13): Permission denied' >&2; exit 32; }
[ "\$1" = //127.0.0.1/backup ] || { echo 'mount error(2): No such file or directory' >&2; exit 32; }
cp -a "$TMP/share/." "\$2/" && printf '%s\n' "\$2" >>"$TMP/mounted"
EOF
cat >"$FB/umount" <<EOF
#!/bin/sh
[ "\$1" = -l ] && shift; [ "\$1" = -- ] && shift
grep -qx "\$1" "$TMP/mounted" 2>/dev/null || exit 32
rm -rf "$TMP/share" && mkdir "$TMP/share" && cp -a "\$1/." "$TMP/share/" && find "\$1" -mindepth 1 -delete
grep -vx "\$1" "$TMP/mounted" >"$TMP/m2"; mv "$TMP/m2" "$TMP/mounted"
EOF
cat >"$FB/mountpoint" <<EOF
#!/bin/sh
[ "\$1" = -q ] && shift; [ "\$1" = -- ] && shift
grep -qx "\$1" "$TMP/mounted" 2>/dev/null
EOF
chmod +x "$FB/mount" "$FB/umount" "$FB/mountpoint"
: >"$TMP/mounted"
MP=$TMP/mp
aconf() { conf smb rt incremental "smb_mount=$MP" host=127.0.0.1 user=tester smb_share=backup "$@"; }
reset_src
aconf "secrets_file=$SEC"
code 'smb auto : incrémental accepté' 0 vs check
if [ "$(id -u)" -ne 0 ]; then
	code 'smb auto : root exigé -> 8' 8 env PATH="$FB:$PATH" "$SHELL_UNDER_TEST" "$SCRIPT" run j
	ok 'smb auto : message root' grep -q 'root' "$TMP/out"
fi
export VAULTSYNC_MOUNT_NOROOT=1
code 'smb auto : run' 0 env PATH="$FB:$PATH" "$SHELL_UNDER_TEST" "$SCRIPT" run j
ok 'smb auto : a.txt dans le partage' test "$(cat "$TMP/share/rt/incremental/$(last_inc "$TMP/share/rt")/a.txt" 2>/dev/null)" = v1
ok 'smb auto : démonté après le run' test ! -s "$TMP/mounted"
ok 'smb auto : point de montage retiré' test -z "$(ls -A "$MP" 2>/dev/null)"
ok 'smb auto : identifiants passés à mount' grep -q '^username=tester$' "$TMP/mount.cred"
ok 'smb auto : fichier d identifiants effacé' sh -c '! find "$1" -name smbmount.cred 2>/dev/null | grep -q .' _ "${TMPDIR:-/tmp}"
ok 'smb auto : partage et point propre au processus' grep -q "//127.0.0.1/backup $MP/[0-9]*-[0-9]*$" "$TMP/mount.args"
sleep 1
echo v4 >"$SRC/a.txt"
code 'smb auto : run 2' 0 env PATH="$FB:$PATH" "$SHELL_UNDER_TEST" "$SCRIPT" run j
ok 'smb auto : a.txt mis à jour' test "$(cat "$TMP/share/rt/incremental/$(last_inc "$TMP/share/rt")/a.txt")" = v4
ok 'smb auto : jour précédent intact' grep -qx v1 "$TMP/share/rt/incremental/$(ls -1 "$TMP/share/rt/incremental" | head -n 1)/a.txt"
code 'smb auto : points de restauration (partage monté)' 0 env PATH="$FB:$PATH" "$SHELL_UNDER_TEST" "$SCRIPT" restore list j
IP=$(grep -o 'incremental/[0-9-]*' "$TMP/out" | head -n 1)
ok 'smb auto : incrémental listé' test -n "$IP"
code 'smb auto : restauration' 0 env PATH="$FB:$PATH" "$SHELL_UNDER_TEST" "$SCRIPT" restore j - "$IP" "$TMP/r-auto"
ok 'smb auto : fichier restauré' test "$(cat "$TMP/r-auto/a.txt" 2>/dev/null)" = v4
code 'smb auto : test de restauration' 0 env PATH="$FB:$PATH" "$SHELL_UNDER_TEST" "$SCRIPT" verify j
ok 'smb auto : démonté après restauration et test' test ! -s "$TMP/mounted"
mkdir -p "$MP/999999-1"
aconf "secrets_file=$TMP/badsec"
code 'smb auto : mauvais mot de passe -> 10' 10 env PATH="$FB:$PATH" "$SHELL_UNDER_TEST" "$SCRIPT" run j
ok 'smb auto : point orphelin nettoyé' test ! -e "$MP/999999-1"
ok 'smb auto : rien de monté après échec' test ! -s "$TMP/mounted"
ok 'smb auto : mot de passe absent des logs' sh -c '! grep -rq testpass "$1"' _ "$VAULTSYNC_LOG_DIR"
aconf
code 'smb auto : sans secrets_file -> 3' 3 vs check
conf smb rt incremental "smb_mount=$MP" host=127.0.0.1 user=tester "secrets_file=$SEC"
code 'smb auto : sans smb_share -> 3' 3 vs check
conf smb rt incremental smb_mount=/etc/x host=127.0.0.1 user=tester smb_share=backup "secrets_file=$SEC"
code 'smb auto : point de montage système refusé' 3 vs check
unset VAULTSYNC_MOUNT_NOROOT

# ---------------------------------------------------------------- restauration
for P in sftp ftps smb mnt; do
	case $P in
	sftp) rconf() { conf sftp rt/rs-sftp "$1" host=127.0.0.1 user=tester "ssh_key=$HOME/.ssh/id_ed25519"; } ;;
	ftps) rconf() { conf ftps rt/rs-ftps "$1" host=127.0.0.1 user=tester "secrets_file=$SEC" tls_verify=no; } ;;
	smb) rconf() { conf smb rt/rs-smb "$1" host=127.0.0.1 user=tester smb_share=backup "secrets_file=$SEC"; } ;;
	mnt) rconf() { conf smb rs "$1" "smb_mount=$HOME/mnt"; }; export VAULTSYNC_SKIP_MOUNTCHECK=1 ;;
	esac
	reset_src
	rconf full
	code "$P : copie complète à restaurer" 0 vs run j
	rconf archive
	code "$P : archive à restaurer" 0 vs run j
	[ "$P" = smb ] || { rconf incremental; code "$P : incrémental à restaurer" 0 vs run j; }
	code "$P : restore list" 0 vs restore list j
	cp "$TMP/out" "$TMP/points"
	FP=$(grep -o 'full/[0-9-]*' "$TMP/out" | head -n 1)
	AP=$(grep -o 'archives/[A-Za-z0-9_.-]*' "$TMP/out" | head -n 1)
	ok "$P : points listés" test -n "$FP" -a -n "$AP"
	code "$P : restaurer la copie complète" 0 vs restore j - "$FP" "$TMP/r-$P-full"
	ok "$P : copie complète identique" diff -r "$SRC" "$TMP/r-$P-full"
	code "$P : restaurer l'archive" 0 vs restore j - "$AP" "$TMP/r-$P-arch"
	ok "$P : archive identique" diff -r "$SRC" "$TMP/r-$P-arch/$(basename "$SRC")"
	if [ "$P" != smb ]; then
		IP=$(grep -o "incremental/[0-9-]*" "$TMP/points" | head -n 1)
		ok "$P : incrémental listé" test -n "$IP"
		code "$P : restaurer le dernier incrémental" 0 vs restore j - "$IP" "$TMP/r-$P-cur"
		ok "$P : dernière copie identique" diff -r "$SRC" "$TMP/r-$P-cur"
		# jour suivant : un fichier modifié, un supprimé, un ajouté
		sleep 1
		echo v9 >"$SRC/a.txt"; rm "$SRC/sub/b.txt"; echo n >"$SRC/n.txt"
		code "$P : incrémental du lendemain" 0 vs run j
		code "$P : restore list 2" 0 vs restore list j
		IP2=$(grep -o "incremental/[0-9-]*" "$TMP/out" | head -n 1)
		ok "$P : nouveau point" test -n "$IP2" -a "$IP2" != "$IP"
		code "$P : restaurer le lendemain" 0 vs restore j - "$IP2" "$TMP/r-$P-j2"
		ok "$P : lendemain identique (suppression appliquée)" diff -r "$SRC" "$TMP/r-$P-j2"
		code "$P : restaurer la veille" 0 vs restore j - "$IP" "$TMP/r-$P-j1"
		ok "$P : veille : ancienne version" test "$(cat "$TMP/r-$P-j1/a.txt")" = v1 -a -f "$TMP/r-$P-j1/sub/b.txt" -a ! -e "$TMP/r-$P-j1/n.txt"
		echo v1 >"$SRC/a.txt"; echo b >"$SRC/sub/b.txt"; rm "$SRC/n.txt"
	fi
	code "$P : espace utilisé" 0 vs usage --porcelain j
	ok "$P : taille mesurée sur la destination" awk -F'\t' '$2 == "-" && $3 > 0 { f = 1 } END { exit !f }' "$TMP/out"
	case $P in smb | mnt) ok "$P : place libre mesurée" awk -F'\t' '$4 ~ /^[0-9]+$/ { f = 1 } END { exit !f }' "$TMP/out" ;; esac
	code "$P : dossier non vide refusé" 2 vs restore j - "$FP" "$TMP/r-$P-full"
	ok "$P : source jamais touchée" test "$(cat "$SRC/a.txt")" = v1
done
NOW=$(date +%s)
mkdir -p "$VAULTSYNC_STATE_DIR/usage"
printf '%s nas 1000 -\n%s nas 2000 -\n%s nas 3048 500\n' "$((NOW - 9 * 86400))" "$((NOW - 8 * 86400))" "$NOW" >"$VAULTSYNC_STATE_DIR/usage/z"
code 'usage : évolution sur 7 jours' 0 vs usage --porcelain z
ok 'usage : +1048 Ko depuis la mesure d il y a 8 jours' grep -q "^z	nas	3048	500	1048	$NOW$" "$TMP/out"
code 'usage : tableau lisible' 0 vs usage z
ok 'usage : tailles lisibles' grep -q 'z  *nas  *3.0 Mo  *500 Ko  *+1.0 Mo' "$TMP/out"
code 'usage : nom invalide refusé' 2 vs usage '../x'
code 'restore : point avec .. refusé' 2 vs restore j - 'full/../../etc' "$TMP/r-x"
code 'restore : point absent refusé' 2 vs restore j - full/20000101-000000 "$TMP/r-y"
code 'restore : destination inconnue refusée' 2 vs restore j autre current "$TMP/r-z"
code 'restore : dossier relatif refusé' 2 vs restore j - current relatif
unset VAULTSYNC_SKIP_MOUNTCHECK

# ---------------------------------------------------------------- rangement (reorganize)
reset_src
conf smb rt/rg-smb archive host=127.0.0.1 user=tester smb_share=backup "secrets_file=$SEC"
code 'rangement smb : archive' 0 vs run j
code 'rangement smb' 0 vs reorganize --apply
ok 'rangement smb : déplacé' test -n "$(find "$HOME/smbshare/rt/fichiers/rg-smb/archives" -name 'j-*.tar.gz' 2>/dev/null)"
ok 'rangement smb : ancien parti' test ! -e "$HOME/smbshare/rt/rg-smb"
ok 'rangement smb : config' grep -qx 'destination=rt/fichiers/rg-smb' "$VAULTSYNC_CONFIG"
code 'rangement smb : run au nouvel endroit' 0 vs run j
for P in ftp sftp; do
	case $P in
	sftp) AUTH="ssh_key=$HOME/.ssh/id_ed25519" ;;
	*) AUTH="secrets_file=$SEC" ;;
	esac
	conf "$P" "rt/rg-$P" incremental host=127.0.0.1 user=tester "$AUTH"
	code "rangement $P : run" 0 vs run j
	code "rangement $P" 0 vs reorganize --apply
	ok "rangement $P : déplacé" test -f "$HOME/rt/fichiers/rg-$P/incremental/$(last_inc "$HOME/rt/fichiers/rg-$P")/a.txt"
	ok "rangement $P : ancien parti" test ! -e "$HOME/rt/rg-$P"
	code "rangement $P : run au nouvel endroit" 0 vs run j
done
rm -rf "$HOME/rt/fichiers" "$HOME/smbshare/rt/fichiers"

# ---------------------------------------------------------------- deps
rm -f "$VAULTSYNC_CONFIG"
code 'deps --check : tout présent' 0 vs deps --check
code 'deps --check : manquants -> 12' 12 env VAULTSYNC_DEPS_HIDE='lftp gpg' "$SHELL_UNDER_TEST" "$SCRIPT" deps --check
ok 'deps : lftp signalé absent' grep -q '^lftp  *absent' "$TMP/out"
ok 'deps : paquet gnupg proposé' grep -q '^gpg  *absent  *gnupg' "$TMP/out"
mkdir -p "$TMP/fakebin"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"%s"\n' "$TMP/sudo.log" >"$TMP/fakebin/sudo"
chmod +x "$TMP/fakebin/sudo"
code 'deps sans -y ni terminal : refus' 12 env PATH="$TMP/fakebin:$PATH" VAULTSYNC_DEPS_HIDE=lftp "$SHELL_UNDER_TEST" "$SCRIPT" deps
ok 'deps : sudo non appelé sans confirmation' test ! -f "$TMP/sudo.log"
code 'deps -y : installation demandée' 12 env PATH="$TMP/fakebin:$PATH" VAULTSYNC_DEPS_HIDE=lftp "$SHELL_UNDER_TEST" "$SCRIPT" -y deps
ok 'deps : commande apt-get via sudo' grep -q 'apt-get install -y lftp' "$TMP/sudo.log"
ok 'deps : vérification après installation' grep -q 'toujours absent' "$TMP/out"
printf '[s]\nprotocol=smb\nsmb_mount=/mnt/x\nsource=/tmp\ndestination=d\n' >"$VAULTSYNC_CONFIG"
chmod 600 "$VAULTSYNC_CONFIG"
code 'deps selon la config' 12 env VAULTSYNC_DEPS_HIDE=mount.cifs "$SHELL_UNDER_TEST" "$SCRIPT" deps --check
ok 'deps : cifs-utils pour smb_mount' grep -q 'mount.cifs  *absent  *cifs-utils' "$TMP/out"
ok 'deps : lftp non requis' sh -c '! grep -q "^lftp" "$1"' _ "$TMP/out"

printf '%s (protocoles) : %d réussi(s), %d échec(s)\n' "$SHELL_UNDER_TEST" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
