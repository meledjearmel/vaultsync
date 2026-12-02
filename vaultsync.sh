#!/bin/sh
# vaultsync.sh - sauvegardes planifiées vers un serveur distant (mode push).
# POSIX sh strict (dash, bash, zsh en mode sh). Cahier des charges : SPEC.md.

set -u
umask 077

VERSION='0.1.0'
PROG='vaultsync'
MARKER_PREFIX='vaultsync:job='

# --- Codes de retour -------------------------------------------------------
E_OK=0           # succès
E_GENERIC=1      # erreur générique
E_USAGE=2        # mauvaise utilisation (arguments)
E_CONFIG=3       # configuration absente ou invalide
E_NOJOB=4        # job inconnu
E_DISABLED=5     # job désactivé
E_LOCKED=6       # job déjà en cours (verrou du job tenu)
E_QUEUE=7        # délai d'attente du verrou global dépassé
E_PRECHECK=8     # pré-contrôle en échec (source, destination...)
E_TRANSFER=9     # échec du transfert
E_AUTH=10        # échec d'authentification
E_DISK=11        # espace disque insuffisant
E_DEPS=12        # dépendance manquante
E_TIMEOUT=13     # job_timeout dépassé
E_NOTIMPL=20     # fonctionnalité pas encore disponible

JOB_KEYS='enabled protocol host user port source destination mode schedule
retention_days delete exclude gpg gpg_recipient ssh_key secrets_file
on_success on_failure retries retry_delay retry_backoff job_timeout'
GLOBAL_KEYS='max_parallel queue_timeout log_max_kb log_keep log_retention_days
web_bind web_port'

VERBOSE=0
QUIET=0
ASSUME_YES=0
CUR_JOB=''
RUN_LOG=''
LOCK_JOB=''
LOCK_SLOT=''

# --- Utilitaires ------------------------------------------------------------
die() { # code message...
	_dc=$1; shift
	printf '%s: %s\n' "$PROG" "$*" >&2
	exit "$_dc"
}

warn() { printf '%s: %s\n' "$PROG" "$*" >&2; }

is_uint() {
	case ${1:-} in '' | *[!0-9]*) return 1 ;; esac
	return 0
}

is_bool() {
	case ${1:-} in yes | no | true | false | on | off | 1 | 0) return 0 ;; esac
	return 1
}

is_true() {
	case ${1:-} in yes | true | on | 1) return 0 ;; esac
	return 1
}

valid_name() {
	case ${1:-} in '' | -* | *[!A-Za-z0-9_-]*) return 1 ;; esac
	[ "$1" != global ] && [ "${#1}" -le 64 ]
}

now_iso() { date '+%Y-%m-%dT%H:%M:%S%z'; }
now_epoch() { date '+%s'; }

# --- Chemins (SPEC §9) -------------------------------------------------------
init_paths() {
	if [ "$(id -u)" -eq 0 ]; then
		_cfgdir=/etc/vaultsync
		_logdir=/var/log/vaultsync
		_statedir=/var/lib/vaultsync
	else
		: "${HOME:?HOME non défini}"
		_cfgdir=${XDG_CONFIG_HOME:-$HOME/.config}/vaultsync
		_logdir=${XDG_STATE_HOME:-$HOME/.local/state}/vaultsync
		_statedir=$_logdir
	fi
	CONFIG_FILE=${VAULTSYNC_CONFIG:-$_cfgdir/vaultsync.conf}
	LOG_DIR=${VAULTSYNC_LOG_DIR:-$_logdir}
	STATE_DIR=${VAULTSYNC_STATE_DIR:-$_statedir}
	GLOBAL_LOG=$LOG_DIR/vaultsync.log
	LOCK_DIR=$STATE_DIR/locks
	STATUS_DIR=$STATE_DIR/status
}

ensure_dirs() {
	mkdir -p "$LOG_DIR/jobs" "$LOCK_DIR" "$STATUS_DIR" ||
		die "$E_GENERIC" "impossible de créer $LOG_DIR ou $STATE_DIR"
}

# --- Logs (SPEC §10) ---------------------------------------------------------
glog_rotate() {
	[ -f "$GLOBAL_LOG" ] || return 0
	_sz=$(wc -c <"$GLOBAL_LOG" 2>/dev/null | tr -d ' ')
	is_uint "$_sz" || return 0
	[ "$_sz" -gt $((G_log_max_kb * 1024)) ] || return 0
	_n=$G_log_keep
	rm -f "$GLOBAL_LOG.$_n"
	while [ "$_n" -gt 1 ]; do
		_p=$((_n - 1))
		[ -f "$GLOBAL_LOG.$_p" ] && mv -f "$GLOBAL_LOG.$_p" "$GLOBAL_LOG.$_n"
		_n=$_p
	done
	mv -f "$GLOBAL_LOG" "$GLOBAL_LOG.1"
}

# log NIVEAU message... : journal du run + journal global (+ stderr)
log() {
	_lv=$1; shift
	_line="$(now_iso) [$_lv] [${CUR_JOB:--}] $*"
	if [ -n "$RUN_LOG" ]; then
		printf '%s\n' "$_line" >>"$RUN_LOG" 2>/dev/null || :
	fi
	if mkdir -p "$LOG_DIR" 2>/dev/null; then
		glog_rotate
		printf '%s\n' "$_line" >>"$GLOBAL_LOG" 2>/dev/null || :
	fi
	case $_lv in
	ERROR | WARN) printf '%s\n' "$_line" >&2 ;;
	*)
		if [ "$QUIET" -eq 0 ] && { [ "$VERBOSE" -ge 1 ] || [ -t 2 ]; }; then
			printf '%s\n' "$_line" >&2
		fi
		;;
	esac
}

# --- Configuration (SPEC §14) ------------------------------------------------
# Format : sections [global] et [nom_du_job], lignes cle=valeur,
# commentaires # ou ; en début de ligne, guillemets externes retirés.

config_perm_check() {
	[ -f "$CONFIG_FILE" ] || die "$E_CONFIG" "configuration introuvable : $CONFIG_FILE (lancez '$PROG setup')"
	[ -r "$CONFIG_FILE" ] || die "$E_CONFIG" "configuration illisible : $CONFIG_FILE"
	# shellcheck disable=SC2012
	_perm=$(ls -ld -- "$CONFIG_FILE" | cut -c1-10)
	case $_perm in
	?????w???? | ????????w?)
		die "$E_CONFIG" "$CONFIG_FILE est modifiable par le groupe ou les autres (chmod 600 conseillé) : refusé, les hooks y sont exécutés"
		;;
	esac
}

# Liste des sections de jobs, dans l'ordre du fichier
config_jobs() {
	awk '
	{ sub(/\r$/, "") }
	/^[ \t]*\[[A-Za-z0-9_-]+\][ \t]*$/ {
		s = $0; sub(/^[ \t]*\[/, "", s); sub(/\][ \t]*$/, "", s)
		if (s != "global") print s
	}' "$CONFIG_FILE"
}

# Affiche cle=valeur de la section (valeurs nettoyées)
config_dump() {
	awk -v want="$1" '
	function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
	{ sub(/\r$/, "") }
	/^[ \t]*([#;]|$)/ { next }
	/^[ \t]*\[/ { s = $0; sub(/^[ \t]*\[/, "", s); sub(/\][ \t]*$/, "", s); cur = s; next }
	cur == want {
		i = index($0, "="); if (!i) next
		k = trim(substr($0, 1, i - 1)); v = trim(substr($0, i + 1))
		if (v ~ /^".*"$/ || v ~ /^\047.*\047$/) v = substr(v, 2, length(v) - 2)
		print k "=" v
	}' "$CONFIG_FILE"
}

# Contrôle syntaxique : sections, clés connues, doublons
config_syntax_check() {
	awk -v jk="$JOB_KEYS" -v gk="$GLOBAL_KEYS" -v f="$CONFIG_FILE" '
	function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
	function err(m) { printf "%s:%d: %s\n", f, NR, m > "/dev/stderr"; n++ }
	BEGIN {
		c = split(jk, a, /[ \t\n]+/); for (i = 1; i <= c; i++) if (a[i] != "") J[a[i]] = 1
		c = split(gk, a, /[ \t\n]+/); for (i = 1; i <= c; i++) if (a[i] != "") G[a[i]] = 1
	}
	{ sub(/\r$/, "") }
	/^[ \t]*([#;]|$)/ { next }
	/^[ \t]*\[/ {
		if ($0 !~ /^[ \t]*\[[A-Za-z0-9_-]+\][ \t]*$/) { err("section invalide (lettres, chiffres, _ et - uniquement)"); cur = "!"; next }
		s = $0; sub(/^[ \t]*\[/, "", s); sub(/\][ \t]*$/, "", s)
		if (length(s) > 64) err("nom de section trop long")
		if (s in seen) err("section [" s "] en double")
		seen[s] = 1; cur = s; next
	}
	{
		i = index($0, "=")
		if (!i) { err("ligne invalide (attendu cle=valeur)"); next }
		k = trim(substr($0, 1, i - 1))
		if (cur == "") { err("clé \"" k "\" hors de toute section"); next }
		if (cur == "!") next
		if (cur == "global") { if (!(k in G)) err("clé globale inconnue : " k) }
		else if (!(k in J)) err("clé inconnue dans [" cur "] : " k)
		if ((cur SUBSEP k) in ks) err("clé \"" k "\" en double dans [" cur "]")
		ks[cur SUBSEP k] = 1
	}
	END { exit (n > 0) }' "$CONFIG_FILE"
}

global_load() {
	G_max_parallel=1
	G_queue_timeout=7200
	G_log_max_kb=1024
	G_log_keep=5
	G_log_retention_days=30
	G_web_bind=127.0.0.1
	G_web_port=8765
	[ -f "$CONFIG_FILE" ] || return 0
	while IFS= read -r _l; do
		[ -n "$_l" ] || continue
		_k=${_l%%=*}; _v=${_l#*=}
		case $_k in
		max_parallel) G_max_parallel=$_v ;;
		queue_timeout) G_queue_timeout=$_v ;;
		log_max_kb) G_log_max_kb=$_v ;;
		log_keep) G_log_keep=$_v ;;
		log_retention_days) G_log_retention_days=$_v ;;
		web_bind) G_web_bind=$_v ;;
		web_port) G_web_port=$_v ;;
		esac
	done <<EOF
$(config_dump global)
EOF
}

# Charge un job dans les variables J_* ; retourne 1 si le job n'existe pas
job_load() {
	J_name=$1
	J_enabled=yes; J_protocol=''; J_host=''; J_user=''; J_port=''
	J_source=''; J_destination=''; J_mode=incremental; J_schedule=''
	J_retention_days=0; J_delete=no; J_exclude=''; J_gpg=no; J_gpg_recipient=''
	J_ssh_key=''; J_secrets_file=''; J_on_success=''; J_on_failure=''
	J_retries=3; J_retry_delay=300; J_retry_backoff=no; J_job_timeout=0
	config_jobs | grep -qx -- "$1" || return 1
	while IFS= read -r _l; do
		[ -n "$_l" ] || continue
		_k=${_l%%=*}; _v=${_l#*=}
		case $_k in
		enabled) J_enabled=$_v ;;
		protocol) J_protocol=$_v ;;
		host) J_host=$_v ;;
		user) J_user=$_v ;;
		port) J_port=$_v ;;
		source) J_source=$_v ;;
		destination) J_destination=$_v ;;
		mode) J_mode=$_v ;;
		schedule) J_schedule=$_v ;;
		retention_days) J_retention_days=$_v ;;
		delete) J_delete=$_v ;;
		exclude) J_exclude=$_v ;;
		gpg) J_gpg=$_v ;;
		gpg_recipient) J_gpg_recipient=$_v ;;
		ssh_key) J_ssh_key=$_v ;;
		secrets_file) J_secrets_file=$_v ;;
		on_success) J_on_success=$_v ;;
		on_failure) J_on_failure=$_v ;;
		retries) J_retries=$_v ;;
		retry_delay) J_retry_delay=$_v ;;
		retry_backoff) J_retry_backoff=$_v ;;
		job_timeout) J_job_timeout=$_v ;;
		esac
	done <<EOF
$(config_dump "$1")
EOF
	# utilisées aux étapes 2 et 4
	: "$J_exclude" "$J_on_success" "$J_on_failure"
	return 0
}

# --- Jours, modes, planification --------------------------------------------
day_num() { # mon..sun ou 1..7 -> 1..7
	case $1 in
	mon | 1) echo 1 ;; tue | 2) echo 2 ;; wed | 3) echo 3 ;; thu | 4) echo 4 ;;
	fri | 5) echo 5 ;; sat | 6) echo 6 ;; sun | 7) echo 7 ;;
	*) return 1 ;;
	esac
}

# days_match LISTE JOUR(1..7) ; LISTE = jour|jour-jour, séparés par +
days_match() {
	printf '%s\n' "$1" | tr '+' '\n' | {
		_hit=1
		while IFS= read -r _d; do
			case $_d in
			*-*)
				_a=$(day_num "${_d%-*}") || exit 2
				_b=$(day_num "${_d#*-}") || exit 2
				if [ "$_a" -le "$_b" ]; then
					[ "$2" -ge "$_a" ] && [ "$2" -le "$_b" ] && _hit=0
				else
					{ [ "$2" -ge "$_a" ] || [ "$2" -le "$_b" ]; } && _hit=0
				fi
				;;
			*)
				_a=$(day_num "$_d") || exit 2
				[ "$_a" -eq "$2" ] && _hit=0
				;;
			esac
		done
		exit "$_hit"
	}
}

# mode = entrée[,entrée] ; entrée = incremental|archive|full[@jours]
mode_spec_valid() {
	printf '%s\n' "$1" | tr ',' '\n' | {
		_any=0
		while IFS= read -r _e; do
			_any=1
			case ${_e%%@*} in incremental | archive | full) ;; *) exit 1 ;; esac
			case $_e in
			*@*) days_match "${_e#*@}" 1; [ $? -eq 2 ] && exit 1 ;;
			esac
		done
		[ "$_any" -eq 1 ]
	}
}

# Modes à exécuter pour le jour donné (1..7), un par ligne, sans doublon
modes_for_day() {
	printf '%s\n' "$1" | tr ',' '\n' | while IFS= read -r _e; do
		case $_e in
		*@*) days_match "${_e#*@}" "$2" && printf '%s\n' "${_e%%@*}" ;;
		*) printf '%s\n' "$_e" ;;
		esac
	done | awk '!seen[$0]++'
}

strip0() { # retire les zéros de tête : 08 -> 8, 00 -> 0
	_s=$1
	while [ "${#_s}" -gt 1 ] && [ "${_s#0}" != "$_s" ]; do _s=${_s#0}; done
	printf '%s' "$_s"
}

hhmm_ok() {
	case $1 in [0-9]:[0-9][0-9] | [0-9][0-9]:[0-9][0-9]) ;; *) return 1 ;; esac
	[ "${1%%:*}" -le 23 ] && [ "${1#*:}" -le 59 ]
}

# schedule (SPEC §7) -> expression cron 5 champs
#   hourly [MM] | daily HH:MM | weekly JOUR HH:MM | monthly JJ HH:MM | cron F F F F F
schedule_to_cron() {
	set -f
	# shellcheck disable=SC2086
	set -- $1
	set +f
	case ${1:-} in
	hourly)
		[ $# -le 2 ] || return 1
		_m=${2:-0}
		is_uint "$_m" && [ "$_m" -le 59 ] || return 1
		printf '%s * * * *\n' "$(strip0 "$_m")"
		;;
	daily)
		[ $# -eq 2 ] && hhmm_ok "$2" || return 1
		printf '%s %s * * *\n' "$(strip0 "${2#*:}")" "$(strip0 "${2%%:*}")"
		;;
	weekly)
		[ $# -eq 3 ] && hhmm_ok "$3" || return 1
		_d=$(day_num "$2") || return 1
		printf '%s %s * * %s\n' "$(strip0 "${3#*:}")" "$(strip0 "${3%%:*}")" "$((_d % 7))"
		;;
	monthly)
		[ $# -eq 3 ] && hhmm_ok "$3" && is_uint "$2" || return 1
		[ "$2" -ge 1 ] && [ "$2" -le 28 ] || return 1
		printf '%s %s %s * *\n' "$(strip0 "${3#*:}")" "$(strip0 "${3%%:*}")" "$(strip0 "$2")"
		;;
	cron)
		shift
		[ $# -eq 5 ] || return 1
		for _f in "$@"; do
			case $_f in *[!0-9A-Za-z*/,-]*) return 1 ;; esac
		done
		printf '%s\n' "$*"
		;;
	*) return 1 ;;
	esac
}

# --- Validation sémantique --------------------------------------------------
VALID_ERRS=0
verr() { warn "config [$CUR_JOB]: $*"; VALID_ERRS=$((VALID_ERRS + 1)); }

job_validate() { # suppose job_load déjà fait
	CUR_JOB=$J_name
	VALID_ERRS=0
	is_bool "$J_enabled" || verr "enabled doit valoir yes ou no"
	case $J_protocol in
	ssh | sftp | smb | ftp | ftps) ;;
	'') verr "protocol manquant (ssh, sftp, smb, ftp, ftps)" ;;
	*) verr "protocol inconnu : $J_protocol" ;;
	esac
	case $J_host in
	'') verr "host manquant" ;;
	-* | *[!A-Za-z0-9._:-]*) verr "host invalide : $J_host" ;;
	esac
	case $J_user in
	'') verr "user manquant" ;;
	-* | *[!A-Za-z0-9._@-]*) verr "user invalide : $J_user" ;;
	esac
	if [ -n "$J_port" ]; then
		{ is_uint "$J_port" && [ "$J_port" -ge 1 ] && [ "$J_port" -le 65535 ]; } || verr "port invalide : $J_port"
	fi
	case $J_source in
	'') verr "source manquante" ;;
	/*) ;;
	*) verr "source doit être un chemin absolu" ;;
	esac
	case $J_destination in
	'') verr "destination manquante" ;;
	/ | . | .. | -* | ../* | */../* | */.. | */) verr "destination refusée (racine, .., ou / final) : $J_destination" ;;
	esac
	mode_spec_valid "$J_mode" || verr "mode invalide : $J_mode (ex. incremental@mon-sat,archive@sun)"
	if [ -n "$J_schedule" ]; then
		schedule_to_cron "$J_schedule" >/dev/null || verr "schedule invalide : $J_schedule"
	fi
	is_uint "$J_retention_days" || verr "retention_days doit être un entier"
	is_bool "$J_delete" || verr "delete doit valoir yes ou no"
	is_bool "$J_gpg" || verr "gpg doit valoir yes ou no"
	if is_true "$J_gpg" && [ -z "$J_gpg_recipient" ]; then
		verr "gpg=yes exige gpg_recipient"
	fi
	for _p in "$J_ssh_key" "$J_secrets_file"; do
		case $_p in '' | /*) ;; *) verr "chemin non absolu : $_p" ;; esac
	done
	is_uint "$J_retries" || verr "retries doit être un entier"
	is_uint "$J_retry_delay" || verr "retry_delay doit être un entier (secondes)"
	is_bool "$J_retry_backoff" || verr "retry_backoff doit valoir yes ou no"
	is_uint "$J_job_timeout" || verr "job_timeout doit être un entier (secondes, 0 = illimité)"
	CUR_JOB=''
	[ "$VALID_ERRS" -eq 0 ]
}

global_validate() {
	_ge=0
	for _kv in "max_parallel:$G_max_parallel" "queue_timeout:$G_queue_timeout" \
		"log_max_kb:$G_log_max_kb" "log_keep:$G_log_keep" \
		"log_retention_days:$G_log_retention_days" "web_port:$G_web_port"; do
		is_uint "${_kv#*:}" || { warn "config [global]: ${_kv%%:*} doit être un entier"; _ge=1; }
	done
	if is_uint "$G_max_parallel" && [ "$G_max_parallel" -lt 1 ]; then
		warn "config [global]: max_parallel doit être >= 1"; _ge=1
	fi
	if is_uint "$G_log_keep" && [ "$G_log_keep" -lt 1 ]; then
		warn "config [global]: log_keep doit être >= 1"; _ge=1
	fi
	case $G_web_bind in
	0.0.0.0 | '::' | '') warn "config [global]: web_bind ne peut pas écouter sur toutes les interfaces"; _ge=1 ;;
	esac
	return "$_ge"
}

# Charge et valide toute la configuration ; quitte avec E_CONFIG si invalide
config_require_valid() {
	config_perm_check
	config_syntax_check || die "$E_CONFIG" "configuration invalide : $CONFIG_FILE"
	global_load
	global_validate || die "$E_CONFIG" "configuration invalide : $CONFIG_FILE"
	_bad=0
	for _j in $(config_jobs); do
		job_load "$_j"
		job_validate || _bad=1
	done
	[ "$_bad" -eq 0 ] || die "$E_CONFIG" "configuration invalide : $CONFIG_FILE"
}

# --- Verrous (SPEC §13, §18) -------------------------------------------------
# Verrou = répertoire créé atomiquement par mkdir, contenant le PID.
lock_try() {
	if mkdir "$1" 2>/dev/null; then
		printf '%s\n' "$$" >"$1/pid"
		return 0
	fi
	_pid=$(cat "$1/pid" 2>/dev/null)
	# PID absent : le détenteur est en train de l'écrire, verrou considéré tenu
	[ -n "$_pid" ] || return 1
	kill -0 "$_pid" 2>/dev/null && return 1
	# verrou orphelin (processus disparu) : on le reprend
	rm -rf "$1"
	if mkdir "$1" 2>/dev/null; then
		printf '%s\n' "$$" >"$1/pid"
		return 0
	fi
	return 1
}

lock_release() {
	[ -n "$1" ] || return 0
	[ "$(cat "$1/pid" 2>/dev/null)" = "$$" ] && rm -rf "$1"
	return 0
}

lock_holder() { # affiche le PID vivant qui tient le verrou
	_pid=$(cat "$1/pid" 2>/dev/null) || return 1
	[ -n "$_pid" ] && kill -0 "$_pid" 2>/dev/null && printf '%s\n' "$_pid"
}

# Attend un créneau global (max_parallel) au plus queue_timeout secondes
slot_acquire() {
	_deadline=$(($(now_epoch) + G_queue_timeout))
	_said=0
	while :; do
		_i=1
		while [ "$_i" -le "$G_max_parallel" ]; do
			if lock_try "$LOCK_DIR/global.$_i"; then
				LOCK_SLOT=$LOCK_DIR/global.$_i
				return 0
			fi
			_i=$((_i + 1))
		done
		if [ "$_said" -eq 0 ]; then
			log INFO "en attente du verrou global (max_parallel=$G_max_parallel, queue_timeout=${G_queue_timeout}s)"
			_said=1
		fi
		[ "$(now_epoch)" -lt "$_deadline" ] || return 1
		sleep "${VAULTSYNC_POLL:-5}"
	done
}

cleanup() {
	lock_release "$LOCK_SLOT"; LOCK_SLOT=''
	lock_release "$LOCK_JOB"; LOCK_JOB=''
}

# --- Statut des jobs --------------------------------------------------------
status_write() { # job puis paires cle=valeur
	_sf=$STATUS_DIR/$1; shift
	_tmp=$_sf.tmp.$$
	printf '%s\n' "$@" >"$_tmp" && mv -f "$_tmp" "$_sf"
}

status_get() { # job cle
	[ -f "$STATUS_DIR/$1" ] || return 1
	sed -n "s/^$2=//p" "$STATUS_DIR/$1" | tail -n 1
}

cron_active() { # job
	command -v crontab >/dev/null 2>&1 || return 1
	crontab -l 2>/dev/null | awk -v m="$MARKER_PREFIX$1" '
		/^[ \t]*#/ { next }
		$NF == m && $(NF - 1) == "#" { f = 1 }
		END { exit !f }'
}

# --- Exécution d'un job (SPEC §17) ------------------------------------------
# Corps du transfert : complété à l'étape 2 (protocoles et modes).
job_execute() {
	_dow=$(date '+%u')
	_modes=$(modes_for_day "$J_mode" "$_dow" | tr '\n' ' ')
	if [ -z "$_modes" ]; then
		log INFO "aucun mode prévu aujourd'hui (jour $_dow) : rien à faire"
		return "$E_OK"
	fi
	log INFO "mode(s) du jour : $_modes"
	log WARN "transfert pas encore implémenté (étape 2) : aucune donnée copiée"
	return "$E_OK"
}

# run_job JOB DRY(0|1)
run_job() {
	config_require_valid
	job_load "$1" || die "$E_NOJOB" "job inconnu : $1"
	ensure_dirs
	CUR_JOB=$1
	DRY_RUN=$2
	if [ "$DRY_RUN" -eq 0 ] && ! is_true "$J_enabled"; then
		log WARN "job désactivé (enabled=$J_enabled) : non exécuté"
		exit "$E_DISABLED"
	fi

	trap cleanup EXIT
	trap 'exit 130' INT
	trap 'exit 143' TERM

	if ! lock_try "$LOCK_DIR/job.$1"; then
		log ERROR "déjà en cours (PID $(lock_holder "$LOCK_DIR/job.$1" || echo '?')) : exécution ignorée"
		exit "$E_LOCKED"
	fi
	LOCK_JOB=$LOCK_DIR/job.$1

	mkdir -p "$LOG_DIR/jobs/$1"
	_suffix=''
	[ "$DRY_RUN" -eq 1 ] && _suffix='.dry-run'
	RUN_LOG=$LOG_DIR/jobs/$1/$(date '+%Y%m%d-%H%M%S')-$$$_suffix.log
	_start=$(now_epoch)
	_start_iso=$(now_iso)
	log INFO "début : protocole=$J_protocol hote=$J_host mode=$J_mode dry_run=$DRY_RUN log=$RUN_LOG"

	_rc=$E_OK
	if [ "$DRY_RUN" -eq 0 ]; then
		if ! slot_acquire; then
			log ERROR "verrou global non obtenu après ${G_queue_timeout}s : abandon"
			_rc=$E_QUEUE
		fi
	fi
	if [ "$_rc" -eq "$E_OK" ]; then
		job_execute
		_rc=$?
	fi

	_dur=$(($(now_epoch) - _start))
	if [ "$_rc" -eq 0 ]; then _st=success; else _st=failure; fi
	log INFO "fin : statut=$_st code=$_rc duree=${_dur}s"

	if [ "$DRY_RUN" -eq 0 ]; then
		status_write "$1" "last_start=$_start_iso" "last_end=$(now_iso)" \
			"last_status=$_st" "last_rc=$_rc" "last_duration=$_dur" "last_log=$RUN_LOG"
		find "$LOG_DIR/jobs/$1" -type f -name '*.log' -mtime +"$G_log_retention_days" -exec rm -f {} \; 2>/dev/null
	fi
	cleanup
	exit "$_rc"
}

# --- Sous-commandes ---------------------------------------------------------
cmd_list() {
	config_require_valid
	printf '%-20s %-6s %-6s %-25s %-8s %-5s %s\n' JOB ACTIF PROTO 'DERNIERE EXECUTION' RESULTAT CRON 'EN COURS'
	for _j in $(config_jobs); do
		job_load "$_j"
		_last=$(status_get "$_j" last_end) || _last='-'
		_res=$(status_get "$_j" last_status) || _res='-'
		if cron_active "$_j"; then _cr=oui; else _cr=non; fi
		if lock_holder "$LOCK_DIR/job.$_j" >/dev/null 2>&1; then _run=oui; else _run=non; fi
		if is_true "$J_enabled"; then _en=oui; else _en=non; fi
		printf '%-20s %-6s %-6s %-25s %-8s %-5s %s\n' "$_j" "$_en" "$J_protocol" "${_last:--}" "${_res:--}" "$_cr" "$_run"
	done
}

cmd_status() {
	[ $# -eq 0 ] && { cmd_list; return; }
	config_require_valid
	job_load "$1" || die "$E_NOJOB" "job inconnu : $1"
	_sched=-
	[ -n "$J_schedule" ] && _sched="$J_schedule ($(schedule_to_cron "$J_schedule"))"
	printf 'job            : %s\n' "$1"
	printf 'actif          : %s\n' "$J_enabled"
	printf 'protocole      : %s\n' "$J_protocol"
	printf 'cible          : %s@%s:%s\n' "$J_user" "$J_host" "$J_destination"
	printf 'source         : %s\n' "$J_source"
	printf 'mode           : %s\n' "$J_mode"
	printf 'planification  : %s\n' "$_sched"
	if cron_active "$1"; then _cr=oui; else _cr=non; fi
	printf 'cron installé  : %s\n' "$_cr"
	_pid=$(lock_holder "$LOCK_DIR/job.$1" 2>/dev/null) || _pid=''
	printf 'en cours       : %s\n' "${_pid:+oui (PID $_pid)}${_pid:-non}"
	for _k in last_start last_end last_status last_rc last_duration last_log; do
		_v=$(status_get "$1" "$_k") || _v=''
		printf '%-15s: %s\n' "$_k" "${_v:--}"
	done
}

cmd_check() {
	config_require_valid
	printf 'configuration valide : %s (%s job(s))\n' "$CONFIG_FILE" "$(config_jobs | wc -l | tr -d ' ')"
}

not_yet() { die "$E_NOTIMPL" "'$1' sera disponible à l'étape $2"; }

usage() {
	cat <<EOF
Usage : $PROG [options] <commande> [arguments]

Commandes :
  setup                 assistant interactif (création / modification d'un job)
  install [job]         installe la tâche cron du job (ou de tous les jobs)
  uninstall [job]       retire les lignes cron marquées par $PROG
  run <job>             exécute un job (appelé par cron)
  dry-run <job>         simule un job sans rien copier ni supprimer
  list | status [job]   liste les jobs ou détaille un job
  check                 valide la configuration
  deps                  vérifie et installe les dépendances
  web start|stop|status page web de consultation et de pilotage

Options :
  -c FICHIER   fichier de configuration (défaut : $CONFIG_FILE)
  -v           verbeux        -q   silencieux
  -y           répondre oui aux confirmations
  -h           aide           -V   version

Codes de retour :
  0 succès, 1 erreur, 2 usage, 3 config, 4 job inconnu, 5 job désactivé,
  6 déjà en cours, 7 attente verrou global dépassée, 8 pré-contrôle,
  9 transfert, 10 authentification, 11 espace disque, 12 dépendance,
  13 job_timeout, 20 non disponible
EOF
}

main() {
	init_paths
	while [ $# -gt 0 ]; do
		case $1 in
		-c) [ $# -ge 2 ] || die "$E_USAGE" "-c exige un fichier"; CONFIG_FILE=$2; shift 2 ;;
		-v) VERBOSE=$((VERBOSE + 1)); shift ;;
		-q) QUIET=1; shift ;;
		-y) ASSUME_YES=1; shift ;;
		-h | --help) usage; exit 0 ;;
		-V | --version) printf '%s %s\n' "$PROG" "$VERSION"; exit 0 ;;
		--) shift; break ;;
		-*) die "$E_USAGE" "option inconnue : $1" ;;
		*) break ;;
		esac
	done
	global_load 2>/dev/null || :
	[ $# -gt 0 ] || { usage >&2; exit "$E_USAGE"; }
	_cmd=$1; shift
	case $_cmd in
	run | dry-run)
		[ $# -eq 1 ] || die "$E_USAGE" "usage : $PROG $_cmd <job>"
		valid_name "$1" || die "$E_USAGE" "nom de job invalide : $1"
		if [ "$_cmd" = run ]; then run_job "$1" 0; else run_job "$1" 1; fi
		;;
	list) [ $# -eq 0 ] || die "$E_USAGE" "usage : $PROG list"; cmd_list ;;
	status)
		[ $# -le 1 ] || die "$E_USAGE" "usage : $PROG status [job]"
		cmd_status "$@"
		;;
	check) cmd_check ;;
	setup) not_yet setup 6 ;;
	install | uninstall) not_yet "$_cmd" 3 ;;
	deps) not_yet deps 5 ;;
	web) not_yet web 7 ;;
	help) usage ;;
	*) die "$E_USAGE" "commande inconnue : $_cmd (voir $PROG -h)" ;;
	esac
}

# Variables utilisées par les étapes suivantes (retirer au fil de l'implémentation)
: "$ASSUME_YES" "$E_PRECHECK" "$E_TRANSFER" "$E_AUTH" "$E_DISK" "$E_DEPS" "$E_TIMEOUT"

main "$@"
