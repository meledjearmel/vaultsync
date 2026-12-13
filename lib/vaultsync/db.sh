# vaultsync : export des bases de données avant la sauvegarde
# shellcheck shell=sh
#
# Un job avec db_type=mysql|postgres exporte ses bases dans son dossier source
# (réservé à ces exports), puis l'envoie comme n'importe quel dossier :
#   mysql    : NOM.sql.gz (mysqldump --single-transaction, recrée la base)
#   postgres : NOM.dump (pg_dump -Fc, pour pg_restore) et _globals.sql.gz (rôles)
# Sans db_user, connexion locale en administrateur : socket unix de root pour
# MariaDB/MySQL, compte postgres (runuser) pour PostgreSQL.
# Le mot de passe éventuel est lu dans db_secrets_file (password=...) et passé
# par un fichier temporaire en mode 600, jamais sur la ligne de commande.

db_tool() { # nom1 nom2 -> premier outil présent
	for _t in "$@"; do
		command -v "$_t" >/dev/null 2>&1 && { printf '%s' "$_t"; return 0; }
	done
	return 1
}

db_validate() { # appelée par job_validate
	case $J_db_type in
	'') return 0 ;;
	mysql | postgres) ;;
	*) verr "db_type doit valoir mysql ou postgres" ;;
	esac
	case $J_db_names in
	*[!A-Za-z0-9_.,\ -]*) verr "db_names : noms de bases séparés par des virgules (ou all)" ;;
	esac
	[ -z "$J_db_port" ] || is_uint "$J_db_port" || verr "db_port doit être un entier"
	case $J_db_host in *[!A-Za-z0-9_.:-]*) verr "db_host invalide : $J_db_host" ;; esac
	case $J_db_user in *[!A-Za-z0-9_.@-]*) verr "db_user invalide : $J_db_user" ;; esac
	if [ -n "$J_db_secrets_file" ] && [ -z "$J_db_user" ]; then
		verr "db_secrets_file exige db_user"
	fi
	return 0
}

# Commande cliente avec les bons paramètres de connexion : db_run outil args...
db_run() {
	_dbt=$1; shift
	if [ "$J_db_type" = mysql ]; then
		"$_dbt" --defaults-extra-file="$DB_WORK/my.cnf" "$@"
	elif [ -z "$J_db_user" ] && [ "$(id -u)" -eq 0 ] && command -v runuser >/dev/null 2>&1; then
		runuser -u postgres -- "$_dbt" "$@"
	else
		PGHOST=$J_db_host PGPORT=$J_db_port PGUSER=$J_db_user PGPASSFILE=$DB_WORK/pgpass "$_dbt" "$@"
	fi
}

db_prepare() {
	DB_WORK=$(mktemp -d "${TMPDIR:-/tmp}/vaultsync-db.XXXXXX") || { log ERROR "mktemp impossible"; return "$E_GENERIC"; }
	chmod 700 "$DB_WORK"
	_dbpw=''
	if [ -n "$J_db_secrets_file" ]; then
		if ! _spm=$(secrets_perm_ok "$J_db_secrets_file" 2>&1); then
			log ERROR "$_spm"
			return "$E_PRECHECK"
		fi
		_dbpw=$(awk '{ sub(/\r$/, "") } index($0, "password=") == 1 { v = substr($0, 10) } END { print v }' "$J_db_secrets_file")
	fi
	(
		umask 077
		if [ "$J_db_type" = mysql ]; then
			printf '[client]\n'
			[ -n "$J_db_user" ] && printf 'user=%s\n' "$J_db_user"
			# guillemets : le mot de passe peut contenir # ou ;
			[ -n "$_dbpw" ] && printf 'password="%s"\n' "$(printf '%s' "$_dbpw" | sed 's/[\\"]/\\&/g')"
			[ -n "$J_db_host" ] && printf 'host=%s\n' "$J_db_host"
			[ -n "$J_db_port" ] && printf 'port=%s\n' "$J_db_port"
			:
		elif [ -n "$_dbpw" ]; then
			printf '*:*:*:*:%s\n' "$(printf '%s' "$_dbpw" | sed 's/[\\:]/\\&/g')"
		fi >"$DB_WORK/${J_db_type%%sql}.cnf"
	)
	if [ "$J_db_type" = postgres ]; then mv -f "$DB_WORK/postgres.cnf" "$DB_WORK/pgpass" || return "$E_GENERIC"; fi
	return 0
}

db_list() { # -> une base par ligne
	if [ "$J_db_type" = mysql ]; then
		_dbl=$(db_run "$DB_CLIENT" -N -B -e 'SHOW DATABASES') || return
		printf '%s\n' "$_dbl" | grep -v -x -e information_schema -e performance_schema -e sys
		return 0
	else
		db_run "$DB_CLIENT" -X -A -t -d postgres -c \
			'SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate ORDER BY 1'
	fi
}

# Exporte une base dans un fichier .part puis le renomme : un export coupé
# ne remplace jamais le précédent
db_dump_one() { # base fichier_final
	_part="$J_source/.$2.part"
	if [ "$J_db_type" = mysql ]; then
		{
			db_run "$DB_DUMP" --single-transaction --quick --routines --triggers --events \
				--databases "$1" 2>"$DB_WORK/err"
			echo $? >"$DB_WORK/rc"
		} | gzip >"$_part"
	else
		db_run "$DB_DUMP" -Fc -d "$1" 2>"$DB_WORK/err" >"$_part"
		echo $? >"$DB_WORK/rc"
	fi
	if [ "$(cat "$DB_WORK/rc")" != 0 ] || [ ! -s "$_part" ]; then
		log ERROR "export de la base $1 en échec : $(head -n 3 "$DB_WORK/err" | tr '\n' ' ')"
		rm -f "$_part"
		return 1
	fi
	mv -f "$_part" "$J_source/$2"
	step "base $1 exportée : $2 ($(du -k "$J_source/$2" | cut -f1) Ko)"
}

db_tools() { # -> DB_CLIENT, DB_DUMP, DB_EXT
	if [ "$J_db_type" = mysql ]; then
		DB_EXT=.sql.gz
		DB_CLIENT=$(db_tool mysql mariadb) && DB_DUMP=$(db_tool mysqldump mariadb-dump) || {
			log ERROR "dépendance manquante : client MariaDB/MySQL (apt install mariadb-client)"
			return "$E_DEPS"
		}
	else
		DB_EXT=.dump
		DB_CLIENT=$(db_tool psql) && DB_DUMP=$(db_tool pg_dump) || {
			log ERROR "dépendance manquante : client PostgreSQL (apt install postgresql-client)"
			return "$E_DEPS"
		}
	fi
}

db_dump_all() {
	step "export des bases ($J_db_type${J_db_host:+ sur $J_db_host}) vers $J_source"
	db_tools || return
	_ext=$DB_EXT
	mkdir -p "$J_source" && chmod 700 "$J_source" || { log ERROR "dossier des exports impossible à créer : $J_source"; return "$E_PRECHECK"; }
	db_prepare || return
	if [ "${J_db_names:-all}" = all ]; then
		if ! _dbs=$(db_list 2>"$DB_WORK/err"); then
			log ERROR "connexion à la base impossible : $(head -n 3 "$DB_WORK/err" | tr '\n' ' ')"
			return "$E_AUTH"
		fi
	else
		_dbs=$(printf '%s\n' "$J_db_names" | tr ',' '\n' | sed -e 's/^ *//' -e 's/ *$//' -e '/^$/d')
	fi
	[ -n "$_dbs" ] || { log ERROR "aucune base à exporter"; return "$E_PRECHECK"; }
	_dbok=0; _dbko=0; _keep=''
	for _db in $_dbs; do
		if db_dump_one "$_db" "$_db$_ext"; then _dbok=$((_dbok + 1)); else _dbko=$((_dbko + 1)); fi
		_keep="$_keep $_db$_ext"
	done
	if [ "$J_db_type" = postgres ]; then
		# rôles et droits : utiles pour tout recréer, réservés au superutilisateur
		_gd=$(db_tool pg_dumpall) && {
			db_run "$_gd" --globals-only 2>"$DB_WORK/err" | gzip >"$J_source/._globals.sql.gz.part"
		} && [ -n "$(gzip -dc "$J_source/._globals.sql.gz.part" 2>/dev/null | head -c 1)" ] &&
			mv -f "$J_source/._globals.sql.gz.part" "$J_source/_globals.sql.gz" ||
			{ rm -f "$J_source/._globals.sql.gz.part"; log WARN "rôles PostgreSQL non exportés (superutilisateur requis)"; }
		_keep="$_keep _globals.sql.gz"
	fi
	if [ "$_dbko" -gt 0 ]; then
		log ERROR "$_dbko base(s) non exportée(s) sur $((_dbok + _dbko)) : sauvegarde annulée, la copie existante est conservée"
		return "$E_PRECHECK"
	fi
	# exports des bases disparues : retirés (la copie distante garde l'historique)
	for _f in "$J_source"/*.sql.gz "$J_source"/*.dump; do
		[ -f "$_f" ] || continue
		case " $_keep " in *" ${_f##*/} "*) ;; *) rm -f "$_f"; log INFO "export obsolète retiré : ${_f##*/}" ;; esac
	done
	step "$_dbok base(s) exportée(s)"
	return 0
}

# --- Test de connexion et liste des bases (page web) -------------------------
# db probe : paramètres sur l'entrée standard (db_type, db_host, db_port,
# db_user, db_password ; job=NOM pour reprendre le mot de passe enregistré).
# Sortie : une base par ligne, bases système exclues.
cmd_db() {
	[ "${1:-}" = probe ] || die "$E_USAGE" "usage : $PROG db probe (paramètres cle=valeur sur l'entrée standard)"
	job_load '' 2>/dev/null
	E_db_password='' E_job=''
	edit_read 'db_type db_host db_port db_user db_password job'
	for _ek in $E_KEYS; do
		case $_ek in db_password | job) ;; *) eval "J_$_ek=\$E_$_ek" ;; esac
	done
	[ -n "$J_db_type" ] || die "$E_CONFIG" "choisissez le type de base (MariaDB/MySQL ou PostgreSQL)"
	VALID_ERRS=0 CUR_JOB=db
	db_validate
	[ "$VALID_ERRS" -eq 0 ] || exit "$E_CONFIG"
	db_tools 2>/dev/null || die "$E_DEPS" "client $J_db_type absent sur le serveur : lancez « $PROG deps »"
	DB_WORK=$(mktemp -d "${TMPDIR:-/tmp}/vaultsync-db.XXXXXX") || die "$E_GENERIC" "mktemp impossible"
	trap 'rm -rf "$DB_WORK"' EXIT
	chmod 700 "$DB_WORK"
	J_db_secrets_file=''
	if [ -n "$E_db_password" ]; then
		(umask 077 && printf 'password=%s\n' "$E_db_password" >"$DB_WORK/secret")
		J_db_secrets_file=$DB_WORK/secret
	elif [ -n "$E_job" ] && [ -n "$J_db_user" ]; then
		valid_name "$E_job" || die "$E_USAGE" "nom de job invalide"
		_pf=$(secrets_default "db-$E_job")
		[ -f "$_pf" ] && J_db_secrets_file=$_pf
	fi
	# db_prepare crée son propre dossier de travail : l'ancien (mot de passe saisi) est retiré
	_pw=$DB_WORK
	db_prepare >/dev/null 2>&1 || { rm -rf "$_pw"; die "$E_PRECHECK" "mot de passe illisible"; }
	rm -rf "$_pw"
	trap 'rm -rf "$DB_WORK"' EXIT
	if ! _dbs=$(db_list 2>"$DB_WORK/err"); then
		_e=$(head -n 3 "$DB_WORK/err" | tr '\n' ' ')
		case $_e in
		*"ccess denied"* | *"authentication failed"* | *"password"*) die "$E_AUTH" "connexion refusée : utilisateur ou mot de passe incorrect ($_e)" ;;
		*) die "$E_TRANSFER" "connexion impossible : $_e" ;;
		esac
	fi
	printf '%s\n' "$_dbs" | sed -e 's/^ *//' -e 's/ *$//' | grep -v -x -e '' -e mysql -e information_schema -e performance_schema -e sys -e postgres
	return 0
}

db_cleanup() { [ -n "${DB_WORK:-}" ] && rm -rf "$DB_WORK"; DB_WORK=''; }

# --- Restauration d'une base, toujours dans une base NEUVE ----------------------
# restore-db <job> <destination|-> <point> <base> [nouvelle_base]
# La base en service n'est jamais touchée : l'export est importé dans une
# nouvelle base (par défaut BASE_restauree_AAAAMMJJ_HHMM), qui ne doit pas exister.

db_exists() { # base -> 0 si elle existe
	if [ "$J_db_type" = mysql ]; then
		[ -n "$(db_run "$DB_CLIENT" -N -B -e "SHOW DATABASES LIKE '$1'")" ]
	else
		[ "$(db_run "$DB_CLIENT" -X -A -t -d postgres -c "SELECT 1 FROM pg_database WHERE datname = '$1'")" = 1 ]
	fi
}

db_drop_new() { # base : retire une base créée par une restauration ratée
	if [ "$J_db_type" = mysql ]; then
		db_run "$DB_CLIENT" -e "DROP DATABASE \`$1\`" 2>/dev/null
	else
		db_run "$DB_CLIENT" -X -q -d postgres -c "DROP DATABASE \"$1\"" 2>/dev/null
	fi
}

db_import() { # fichier_export nouvelle_base
	if [ "$J_db_type" = mysql ]; then
		# l'export recrée sa base d'origine (CREATE DATABASE, USE) : ces lignes
		# d'en-tête sont retirées, et refus s'il en reste une
		gzip -dc "$1" | sed -e '1,/^USE `/{/^CREATE DATABASE /d;/^USE `/d;}' >"$DB_WORK/import.sql" || {
			log ERROR "export illisible (gzip)"; return "$E_TRANSFER"
		}
		if grep -q -e '^USE `' -e '^CREATE DATABASE ' "$DB_WORK/import.sql"; then
			log ERROR "export inattendu (plusieurs bases) : import refusé pour ne pas toucher la base en service"
			return "$E_PRECHECK"
		fi
		db_run "$DB_CLIENT" -e "CREATE DATABASE \`$2\`" 2>"$DB_WORK/err" &&
			db_run "$DB_CLIENT" "$2" <"$DB_WORK/import.sql" 2>>"$DB_WORK/err"
	else
		db_run "$DB_CLIENT" -X -q -d postgres -c "CREATE DATABASE \"$2\"" 2>"$DB_WORK/err" &&
			db_run "$(db_tool pg_restore)" --no-owner --no-acl -d "$2" <"$1" 2>>"$DB_WORK/err"
	fi
}

cmd_restore_db() {
	[ $# -ge 4 ] && [ $# -le 5 ] ||
		die "$E_USAGE" "usage : $PROG restore-db <job> <destination|-> <point> <base> [nouvelle_base]"
	_job=$1 _rd=$2 _pt=$3 _db=$4 _new=${5:-${4}_restauree_$(date '+%Y%m%d_%H%M')}
	config_require_job "$_job"
	job_load "$_job"
	[ -n "$J_db_type" ] || die "$E_CONFIG" "le job $_job n'exporte pas de base (db_type)"
	for _n in "$_db" "$_new"; do
		case $_n in '' | *[!A-Za-z0-9_]*) die "$E_USAGE" "nom de base invalide : $_n (lettres, chiffres et _)" ;; esac
	done
	[ "${#_new}" -le 63 ] || die "$E_USAGE" "nom de base trop long : $_new"
	[ "$_new" != "$_db" ] || die "$E_USAGE" "la restauration va dans une base neuve : choisissez un autre nom que $_db"
	case $_pt in
	current | full/[0-9]*-[0-9]* | incremental/[0-9]*-[0-9]* | archives/*.tar.gz | archives/*.tar.gz.gpg) ;;
	*) die "$E_USAGE" "point invalide : $_pt (voir '$PROG restore list $_job')" ;;
	esac
	case $_pt in *..* | */*/* | *[!A-Za-z0-9_./-]*) die "$E_USAGE" "point invalide : $_pt" ;; esac
	_rp=$(restore_targets | awk -F'\t' -v d="$_rd" '$1 == d { print $2; exit }')
	[ -n "$_rp" ] || die "$E_USAGE" "destination inconnue pour $_job : $_rd"
	ensure_dirs
	CUR_JOB=$_job
	mkdir -p "$LOG_DIR/jobs/$_job"
	RUN_LOG=$LOG_DIR/jobs/$_job/$(date '+%Y%m%d-%H%M%S')-$$.restore.log
	restore_apply "$_job" "$_rd" "$_rp" || die "$E_CONFIG" "destination $_rd introuvable"
	trap cleanup EXIT
	db_tools || exit
	db_prepare || exit
	if db_exists "$_new"; then die "$E_PRECHECK" "la base $_new existe déjà : choisissez un autre nom"; fi
	restore_open
	log INFO "restauration de la base $_db ($_pt, ${_rd#-}) dans la nouvelle base $_new"
	restore_points >"$WORK_DIR/points"
	grep -qx -- "$_pt" "$WORK_DIR/points" || die "$E_USAGE" "point introuvable sur la destination : $_pt"
	case $_pt in
	archives/*)
		mkdir -p "$WORK_DIR/x"
		restore_archive "$_pt" "$WORK_DIR/x" || exit
		_f=$WORK_DIR/x/$(basename -- "$J_source")/$_db$DB_EXT
		;;
	*)
		restore_point_file "$_pt" "$_db$DB_EXT" "$WORK_DIR" >>"$RUN_LOG" 2>&1
		_f=$WORK_DIR/$_db$DB_EXT
		;;
	esac
	[ -s "$_f" ] || die "$E_PRECHECK" "la base $_db n'est pas dans cette sauvegarde ($_pt)"
	db_import "$_f" "$_new"
	_irc=$?
	if [ "$_irc" -eq 0 ]; then
		log INFO "base restaurée : $_new (la base $_db n'a pas été modifiée)"
		printf 'base %s restaurée dans %s\n' "$_db" "$_new"
		return 0
	fi
	log ERROR "import en échec : $(head -n 5 "$DB_WORK/err" | tr '\n' ' ')"
	db_drop_new "$_new"
	die "$_irc" "restauration de la base en échec (la base $_new est retirée), voir $RUN_LOG"
}
