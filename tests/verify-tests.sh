#!/bin/sh
# Test de restauration (verify) : copie, archive, partage SMB réel, base de
# données, altérations détectées, alerte, ligne cron. Usage : tests/verify-tests.sh [shell]
# shellcheck disable=SC2016 # sh -c '...' : expansion voulue côté sous-shell
set -u

SHELL_UNDER_TEST=${1:-sh}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT=$ROOT/bin/vaultsync
TMP=$(mktemp -d)
NSRV=''
trap '[ -n "$NSRV" ] && kill "$NSRV" 2>/dev/null; crontab -r 2>/dev/null; rm -rf "$TMP"' EXIT

export VAULTSYNC_CONFIG="$TMP/conf/vaultsync.conf"
export VAULTSYNC_LOG_DIR="$TMP/log"
export VAULTSYNC_STATE_DIR="$TMP/state"
export VAULTSYNC_SSH="$ROOT/tests/fake-ssh"
export VAULTSYNC_VERIFY_SAMPLES=50
mkdir -p "$TMP/conf" "$TMP/src/sous" "$TMP/remote"
chmod 700 "$TMP/conf"
# fichiers anciens : inchangés depuis la sauvegarde
for f in a.txt b.bin sous/c.txt x.tmp; do printf 'contenu %s\n' "$f" >"$TMP/src/$f"; done
touch -d '2020-01-01 00:00' "$TMP/src/a.txt" "$TMP/src/b.bin" "$TMP/src/sous/c.txt" "$TMP/src/x.tmp"

PASS=0
FAIL=0
vs() { "$SHELL_UNDER_TEST" "$SCRIPT" "$@"; }
cur() { printf "%s/incremental/%s" "$1" "$(ls -1 "$1/incremental" 2>/dev/null | grep -x "[0-9]\{8\}-[0-9]\{6\}" | tail -n 1)"; }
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

conf() { # bloc des jobs sur stdin
	{ printf '[global]\nmax_parallel=1\nqueue_timeout=5\n%s\n' "${GLOBAL_EXTRA:-}"; cat; } >"$VAULTSYNC_CONFIG"
	chmod 600 "$VAULTSYNC_CONFIG"
}
GLOBAL_EXTRA=''
jobs_conf() {
	conf <<EOF
[copie]
protocol=ssh
host=b
user=bk
source=$TMP/src
destination=$TMP/remote/copie
exclude=*.tmp

[arch]
protocol=ssh
host=b
user=bk
source=$TMP/src
destination=$TMP/remote/arch
mode=archive

[jamais]
protocol=ssh
host=b
user=bk
source=$TMP/src
destination=$TMP/remote/jamais
EOF
}
jobs_conf

# --- avant toute sauvegarde ---
code 'job jamais lancé : non vérifié (code 0)' 0 vs verify jamais
ok 'raison donnée' grep -q 'jamais : non vérifié - aucune sauvegarde réussie' "$TMP/out"
code 'verify --last vide au départ' 0 vs verify --last copie
ok 'rien à afficher' test ! -s "$TMP/out"

# --- copie incrémentale ---
code 'sauvegarde copie' 0 vs run copie
code 'test de restauration : copie relisible' 0 vs verify copie
ok 'fichiers comparés' grep -q 'copie : OK - 3 fichier(s) relu(s) et identique(s) (incremental/' "$TMP/out"
code 'verify --last' 0 vs verify --last copie
ok 'statut enregistré' grep -q '^ok	20' "$TMP/out"

# fichier modifié après la sauvegarde : pas comparé, pas d'erreur
printf 'nouveau\n' >"$TMP/src/a.txt"
code 'fichier modifié depuis : ignoré' 0 vs verify copie
ok 'deux fichiers comparés' grep -q '2 fichier(s) relu(s)' "$TMP/out"
printf 'contenu a.txt\n' >"$TMP/src/a.txt"
touch -d '2020-01-01 00:00' "$TMP/src/a.txt"

# altération de la copie distante
printf 'abîmé\n' >"$(cur "$TMP/remote/copie")/b.bin"
code 'copie altérée détectée -> 9' 9 vs verify copie
ok 'fichier nommé' grep -q 'ÉCHEC - fichier b.bin différent' "$TMP/out"
code 'statut failure' 0 vs verify --last copie
ok 'failure enregistré' grep -q '^failure	' "$TMP/out"
rm -f "$(cur "$TMP/remote/copie")/sous/c.txt"
cp "$TMP/src/b.bin" "$(cur "$TMP/remote/copie")/b.bin"
code 'fichier disparu de la copie -> 9' 9 vs verify copie
ok 'fichier introuvable expliqué' grep -q 'sous/c.txt introuvable' "$TMP/out"

# --- archive ---
code 'sauvegarde archive' 0 vs run arch
code 'archive relisible' 0 vs verify arch
ok 'archive comparée' grep -q 'arch : OK - 4 fichier(s) relu(s) et identique(s) (archives/' "$TMP/out"
for _a in "$TMP"/remote/arch/archives/*.tar.gz; do break; done
printf 'X' | dd of="$_a" bs=1 seek=200 conv=notrunc 2>/dev/null
code 'archive abîmée -> 9' 9 vs verify arch
ok 'archive illisible expliquée' grep -q 'arch : ÉCHEC - archive .* illisible' "$TMP/out"
ok 'sha256 dans le log' sh -c 'grep -q "la somme sha256 ne correspond pas" "$(ls -t "$1"/*.verify.log | head -n 1)"' _ "$TMP/log/jobs/arch"

# --- tous les jobs, alerte et cron ---
rm -rf "$TMP/remote/arch" "$TMP/remote/copie"
vs run copie >/dev/null 2>&1
vs run arch >/dev/null 2>&1
NPORT=18923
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
GLOBAL_EXTRA="notify_url=http://127.0.0.1:$NPORT/alerte"
jobs_conf
code 'tous les jobs : succès' 0 vs verify --send
ok 'pas d alerte si tout va bien' test ! -s "$TMP/notif"
printf 'abîmé\n' >"$(cur "$TMP/remote/copie")/a.txt"
code 'tous les jobs : un échec' 9 vs verify --send
ok 'alerte reçue' grep -q 'test de restauration|vaultsync sur .* : 1 sauvegarde(s) non restaurable(s)' "$TMP/notif"
ok 'job en échec nommé dans l alerte' grep -q 'copie : ÉCHEC' "$TMP/notif"

code 'verify invalide refusé' 3 sh -c 'printf "verify=dimanche\n" | "$1" "$2" global put' _ "$SHELL_UNDER_TEST" "$SCRIPT"
if command -v crontab >/dev/null 2>&1; then
	crontab -r 2>/dev/null
	code 'verify réglé' 0 sh -c 'printf "verify=sun 05:30\n" | "$1" "$2" global put' _ "$SHELL_UNDER_TEST" "$SCRIPT"
	crontab -l >"$TMP/out" 2>&1
	ok 'ligne cron hebdomadaire' grep -q '^30 5 \* \* 0 .* verify --send >/dev/null # vaultsync:verify$' "$TMP/out"
	code 'verify retiré' 0 sh -c 'printf "verify=\n" | "$1" "$2" global put' _ "$SHELL_UNDER_TEST" "$SCRIPT"
	crontab -l >"$TMP/out" 2>&1
	ok 'ligne cron retirée' sh -c '! grep -q vaultsync:verify "$1"' _ "$TMP/out"
fi

# --- partage SMB réel (archive) ---
printf 'password=testpass\n' >"$TMP/conf/smb.secret"
chmod 600 "$TMP/conf/smb.secret"
GLOBAL_EXTRA=''
conf <<EOF
[smb]
protocol=smb
host=127.0.0.1
user=tester
smb_share=backup
secrets_file=$TMP/conf/smb.secret
source=$TMP/src
destination=verif-$$
mode=archive
min_free_mb=0
EOF
code 'sauvegarde smb' 0 vs run smb
code 'smb relisible' 0 vs verify smb
ok 'smb comparé' grep -q 'smb : OK - 4 fichier(s) relu(s)' "$TMP/out"

printf '%s : %d réussi(s), %d échec(s)\n' "$SHELL_UNDER_TEST (vérification)" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
