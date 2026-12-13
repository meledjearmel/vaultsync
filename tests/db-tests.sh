#!/bin/sh
# Sauvegarde de bases de données (MariaDB et PostgreSQL démarrés par
# services.sh, compte tester/testpass). Usage : tests/db-tests.sh [shell]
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
mkdir -p "$TMP/conf" "$TMP/remote"
chmod 700 "$TMP/conf"

PASS=0
FAIL=0
vs() { "$SHELL_UNDER_TEST" "$SCRIPT" "$@"; }
cur() { printf "%s/incremental/%s" "$1" "$(ls -1 "$1/incremental" 2>/dev/null | grep -x "[0-9]\{8\}-[0-9]\{6\}" | tail -n 1)"; }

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
		[ -f "$TMP/last.log" ] && sed 's/^/    log| /' "$TMP/last.log"
	fi
}
ok() { _d=$1; shift; if "$@"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); printf 'ÉCHEC : %s\n' "$_d"; fi; }
contains() { # description motif
	if grep -q -- "$2" "$TMP/out"; then PASS=$((PASS + 1)); else
		FAIL=$((FAIL + 1)); printf 'ÉCHEC : %s (motif absent : %s)\n' "$1" "$2"; sed 's/^/    | /' "$TMP/out"
	fi
}
# shellcheck disable=SC2012 # noms de logs maîtrisés
lastlog() { cat "$(ls -t "$VAULTSYNC_LOG_DIR/jobs/$1"/*.log | head -n 1)"; }

conf() { # bloc [job] supplémentaire
	{
		printf '[global]\nmax_parallel=1\nqueue_timeout=5\n\n'
		cat
	} >"$VAULTSYNC_CONFIG"
	chmod 600 "$VAULTSYNC_CONFIG"
}

printf 'password=testpass\n' >"$TMP/conf/db.secret"
chmod 600 "$TMP/conf/db.secret"
printf '[client]\nuser=tester\npassword=testpass\n' >"$TMP/my.cnf"
my() { mysql --defaults-extra-file="$TMP/my.cnf" -N -B "$@"; }

# --- validation ---
conf <<EOF
[bad]
protocol=ssh
host=b
user=bk
source=$TMP/dumps
destination=$TMP/remote/bad
db_type=oracle
db_port=abc
EOF
check 'db_type et db_port invalides refusés' 3 vs check
contains 'message db_type' 'db_type doit valoir mysql ou postgres'
contains 'message db_port' 'db_port doit être un entier'

# --- MariaDB : toutes les bases ---
mysql_conf() { # db_names [secret]
	conf <<EOF
[shop]
protocol=ssh
host=b
user=bk
source=$TMP/my
destination=$TMP/remote/my
db_type=mysql
db_names=$1
db_user=tester
db_secrets_file=${2:-$TMP/conf/db.secret}
EOF
}
mysql_conf all
check 'mysql : toutes les bases' 0 vs run shop
lastlog shop >"$TMP/out"
contains 'bases exportées' 'base(s) exportée(s)'
ok 'shop.sql.gz envoyé' test -s "$(cur "$TMP/remote/my")/shop.sql.gz"
ok 'blog.sql.gz envoyé' test -s "$(cur "$TMP/remote/my")/blog.sql.gz"
ok 'information_schema exclue' test ! -e "$TMP/my/information_schema.sql.gz"
ok 'dossier des exports en 700' sh -c 'ls -ld "$1" | grep -q "^drwx------"' _ "$TMP/my"
ok 'export contenant la création de la base' sh -c 'gzip -dc "$1" | grep -q "CREATE DATABASE.*shop"' _ "$(cur "$TMP/remote/my")/shop.sql.gz"
ok 'pas de fichier temporaire laissé' sh -c '! ls -A "$1" | grep -q "part$"' _ "$TMP/my"
ok 'mot de passe absent du log' sh -c '! grep -rq testpass "$1"' _ "$TMP/log"

# restauration réelle : la base supprimée revient depuis la copie
my -e 'DROP DATABASE shop'
gzip -dc "$(cur "$TMP/remote/my")/shop.sql.gz" | my
ok 'base restaurée depuis la sauvegarde' test "$(my -e 'SELECT label FROM shop.items WHERE id=42')" = velo

# --- échecs : rien n'est envoyé, l'export précédent reste ---
_before=$(cksum <"$TMP/my/shop.sql.gz")
printf 'password=mauvais\n' >"$TMP/conf/bad.secret"
chmod 600 "$TMP/conf/bad.secret"
mysql_conf all "$TMP/conf/bad.secret"
check 'mauvais mot de passe -> 10' 10 vs run shop
lastlog shop >"$TMP/out"
contains 'connexion impossible expliquée' 'connexion à la base impossible'
ok 'export précédent intact' test "$(cksum <"$TMP/my/shop.sql.gz")" = "$_before"

mysql_conf 'shop, absente'
check 'base inconnue -> 8' 8 vs run shop
lastlog shop >"$TMP/out"
contains 'base en échec nommée' 'base absente en échec'
contains 'sauvegarde annulée' 'sauvegarde annulée'

chmod 644 "$TMP/conf/db.secret"
mysql_conf shop
check 'secret lisible par tous -> 8' 8 vs run shop
chmod 600 "$TMP/conf/db.secret"

mysql_conf shop
check 'une seule base' 0 vs run shop
ok 'export d une base retirée supprimé' test ! -e "$TMP/my/blog.sql.gz"
ok 'shop conservé' test -s "$TMP/my/shop.sql.gz"
check 'test de restauration de la base' 0 vs verify shop
contains 'export relu' 'shop : OK - 1 fichier(s) relu(s)'

# --- restauration d'une base dans une base neuve ---
my -e 'DROP DATABASE IF EXISTS shop_r'
my -e "UPDATE shop.items SET label='modifie' WHERE id=42"
PT=incremental/$(basename "$(cur "$TMP/remote/my")")
check 'restore-db mysql' 0 vs restore-db shop - "$PT" shop shop_r
contains 'nom de la base restaurée' 'base shop restaurée dans shop_r'
ok 'données restaurées' test "$(my -e 'SELECT label FROM shop_r.items WHERE id=42')" = velo
ok 'base en service intacte' test "$(my -e 'SELECT label FROM shop.items WHERE id=42')" = modifie
my -e "UPDATE shop.items SET label='velo' WHERE id=42"
check 'base cible existante refusée' 8 vs restore-db shop - "$PT" shop shop_r
contains 'existe déjà' 'existe déjà'
check 'même nom que l origine refusé' 2 vs restore-db shop - "$PT" shop shop
check 'nom de base invalide refusé' 2 vs restore-db shop - "$PT" 'shop;x' y
check 'base absente de la sauvegarde' 8 vs restore-db shop - "$PT" inconnue inconnue_r
ok 'aucune base créée pour rien' test -z "$(my -e "SHOW DATABASES LIKE 'inconnue_r'")"
check 'nom par défaut daté' 0 vs restore-db shop - "$PT" shop
ok 'base datée créée' sh -c 'mysql --defaults-extra-file="$1" -N -B -e "SHOW DATABASES" | grep -q "^shop_restauree_[0-9]\{8\}_[0-9]\{4\}$"' _ "$TMP/my.cnf"
for _d in $(my -e 'SHOW DATABASES' | grep '^shop_r'); do my -e "DROP DATABASE $_d"; done

# --- PostgreSQL ---
conf <<EOF
[pg]
protocol=ssh
host=b
user=bk
source=$TMP/pg
destination=$TMP/remote/pg
mode=archive
db_type=postgres
db_names=app
db_host=127.0.0.1
db_user=tester
db_secrets_file=$TMP/conf/db.secret
EOF
check 'postgres : base app' 0 vs run pg
ok 'app.dump créé' test -s "$TMP/pg/app.dump"
ok 'archive envoyée' sh -c 'ls "$1"/archives/*.tar.gz >/dev/null 2>&1' _ "$TMP/remote/pg"
_n=$(PGPASSWORD=testpass psql -X -A -t -h 127.0.0.1 -U tester -d postgres -c "SELECT count(*) FROM pg_database WHERE datname='app_r'")
[ "$_n" = 1 ] && PGPASSWORD=testpass dropdb -h 127.0.0.1 -U tester app_r
PGPASSWORD=testpass createdb -h 127.0.0.1 -U tester app_r
PGPASSWORD=testpass pg_restore -h 127.0.0.1 -U tester -d app_r "$TMP/pg/app.dump"
ok 'pg_restore dans une nouvelle base' test "$(PGPASSWORD=testpass psql -X -A -t -h 127.0.0.1 -U tester -d app_r -c 'SELECT txt FROM notes WHERE id=7')" = bonjour
pgq() { PGPASSWORD=testpass psql -X -A -t -h 127.0.0.1 -U tester "$@"; }
[ "$(pgq -d postgres -c "SELECT count(*) FROM pg_database WHERE datname='app_r2'")" = 1 ] && PGPASSWORD=testpass dropdb -h 127.0.0.1 -U tester app_r2
_pt=$(vs restore list pg | cut -f2 | grep '^archives/' | head -n 1)
check 'restore-db postgres depuis une archive' 0 vs restore-db pg - "$_pt" app app_r2
ok 'données postgres restaurées' test "$(pgq -d app_r2 -c 'SELECT txt FROM notes WHERE id=7')" = bonjour
check 'job sans base refusé' 3 sh -c 'printf "[x]\nprotocol=ssh\nhost=b\nuser=bk\nsource=/tmp\ndestination=/tmp/x\n" >>"$VAULTSYNC_CONFIG"; "$1" "$2" restore-db x - current a b' _ "$SHELL_UNDER_TEST" "$SCRIPT"

# --- édition (page web) : mot de passe rangé à part ---
conf </dev/null
printf 'source=%s\ndestinations=\ndb_type=mysql\ndb_names=shop\ndb_user=tester\ndb_password=testpass\nschedule=\n' "$TMP/w" >"$TMP/in"
check 'job put sans destination refusé' 3 vs job put --new w <"$TMP/in"
cat >>"$VAULTSYNC_CONFIG" <<EOF
[dest:loc]
protocol=ssh
host=b
user=bk
host_key=ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl
EOF
printf 'source=%s\ndestinations=loc:%s\ndb_type=mysql\ndb_names=shop\ndb_user=tester\ndb_password=testpass\n' "$TMP/w" "$TMP/remote/w" >"$TMP/in"
check 'job put avec base' 0 vs job put --new w <"$TMP/in"
_sf=$(sed -n 's/^db_secrets_file=//p' "$VAULTSYNC_CONFIG")
ok 'secret créé en 600' sh -c '[ -f "$1" ] && ls -l "$1" | grep -q "^-rw-------"' _ "$_sf"
ok 'mot de passe hors de la configuration' sh -c '! grep -q testpass "$1"' _ "$VAULTSYNC_CONFIG"
printf 'db_names=shop,blog\ndb_password=\n' >"$TMP/in"
check 'modification sans mot de passe : conservé' 0 vs job put w <"$TMP/in"
ok 'secret toujours référencé' grep -q "^db_secrets_file=$_sf" "$VAULTSYNC_CONFIG"
check 'job w lancé' 0 vs run w
ok 'deux bases envoyées' test -s "$(cur "$TMP/remote/w")/blog.sql.gz"

# --- test de connexion et liste des bases (page web) ---
printf 'db_type=mysql\ndb_user=tester\ndb_password=testpass\n' >"$TMP/in"
check 'db probe mysql' 0 vs db probe <"$TMP/in"
contains 'bases listées' '^shop$'
contains 'bases listées (2)' '^blog$'
ok 'bases système masquées' sh -c '! grep -qx -e information_schema -e mysql -e performance_schema "$1"' _ "$TMP/out"
printf 'db_type=mysql\ndb_user=tester\ndb_password=faux\n' >"$TMP/in"
check 'db probe : mauvais mot de passe -> 10' 10 vs db probe <"$TMP/in"
contains 'cause expliquée' 'mot de passe incorrect'
printf 'db_type=mysql\ndb_user=tester\njob=w\n' >"$TMP/in"
check 'db probe : mot de passe enregistré du job' 0 vs db probe <"$TMP/in"
contains 'liste avec le secret du job' '^shop$'
printf 'db_type=postgres\ndb_host=127.0.0.1\ndb_user=tester\ndb_password=testpass\n' >"$TMP/in"
check 'db probe postgres' 0 vs db probe <"$TMP/in"
contains 'base postgres listée' '^app$'
ok 'postgres : base système masquée' sh -c '! grep -qx postgres "$1"' _ "$TMP/out"
printf 'db_type=oracle\n' >"$TMP/in"
check 'db probe : type invalide -> 3' 3 vs db probe <"$TMP/in"
printf 'db_type=mysql\ndb_host=127.0.0.1\ndb_port=1\ndb_user=tester\ndb_password=testpass\n' >"$TMP/in"
check 'db probe : serveur injoignable -> 9' 9 vs db probe <"$TMP/in"
ok 'aucun mot de passe laissé dans /tmp' sh -c '! grep -rqs testpass "${TMPDIR:-/tmp}"/vaultsync-db.* 2>/dev/null'
printf 'destinations=loc:%s\ndb_type=mysql\ndb_names=shop\ndb_user=tester\ndb_password=testpass\n' "$TMP/remote/w2" >"$TMP/in"
check 'job de bases sans dossier choisi' 0 vs job put --new w2 <"$TMP/in"
ok 'dossier des exports automatique' grep -qx "source=$VAULTSYNC_STATE_DIR/db-exports/w2" "$VAULTSYNC_CONFIG"
check 'job w2 lancé' 0 vs run w2
ok 'export dans le dossier automatique' test -s "$VAULTSYNC_STATE_DIR/db-exports/w2/shop.sql.gz"

printf '%s : %d réussi(s), %d échec(s)\n' "$SHELL_UNDER_TEST" "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
