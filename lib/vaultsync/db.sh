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
	log INFO "base $1 exportée : $2 ($(du -k "$J_source/$2" | cut -f1) Ko)"
}

db_dump_all() {
	log INFO "export des bases ($J_db_type${J_db_host:+ sur $J_db_host}) vers $J_source"
	if [ "$J_db_type" = mysql ]; then
		DB_CLIENT=$(db_tool mysql mariadb) && DB_DUMP=$(db_tool mysqldump mariadb-dump) || {
			log ERROR "dépendance manquante : client MariaDB/MySQL (apt install mariadb-client)"
			return "$E_DEPS"
		}
		_ext=.sql.gz
	else
		DB_CLIENT=$(db_tool psql) && DB_DUMP=$(db_tool pg_dump) || {
			log ERROR "dépendance manquante : client PostgreSQL (apt install postgresql-client)"
			return "$E_DEPS"
		}
		_ext=.dump
	fi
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
	log INFO "$_dbok base(s) exportée(s)"
	return 0
}

db_cleanup() { [ -n "${DB_WORK:-}" ] && rm -rf "$DB_WORK"; DB_WORK=''; }
