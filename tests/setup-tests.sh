#!/bin/sh
# Tests de l'étape 6 : assistant setup (réponses sur stdin) et clé SSH.
# À lancer via tests/docker-test.sh (le test FTP utilise vsftpd).
# shellcheck disable=SC2016 # sh -c '...' : expansion voulue côté sous-shell
set -u

SHELL_UNDER_TEST=${1:-sh}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=$ROOT/bin/vaultsync
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

export VAULTSYNC_CONFIG="$TMP/cfg/vaultsync.conf"
export VAULTSYNC_LOG_DIR="$TMP/log"
export VAULTSYNC_STATE_DIR="$TMP/state"
export VAULTSYNC_SSH="$ROOT/tests/fake-ssh"
export VAULTSYNC_SSH_COPY_ID="$ROOT/tests/fake-ssh-copy-id"
export FAKECOPYID_LOG="$TMP/copyid.log"
export FAKESSH_ERR_FILE="$TMP/ssh-error"
SRC=$TMP/src
mkdir -p "$SRC"
echo a >"$SRC/a"
CONF=$VAULTSYNC_CONFIG

PASS=0
FAIL=0
ok() {
	_d=$1; shift
	if "$@"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'ÉCHEC : %s\n' "$_d"; fi
}
# answers description code_attendu réponses... -- arguments de vaultsync
answers() {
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
has() { grep -qFx -- "$2" "$CONF" || { printf '    (ligne absente : %s)\n' "$2"; return 1; }; }

# --- création d'un job ssh ---
answers 'setup ssh complet' 0 \
	ssh backup.lan bk '' '' "$SRC" "$TMP/remote/web" '' daily 03:15 7 n '*.tmp' n '' '' '' '' '' 'echo echec' o o \
	-- setup web
ok 'config créée en 600' sh -c 'ls -l "$1" | grep -q "^-rw-------"' _ "$CONF"
ok 'dossier de config en 700' sh -c 'ls -ld "$(dirname "$1")" | grep -q "^drwx------"' _ "$CONF"
ok 'section [web]' has web '[web]'
ok 'protocol=ssh' has web 'protocol=ssh'
ok 'schedule=daily 03:15' has web 'schedule=daily 03:15'
ok 'retention_days=7' has web 'retention_days=7'
ok 'exclude' has web 'exclude=*.tmp'
ok 'on_failure' has web 'on_failure=echo echec'
ok 'configuration valide' "$SHELL_UNDER_TEST" "$SCRIPT" check
ok 'connexion testée' grep -q 'connexion réussie' "$TMP/out"
ok 'étapes suivantes proposées' grep -q 'dry-run web' "$TMP/out"

# --- un autre job et des commentaires à préserver ---
printf '\n# commentaire de l utilisateur\n[autre]\nprotocol=ssh\nhost=h\nuser=u\nsource=/tmp\ndestination=d\n' >>"$CONF"

# --- modification : seules les réponses changées bougent ---
answers 'setup modification' 0 \
	'' '' '' '' '' '' '' '' '' 04:45 '' '' '' '' '' '' '' '' '' '' '' o n \
	-- setup web
ok 'nouvelle heure' has web 'schedule=daily 04:45'
ok 'host conservé' has web 'host=backup.lan'
ok 'on_failure conservé' has web 'on_failure=echo echec'
ok 'une seule section [web]' test "$(grep -c '^\[web\]$' "$CONF")" -eq 1
ok 'autre job conservé' has autre '[autre]'
ok 'commentaire conservé' grep -q '^# commentaire de l utilisateur$' "$CONF"
ok 'configuration toujours valide' "$SHELL_UNDER_TEST" "$SCRIPT" check

# --- réponses invalides redemandées, valeur à guillemets conservée ---
answers 'setup avec réponses invalides' 0 \
	gopher ssh 'bad host' h2 u2 99999 2222 '' relative "$SRC" / dest2 nonsense full weekly funday sat 25:00 22:10 abc 3 yes n '' n 0 10 n 60 '' '"/bin/echo" a "b"' o n \
	-- setup j2
ok 'protocole redemandé' grep -q 'choix : ssh, sftp' "$TMP/out"
ok 'port redemandé' grep -q 'port entre 1 et 65535' "$TMP/out"
ok 'chemin absolu redemandé' grep -q 'chemin absolu attendu' "$TMP/out"
ok 'destination racine refusée' grep -q 'destination refusée' "$TMP/out"
ok 'mode redemandé' grep -q 'ex. incremental, full' "$TMP/out"
ok 'heure redemandée' grep -q 'heure HH:MM' "$TMP/out"
ok 'weekly sat 22:10' has j2 'schedule=weekly sat 22:10'
ok 'port 2222' has j2 'port=2222'
ok 'valeur à guillemets protégée' has j2 "on_failure='\"/bin/echo\" a \"b\"'"
ok 'relue telle quelle' sh -c 'VAULTSYNC_LIB=1 VAULTSYNC_LIBDIR=${1%/bin/vaultsync}/lib/vaultsync; . "$1"; CONFIG_FILE=$2; job_load j2; [ "$J_on_failure" = "\"/bin/echo\" a \"b\"" ]' _ "$SCRIPT" "$CONF"

# --- abandons : configuration inchangée ---
cp "$CONF" "$TMP/before"
answers 'refus d enregistrer' 1 \
	ssh h u '' '' "$SRC" d '' aucune 0 n '' n '' '' '' '' '' '' n \
	-- setup j3
ok 'config inchangée après refus' cmp -s "$CONF" "$TMP/before"
answers 'entrée interrompue' 2 ssh h -- setup j4
ok 'config inchangée après interruption' cmp -s "$CONF" "$TMP/before"
answers 'nom invalide' 2 -- setup '../x'

# --- ftp : mot de passe dans un fichier secret ---
answers 'setup ftp' 0 \
	ftp 127.0.0.1 tester '' testpass "$SRC" rt-setup '' aucune 0 n '' n '' '' '' '' '' '' o o \
	-- setup ftpjob
ok 'secret en 600' sh -c 'ls -l "$1" | grep -q "^-rw-------"' _ "$TMP/cfg/ftpjob.secret"
ok 'secret contient le mot de passe' grep -qx 'password=testpass' "$TMP/cfg/ftpjob.secret"
ok 'pas de mot de passe dans la config' sh -c '! grep -q testpass "$1"' _ "$CONF"
ok 'secrets_file référencé' has ftpjob "secrets_file=$TMP/cfg/ftpjob.secret"
ok 'connexion FTP réelle réussie' grep -q 'connexion réussie' "$TMP/out"
answers 'setup ftp : mot de passe conservé' 0 \
	'' '' '' '' '' '' '' '' '' '' '' '' '' '' '' '' '' '' '' o n \
	-- setup ftpjob
ok 'secret inchangé' grep -qx 'password=testpass' "$TMP/cfg/ftpjob.secret"

# --- smbclient : incrémental refusé ---
answers 'setup smb' 0 \
	smb n backup 127.0.0.1 tester '' testpass '' "$SRC" rt-smb incremental archive aucune 0 n '' n '' '' '' '' '' '' o n \
	-- setup smbjob
ok 'smb : incrémental refusé' grep -q 'incremental impossible avec smbclient' "$TMP/out"
ok 'smb : mode archive' has smbjob 'mode=archive'
ok 'smb : partage' has smbjob 'smb_share=backup'

# --- clé SSH : proposée quand l'authentification est refusée ---
export HOME="$TMP/home"
mkdir -p "$HOME"
echo 'bk@backup.lan: Permission denied (publickey).' >"$FAKESSH_ERR_FILE"
answers 'setup avec génération de clé' 0 \
	ssh backup.lan bk '' '' "$SRC" "$TMP/remote/k" '' aucune 0 n '' n '' '' '' '' '' '' o o o \
	-- setup keyjob
ok 'clé générée' test -f "$HOME/.ssh/vaultsync_ed25519"
ok 'clé publique' test -f "$HOME/.ssh/vaultsync_ed25519.pub"
ok 'clé sans accès pour les autres' sh -c 'ls -l "$1" | grep -q "^-rw-------"' _ "$HOME/.ssh/vaultsync_ed25519"
ok 'ssh-copy-id appelé avec la clé' grep -q "^-i $HOME/.ssh/vaultsync_ed25519.pub bk@backup.lan$" "$FAKECOPYID_LOG"
ok 'ssh_key enregistré' has keyjob "ssh_key=$HOME/.ssh/vaultsync_ed25519"
ok 'connexion par clé vérifiée' grep -q 'connexion par clé réussie' "$TMP/out"
ok 'config valide après keygen' "$SHELL_UNDER_TEST" "$SCRIPT" check

# --- keygen seul, avec port ---
echo 'bk@backup.lan: Permission denied (publickey).' >"$FAKESSH_ERR_FILE"
answers 'keygen sur job sans clé' 0 -- keygen j2
ok 'clé existante réutilisée' grep -q 'clé existante réutilisée' "$TMP/out"
ok 'port transmis à ssh-copy-id' grep -q -- '-p 2222 u2@h2' "$FAKECOPYID_LOG"
ok 'ssh_key ajouté à j2' has j2 "ssh_key=$HOME/.ssh/vaultsync_ed25519"
answers 'keygen refusé pour ftp' 2 -- keygen ftpjob
answers 'keygen job inconnu' 4 -- keygen nope
echo 'Permission denied (publickey).' >"$FAKESSH_ERR_FILE"
VAULTSYNC_SSH_COPY_ID=false answers 'déploiement en échec -> 10' 10 -- keygen web
ok 'config toujours valide' "$SHELL_UNDER_TEST" "$SCRIPT" check

printf '%s (setup) : %d réussi(s), %d échec(s)\n' "$SHELL_UNDER_TEST" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
