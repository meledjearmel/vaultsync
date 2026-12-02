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
on_success on_failure retries retry_delay retry_backoff job_timeout min_free_mb'
GLOBAL_KEYS='max_parallel queue_timeout log_max_kb log_keep log_retention_days
web_bind web_port'

VERBOSE=0
QUIET=0
ASSUME_YES=0
CUR_JOB=''
RUN_LOG=''
LOCK_JOB=''
LOCK_SLOT=''
WORK_DIR=''
DRY_RUN=0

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
	J_retries=3; J_retry_delay=300; J_retry_backoff=no; J_job_timeout=0; J_min_free_mb=100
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
		min_free_mb) J_min_free_mb=$_v ;;
		esac
	done <<EOF
$(config_dump "$1")
EOF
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
	case $J_ssh_key in *[[:space:]]*) verr "ssh_key ne doit pas contenir d'espace" ;; esac
	for _p in "$J_ssh_key" "$J_secrets_file"; do
		case $_p in '' | /*) ;; *) verr "chemin non absolu : $_p" ;; esac
	done
	is_uint "$J_retries" || verr "retries doit être un entier"
	is_uint "$J_retry_delay" || verr "retry_delay doit être un entier (secondes)"
	is_bool "$J_retry_backoff" || verr "retry_backoff doit valoir yes ou no"
	is_uint "$J_job_timeout" || verr "job_timeout doit être un entier (secondes, 0 = illimité)"
	is_uint "$J_min_free_mb" || verr "min_free_mb doit être un entier (Mo, 0 = pas de contrôle)"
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
	[ -n "$WORK_DIR" ] && rm -rf "$WORK_DIR"
	WORK_DIR=''
	lock_release "$LOCK_SLOT"; LOCK_SLOT=''
	lock_release "$LOCK_JOB"; LOCK_JOB=''
}

# --- Statut des jobs --------------------------------------------------------
status_write() { # job puis paires cle=valeur (les autres clés sont conservées)
	_sf=$STATUS_DIR/$1; shift
	_tmp=$_sf.tmp.$$
	_keys=' '
	for _p in "$@"; do _keys="$_keys${_p%%=*} "; done
	{
		if [ -f "$_sf" ]; then
			awk -v keys="$_keys" '{ k = $0; sub(/=.*/, "", k); if (index(keys, " " k " ") == 0) print }' "$_sf"
		fi
		printf '%s\n' "$@"
	} >"$_tmp" && mv -f "$_tmp" "$_sf"
}

status_get() { # job cle
	[ -f "$STATUS_DIR/$1" ] || return 1
	sed -n "s/^$2=//p" "$STATUS_DIR/$1" | tail -n 1
}

cron_active() { # job
	command -v crontab >/dev/null 2>&1 || return 1
	crontab -l 2>/dev/null | cron_marked "$1" | grep -q .
}

# --- Cron (SPEC §8) ------------------------------------------------------------
# Chaque ligne installée se termine par « # vaultsync:job=NOM ». Seules ces
# lignes sont modifiées ; le reste du crontab est recopié tel quel.

# Filtre : garde les lignes marquées pour JOB (ou toutes si JOB vide)
cron_marked() {
	awk -v m="$MARKER_PREFIX" -v j="${1:-}" '
		/^[ \t]*#/ { next }
		$(NF - 1) == "#" && index($NF, m) == 1 {
			if (j == "" || $NF == m j) print
		}'
}

# Filtre inverse : tout sauf les lignes marquées pour JOB (ou toutes)
cron_unmarked() {
	awk -v m="$MARKER_PREFIX" -v j="${1:-}" '
		!/^[ \t]*#/ && $(NF - 1) == "#" && index($NF, m) == 1 && (j == "" || $NF == m j) { next }
		{ print }'
}

crontab_read() { # crontab actuel (vide s'il n'existe pas)
	crontab -l 2>/dev/null || :
}

crontab_write() { # fichier : sauvegarde l'ancien crontab puis installe
	mkdir -p "$STATE_DIR/crontab-backups"
	crontab_read >"$STATE_DIR/crontab-backups/crontab.$(utc_stamp)"
	crontab "$1"
}

confirm() { # question
	[ "$ASSUME_YES" -eq 1 ] && return 0
	if [ ! -t 0 ]; then
		warn "confirmation impossible sans terminal : relancez avec -y pour confirmer"
		return 1
	fi
	printf '%s [o/N] ' "$1" >&2
	read -r _ans || return 1
	case $_ans in o | O | oui | y | Y | yes) return 0 ;; esac
	return 1
}

self_path() { # chemin absolu du script
	case $0 in
	/*) _sp=$0 ;;
	*) _sp=$(cd "$(dirname -- "$0")" && pwd)/$(basename -- "$0") ;;
	esac
	printf '%s' "$_sp"
}

abs_path() {
	case $1 in
	/*) printf '%s' "$1" ;;
	*) printf '%s/%s' "$(cd "$(dirname -- "$1")" && pwd)" "$(basename -- "$1")" ;;
	esac
}

# Ligne cron du job chargé dans J_* (aucun secret : seulement des chemins)
cron_line() {
	_expr=$(schedule_to_cron "$J_schedule") || return 1
	_env=''
	for _ev in VAULTSYNC_LOG_DIR VAULTSYNC_STATE_DIR; do
		eval "_evv=\${$_ev:-}"
		[ -n "$_evv" ] && _env="$_env$_ev=$(squote "$_evv") "
	done
	_cl="$_expr ${_env}/bin/sh $(squote "$SELF") -q -c $(squote "$CONFIG_ABS") run $J_name >/dev/null # $MARKER_PREFIX$J_name"
	case $_cl in
	*%*) warn "le caractère % est interdit dans les chemins (cron l'interprète)"; return 1 ;;
	esac
	printf '%s\n' "$_cl"
}

cmd_install() {
	_force=0
	while [ $# -gt 0 ]; do
		case $1 in
		-f | --force) _force=1; shift ;;
		-*) die "$E_USAGE" "option inconnue pour install : $1" ;;
		*) break ;;
		esac
	done
	[ $# -le 1 ] || die "$E_USAGE" "usage : $PROG install [-f] [job]"
	command -v crontab >/dev/null 2>&1 || die "$E_DEPS" "crontab introuvable (installez cron)"
	config_require_valid
	SELF=$(self_path)
	CONFIG_ABS=$(abs_path "$CONFIG_FILE")

	if [ $# -eq 1 ]; then
		job_load "$1" || die "$E_NOJOB" "job inconnu : $1"
		is_true "$J_enabled" || die "$E_DISABLED" "job $1 désactivé : activez-le avant d'installer sa tâche cron"
		[ -n "$J_schedule" ] || die "$E_CONFIG" "job $1 : aucune planification (schedule)"
		_jobs=$1
	else
		_jobs=''
		for _j in $(config_jobs); do
			job_load "$_j"
			if ! is_true "$J_enabled"; then
				printf 'ignoré : %s (désactivé)\n' "$_j"
			elif [ -z "$J_schedule" ]; then
				printf 'ignoré : %s (pas de schedule)\n' "$_j"
			else
				_jobs="$_jobs $_j"
			fi
		done
		[ -n "$_jobs" ] || die "$E_CONFIG" "aucun job installable"
	fi

	# dry-run obligatoire avant installation (SPEC §13)
	_retained=''
	for _j in $_jobs; do
		printf '== dry-run de %s ==\n' "$_j"
		(run_job "$_j" 1)
		_drc=$?
		if [ "$_drc" -ne 0 ] && [ "$_force" -eq 0 ]; then
			warn "dry-run de $_j en échec (code $_drc) : non installé (-f pour forcer)"
			continue
		fi
		[ "$_drc" -ne 0 ] && warn "dry-run de $_j en échec (code $_drc) : installation forcée"
		_retained="$_retained $_j"
	done
	[ -n "$_retained" ] || exit "$E_PRECHECK"

	_cur=$(mktemp) || die "$E_GENERIC" "mktemp impossible"
	_new=$(mktemp) || { rm -f "$_cur"; die "$E_GENERIC" "mktemp impossible"; }
	crontab_read >"$_cur"
	cp "$_cur" "$_new"
	_changes=0
	for _j in $_retained; do
		job_load "$_j"
		_line=$(cron_line) || { rm -f "$_cur" "$_new"; die "$E_CONFIG" "ligne cron impossible pour $_j"; }
		_old=$(cron_marked "$_j" <"$_cur")
		if [ "$_old" = "$_line" ]; then
			printf 'déjà à jour : %s\n' "$_j"
			continue
		fi
		[ -n "$_old" ] && printf 'remplace : %s\n' "$_old"
		printf 'ajoute   : %s\n' "$_line"
		cron_unmarked "$_j" <"$_new" >"$_new.t" && mv -f "$_new.t" "$_new"
		printf '%s\n' "$_line" >>"$_new"
		_changes=1
	done
	if [ "$_changes" -eq 0 ]; then
		rm -f "$_cur" "$_new"
		return 0
	fi
	if ! confirm "Modifier le crontab de $(id -un) ?"; then
		rm -f "$_cur" "$_new"
		printf 'crontab inchangé\n'
		exit "$E_GENERIC"
	fi
	crontab_write "$_new" || { rm -f "$_cur" "$_new"; die "$E_GENERIC" "écriture du crontab impossible"; }
	rm -f "$_cur" "$_new"
	log INFO "crontab mis à jour (install :$_retained)"
	printf 'crontab mis à jour\n'
}

cmd_uninstall() {
	[ $# -le 1 ] || die "$E_USAGE" "usage : $PROG uninstall [job]"
	if [ $# -eq 1 ]; then
		valid_name "$1" || die "$E_USAGE" "nom de job invalide : $1"
	fi
	command -v crontab >/dev/null 2>&1 || die "$E_DEPS" "crontab introuvable"
	_cur=$(mktemp) || die "$E_GENERIC" "mktemp impossible"
	crontab_read >"$_cur"
	_gone=$(cron_marked "${1:-}" <"$_cur")
	if [ -z "$_gone" ]; then
		rm -f "$_cur"
		printf 'aucune ligne %s à retirer%s\n' "$PROG" "${1:+ pour $1}"
		return 0
	fi
	printf '%s\n' "$_gone" | sed 's/^/retire : /'
	if ! confirm "Modifier le crontab de $(id -un) ?"; then
		rm -f "$_cur"
		printf 'crontab inchangé\n'
		exit "$E_GENERIC"
	fi
	cron_unmarked "${1:-}" <"$_cur" >"$_cur.new"
	crontab_write "$_cur.new" || { rm -f "$_cur" "$_cur.new"; die "$E_GENERIC" "écriture du crontab impossible"; }
	rm -f "$_cur" "$_cur.new"
	log INFO "crontab mis à jour (uninstall ${1:-tous})"
	printf 'crontab mis à jour\n'
}

# --- Outils communs aux transferts ------------------------------------------
# Arborescence gérée sur la destination D (périmètre du job, SPEC §6 et §13) :
#   D/current/              miroir incrémental
#   D/history/STAMP/        fichiers remplacés ou supprimés par l'incrémental
#   D/full/STAMP/           copies complètes (fichiers identiques en liens durs)
#   D/archives/JOB-STAMP.tar.gz[.gpg][.sha256]
# STAMP = AAAAMMJJ-HHMMSS en UTC. La rétention ne touche qu'à ces noms.

D8='[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]'
D6='[0-9][0-9][0-9][0-9][0-9][0-9]'

squote() { # protège une valeur pour le shell distant
	printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

utc_stamp() { date -u '+%Y%m%d-%H%M%S'; }

epoch_to_stamp() { # secondes epoch -> STAMP UTC (calcul pur, sans date -d)
	awk -v t="$1" 'BEGIN {
		d = int(t / 86400); s = t - d * 86400; z = d + 719468
		era = int((z >= 0 ? z : z - 146096) / 146097); doe = z - era * 146097
		yoe = int((doe - int(doe / 1460) + int(doe / 36524) - int(doe / 146096)) / 365)
		y = yoe + era * 400; doy = doe - (365 * yoe + int(yoe / 4) - int(yoe / 100))
		mp = int((5 * doy + 2) / 153); dd = doy - int((153 * mp + 2) / 5) + 1
		m = mp < 10 ? mp + 3 : mp - 9; if (m <= 2) y++
		printf "%04d%02d%02d-%02d%02d%02d\n", y, m, dd, int(s / 3600), int(s % 3600 / 60), s % 60
	}'
}

ssh_setup() {
	SSH_E="${VAULTSYNC_SSH:-ssh} -o BatchMode=yes -o ConnectTimeout=${VAULTSYNC_SSH_TIMEOUT:-20}"
	[ -n "$J_port" ] && SSH_E="$SSH_E -p $J_port"
	[ -n "$J_ssh_key" ] && SSH_E="$SSH_E -i $J_ssh_key"
	RSYNC=${VAULTSYNC_RSYNC:-rsync}
	REMOTE="$J_user@$J_host"
	QD=$(squote "$J_destination")
}

# Classe une erreur : ERR_CODE (code vaultsync) et TRANSIENT (1 = réessayable)
classify_err() { # code fichier_erreurs
	TRANSIENT=0
	if grep -qE 'Permission denied \(|Permission denied, please|Host key verification failed|Authentication failed|Too many authentication failures' "$2" 2>/dev/null; then
		ERR_CODE=$E_AUTH
	elif grep -qE 'No space left on device|Disk quota exceeded' "$2" 2>/dev/null; then
		ERR_CODE=$E_DISK
	elif grep -qiE 'connection (timed out|refused|reset|closed)|network is unreachable|no route to host|could not resolve hostname|temporary failure|broken pipe|timed out|timeout' "$2" 2>/dev/null; then
		ERR_CODE=$E_TRANSFER; TRANSIENT=1
	else
		ERR_CODE=$E_TRANSFER
		case $1 in 255 | 10 | 12 | 30 | 35) TRANSIENT=1 ;; esac
	fi
}

# remote_sh CMD : exécute CMD sur la destination (stderr dans $WORK_DIR/err)
remote_sh() {
	set -f
	# shellcheck disable=SC2086
	$SSH_E "$REMOTE" "$1" 2>"$WORK_DIR/err"
	_rs=$?
	set +f
	[ "$_rs" -eq 0 ] || sed 's/^/[ssh] /' "$WORK_DIR/err" >>"$RUN_LOG"
	return "$_rs"
}

remote_fail() { # code_ssh contexte -> journalise et retourne le code vaultsync
	classify_err "$1" "$WORK_DIR/err"
	log ERROR "$2 (code $1)$(head -n 1 "$WORK_DIR/err" | sed 's/^/ : /')"
	return "$ERR_CODE"
}

# rsync_run ARGS... : rsync via ssh, sortie et stats dans le log du run
rsync_run() {
	"$RSYNC" -e "$SSH_E" "$@" >"$WORK_DIR/out" 2>"$WORK_DIR/err"
	_rr=$?
	cat "$WORK_DIR/out" >>"$RUN_LOG"
	sed 's/^/[rsync] /' "$WORK_DIR/err" >>"$RUN_LOG"
	if [ "$DRY_RUN" -eq 1 ]; then
		grep -v -e '^$' -e '^Number of' -e '^Total' -e '^Literal' -e '^Matched' \
			-e '^File list' -e '^sent ' -e '^total size' "$WORK_DIR/out"
	fi
	_nf=$(sed -n 's/^Number of regular files transferred: //p' "$WORK_DIR/out")
	_vol=$(sed -n 's/^Total transferred file size: //p' "$WORK_DIR/out")
	[ -n "$_nf" ] && log INFO "fichiers transférés : $_nf, volume : ${_vol:-?}"
	case $_rr in
	0) return 0 ;;
	24)
		log WARN "des fichiers ont disparu pendant le transfert (rsync code 24)"
		return 0
		;;
	esac
	classify_err "$_rr" "$WORK_DIR/err"
	log ERROR "rsync a échoué (code $_rr)$(tail -n 1 "$WORK_DIR/err" | sed 's/^/ : /')"
	return "$ERR_CODE"
}

src_arg() { # dossier -> contenu (slash final), fichier -> tel quel
	if [ -d "$J_source" ]; then printf '%s/' "$J_source"; else printf '%s' "$J_source"; fi
}

# --- Modes de copie (SPEC §5) -------------------------------------------------
mode_incremental() {
	if [ "$DRY_RUN" -eq 0 ]; then
		remote_sh "mkdir -p -- $QD/current" || { remote_fail $? "création de $J_destination/current impossible"; return; }
	fi
	set -- -a -s --stats -i --exclude-from="$WORK_DIR/excludes" \
		--backup "--backup-dir=../history/$RUN_STAMP"
	is_true "$J_delete" && set -- "$@" --delete
	[ "$DRY_RUN" -eq 1 ] && set -- "$@" -n
	rsync_run "$@" "$(src_arg)" "$REMOTE:$J_destination/current/"
}

mode_full() {
	_prev=''
	if [ "$DRY_RUN" -eq 0 ]; then
		remote_sh "mkdir -p -- $QD/full" || { remote_fail $? "création de $J_destination/full impossible"; return; }
		_prev=$(remote_sh "ls -1 -- $QD/full" | grep -x -- "$D8-$D6" | sort | tail -n 1)
	fi
	set -- -a -s --stats -i --exclude-from="$WORK_DIR/excludes"
	[ -n "$_prev" ] && set -- "$@" "--link-dest=../$_prev"
	if [ "$DRY_RUN" -eq 1 ]; then
		set -- "$@" -n
		rsync_run "$@" "$(src_arg)" "$REMOTE:$J_destination/full/$RUN_STAMP/"
		return
	fi
	# copie dans STAMP.partial puis renommage : pas de copie incomplète visible
	rsync_run "$@" "$(src_arg)" "$REMOTE:$J_destination/full/$RUN_STAMP.partial/" || return
	remote_sh "mv -- $QD/full/$RUN_STAMP.partial $QD/full/$RUN_STAMP" ||
		{ remote_fail $? "finalisation de la copie complète impossible"; return; }
	log INFO "copie complète : $J_destination/full/$RUN_STAMP${_prev:+ (liens durs vers $_prev)}"
}

mode_archive() {
	_an=$J_name-$RUN_STAMP.tar.gz
	is_true "$J_gpg" && _an=$_an.gpg
	if [ "$DRY_RUN" -eq 1 ]; then
		_kb=$(du -sk -- "$J_source" 2>/dev/null | cut -f1)
		printf 'archive : créerait %s/archives/%s (source : %s Ko avant compression)\n' \
			"$J_destination" "$_an" "${_kb:-?}"
		log INFO "dry-run archive : $_an (${_kb:-?} Ko avant compression)"
		return 0
	fi
	_tgz=$WORK_DIR/$J_name-$RUN_STAMP.tar.gz
	_parent=$(dirname -- "$J_source")
	_base=$(basename -- "$J_source")
	if ! tar -C "$_parent" -X "$WORK_DIR/excludes" -czf "$_tgz" -- "$_base" 2>"$WORK_DIR/err"; then
		sed 's/^/[tar] /' "$WORK_DIR/err" >>"$RUN_LOG"
		log ERROR "création de l'archive impossible$(tail -n 1 "$WORK_DIR/err" | sed 's/^/ : /')"
		return "$E_TRANSFER"
	fi
	if is_true "$J_gpg"; then
		if ! gpg --batch --yes --trust-model always -r "$J_gpg_recipient" \
			-o "$_tgz.gpg" -e "$_tgz" 2>"$WORK_DIR/err"; then
			sed 's/^/[gpg] /' "$WORK_DIR/err" >>"$RUN_LOG"
			log ERROR "chiffrement gpg impossible (destinataire $J_gpg_recipient)"
			return "$E_PRECHECK"
		fi
		rm -f "$_tgz"
	fi
	_file=$WORK_DIR/$_an
	_lsz=$(wc -c <"$_file" | tr -d ' ')
	log INFO "archive créée : $_an ($_lsz octets)"
	set -- "$_file"
	if command -v sha256sum >/dev/null 2>&1; then
		(cd "$WORK_DIR" && sha256sum -- "$_an" >"$_an.sha256")
	elif command -v shasum >/dev/null 2>&1; then
		(cd "$WORK_DIR" && shasum -a 256 -- "$_an" >"$_an.sha256")
	fi
	[ -s "$_file.sha256" ] && set -- "$@" "$_file.sha256"

	remote_sh "mkdir -p -- $QD/archives" || { remote_fail $? "création de $J_destination/archives impossible"; return; }
	rsync_run -s --stats "$@" "$REMOTE:$J_destination/archives/" || return

	# contrôle d'intégrité : checksum distant si possible, sinon taille
	if [ -s "$_file.sha256" ]; then
		remote_sh "cd -- $QD/archives && command -v sha256sum >/dev/null 2>&1 || exit 99; sha256sum -c -- $(squote "$_an.sha256")" >/dev/null
		_vr=$?
		if [ "$_vr" -eq 0 ]; then
			log INFO "intégrité vérifiée (sha256)"
			return 0
		fi
		if [ "$_vr" -ne 99 ]; then
			log ERROR "contrôle sha256 distant en échec (code $_vr)"
			TRANSIENT=1
			return "$E_TRANSFER"
		fi
	fi
	_rsz=$(remote_sh "wc -c < $QD/archives/$(squote "$_an")" | tr -d ' ')
	if [ "$_rsz" != "$_lsz" ]; then
		log ERROR "taille distante ($_rsz) différente de la taille locale ($_lsz)"
		TRANSIENT=1
		return "$E_TRANSFER"
	fi
	log INFO "intégrité vérifiée (taille)"
}

# --- Rétention (SPEC §6) ------------------------------------------------------
retention_apply() {
	if [ "$J_retention_days" -eq 0 ]; then
		log INFO "rétention : désactivée (retention_days=0)"
		return 0
	fi
	_cut=$(epoch_to_stamp $(($(now_epoch) - J_retention_days * 86400)))
	_list=$(remote_sh "cd -- $QD 2>/dev/null || exit 0
for d in history full archives; do [ -d \"\$d\" ] && ls -1A -- \"\$d\" | sed \"s|^|\$d/|\"; done
exit 0") || { remote_fail $? "rétention : lecture de la destination impossible"; return; }
	# Sélection stricte : seuls les noms créés par vaultsync ; on garde toujours
	# la copie complète et l'archive les plus récentes.
	_victims=$(printf '%s\n' "$_list" | awk -v cut="$_cut" -v job="$J_name" -v cur="$RUN_STAMP" \
		-v d8="$D8" -v d6="$D6" '
	BEGIN { st = "^" d8 "-" d6 "$"; pa = "^" d8 "-" d6 "\\.partial$"
		ar = "^" d8 "-" d6 "\\.tar\\.gz(\\.gpg)?(\\.sha256)?$" }
	{
		i = index($0, "/"); if (!i) next
		dir = substr($0, 1, i - 1); n = substr($0, i + 1)
		if (dir == "history" && n ~ st) { if (n < cut) print $0 }
		else if (dir == "full" && n ~ st) { full[++nf] = n; if (n > nfull) nfull = n }
		else if (dir == "full" && n ~ pa) { if (substr(n, 1, 15) != cur) print $0 }
		else if (dir == "archives" && index(n, job "-") == 1) {
			r = substr(n, length(job) + 2)
			if (r ~ ar) { s = substr(r, 1, 15); arc[$0] = s; if (s > narc) narc = s }
		}
	}
	END {
		for (k = 1; k <= nf; k++) if (full[k] < cut && full[k] != nfull) print "full/" full[k]
		for (k in arc) if (arc[k] < cut && arc[k] != narc) print k
	}' | sort)
	if [ -z "$_victims" ]; then
		log INFO "rétention : rien à supprimer (limite $J_retention_days jours, avant $_cut UTC)"
		return 0
	fi
	if [ "$DRY_RUN" -eq 1 ]; then
		printf '%s\n' "$_victims" | sed "s|^|rétention : supprimerait $J_destination/|"
		log INFO "dry-run rétention : $(printf '%s\n' "$_victims" | wc -l | tr -d ' ') élément(s) à supprimer"
		return 0
	fi
	_rmargs=''
	for _v in $_victims; do
		_rmargs="$_rmargs $(squote "$_v")"
		log INFO "rétention : suppression de $J_destination/$_v"
	done
	remote_sh "cd -- $QD && rm -rf --$_rmargs" || { remote_fail $? "rétention : suppression impossible"; return; }
}

# --- job_timeout (SPEC §19) ----------------------------------------------------
# Un processus de surveillance attend job_timeout secondes, signale USR1 au
# script (qui note le dépassement) puis termine tous ses descendants : la
# commande en cours (rsync, ssh, tar...) s'arrête et l'échec remonte.
TIMED_OUT=0
WATCHDOG=''

watchdog_start() { # secondes
	trap 'TIMED_OUT=1' USR1
	# shellcheck disable=SC2016 # script exécuté par le sh de surveillance
	sh -c '
		trap "kill \$sp 2>/dev/null; exit 0" TERM
		sleep "$1" & sp=$!
		wait "$sp" || exit 0
		kill -s USR1 "$2" 2>/dev/null
		ps -A -o pid= -o ppid= | awk -v root="$2" -v me="$$" "
			{ p[\$1] = \$2 }
			END {
				d[root] = 1; c = 1
				while (c) { c = 0; for (x in p) if (!(x in d) && (p[x] in d)) { d[x] = 1; c = 1 } }
				for (x in d) if (x != root && x != me) print x
			}" | xargs kill 2>/dev/null
		exit 0' _ "$1" "$$" &
	WATCHDOG=$!
}

watchdog_stop() {
	[ -n "$WATCHDOG" ] || return 0
	kill "$WATCHDOG" 2>/dev/null
	wait "$WATCHDOG" 2>/dev/null
	WATCHDOG=''
}

# --- Pré-contrôles (SPEC §17.2) -------------------------------------------------
precheck_local() {
	for _dep in "$RSYNC" "${VAULTSYNC_SSH:-ssh}" tar gzip awk; do
		command -v "$_dep" >/dev/null 2>&1 || { log ERROR "dépendance manquante : $_dep (voir '$PROG deps')"; return "$E_DEPS"; }
	done
	if is_true "$J_gpg" && ! command -v gpg >/dev/null 2>&1; then
		log ERROR "dépendance manquante : gpg"
		return "$E_DEPS"
	fi
	if [ ! -e "$J_source" ] || [ ! -r "$J_source" ]; then
		log ERROR "source absente ou illisible : $J_source"
		return "$E_PRECHECK"
	fi
	if [ -n "$J_secrets_file" ]; then
		[ -f "$J_secrets_file" ] || { log ERROR "fichier de secrets introuvable : $J_secrets_file"; return "$E_PRECHECK"; }
		# shellcheck disable=SC2012
		case $(ls -ld -- "$J_secrets_file" | cut -c1-10) in
		????r????? | ?????w???? | ??????x??? | ???????r?? | ????????w? | ?????????x)
			log ERROR "fichier de secrets accessible au groupe ou aux autres (chmod 600 exigé) : $J_secrets_file"
			return "$E_PRECHECK"
			;;
		esac
	fi
	# archive : construite localement, il faut la place de la source dans TMPDIR
	case " $_modes " in
	*" archive "*)
		[ "$DRY_RUN" -eq 1 ] && return 0
		_need=$(du -sk -- "$J_source" 2>/dev/null | cut -f1)
		_free=$(df -Pk "${TMPDIR:-/tmp}" 2>/dev/null | awk 'NR == 2 { print $4 }')
		if is_uint "$_need" && is_uint "$_free" && [ "$_free" -lt "$_need" ]; then
			log ERROR "espace local insuffisant pour l'archive : ${_free} Ko libres dans ${TMPDIR:-/tmp}, ${_need} Ko nécessaires"
			return "$E_DISK"
		fi
		;;
	esac
	return 0
}

# Destination joignable et espace suffisant (dans la boucle de réessai)
precheck_remote() {
	remote_sh true || { remote_fail $? "destination injoignable ($REMOTE)"; return; }
	[ "$DRY_RUN" -eq 1 ] && return 0
	[ "$J_min_free_mb" -gt 0 ] || return 0
	_rfree=$(remote_sh "d=$QD; while [ ! -e \"\$d\" ]; do d=\$(dirname -- \"\$d\"); done; df -Pk -- \"\$d\" | awk 'NR == 2 { print \$4 }'")
	if ! is_uint "$_rfree"; then
		log WARN "espace libre distant inconnu (df indisponible ?) : contrôle ignoré"
		return 0
	fi
	if [ "$_rfree" -lt $((J_min_free_mb * 1024)) ]; then
		log ERROR "espace distant insuffisant : $((_rfree / 1024)) Mo libres, min_free_mb=$J_min_free_mb"
		TRANSIENT=0
		return "$E_DISK"
	fi
}

# --- Exécution d'un job (SPEC §17) ------------------------------------------
job_attempt() {
	TRANSIENT=0
	precheck_remote || return
	for _m in incremental full archive; do
		case " $_modes " in *" $_m "*) ;; *) continue ;; esac
		log INFO "mode $_m : début"
		"mode_$_m"
		_mrc=$?
		if [ "$_mrc" -ne 0 ]; then
			log ERROR "mode $_m : échec (code $_mrc)"
			return "$_mrc"
		fi
		log INFO "mode $_m : terminé"
	done
	retention_apply
}

job_execute() {
	ATTEMPTS=0
	_dow=$(date '+%u')
	_modes=$(modes_for_day "$J_mode" "$_dow" | tr '\n' ' ')
	if [ -z "$_modes" ]; then
		log INFO "aucun mode prévu aujourd'hui (jour $_dow) : rien à faire"
		return "$E_OK"
	fi
	log INFO "mode(s) du jour : $_modes"

	case $J_protocol in
	ssh) ;;
	*)
		log ERROR "protocole $J_protocol : disponible à l'étape 5"
		return "$E_NOTIMPL"
		;;
	esac
	ssh_setup
	precheck_local || return

	WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/vaultsync.XXXXXX") || { log ERROR "mktemp impossible"; return "$E_GENERIC"; }
	printf '%s\n' "$J_exclude" | tr ',' '\n' | sed -e 's/^[ \t]*//' -e 's/[ \t]*$//' -e '/^$/d' >"$WORK_DIR/excludes"
	RUN_STAMP=$(utc_stamp)

	# Réessais (SPEC §19) : uniquement les échecs transitoires
	_max=$((J_retries + 1))
	[ "$DRY_RUN" -eq 1 ] && _max=1
	_delay=$J_retry_delay
	_deadline=0
	[ "$J_job_timeout" -gt 0 ] && _deadline=$(($(now_epoch) + J_job_timeout))
	while :; do
		ATTEMPTS=$((ATTEMPTS + 1))
		log INFO "tentative $ATTEMPTS/$_max"
		job_attempt
		_arc=$?
		[ "$_arc" -eq 0 ] && return 0
		if [ "$TIMED_OUT" -eq 1 ]; then
			log ERROR "job_timeout dépassé (${J_job_timeout}s) : transfert interrompu"
			return "$E_TIMEOUT"
		fi
		if [ "$TRANSIENT" -ne 1 ]; then
			log ERROR "échec non transitoire (code $_arc) : pas de réessai"
			return "$_arc"
		fi
		if [ "$ATTEMPTS" -ge "$_max" ]; then
			log ERROR "échec après $ATTEMPTS tentative(s) (code $_arc)"
			return "$_arc"
		fi
		if [ "$_deadline" -gt 0 ] && [ $(($(now_epoch) + _delay)) -ge "$_deadline" ]; then
			log ERROR "pas de réessai : le délai de ${_delay}s dépasserait job_timeout"
			return "$E_TIMEOUT"
		fi
		log WARN "échec transitoire (code $_arc) : nouvel essai dans ${_delay}s"
		sleep "$_delay"
		if [ "$TIMED_OUT" -eq 1 ]; then
			log ERROR "job_timeout dépassé (${J_job_timeout}s)"
			return "$E_TIMEOUT"
		fi
		is_true "$J_retry_backoff" && _delay=$((_delay * 2))
	done
}

# --- Hooks (SPEC §11) -------------------------------------------------------------
# run_hook success|failure code durée [test] : la commande reçoit les variables
# VAULTSYNC_JOB, _STATUS, _EXIT_CODE, _LOG, _DURATION, _ATTEMPTS, _TEST.
run_hook() {
	if [ "$1" = success ]; then _hk=$J_on_success; else _hk=$J_on_failure; fi
	[ -n "$_hk" ] || return 0
	log INFO "hook on_$1 : exécution"
	VAULTSYNC_JOB=$J_name VAULTSYNC_STATUS=$1 VAULTSYNC_EXIT_CODE=$2 \
		VAULTSYNC_LOG=$RUN_LOG VAULTSYNC_DURATION=$3 VAULTSYNC_ATTEMPTS=${ATTEMPTS:-0} \
		VAULTSYNC_TEST=${4:-0} sh -c "$_hk" >>"$RUN_LOG" 2>&1 </dev/null
	_hrc=$?
	if [ "$_hrc" -eq 0 ]; then
		log INFO "hook on_$1 : terminé"
	else
		log WARN "hook on_$1 : échec (code $_hrc)"
	fi
	return "$_hrc"
}

cmd_test_hook() { # job [success|failure]
	[ $# -ge 1 ] && [ $# -le 2 ] || die "$E_USAGE" "usage : $PROG test-hook <job> [success|failure]"
	_kind=${2:-failure}
	case $_kind in success | failure) ;; *) die "$E_USAGE" "type de hook : success ou failure" ;; esac
	config_require_valid
	job_load "$1" || die "$E_NOJOB" "job inconnu : $1"
	ensure_dirs
	CUR_JOB=$1
	if [ "$_kind" = success ]; then _hk=$J_on_success; else _hk=$J_on_failure; fi
	[ -n "$_hk" ] || die "$E_CONFIG" "job $1 : aucun hook on_$_kind défini"
	mkdir -p "$LOG_DIR/jobs/$1"
	RUN_LOG=$LOG_DIR/jobs/$1/$(date '+%Y%m%d-%H%M%S')-$$.hook-test.log
	ATTEMPTS=0
	if [ "$_kind" = success ]; then _code=0; else _code=$E_TRANSFER; fi
	if run_hook "$_kind" "$_code" 0 1; then
		printf 'hook on_%s exécuté avec succès (log : %s)\n' "$_kind" "$RUN_LOG"
	else
		printf 'hook on_%s en échec (log : %s)\n' "$_kind" "$RUN_LOG"
		exit "$E_GENERIC"
	fi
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
		if [ "$DRY_RUN" -eq 0 ] && [ "$J_job_timeout" -gt 0 ]; then
			watchdog_start "$J_job_timeout"
		fi
		job_execute
		_rc=$?
		watchdog_stop
	fi

	_dur=$(($(now_epoch) - _start))
	if [ "$_rc" -eq 0 ]; then _st=success; else _st=failure; fi
	log INFO "fin : statut=$_st code=$_rc duree=${_dur}s tentatives=${ATTEMPTS:-0}"

	if [ "$DRY_RUN" -eq 0 ]; then
		status_write "$1" "last_start=$_start_iso" "last_end=$(now_iso)" \
			"last_status=$_st" "last_rc=$_rc" "last_duration=$_dur" "last_log=$RUN_LOG" \
			"last_attempts=${ATTEMPTS:-0}"
		find "$LOG_DIR/jobs/$1" -type f -name '*.log' -mtime +"$G_log_retention_days" -exec rm -f {} \; 2>/dev/null
	else
		status_write "$1" "last_dry_run=$(now_iso)" "last_dry_status=$_st" "last_dry_log=$RUN_LOG"
	fi
	# clôture : verrous libérés avant le hook (SPEC §17.8-9)
	cleanup
	if [ "$DRY_RUN" -eq 0 ]; then
		run_hook "$_st" "$_rc" "$_dur"
	fi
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
  install [-f] [job]    dry-run puis installe la tâche cron du job (ou de tous
                        les jobs actifs) ; -f installe même si le dry-run échoue
  uninstall [job]       retire les lignes cron marquées par $PROG
  run <job>             exécute un job (appelé par cron)
  dry-run <job>         simule un job sans rien copier ni supprimer
  list | status [job]   liste les jobs ou détaille un job
  check                 valide la configuration
  test-hook <job> [success|failure]
                        exécute le hook du job avec des variables de test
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
	test-hook) cmd_test_hook "$@" ;;
	setup) not_yet setup 6 ;;
	install) cmd_install "$@" ;;
	uninstall) cmd_uninstall "$@" ;;
	deps) not_yet deps 5 ;;
	web) not_yet web 7 ;;
	help) usage ;;
	*) die "$E_USAGE" "commande inconnue : $_cmd (voir $PROG -h)" ;;
	esac
}


# VAULTSYNC_LIB=1 : charge les fonctions sans exécuter (tests unitaires)
[ "${VAULTSYNC_LIB:-0}" = 1 ] || main "$@"
