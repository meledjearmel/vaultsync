#!/bin/sh
# Tests des destinations nommées ([dest:NOM], destinations=) : validation,
# plusieurs destinations par job, même serveur avec des dossiers différents,
# secrets, clé d'hôte épinglée (vrai sshd), assistant dest add.
# À lancer via tests/docker-test.sh (sshd et vsftpd requis).
# shellcheck disable=SC2016 # sh -c '...' : expansion voulue côté sous-shell
set -u

SHELL_UNDER_TEST=${1:-sh}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=$ROOT/bin/vaultsync
TMP=$(mktemp -d)
trap 'rm -rf "$TMP" "$HOME/rt-dest"' EXIT

export VAULTSYNC_CONFIG="$TMP/cfg/vaultsync.conf"
export VAULTSYNC_LOG_DIR="$TMP/log"
export VAULTSYNC_STATE_DIR="$TMP/state"
export VAULTSYNC_SSH="$ROOT/tests/fake-ssh"
export FAKESSH_ARGS_LOG="$TMP/ssh-args"
CONF=$VAULTSYNC_CONFIG
SRC=$TMP/src
R=$TMP/remote
mkdir -p "$SRC/sub" "$TMP/cfg" "$R"
chmod 700 "$TMP/cfg"
echo v1 >"$SRC/a.txt"
echo b >"$SRC/sub/b.txt"
FAKEKEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl'

PASS=0
FAIL=0
vs() { "$SHELL_UNDER_TEST" "$SCRIPT" "$@"; }
cur() { printf "%s/incremental/%s" "$1" "$(ls -1 "$1/incremental" 2>/dev/null | grep -x "[0-9]\{8\}-[0-9]\{6\}" | tail -n 1)"; }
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
has() { grep -qF -- "$1" "$TMP/out" || { printf '    (absent de la sortie : %s)\n' "$1"; return 1; }; }
answers() { # description code réponses... -- arguments
	_d=$1; _w=$2; shift 2
	: >"$TMP/in"
	while [ $# -gt 0 ] && [ "$1" != -- ]; do printf '%s\n' "$1" >>"$TMP/in"; shift; done
	shift
	"$SHELL_UNDER_TEST" "$SCRIPT" "$@" <"$TMP/in" >"$TMP/out" 2>&1
	_g=$?
	if [ "$_g" -eq "$_w" ]; then PASS=$((PASS + 1)); else
		FAIL=$((FAIL + 1)); printf 'ÉCHEC : %s (attendu %s, obtenu %s)\n' "$_d" "$_w" "$_g"
		tail -n 15 "$TMP/out" | sed 's/^/    | /'
	fi
}
write_conf() { cat >"$CONF"; chmod 600 "$CONF"; }

base_dests() {
	cat <<EOF
[global]
max_parallel=1

[dest:nas]
protocol=ssh
host=nas.lan
user=backup
host_key=$FAKEKEY

[dest:off]
protocol=ssh
host=offsite.example.com
user=vs
port=2222
host_key=$FAKEKEY
EOF
}

# ------------------------------------------------------------ validation
{ base_dests; cat <<EOF

[web]
source=$SRC
destinations=nas:$R/nas/web, off:$R/off/web:archive
retries=0
EOF
} | write_conf
code 'config à destinations valide' 0 vs check

{ base_dests; printf '\n[web]\nsource=%s\ndestinations=nas:%s/x\nhost=h\n' "$SRC" "$R"; } | write_conf
code 'host avec destinations -> 3' 3 vs check
ok 'message clé de connexion' has "host ne s'utilise pas avec destinations="

{ base_dests; printf '\n[web]\nsource=%s\ndestinations=inconnue:/x\n' "$SRC"; } | write_conf
code 'destination inconnue -> 3' 3 vs check
ok 'message destination inconnue' has 'destination inconnue : inconnue'

{ base_dests; printf '\n[web]\nsource=%s\ndestinations=nas:/x:nimporte\n' "$SRC"; } | write_conf
code 'mode invalide -> 3' 3 vs check

{ base_dests; printf '\n[web]\nsource=%s\ndestinations=nas:/srv/../etc\n' "$SRC"; } | write_conf
code 'chemin avec .. -> 3' 3 vs check

{ base_dests; printf '\n[web]\nsource=%s\ndestinations=nas:/x, nas:/x\n' "$SRC"; } | write_conf
code 'destination en double -> 3' 3 vs check

{ base_dests | sed '/^host_key=/d'; printf '\n[web]\nsource=%s\ndestinations=nas:/x\n' "$SRC"; } | write_conf
code 'ssh sans host_key -> 3' 3 vs check
ok 'message host_key' has 'host_key manquante'

{ base_dests; printf '\n[dest:ftp1]\nprotocol=ftp\nhost=h\nuser=u\nsecrets_file=/x/s\n'; } | write_conf
code 'ftp sans allow_insecure -> 3' 3 vs check
ok 'message ftp en clair' has 'mot de passe en clair'

{ base_dests; printf '\n[dest:coffre]\nprotocol=ssh\nhost=h\nuser=u\nhost_key=%s\nencrypt=gpg\n' "$FAKEKEY"; } | write_conf
code 'encrypt sans gpg_recipient -> 3' 3 vs check

{ base_dests; printf '\n[dest:coffre]\nprotocol=ssh\nhost=h\nuser=u\nhost_key=%s\nencrypt=gpg\ngpg_recipient=x@y\n' "$FAKEKEY"
  printf '\n[web]\nsource=%s\ndestinations=coffre:/x\n' "$SRC"; } | write_conf
code 'destination chiffrée + incrémental -> 3' 3 vs check
ok 'message archive seule' has 'seul le mode archive'

{ base_dests; printf '\n[dest:x]\nprotocol=ssh\nhote=h\n'; } | write_conf
code 'clé inconnue dans [dest:x] -> 3' 3 vs check

# chevauchements : même destination, dossiers égaux ou imbriqués
{ base_dests; printf '\n[a]\nsource=%s\ndestinations=nas:/srv/b\n\n[b]\nsource=%s\ndestinations=nas:/srv/b/web\n' "$SRC" "$SRC"; } | write_conf
code 'dossiers imbriqués -> 3' 3 vs check
ok 'message chevauchement' has 'se chevauchent'
{ base_dests; printf '\n[a]\nsource=%s\ndestinations=nas:/srv/web\n\n[b]\nsource=%s\ndestinations=nas:/srv/web\n' "$SRC" "$SRC"; } | write_conf
code 'même dossier -> 3' 3 vs check
{ base_dests; printf '\n[a]\nsource=%s\ndestinations=nas:/srv/web\n\n[b]\nsource=%s\ndestinations=nas:/srv/webapp, off:/srv/web\n' "$SRC" "$SRC"; } | write_conf
code 'dossiers voisins, autre serveur : valide' 0 vs check

# ------------------------------------- plusieurs destinations, même serveur
{ base_dests; cat <<EOF

[web]
source=$SRC
destinations=nas:$R/nas/web, off:$R/off/web:archive
retries=0
on_failure=echo echec >"$TMP/hook"

[bdd]
source=$SRC/sub
destinations=nas:$R/nas/bdd:full
retries=0
EOF
} | write_conf
code 'dry-run à deux destinations' 0 vs dry-run web
ok 'dry-run : rien de créé' test ! -e "$R/nas"
: >"$FAKESSH_ARGS_LOG"
code 'run à deux destinations' 0 vs run web
ok 'nas : incrémental' test "$(cat "$(cur "$R/nas/web")/a.txt" 2>/dev/null)" = v1
ok 'off : seulement une archive' sh -c 'ls "$1"/off/web/archives/web-*.tar.gz >/dev/null 2>&1 && [ ! -e "$1/off/web/incremental" ]' _ "$R"
ok 'clé d hôte épinglée transmise à ssh' grep -q 'StrictHostKeyChecking=yes .*UserKnownHostsFile=.*HostKeyAlias=vaultsync-nas' "$FAKESSH_ARGS_LOG"
ok 'port de off transmis' grep -q -- '-p 2222' "$FAKESSH_ARGS_LOG"
ok 'known_hosts épinglé' grep -qx "vaultsync-nas $FAKEKEY" "$VAULTSYNC_STATE_DIR/known_hosts/nas"
code 'même NAS, autre dossier (bdd)' 0 vs run bdd
ok 'bdd : copie complète dans son dossier' sh -c 'ls -d "$1"/nas/bdd/full/2* >/dev/null 2>&1' _ "$R"
ok 'bdd : web intact' test -f "$(cur "$R/nas/web")/a.txt"
code 'status' 0 vs status web
ok 'status : nas success' sh -c 'grep "nas " "$1" | grep -q "dernier : success"' _ "$TMP/out"
ok 'status : off mode archive' sh -c 'grep "off " "$1" | grep -q archive' _ "$TMP/out"
code 'list' 0 vs list
ok 'list : protocole multi' sh -c 'grep "^web " "$1" | grep -q multi' _ "$TMP/out"
code 'keygen sur un job à destinations -> 2' 2 vs keygen web

# une destination en échec : les autres passent, le job échoue
chmod 500 "$R/off/web/archives"
echo v2 >"$SRC/a.txt"
rm -f "$TMP/hook"
code 'une destination en échec -> 9' 9 vs run web
chmod 700 "$R/off/web/archives"
ok 'nas mis à jour malgré tout' test "$(cat "$(cur "$R/nas/web")/a.txt")" = v2
ok 'hook on_failure appelé' test -f "$TMP/hook"
vs status web >"$TMP/out" 2>&1
ok 'status : nas success' sh -c 'grep "nas " "$1" | grep -q "dernier : success"' _ "$TMP/out"
ok 'status : off failure' sh -c 'grep "off " "$1" | grep -q "dernier : failure"' _ "$TMP/out"

# ---------------------------------------------- secrets (vrai serveur FTP)
mkdir -p "$TMP/cfg/secrets"
chmod 700 "$TMP/cfg/secrets"
(umask 077; printf 'password=testpass\n' >"$TMP/cfg/secrets/ftpnas")
{ base_dests; cat <<EOF

[dest:ftpnas]
protocol=ftp
host=127.0.0.1
user=tester
allow_insecure=yes

[docs]
source=$SRC
destinations=ftpnas:rt-dest/docs
retries=0
EOF
} | write_conf
code 'ftp : secrets/NOM implicite' 0 vs run docs
ok 'ftp : copié' test -f "$(cur "$HOME/rt-dest/docs")/a.txt"
code 'show : secret masqué' 0 vs dest show ftpnas
ok 'show : chemin du secret' has "secrets : $TMP/cfg/secrets/ftpnas (contenu masqué)"
ok 'show : mot de passe absent' sh -c '! grep -q testpass "$1"' _ "$TMP/out"
chmod 640 "$TMP/cfg/secrets/ftpnas"
code 'secret lisible par le groupe -> 8' 8 vs run docs
ok 'message chmod 600' grep -rq 'chmod 600 exigé' "$VAULTSYNC_LOG_DIR/jobs/docs"
chmod 600 "$TMP/cfg/secrets/ftpnas"
chmod 750 "$TMP/cfg/secrets"
code 'dossier secrets ouvert -> 8' 8 vs run docs
chmod 700 "$TMP/cfg/secrets"
ok 'mot de passe absent des logs' sh -c '! grep -rq testpass "$1"' _ "$VAULTSYNC_LOG_DIR"

# -------------------------------------- clé d'hôte épinglée (vrai sshd)
REAL=$(ssh-keyscan -t ed25519 127.0.0.1 2>/dev/null | awk '!/^#/ { print $2 " " $3 }')
ssh-keygen -q -t ed25519 -N '' -f "$TMP/autre" >/dev/null
WRONG=$(awk '{ print $1 " " $2 }' "$TMP/autre.pub")
sftp_conf() {
	{ base_dests; cat <<EOF

[dest:sftpnas]
protocol=sftp
host=127.0.0.1
user=tester
ssh_key=$HOME/.ssh/id_ed25519
host_key=$1

[sauve]
source=$SRC
destinations=sftpnas:rt-dest/sauve
retries=2
retry_delay=1
EOF
	} | write_conf
}
sftp_conf "$REAL"
code 'sftp : bonne clé d hôte' 0 vs run sauve
ok 'sftp : copié' test -f "$(cur "$HOME/rt-dest/sauve")/a.txt"
sftp_conf "$WRONG"
code 'sftp : clé d hôte différente -> 10' 10 vs run sauve
ok 'sftp : pas de réessai' sh -c '! grep -rq "tentative 2/" "$1"' _ "$VAULTSYNC_LOG_DIR/jobs/sauve"
ok 'sftp : vérification de clé en cause' grep -rq 'Host key verification failed' "$VAULTSYNC_LOG_DIR/jobs/sauve"

# --------------------------------------------------- assistant dest add
sftp_conf "$REAL"
answers 'dest add sftp' 0 \
	sftp 127.0.0.1 tester '' "$HOME/.ssh/id_ed25519" o n o o \
	-- dest add nas2
ok 'empreinte affichée' has 'empreinte : SHA256:'
ok 'section [dest:nas2]' grep -qx '\[dest:nas2\]' "$CONF"
ok 'host_key enregistrée' grep -qx "host_key=$REAL" "$CONF"
ok 'connexion testée' has 'connexion réussie'
ok 'config valide' vs check
sed -i "s|^host_key=$REAL\$|host_key=$WRONG|" "$CONF"
cp "$CONF" "$TMP/avant"
answers 'clé du serveur changée : refus' 10 \
	sftp 127.0.0.1 tester '' "$HOME/.ssh/id_ed25519" n \
	-- dest add nas2
ok 'alerte clé changée' has 'la clé du serveur a changé'
ok 'config inchangée' cmp -s "$CONF" "$TMP/avant"
sed -i "s|^host_key=$WRONG$|host_key=$REAL|" "$CONF"
answers 'ftp refusé sans accord explicite' 2 ftp n -- dest add ftpx
answers 'serveur injoignable : pas de clé' 8 sftp 127.0.0.9 tester 1 '' -- dest add loin
ok 'pas de section loin' sh -c '! grep -q "dest:loin" "$1"' _ "$CONF"

# ------------------------------------------------ setup d'un job, list, rm
answers 'setup avec destinations' 0 \
	"nas2:rt-dest/nouveau, inconnue:/x" "nas2:rt-dest/nouveau" "$SRC" '' aucune 0 n '' n 0 10 n 60 '' '' o o \
	-- setup nouveau
ok 'destination inconnue redemandée' has 'destination inconnue : inconnue'
ok 'destinations enregistrées' grep -qx 'destinations=nas2:rt-dest/nouveau' "$CONF"
ok 'aucune clé de connexion dans le job' sh -c '! sed -n "/^\[nouveau\]/,/^\[dest/p" "$1" | grep -qE "^(protocol|host|user)="' _ "$CONF"
ok 'connexion de la destination testée' has '[destination nas2]'
code 'run du job créé' 0 vs run nouveau
ok 'copié' test -f "$(cur "$HOME/rt-dest/nouveau")/a.txt"
code 'dest list' 0 vs dest list
ok 'list : nas2 utilisée par nouveau' sh -c 'grep "^nas2 " "$1" | grep -q nouveau' _ "$TMP/out"
code 'rm d une destination utilisée -> 3' 3 vs -y dest rm nas2
code 'rm sans confirmation -> 1' 1 vs dest rm off
code 'rm confirmé' 0 vs -y dest rm nas
ok 'section retirée' sh -c '! grep -q "^\[dest:nas\]" "$1"' _ "$CONF"
ok 'autres sections intactes' grep -q '^\[dest:off\]' "$CONF"
ok 'config toujours valide' vs check


# --- SMB : assistant (mode proposé, noms avec espaces, explication des échecs) ---
SMBC=$TMP/smbcfg/vaultsync.conf
export VAULTSYNC_CONFIG="$SMBC"
smbv() { vs "$@"; }
codein() { # comme code, en gardant l entrée standard
	_d=$1; _w=$2; shift 2
	"$@" >"$TMP/out" 2>&1
	_g=$?
	if [ "$_g" -eq "$_w" ]; then PASS=$((PASS + 1)); else
		FAIL=$((FAIL + 1)); printf "ÉCHEC : %s (attendu %s, obtenu %s)\n" "$_d" "$_w" "$_g"; tail -n 15 "$TMP/out"
	fi
}
mkdir -p "$TMP/smbsrc" && echo a >"$TMP/smbsrc/a"
printf 'smb\n3\nbackup\n127.0.0.1\ntester\n\ntestpass\n\nn\no\no\n' >"$TMP/in"
codein 'smb : dest add' 0 smbv dest add partage <"$TMP/in"
printf 'partage:/smbjob\n%s\n\n\n\n\n\n\n\n\n\n\n\n\n\n\no\nn\n' "$TMP/smbsrc" >"$TMP/in"
codein 'smb : setup avec les réponses par défaut' 0 smbv setup smbjob <"$TMP/in"
ok 'smb : mode archive proposé' grep -qx 'mode=archive' "$SMBC"
code 'smb : run' 0 smbv run smbjob
printf 'smb\n3\nbackup\n127.0.0.1\ntester\n\nfaux\n\nn\no\no\n' >"$TMP/in"
codein 'smb : mauvais mot de passe' 8 smbv dest add faux <"$TMP/in"
ok 'smb : cause expliquée' grep -q 'mot de passe ou domaine incorrect' "$TMP/out"
printf 'smb\n3\nMes Documents\n127.0.0.1\njean dupont\n\nsecret\n\nn\no\nn\n' >"$TMP/in"
codein 'smb : partage et compte avec espaces' 0 smbv dest add espaces <"$TMP/in"
code 'smb : configuration valide' 0 smbv check

printf '%s (destinations) : %d réussi(s), %d échec(s)\n' "$SHELL_UNDER_TEST" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
