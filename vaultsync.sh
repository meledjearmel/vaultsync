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
on_success on_failure retries retry_delay retry_backoff job_timeout min_free_mb
smb_share smb_mount tls_verify'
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
	J_smb_share=""; J_smb_mount=""; J_tls_verify=yes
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
		smb_share) J_smb_share=$_v ;;
		smb_mount) J_smb_mount=$_v ;;
		tls_verify) J_tls_verify=$_v ;;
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
	# smb monté (smb_mount) : ni hôte ni utilisateur, la destination est locale
	if [ "$J_protocol" != smb ] || [ -z "$J_smb_mount" ]; then
		case $J_host in
		'') verr "host manquant" ;;
		-* | *[!A-Za-z0-9._:-]*) verr "host invalide : $J_host" ;;
		esac
		case $J_user in
		'') verr "user manquant" ;;
		-* | *[!A-Za-z0-9._@-]*) verr "user invalide : $J_user" ;;
		esac
	fi
	case $J_protocol in
	ftp | ftps)
		[ -n "$J_secrets_file" ] || verr "$J_protocol exige secrets_file (password=...)"
		;;
	smb)
		if [ -n "$J_smb_mount" ]; then
			case $J_smb_mount in /*) ;; *) verr "smb_mount doit être un chemin absolu" ;; esac
		else
			case $J_smb_share in
			'') verr "smb exige smb_share (nom du partage) ou smb_mount (partage monté)" ;;
			*[!A-Za-z0-9._\$-]*) verr "smb_share invalide : $J_smb_share" ;;
			esac
			[ -n "$J_secrets_file" ] || verr "smb (smbclient) exige secrets_file (password=..., domain=...)"
			case ",$J_mode" in
			*,incremental*) verr "mode incremental impossible avec smbclient : utilisez smb_mount" ;;
			esac
			case "$J_source$J_destination" in
			*'"'* | *';'*) verr "guillemet ou ; interdits dans source et destination avec smbclient" ;;
			esac
		fi
		;;
	esac
	is_bool "$J_tls_verify" || verr "tls_verify doit valoir yes ou no"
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

# --- Moteurs de transfert (SPEC §4) ---------------------------------------------
# ENGINE=rsync : ssh (rsync sur ssh) et smb monté (smb_mount : destination locale)
# ENGINE=lftp  : sftp, ftp, ftps (FTPS explicite, AUTH TLS)
# ENGINE=smb   : smbclient (modes full et archive uniquement)
# Chaque moteur fournit : check_<e>, mode_incremental_<e>, mode_full_<e>,
# archive_upload_<e>, list_<e> (pour la rétention) et rm_<e>.

backend_setup() {
	RSYNC=${VAULTSYNC_RSYNC:-rsync}
	LOCAL_DEST=0
	SECRET_PASSWORD=''
	SSH_E="${VAULTSYNC_SSH:-ssh} -o BatchMode=yes -o ConnectTimeout=${VAULTSYNC_NET_TIMEOUT:-20}"
	[ -n "$J_port" ] && SSH_E="$SSH_E -p $J_port"
	[ -n "$J_ssh_key" ] && SSH_E="$SSH_E -i $J_ssh_key"
	REMOTE="$J_user@$J_host"
	DEST_PATH=$J_destination
	case $J_protocol in
	ssh) ENGINE=rsync; RDEST="$REMOTE:$DEST_PATH" ;;
	smb)
		if [ -n "$J_smb_mount" ]; then
			ENGINE=rsync; LOCAL_DEST=1
			DEST_PATH=${J_smb_mount%/}/$J_destination
			RDEST=$DEST_PATH
		else
			ENGINE=smb
		fi
		;;
	sftp | ftp | ftps) ENGINE=lftp ;;
	esac
	QD=$(squote "$DEST_PATH")
}

engine_deps() { # commandes nécessaires au job chargé
	printf '%s\n' tar gzip awk
	case $J_protocol in
	ssh) printf '%s\n' "$RSYNC" "${VAULTSYNC_SSH:-ssh}" ;;
	sftp) printf '%s\n' lftp ssh ;;
	ftp | ftps) printf '%s\n' lftp ;;
	smb) if [ -n "$J_smb_mount" ]; then printf '%s\n' "$RSYNC"; else printf '%s\n' smbclient; fi ;;
	esac
	is_true "$J_gpg" && printf '%s\n' gpg
	return 0
}

secret_get() { # clé -> valeur lue dans secrets_file (jamais journalisée)
	awk -v k="$1" '{ sub(/\r$/, "") } index($0, k "=") == 1 { v = substr($0, length(k) + 2) } END { if (v != "") print v }' "$J_secrets_file"
}

is_mounted() {
	[ "${VAULTSYNC_SKIP_MOUNTCHECK:-0}" = 1 ] && return 0
	if command -v mountpoint >/dev/null 2>&1; then
		mountpoint -q -- "$1"
	else
		awk -v m="${1%/}" '$2 == m { f = 1 } END { exit !f }' /proc/mounts 2>/dev/null
	fi
}

# Classe une erreur : ERR_CODE (code vaultsync) et TRANSIENT (1 = réessayable)
classify_err() { # code fichier_erreurs
	TRANSIENT=0
	if grep -qE 'Permission denied \(|Permission denied, please|Host key verification failed|Authentication failed|Too many authentication failures|Login incorrect|Login failed|NT_STATUS_LOGON_FAILURE|NT_STATUS_ACCESS_DENIED|NT_STATUS_ACCOUNT_' "$2" 2>/dev/null; then
		ERR_CODE=$E_AUTH
	elif grep -qE 'No space left on device|Disk quota exceeded|NT_STATUS_DISK_FULL|^55[2] |^452 ' "$2" 2>/dev/null; then
		ERR_CODE=$E_DISK
	elif grep -qiE 'connection (timed out|refused|reset|closed|lost)|network is unreachable|no route to host|could not resolve hostname|temporary failure|broken pipe|timed out|timeout|max-retries exceeded|not connected|NT_STATUS_(IO_TIMEOUT|CONNECTION_REFUSED|CONNECTION_RESET|HOST_UNREACHABLE|NETWORK_UNREACHABLE)' "$2" 2>/dev/null; then
		ERR_CODE=$E_TRANSFER; TRANSIENT=1
	else
		ERR_CODE=$E_TRANSFER
		case $1 in 255 | 10 | 12 | 30 | 35) TRANSIENT=1 ;; esac
	fi
}

engine_fail() { # code contexte -> journalise et retourne le code vaultsync
	classify_err "$1" "$WORK_DIR/err"
	log ERROR "$2 (code $1)$(grep -v '^[[:space:]]*$' "$WORK_DIR/err" | tail -n 1 | sed 's/^/ : /')"
	return "$ERR_CODE"
}
remote_fail() { engine_fail "$@"; }

# --- Moteur rsync -------------------------------------------------------------------
# remote_sh CMD : exécute CMD sur la destination (stderr dans $WORK_DIR/err)
remote_sh() {
	if [ "$LOCAL_DEST" -eq 1 ]; then
		sh -c "$1" 2>"$WORK_DIR/err"
		_rs=$?
	else
		set -f
		# shellcheck disable=SC2086
		$SSH_E "$REMOTE" "$1" 2>"$WORK_DIR/err"
		_rs=$?
		set +f
	fi
	[ "$_rs" -eq 0 ] || sed 's/^/[ssh] /' "$WORK_DIR/err" >>"$RUN_LOG"
	return "$_rs"
}

# rsync_run ARGS... : sortie et stats dans le log du run
rsync_run() {
	if [ "$LOCAL_DEST" -eq 1 ]; then
		"$RSYNC" "$@" >"$WORK_DIR/out" 2>"$WORK_DIR/err"
	else
		"$RSYNC" -e "$SSH_E" "$@" >"$WORK_DIR/out" 2>"$WORK_DIR/err"
	fi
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

check_rsync() {
	if [ "$LOCAL_DEST" -eq 1 ]; then
		is_mounted "$J_smb_mount" || {
			log ERROR "partage SMB non monté : $J_smb_mount (rien n'est copié sur le disque local)"
			TRANSIENT=0
			return "$E_PRECHECK"
		}
	fi
	remote_sh true || { remote_fail $? "destination injoignable ($REMOTE)"; return; }
}

free_kb_rsync() {
	remote_sh "d=$QD; while [ ! -e \"\$d\" ]; do d=\$(dirname -- \"\$d\"); done; df -Pk -- \"\$d\" | awk 'NR == 2 { print \$4 }'"
}

mode_incremental_rsync() {
	if [ "$DRY_RUN" -eq 0 ]; then
		remote_sh "mkdir -p -- $QD/current" || { remote_fail $? "création de $DEST_PATH/current impossible"; return; }
	fi
	set -- -a -s --stats -i --exclude-from="$WORK_DIR/excludes" \
		--backup "--backup-dir=../history/$RUN_STAMP"
	is_true "$J_delete" && set -- "$@" --delete
	[ "$DRY_RUN" -eq 1 ] && set -- "$@" -n
	rsync_run "$@" "$(src_arg)" "$RDEST/current/"
}

mode_full_rsync() {
	_prev=''
	if [ "$DRY_RUN" -eq 0 ]; then
		remote_sh "mkdir -p -- $QD/full" || { remote_fail $? "création de $DEST_PATH/full impossible"; return; }
		_prev=$(remote_sh "ls -1 -- $QD/full" | grep -x -- "$D8-$D6" | sort | tail -n 1)
	fi
	set -- -a -s --stats -i --exclude-from="$WORK_DIR/excludes"
	[ -n "$_prev" ] && set -- "$@" "--link-dest=../$_prev"
	if [ "$DRY_RUN" -eq 1 ]; then
		set -- "$@" -n
		rsync_run "$@" "$(src_arg)" "$RDEST/full/$RUN_STAMP/"
		return
	fi
	# copie dans STAMP.partial puis renommage : pas de copie incomplète visible
	rsync_run "$@" "$(src_arg)" "$RDEST/full/$RUN_STAMP.partial/" || return
	remote_sh "mv -- $QD/full/$RUN_STAMP.partial $QD/full/$RUN_STAMP" ||
		{ remote_fail $? "finalisation de la copie complète impossible"; return; }
	log INFO "copie complète : $DEST_PATH/full/$RUN_STAMP${_prev:+ (liens durs vers $_prev)}"
}

archive_upload_rsync() {
	remote_sh "mkdir -p -- $QD/archives" || { remote_fail $? "création de $DEST_PATH/archives impossible"; return; }
	set -- "$ARCH_FILE"
	[ -n "$ARCH_SHA" ] && set -- "$@" "$ARCH_SHA"
	rsync_run -s --stats "$@" "$RDEST/archives/" || return
	# contrôle d'intégrité : checksum distant si possible, sinon taille
	if [ -n "$ARCH_SHA" ]; then
		remote_sh "cd -- $QD/archives && command -v sha256sum >/dev/null 2>&1 || exit 99; sha256sum -c -- $(squote "$ARCH_NAME.sha256")" >/dev/null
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
	ARCH_RSIZE=$(remote_sh "wc -c < $QD/archives/$(squote "$ARCH_NAME")" | tr -d ' ')
	archive_size_check
}

list_rsync() {
	remote_sh "cd -- $QD 2>/dev/null || exit 0
for d in history full archives; do [ -d \"\$d\" ] && ls -1A -- \"\$d\" | sed \"s|^|\$d/|\"; done
exit 0"
}

rm_rsync() { # chemins relatifs à la destination
	_rmargs=''
	for _v in "$@"; do _rmargs="$_rmargs $(squote "$_v")"; done
	remote_sh "cd -- $QD && rm -rf --$_rmargs"
}

# --- Moteur lftp (sftp, ftp, ftps) ----------------------------------------------------
lq() { # protège une valeur pour un script lftp
	printf '"%s"' "$(printf '%s' "$1" | sed 's/[\\"]/\\&/g')"
}

lftp_header() {
	printf 'set cmd:fail-exit yes\nset net:max-retries 1\nset net:timeout %s\n' "${VAULTSYNC_NET_TIMEOUT:-20}"
	printf 'set net:reconnect-interval-base 5\nset xfer:clobber on\n'
	case $J_protocol in
	sftp)
		_cp="ssh -a -x -o ConnectTimeout=${VAULTSYNC_NET_TIMEOUT:-20}"
		[ -z "$SECRET_PASSWORD" ] && _cp="$_cp -o BatchMode=yes"
		[ -n "$J_ssh_key" ] && _cp="$_cp -i $J_ssh_key"
		printf 'set sftp:connect-program %s\n' "$(lq "$_cp")"
		_url=sftp
		;;
	ftp)
		printf 'set ftp:ssl-allow no\n'
		_url=ftp
		;;
	ftps)
		if is_true "$J_tls_verify"; then _tv=yes; else _tv=no; fi
		printf 'set ftp:ssl-force yes\nset ftp:ssl-protect-data yes\nset ssl:verify-certificate %s\n' "$_tv"
		_url=ftp
		;;
	esac
	_url="$_url://$J_host${J_port:+:$J_port}"
	if [ -n "$SECRET_PASSWORD" ]; then
		printf 'open --env-password -u %s %s\n' "$(lq "$J_user")" "$_url"
	else
		printf 'open -u %s %s\n' "$(lq "$J_user,")" "$_url"
	fi
}

# lftp_run : script lftp lu sur l'entrée standard ; mot de passe par
# l'environnement (LFTP_PASSWORD), jamais sur la ligne de commande
lftp_run() {
	{ lftp_header; cat; } >"$WORK_DIR/lftp.cmd"
	if [ -n "$SECRET_PASSWORD" ]; then
		LFTP_PASSWORD=$SECRET_PASSWORD lftp -f "$WORK_DIR/lftp.cmd" >"$WORK_DIR/out" 2>"$WORK_DIR/err" </dev/null
	else
		lftp -f "$WORK_DIR/lftp.cmd" >"$WORK_DIR/out" 2>"$WORK_DIR/err" </dev/null
	fi
	_lr=$?
	cat "$WORK_DIR/out" >>"$RUN_LOG"
	sed 's/^/[lftp] /' "$WORK_DIR/err" >>"$RUN_LOG"
	return "$_lr"
}

lftp_excludes() {
	while IFS= read -r _x; do
		printf ' -X %s' "$(lq "$_x")"
	done <"$WORK_DIR/excludes"
}

# commande de copie de la source vers DIR (mirror pour un dossier, put sinon)
lftp_copy() { # dossier_cible options_mirror
	if [ -d "$J_source" ]; then
		printf 'mirror -R --no-perms --no-umask -v%s%s %s %s\n' "$2" "$(lftp_excludes)" "$(lq "$J_source")" "$(lq "$1")"
	else
		printf 'mkdir -p -f %s\nput -O %s %s\n' "$(lq "$1")" "$(lq "$1")" "$(lq "$J_source")"
	fi
}

lftp_stats() {
	_nf=$(grep -c -e '^Transferring file' -e '^put ' "$WORK_DIR/out")
	log INFO "fichiers transférés : $_nf"
}

check_lftp() {
	printf 'cls -1 >/dev/null\n' | lftp_run || engine_fail $? "destination injoignable ($J_protocol://$J_host)"
}

mode_incremental_lftp() {
	log INFO "$J_protocol : pas d'historique des versions remplacées (history/) avec ce protocole"
	_o=''
	is_true "$J_delete" && _o="$_o --delete"
	if [ "$DRY_RUN" -eq 1 ]; then
		if [ -d "$J_source" ]; then
			lftp_copy "$DEST_PATH/current" "$_o --dry-run" | lftp_run || { engine_fail $? "simulation lftp en échec"; return; }
			grep -v '^$' "$WORK_DIR/out"
		else
			printf 'incremental : enverrait %s vers %s/current\n' "$J_source" "$DEST_PATH"
		fi
		return 0
	fi
	{
		printf 'mkdir -p -f %s\n' "$(lq "$DEST_PATH")"
		lftp_copy "$DEST_PATH/current" "$_o"
	} | lftp_run || { engine_fail $? "synchronisation $J_protocol en échec"; return; }
	lftp_stats
}

mode_full_lftp() {
	_p=$DEST_PATH/full/$RUN_STAMP
	if [ "$DRY_RUN" -eq 1 ]; then
		if [ -d "$J_source" ]; then
			lftp_copy "$_p" ' --dry-run' | lftp_run || { engine_fail $? "simulation lftp en échec"; return; }
			grep -v '^$' "$WORK_DIR/out"
		else
			printf 'full : enverrait %s vers %s\n' "$J_source" "$_p"
		fi
		return 0
	fi
	{
		printf 'mkdir -p -f %s\n' "$(lq "$DEST_PATH/full")"
		lftp_copy "$_p.partial" ''
		printf 'mv %s %s\n' "$(lq "$_p.partial")" "$(lq "$_p")"
	} | lftp_run || { engine_fail $? "copie complète $J_protocol en échec"; return; }
	lftp_stats
	log INFO "copie complète : $_p"
}

archive_upload_lftp() {
	{
		printf 'mkdir -p -f %s\n' "$(lq "$DEST_PATH/archives")"
		printf 'put -O %s %s\n' "$(lq "$DEST_PATH/archives")" "$(lq "$ARCH_FILE")"
		[ -n "$ARCH_SHA" ] && printf 'put -O %s %s\n' "$(lq "$DEST_PATH/archives")" "$(lq "$ARCH_SHA")"
		printf 'cls -1 -s --block-size=1 %s\n' "$(lq "$DEST_PATH/archives/$ARCH_NAME")"
	} | lftp_run || { engine_fail $? "envoi de l'archive en échec"; return; }
	ARCH_RSIZE=$(grep -F "$ARCH_NAME" "$WORK_DIR/out" | tail -n 1 | awk '{ print $1 }')
	archive_size_check
}

list_lftp() {
	{
		printf 'set cmd:fail-exit no\n'
		for _d in history full archives; do
			printf 'echo @@%s\ncls -1 %s\n' "$_d" "$(lq "$DEST_PATH/$_d/")"
		done
	} | lftp_run
	awk '/^@@/ { d = substr($0, 3); next }
		d != "" { n = $0; sub(/\/$/, "", n); sub(/.*\//, "", n); if (n != "") print d "/" n }' "$WORK_DIR/out"
}

rm_lftp() {
	for _v in "$@"; do
		printf 'rm -r -f %s\n' "$(lq "$DEST_PATH/$_v")"
	done | lftp_run
}

# --- Moteur smbclient ---------------------------------------------------------------------
# Les erreurs smbclient (NT_STATUS_*) ne changent pas toujours le code de
# retour : elles sont recherchées dans la sortie. NAME_COLLISION (mkdir
# d'un dossier existant) est ignorée.
smb_run() { # commandes smbclient séparées par ;
	set -- "//$J_host/$J_smb_share" -A "$WORK_DIR/smbauth" -c "$1"
	[ -n "$J_port" ] && set -- "$@" -p "$J_port"
	smbclient "$@" >"$WORK_DIR/out" 2>"$WORK_DIR/err" </dev/null
	_sr=$?
	cat "$WORK_DIR/out" >>"$RUN_LOG"
	sed 's/^/[smbclient] /' "$WORK_DIR/err" >>"$RUN_LOG"
	grep -h 'NT_STATUS_' "$WORK_DIR/out" >>"$WORK_DIR/err"
	if [ "$_sr" -eq 0 ] && grep -v 'NT_STATUS_OBJECT_NAME_COLLISION' "$WORK_DIR/err" | grep -q 'NT_STATUS_'; then
		_sr=1
	fi
	return "$_sr"
}

smb_mkdirs() { # chemin -> « mkdir "a"; mkdir "a/b"; ... »
	printf '%s\n' "$1" | awk -F/ '{
		p = ""
		for (i = 1; i <= NF; i++) {
			if ($i == "" || $i == ".") continue
			p = (p == "" ? $i : p "/" $i)
			printf "mkdir \"%s\"; ", p
		}
	}'
}

smb_auth_write() {
	{
		printf 'username=%s\npassword=%s\n' "$J_user" "$SECRET_PASSWORD"
		_dom=$(secret_get domain)
		[ -n "$_dom" ] && printf 'domain=%s\n' "$_dom"
	} >"$WORK_DIR/smbauth"
	chmod 600 "$WORK_DIR/smbauth"
}

check_smb() {
	smb_run 'du' >/dev/null || engine_fail $? "partage injoignable (//$J_host/$J_smb_share)"
}

free_kb_smb() {
	smb_run 'du' || return 1
	awk '/blocks of size/ { s = $5; sub(/\.$/, "", s); print int($6 * s / 1024) }' "$WORK_DIR/out" | tail -n 1
}

mode_incremental_smb() {
	log ERROR "mode incremental impossible avec smbclient : utilisez smb_mount (partage monté)"
	return "$E_CONFIG"
}

mode_full_smb() {
	_p=$DEST_PATH/full/$RUN_STAMP
	if [ "$DRY_RUN" -eq 1 ]; then
		_n=$(find "$J_source" -type f 2>/dev/null | wc -l | tr -d ' ')
		_kb=$(du -sk -- "$J_source" 2>/dev/null | cut -f1)
		printf 'full : copierait %s fichier(s) (%s Ko) vers //%s/%s/%s\n' "$_n" "${_kb:-?}" "$J_host" "$J_smb_share" "$_p"
		return 0
	fi
	[ -s "$WORK_DIR/excludes" ] && log WARN "exclude n'est pas pris en charge par smbclient : ignoré"
	if [ -d "$J_source" ]; then
		_c="$(smb_mkdirs "$_p.partial")prompt off; recurse on; lcd \"$J_source\"; cd \"$_p.partial\"; mput *"
	else
		_c="$(smb_mkdirs "$_p.partial")put \"$J_source\" \"$_p.partial/$(basename -- "$J_source")\""
	fi
	smb_run "$_c" || { engine_fail $? "copie complète SMB en échec"; return; }
	log INFO "fichiers transférés : $(grep -c '^putting file' "$WORK_DIR/out")"
	smb_run "rename \"$_p.partial\" \"$_p\"" || { engine_fail $? "finalisation de la copie complète impossible"; return; }
	log INFO "copie complète : //$J_host/$J_smb_share/$_p"
}

archive_upload_smb() {
	_a=$DEST_PATH/archives
	_c="$(smb_mkdirs "$_a")put \"$ARCH_FILE\" \"$_a/$ARCH_NAME\""
	[ -n "$ARCH_SHA" ] && _c="$_c; put \"$ARCH_SHA\" \"$_a/$ARCH_NAME.sha256\""
	smb_run "$_c" || { engine_fail $? "envoi de l'archive en échec"; return; }
	smb_run "ls \"$_a/$ARCH_NAME\"" || { engine_fail $? "archive introuvable après envoi"; return; }
	ARCH_RSIZE=$(awk -v n="$ARCH_NAME" '$1 == n { print $3 }' "$WORK_DIR/out")
	archive_size_check
}

list_smb() {
	for _d in history full archives; do
		smb_run "ls \"$DEST_PATH/$_d/*\"" >/dev/null 2>&1 || continue
		awk -v d="$_d" '$1 != "." && $1 != ".." && NF >= 3 && $2 ~ /^[A-Z]+$/ { print d "/" $1 }' "$WORK_DIR/out"
	done
	return 0
}

rm_smb() {
	_c=''
	for _v in "$@"; do
		case $_v in
		archives/*) _c="$_c del \"$DEST_PATH/$_v\";" ;;
		*) _c="$_c deltree \"$DEST_PATH/$_v\";" ;;
		esac
	done
	smb_run "$_c"
}

# --- Archive (commune aux moteurs) -------------------------------------------------
archive_size_check() {
	if [ "$ARCH_RSIZE" != "$ARCH_SIZE" ]; then
		log ERROR "taille distante (${ARCH_RSIZE:-?}) différente de la taille locale ($ARCH_SIZE)"
		TRANSIENT=1
		return "$E_TRANSFER"
	fi
	log INFO "intégrité vérifiée (taille)"
}

mode_archive() {
	ARCH_NAME=$J_name-$RUN_STAMP.tar.gz
	is_true "$J_gpg" && ARCH_NAME=$ARCH_NAME.gpg
	if [ "$DRY_RUN" -eq 1 ]; then
		_kb=$(du -sk -- "$J_source" 2>/dev/null | cut -f1)
		printf 'archive : créerait %s/archives/%s (source : %s Ko avant compression)\n' \
			"$DEST_PATH" "$ARCH_NAME" "${_kb:-?}"
		log INFO "dry-run archive : $ARCH_NAME (${_kb:-?} Ko avant compression)"
		return 0
	fi
	_tgz=$WORK_DIR/$J_name-$RUN_STAMP.tar.gz
	_parent=$(dirname -- "$J_source")
	_base=$(basename -- "$J_source")
	if ! tar -C "$_parent" -X "$WORK_DIR/excludes" -czf "$_tgz" -- "$_base" 2>"$WORK_DIR/err"; then
		sed 's/^/[tar] /' "$WORK_DIR/err" >>"$RUN_LOG"
		log ERROR "création de l'archive impossible$(tail -n 1 "$WORK_DIR/err" | sed 's/^/ : /')"
		TRANSIENT=0
		return "$E_TRANSFER"
	fi
	if is_true "$J_gpg"; then
		if ! gpg --batch --yes --trust-model always -r "$J_gpg_recipient" \
			-o "$_tgz.gpg" -e "$_tgz" 2>"$WORK_DIR/err"; then
			sed 's/^/[gpg] /' "$WORK_DIR/err" >>"$RUN_LOG"
			log ERROR "chiffrement gpg impossible (destinataire $J_gpg_recipient)"
			TRANSIENT=0
			return "$E_PRECHECK"
		fi
		rm -f "$_tgz"
	fi
	ARCH_FILE=$WORK_DIR/$ARCH_NAME
	ARCH_SIZE=$(wc -c <"$ARCH_FILE" | tr -d ' ')
	log INFO "archive créée : $ARCH_NAME ($ARCH_SIZE octets)"
	if command -v sha256sum >/dev/null 2>&1; then
		(cd "$WORK_DIR" && sha256sum -- "$ARCH_NAME" >"$ARCH_NAME.sha256")
	elif command -v shasum >/dev/null 2>&1; then
		(cd "$WORK_DIR" && shasum -a 256 -- "$ARCH_NAME" >"$ARCH_NAME.sha256")
	fi
	ARCH_SHA=''
	[ -s "$ARCH_FILE.sha256" ] && ARCH_SHA=$ARCH_FILE.sha256
	"archive_upload_$ENGINE"
}

# --- Rétention (SPEC §6) ------------------------------------------------------
retention_apply() {
	if [ "$J_retention_days" -eq 0 ]; then
		log INFO "rétention : désactivée (retention_days=0)"
		return 0
	fi
	_cut=$(epoch_to_stamp $(($(now_epoch) - J_retention_days * 86400)))
	_list=$("list_$ENGINE") || { engine_fail $? "rétention : lecture de la destination impossible"; return; }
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
	}' | sort -u)
	if [ -z "$_victims" ]; then
		log INFO "rétention : rien à supprimer (limite $J_retention_days jours, avant $_cut UTC)"
		return 0
	fi
	if [ "$DRY_RUN" -eq 1 ]; then
		printf '%s\n' "$_victims" | sed "s|^|rétention : supprimerait $DEST_PATH/|"
		log INFO "dry-run rétention : $(printf '%s\n' "$_victims" | wc -l | tr -d ' ') élément(s) à supprimer"
		return 0
	fi
	for _v in $_victims; do log INFO "rétention : suppression de $DEST_PATH/$_v"; done
	# shellcheck disable=SC2086 # noms validés par l'expression ci-dessus
	"rm_$ENGINE" $_victims || { engine_fail $? "rétention : suppression impossible"; return; }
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
	for _dep in $(engine_deps); do
		command -v "$_dep" >/dev/null 2>&1 || { log ERROR "dépendance manquante : $_dep (voir '$PROG deps')"; return "$E_DEPS"; }
	done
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
	"check_$ENGINE" || return
	[ "$DRY_RUN" -eq 1 ] && return 0
	[ "$J_min_free_mb" -gt 0 ] || return 0
	case $ENGINE in
	rsync) _rfree=$(free_kb_rsync) ;;
	smb) _rfree=$(free_kb_smb) ;;
	*)
		log INFO "contrôle d'espace distant indisponible avec $J_protocol : ignoré"
		return 0
		;;
	esac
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
		if [ "$_m" = archive ]; then mode_archive; else "mode_${_m}_$ENGINE"; fi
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

	backend_setup
	precheck_local || return

	WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/vaultsync.XXXXXX") || { log ERROR "mktemp impossible"; return "$E_GENERIC"; }
	if [ -n "$J_secrets_file" ]; then
		SECRET_PASSWORD=$(secret_get password)
		if [ -z "$SECRET_PASSWORD" ] && { [ "$ENGINE" = smb ] || [ "$J_protocol" = ftp ] || [ "$J_protocol" = ftps ]; }; then
			log ERROR "aucun « password= » dans $J_secrets_file"
			return "$E_PRECHECK"
		fi
	fi
	[ "$ENGINE" = smb ] && smb_auth_write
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
		# sans python3 : page statique régénérée après chaque job (SPEC §12)
		has_python || web_static >/dev/null 2>&1
	fi
	exit "$_rc"
}

# --- Sous-commandes ---------------------------------------------------------
# list [--porcelain] : --porcelain = une ligne par job, champs séparés par
# des tabulations : nom actif protocole planification dernière_fin statut
# code cron en_cours dernier_log mode
cmd_list() {
	_porc=0
	case ${1:-} in --porcelain) _porc=1 ;; '') ;; *) die "$E_USAGE" "usage : $PROG list [--porcelain]" ;; esac
	config_require_valid
	[ "$_porc" -eq 1 ] || printf '%-20s %-6s %-6s %-25s %-8s %-5s %s\n' JOB ACTIF PROTO 'DERNIERE EXECUTION' RESULTAT CRON 'EN COURS'
	for _j in $(config_jobs); do
		job_load "$_j"
		_last=$(status_get "$_j" last_end) || _last='-'
		_res=$(status_get "$_j" last_status) || _res='-'
		if cron_active "$_j"; then _cr=oui; else _cr=non; fi
		if lock_holder "$LOCK_DIR/job.$_j" >/dev/null 2>&1; then _run=oui; else _run=non; fi
		if is_true "$J_enabled"; then _en=oui; else _en=non; fi
		if [ "$_porc" -eq 1 ]; then
			_lrc=$(status_get "$_j" last_rc) || _lrc=''
			_llog=$(status_get "$_j" last_log) || _llog=''
			printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$_j" "$_en" "$J_protocol" \
				"${J_schedule:--}" "${_last:--}" "${_res:--}" "${_lrc:--}" "$_cr" "$_run" "${_llog:--}" "$J_mode"
		else
			printf '%-20s %-6s %-6s %-25s %-8s %-5s %s\n' "$_j" "$_en" "$J_protocol" "${_last:--}" "${_res:--}" "$_cr" "$_run"
		fi
	done
}

cmd_enable() { # job yes|no
	config_require_valid
	job_load "$1" || die "$E_NOJOB" "job inconnu : $1"
	config_set_key "$1" enabled "$2" || die "$E_GENERIC" "écriture de la configuration impossible"
	CUR_JOB=$1
	log INFO "job $([ "$2" = yes ] && echo activé || echo désactivé)"
	printf 'job %s : enabled=%s\n' "$1" "$2"
}

# show <job> : paramètres du job ; le contenu du fichier de secrets n'est
# jamais lu ni affiché
cmd_show() {
	config_require_valid
	job_load "$1" || die "$E_NOJOB" "job inconnu : $1"
	config_dump "$1" | sed 's/^\(secrets_file=.*\)$/\1  (contenu masqué)/'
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

# --- deps (SPEC §4, §16.1) -------------------------------------------------------
# Commandes requises selon les jobs configurés (toutes s'il n'y a pas de
# configuration), avec python3 pour la page web.
deps_needed() {
	printf '%s\n' tar gzip awk crontab python3
	if [ ! -r "$CONFIG_FILE" ]; then
		printf '%s\n' rsync ssh gpg lftp smbclient
		return 0
	fi
	for _j in $(config_jobs); do
		job_load "$_j"
		case $J_protocol in
		ssh) printf '%s\n' rsync ssh ;;
		sftp) printf '%s\n' lftp ssh ;;
		ftp | ftps) printf '%s\n' lftp ;;
		smb)
			if [ -n "$J_smb_mount" ]; then printf '%s\n' rsync mount.cifs; else printf '%s\n' smbclient; fi
			;;
		esac
		is_true "$J_gpg" && printf '%s\n' gpg
	done
	return 0
}

has_cmd() {
	# VAULTSYNC_DEPS_HIDE : commandes à considérer absentes (tests)
	case " ${VAULTSYNC_DEPS_HIDE:-} " in *" $1 "*) return 1 ;; esac
	command -v "$1" >/dev/null 2>&1 && return 0
	[ "$1" = mount.cifs ] && { [ -x /sbin/mount.cifs ] || [ -x /usr/sbin/mount.cifs ]; }
}

pkg_manager() {
	for _pm in apt-get dnf yum apk pacman zypper; do
		command -v "$_pm" >/dev/null 2>&1 && { printf '%s\n' "$_pm"; return 0; }
	done
	return 1
}

pkg_name() { # commande gestionnaire -> paquet
	case $1 in
	rsync | lftp | tar | gzip) printf '%s' "$1" ;;
	awk) printf 'gawk' ;;
	mount.cifs) printf 'cifs-utils' ;;
	ssh)
		case $2 in
		apt-get | apk) printf 'openssh-client' ;;
		pacman) printf 'openssh' ;;
		*) printf 'openssh-clients' ;;
		esac
		;;
	crontab) if [ "$2" = apt-get ]; then printf 'cron'; else printf 'cronie'; fi ;;
	gpg)
		case $2 in
		dnf | yum) printf 'gnupg2' ;;
		zypper) printf 'gpg2' ;;
		*) printf 'gnupg' ;;
		esac
		;;
	smbclient) case $2 in apt-get | pacman) printf 'smbclient' ;; *) printf 'samba-client' ;; esac ;;
	python3) if [ "$2" = pacman ]; then printf 'python'; else printf 'python3'; fi ;;
	*) printf '%s' "$1" ;;
	esac
}

cmd_deps() {
	_check_only=0
	case ${1:-} in
	--check) _check_only=1 ;;
	'') ;;
	*) die "$E_USAGE" "usage : $PROG deps [--check]" ;;
	esac
	_pm=$(pkg_manager) || _pm=''
	_missing=''
	_pkgs=''
	printf '%-12s %-8s %s\n' COMMANDE ETAT PAQUET
	for _c in $(deps_needed | awk '!seen[$0]++'); do
		_pk=$(pkg_name "$_c" "${_pm:-apt-get}")
		if has_cmd "$_c"; then
			printf '%-12s %-8s %s\n' "$_c" ok "$_pk"
		else
			printf '%-12s %-8s %s\n' "$_c" absent "$_pk"
			_missing="$_missing $_c"
			case " $_pkgs " in *" $_pk "*) ;; *) _pkgs="$_pkgs $_pk" ;; esac
		fi
	done
	if [ -z "$_missing" ]; then
		printf 'toutes les dépendances sont présentes\n'
		return 0
	fi
	[ "$_check_only" -eq 1 ] && exit "$E_DEPS"
	[ -n "$_pm" ] || die "$E_DEPS" "aucun gestionnaire de paquets reconnu (apt, dnf, yum, apk, pacman, zypper) : installez$_pkgs à la main"
	case $_pm in
	apt-get) _ic="apt-get update && apt-get install -y$_pkgs" ;;
	dnf | yum) _ic="$_pm install -y$_pkgs" ;;
	apk) _ic="apk add$_pkgs" ;;
	pacman) _ic="pacman -S --needed --noconfirm$_pkgs" ;;
	zypper) _ic="zypper --non-interactive install$_pkgs" ;;
	esac
	if [ "$(id -u)" -eq 0 ]; then
		_run=''
	elif command -v sudo >/dev/null 2>&1; then
		_run='sudo '
	else
		die "$E_DEPS" "droits root nécessaires : lancez en root « $_ic »"
	fi
	printf 'commande : %ssh -c %s\n' "$_run" "$(squote "$_ic")"
	confirm "Installer les paquets manquants ($_pkgs ) ?" || { printf 'rien installé\n'; exit "$E_DEPS"; }
	if [ -n "$_run" ]; then sudo sh -c "$_ic"; else sh -c "$_ic"; fi || die "$E_DEPS" "installation en échec"
	log INFO "deps : installé$_pkgs"
	_still=''
	for _c in $_missing; do has_cmd "$_c" || _still="$_still $_c"; done
	[ -z "$_still" ] || die "$E_DEPS" "toujours absent après installation :$_still"
	printf 'dépendances installées\n'
}

# --- setup : assistant interactif (SPEC §16.2-3) ---------------------------------
# Les questions vont sur stderr, les réponses sont lues sur stdin (un terminal,
# ou un flux pour l'automatisation). Réponse vide = valeur proposée entre [].

ask() { # variable question défaut validateur
	while :; do
		if [ -n "$3" ]; then printf '%s [%s] : ' "$2" "$3" >&2; else printf '%s : ' "$2" >&2; fi
		IFS= read -r _a || die "$E_USAGE" "setup interrompu (fin de l'entrée)"
		[ -n "$_a" ] || _a=$3
		if "$4" "$_a"; then
			eval "$1=\$_a"
			return 0
		fi
	done
}

ask_yn() { # question défaut(o|n) -> 0 si oui
	while :; do
		if [ "$2" = o ]; then printf '%s [O/n] : ' "$1" >&2; else printf '%s [o/N] : ' "$1" >&2; fi
		IFS= read -r _a || die "$E_USAGE" "setup interrompu (fin de l'entrée)"
		[ -n "$_a" ] || _a=$2
		case $_a in
		o | O | oui | y | Y | yes) return 0 ;;
		n | N | non | no) return 1 ;;
		esac
		printf '  répondez o ou n\n' >&2
	done
}

ask_secret() { # variable question (saisie masquée sur un terminal)
	printf '%s : ' "$2" >&2
	if [ -t 0 ]; then
		trap 'stty echo 2>/dev/null' EXIT
		stty -echo 2>/dev/null
	fi
	IFS= read -r _a || { stty echo 2>/dev/null; die "$E_USAGE" "setup interrompu"; }
	if [ -t 0 ]; then
		stty echo 2>/dev/null
		trap - EXIT
		printf '\n' >&2
	fi
	eval "$1=\$_a"
}

bad() { printf '  %s\n' "$*" >&2; return 1; }
v_any() { return 0; }
v_name() { valid_name "$1" || bad "nom invalide : lettres, chiffres, _ et - (64 max), « global » réservé"; }
v_proto() { case $1 in ssh | sftp | ftp | ftps | smb) ;; *) bad "choix : ssh, sftp, ftp, ftps, smb" ;; esac; }
v_host() { case $1 in '' | -* | *[!A-Za-z0-9._:-]*) bad "hôte invalide" ;; esac; }
v_user() { case $1 in '' | -* | *[!A-Za-z0-9._@-]*) bad "utilisateur invalide" ;; esac; }
v_port() {
	[ -z "$1" ] && return 0
	{ is_uint "$1" && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; } || bad "port entre 1 et 65535 (vide = port par défaut)"
}
v_abs() { case $1 in /*) ;; *) bad "chemin absolu attendu" ;; esac; }
v_abs_opt() { case $1 in '' | /*) ;; *) bad "chemin absolu attendu (ou vide)" ;; esac; }
v_source() {
	v_abs "$1" || return 1
	[ -r "$1" ] || printf '  attention : %s est absent ou illisible pour le moment\n' "$1" >&2
	return 0
}
v_dest() {
	case $1 in
	'' | / | . | .. | -* | ../* | */../* | */.. | */) bad "destination refusée (vide, racine, .. ou / final)" ;;
	esac
}
v_mode() { mode_spec_valid "$1" || bad "ex. incremental, full, archive, incremental@mon-sat,archive@sun"; }
v_uint() { is_uint "$1" || bad "nombre entier attendu"; }
v_share() { case $1 in '' | *[!A-Za-z0-9._\$-]*) bad "nom de partage invalide" ;; esac; }
v_sched_kind() { case $1 in hourly | daily | weekly | monthly | cron | aucune) ;; *) bad "choix : hourly, daily, weekly, monthly, cron, aucune" ;; esac; }
v_hhmm() { hhmm_ok "$1" || bad "heure HH:MM attendue"; }
v_minute() { { is_uint "$1" && [ "$1" -le 59 ]; } || bad "minute entre 0 et 59"; }
v_day() { day_num "$1" >/dev/null || bad "jour : mon tue wed thu fri sat sun"; }
v_dom() { { is_uint "$1" && [ "$1" -ge 1 ] && [ "$1" -le 28 ]; } || bad "jour du mois entre 1 et 28"; }
v_cron() { schedule_to_cron "cron $1" >/dev/null || bad "5 champs cron attendus, ex. */15 * * * *"; }
v_gpg() { [ -n "$1" ] || bad "destinataire gpg (identifiant ou e-mail de la clé publique)"; }

yesno() { if is_true "$1"; then printf o; else printf n; fi; }

# valeur protégée pour le fichier de configuration (guillemets externes ou espaces)
cfg_quote() {
	case $1 in
	\"*\" | \'*\' | ' '* | *' ' | '	'* | *'	') printf "'%s'" "$1" ;;
	*) printf '%s' "$1" ;;
	esac
}

job_block() { # section [J_name] à partir des variables J_*
	printf '[%s]\n' "$J_name"
	for _k in $JOB_KEYS; do
		eval "_v=\${J_$_k}"
		[ -n "$_v" ] && printf '%s=%s\n' "$_k" "$(cfg_quote "$_v")"
	done
	return 0
}

# Remplace (ou ajoute) la section du job, après validation du fichier complet
config_put_job() { # fichier_bloc
	_cdir=$(dirname -- "$CONFIG_FILE")
	mkdir -p "$_cdir" && chmod 700 "$_cdir" 2>/dev/null
	_new=$(mktemp "$CONFIG_FILE.XXXXXX") || die "$E_GENERIC" "mktemp impossible dans $_cdir"
	if [ -f "$CONFIG_FILE" ]; then
		# retire la section du job ; les commentaires placés juste avant la
		# section suivante lui appartiennent et sont conservés
		awk -v s="$J_name" '
			/^[ \t]*\[/ {
				t = $0; sub(/^[ \t]*\[/, "", t); sub(/\][ \t]*$/, "", t)
				if (skip) printf "%s", buf
				buf = ""; skip = (t == s)
			}
			skip && /^[ \t]*([#;]|$)/ { buf = buf $0 "\n"; next }
			skip { buf = ""; next }
			{ print }' "$CONFIG_FILE" | awk 'NF { for (; blank > 0; blank--) print ""; print; next } { blank++ }' >"$_new"
		[ -s "$_new" ] && printf '\n' >>"$_new"
	fi
	cat "$1" >>"$_new"
	chmod 600 "$_new"
	_saved=$CONFIG_FILE
	CONFIG_FILE=$_new
	_valid=1
	config_syntax_check && job_load "$J_name" && job_validate && _valid=0
	CONFIG_FILE=$_saved
	if [ "$_valid" -ne 0 ]; then
		rm -f "$_new"
		return 1
	fi
	mv -f "$_new" "$CONFIG_FILE"
}

config_set_key() { # job clé valeur
	_new=$(mktemp "$CONFIG_FILE.XXXXXX") || return 1
	awk -v s="$1" -v k="$2" -v v="$(cfg_quote "$3")" '
		function flush() { if (insec && !done) { print k "=" v; done = 1 } }
		/^[ \t]*\[/ {
			flush()
			t = $0; sub(/^[ \t]*\[/, "", t); sub(/\][ \t]*$/, "", t); insec = (t == s)
			print; next
		}
		insec && !done {
			i = index($0, "=")
			if (i) { kk = substr($0, 1, i - 1); gsub(/^[ \t]+|[ \t]+$/, "", kk)
				if (kk == k) { print k "=" v; done = 1; next } }
		}
		{ print }
		END { flush() }' "$CONFIG_FILE" >"$_new" && chmod 600 "$_new" && mv -f "$_new" "$CONFIG_FILE"
}

# dflt type valeur_actuelle repli : valeur actuelle si le type est inchangé
dflt() { if [ "${_cur%% *}" = "$1" ] && [ -n "$2" ]; then printf "%s" "$2"; else printf "%s" "$3"; fi; }

setup_schedule() {
	# job existant sans planification : « aucune » proposé ; nouveau job : daily
	if [ -n "$J_schedule" ]; then _cur=$J_schedule
	elif [ "${SETUP_NEW:-1}" -eq 1 ]; then _cur='daily 02:00'
	else _cur=aucune; fi
	_kind=${_cur%% *}
	_min=''; _hm=''; _d=''; _c=''
	# valeurs actuelles proposées si la fréquence ne change pas
	set -f
	# shellcheck disable=SC2086
	set -- $_cur
	set +f
	_a2=${2:-}; _a3=${3:-}
	_cx=${_cur#cron }
	ask _kind "Fréquence (hourly, daily, weekly, monthly, cron, aucune)" "$_kind" v_sched_kind
	case $_kind in
	aucune) J_schedule='' ;;
	hourly)
		ask _min "Minute de chaque heure" "$(dflt hourly "$_a2" 0)" v_minute
		J_schedule="hourly $_min"
		;;
	daily)
		ask _hm "Heure (HH:MM)" "$(dflt daily "$_a2" 02:00)" v_hhmm
		J_schedule="daily $_hm"
		;;
	weekly)
		ask _d "Jour (mon..sun)" "$(dflt weekly "$_a2" sun)" v_day
		ask _hm "Heure (HH:MM)" "$(dflt weekly "$_a3" 03:00)" v_hhmm
		J_schedule="weekly $_d $_hm"
		;;
	monthly)
		ask _d "Jour du mois (1-28)" "$(dflt monthly "$_a2" 1)" v_dom
		ask _hm "Heure (HH:MM)" "$(dflt monthly "$_a3" 04:00)" v_hhmm
		J_schedule="monthly $_d $_hm"
		;;
	cron)
		ask _c "Expression cron (5 champs)" "$(dflt cron "$_cx" '0 2 * * *')" v_cron
		J_schedule="cron $_c"
		;;
	esac
}

setup_secret() { # demande le mot de passe et écrit secrets_file (chmod 600)
	_sf=${J_secrets_file:-$(dirname -- "$CONFIG_FILE")/$J_name.secret}
	if [ -f "$_sf" ]; then
		ask_secret _pw "Mot de passe (vide = conserver celui de $_sf)"
	else
		_pw=''
		while [ -z "$_pw" ]; do ask_secret _pw "Mot de passe de $J_user"; done
	fi
	_dom=''
	[ "$J_protocol" = smb ] && ask _dom "Domaine SMB (vide si aucun)" '' v_any
	if [ -n "$_pw" ]; then
		mkdir -p "$(dirname -- "$_sf")"
		(
			umask 077
			printf 'password=%s\n' "$_pw" >"$_sf"
			[ -n "$_dom" ] && printf 'domain=%s\n' "$_dom" >>"$_sf"
		)
		chmod 600 "$_sf"
		printf '  secret enregistré dans %s (chmod 600)\n' "$_sf" >&2
	fi
	J_secrets_file=$_sf
}

# Test de connexion ; sur échec d'authentification SSH, propose la clé
setup_connection_test() {
	ensure_dirs
	CUR_JOB=$J_name
	RUN_LOG=$LOG_DIR/jobs/$J_name/$(date '+%Y%m%d-%H%M%S')-$$.setup.log
	mkdir -p "$LOG_DIR/jobs/$J_name"
	backend_setup
	WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/vaultsync.XXXXXX") || return 1
	trap cleanup EXIT
	if [ -n "$J_secrets_file" ] && [ -r "$J_secrets_file" ]; then
		SECRET_PASSWORD=$(secret_get password)
	fi
	[ "$ENGINE" = smb ] && smb_auth_write
	printf 'Test de connexion...\n' >&2
	if "check_$ENGINE" 2>/dev/null; then
		printf '  connexion réussie\n' >&2
		return 0
	fi
	printf '  connexion en échec (détail : %s)\n' "$RUN_LOG" >&2
	case $J_protocol in
	ssh | sftp)
		if [ "$ERR_CODE" -eq "$E_AUTH" ] && ask_yn "Authentification refusée : générer et déployer une clé SSH ?" o; then
			keygen_deploy && return 0
		fi
		;;
	esac
	return 1
}

cmd_setup() {
	[ $# -le 1 ] || die "$E_USAGE" "usage : $PROG setup [job]"
	if [ -f "$CONFIG_FILE" ]; then
		config_perm_check
		config_syntax_check || die "$E_CONFIG" "corrigez d'abord la configuration : $CONFIG_FILE"
	fi
	printf '== %s setup : configuration %s ==\n' "$PROG" "$CONFIG_FILE" >&2
	_n=${1:-}
	[ -n "$_n" ] && { v_name "$_n" || exit "$E_USAGE"; }
	[ -n "$_n" ] || ask _n "Nom du job" '' v_name
	if [ -f "$CONFIG_FILE" ] && job_load "$_n"; then
		printf '  le job %s existe : ses valeurs sont proposées par défaut\n' "$_n" >&2
		SETUP_NEW=0
	else
		job_load "$_n" 2>/dev/null
		J_name=$_n
		SETUP_NEW=1
	fi

	ask J_protocol "Protocole (ssh, sftp, ftp, ftps, smb)" "${J_protocol:-ssh}" v_proto
	if [ "$J_protocol" = smb ]; then
		_m=n
		[ -n "$J_smb_mount" ] && _m=o
		if ask_yn "Le partage SMB est-il monté localement (CIFS, fstab) ?" "$_m"; then
			ask J_smb_mount "Point de montage" "$J_smb_mount" v_abs
			J_smb_share=''; J_host=''; J_user=''; J_port=''; J_secrets_file=''
		else
			J_smb_mount=''
			ask J_smb_share "Nom du partage" "$J_smb_share" v_share
		fi
	else
		J_smb_mount=''; J_smb_share=''
	fi
	if [ "$J_protocol" != smb ] || [ -z "$J_smb_mount" ]; then
		ask J_host "Serveur de destination" "$J_host" v_host
		ask J_user "Utilisateur distant" "${J_user:-vaultsync}" v_user
		ask J_port "Port (vide = défaut)" "$J_port" v_port
	fi
	case $J_protocol in
	ssh | sftp)
		ask J_ssh_key "Clé SSH privée (vide = clés par défaut de ssh)" "$J_ssh_key" v_abs_opt
		J_secrets_file=''
		;;
	ftp | ftps | smb)
		if [ "$J_protocol" != smb ] || [ -z "$J_smb_mount" ]; then setup_secret; fi
		J_ssh_key=''
		;;
	esac
	if [ "$J_protocol" = ftps ]; then
		if ask_yn "Vérifier le certificat TLS du serveur ?" "$(yesno "$J_tls_verify")"; then J_tls_verify=yes; else J_tls_verify=no; fi
	fi

	ask J_source "Source à sauvegarder (chemin absolu)" "$J_source" v_source
	ask J_destination "Dossier de destination sur le serveur" "${J_destination:-backups/$J_name}" v_dest
	_dm=$J_mode
	if [ "$J_protocol" = smb ] && [ -z "$J_smb_mount" ]; then
		printf '  smbclient : modes full et archive uniquement\n' >&2
		case $_dm in *incremental*) _dm=archive ;; esac
	fi
	while :; do
		ask J_mode "Mode (incremental, full, archive ; combinable : incremental@mon-sat,archive@sun)" "$_dm" v_mode
		if [ "$J_protocol" = smb ] && [ -z "$J_smb_mount" ]; then
			case $J_mode in *incremental*) bad "incremental impossible avec smbclient"; continue ;; esac
		fi
		break
	done
	setup_schedule
	ask J_retention_days "Rétention en jours (0 = aucune suppression)" "${J_retention_days:-14}" v_uint
	if ask_yn "Supprimer sur la destination les fichiers supprimés à la source (miroir) ?" "$(yesno "$J_delete")"; then J_delete=yes; else J_delete=no; fi
	ask J_exclude "Exclusions (motifs séparés par des virgules, vide = aucune)" "$J_exclude" v_any
	if ask_yn "Chiffrer les archives avec gpg ?" "$(yesno "$J_gpg")"; then
		J_gpg=yes
		ask J_gpg_recipient "Destinataire gpg" "$J_gpg_recipient" v_gpg
	else
		J_gpg=no; J_gpg_recipient=''
	fi
	ask J_retries "Nombre de réessais en cas d'échec réseau" "$J_retries" v_uint
	ask J_retry_delay "Délai entre réessais (secondes)" "$J_retry_delay" v_uint
	if ask_yn "Doubler le délai à chaque réessai ?" "$(yesno "$J_retry_backoff")"; then J_retry_backoff=yes; else J_retry_backoff=no; fi
	ask J_job_timeout "Durée maximale du job en secondes (0 = illimitée)" "$J_job_timeout" v_uint
	ask J_on_success "Commande à lancer en cas de succès (vide = aucune)" "$J_on_success" v_any
	ask J_on_failure "Commande à lancer en cas d'échec (vide = aucune)" "$J_on_failure" v_any
	J_enabled=${J_enabled:-yes}

	_blk=$(mktemp) || die "$E_GENERIC" "mktemp impossible"
	job_block >"$_blk"
	printf '\n--- job à enregistrer ---\n' >&2
	cat "$_blk" >&2
	printf -- '-------------------------\n' >&2
	if ! ask_yn "Enregistrer dans $CONFIG_FILE ?" o; then
		rm -f "$_blk"
		printf 'configuration inchangée\n' >&2
		exit "$E_GENERIC"
	fi
	if ! config_put_job "$_blk"; then
		rm -f "$_blk"
		die "$E_CONFIG" "job refusé par la validation : configuration inchangée"
	fi
	rm -f "$_blk"
	printf 'job %s enregistré\n' "$J_name" >&2
	log INFO "setup : job $J_name enregistré"

	global_load
	if ask_yn "Tester la connexion maintenant ?" o; then
		if setup_connection_test; then
			printf '\nÉtapes suivantes : %s dry-run %s, puis %s run %s, puis %s install %s\n' \
				"$PROG" "$J_name" "$PROG" "$J_name" "$PROG" "$J_name" >&2
		else
			printf '\nConnexion à corriger, puis : %s dry-run %s\n' "$PROG" "$J_name" >&2
			exit "$E_PRECHECK"
		fi
	fi
}

# --- Clé SSH (SPEC §4, §16.3) ------------------------------------------------------
# Génère une clé ed25519 sans phrase de passe (utilisable par cron), la
# déploie avec ssh-copy-id (mot de passe distant demandé une seule fois) et
# l'enregistre dans le job (ssh_key).
keygen_deploy() { # job chargé dans J_*
	_key=${J_ssh_key:-$HOME/.ssh/vaultsync_ed25519}
	if [ -f "$_key" ]; then
		printf 'clé existante réutilisée : %s\n' "$_key" >&2
	else
		mkdir -p "$(dirname -- "$_key")" && chmod 700 "$(dirname -- "$_key")"
		ssh-keygen -q -t ed25519 -N '' -C "vaultsync@$(uname -n)" -f "$_key" ||
			{ warn "ssh-keygen en échec"; return "$E_GENERIC"; }
		printf 'clé générée : %s\n' "$_key" >&2
	fi
	printf 'déploiement sur %s@%s (le mot de passe distant peut être demandé)...\n' "$J_user" "$J_host" >&2
	set -- -i "$_key.pub"
	[ -n "$J_port" ] && set -- "$@" -p "$J_port"
	if command -v "${VAULTSYNC_SSH_COPY_ID:-ssh-copy-id}" >/dev/null 2>&1; then
		"${VAULTSYNC_SSH_COPY_ID:-ssh-copy-id}" "$@" "$J_user@$J_host" || { warn "déploiement de la clé en échec"; return "$E_AUTH"; }
	else
		_p=''
		[ -n "$J_port" ] && _p="-p $J_port"
		# shellcheck disable=SC2086
		${VAULTSYNC_SSH:-ssh} $_p "$J_user@$J_host" \
			'umask 077; mkdir -p ~/.ssh && cat >>~/.ssh/authorized_keys' <"$_key.pub" ||
			{ warn "déploiement de la clé en échec"; return "$E_AUTH"; }
	fi
	if [ "$J_ssh_key" != "$_key" ]; then
		config_set_key "$J_name" ssh_key "$_key" || { warn "impossible d'enregistrer ssh_key"; return "$E_CONFIG"; }
		J_ssh_key=$_key
		printf 'ssh_key=%s enregistré dans le job %s\n' "$_key" "$J_name" >&2
	fi
	backend_setup
	if "check_$ENGINE" 2>/dev/null; then
		printf 'connexion par clé réussie\n' >&2
		log INFO "clé SSH déployée et vérifiée ($_key)"
		return 0
	fi
	warn "la connexion par clé échoue encore (voir $RUN_LOG)"
	return "$E_AUTH"
}

cmd_keygen() {
	[ $# -eq 1 ] || die "$E_USAGE" "usage : $PROG keygen <job>"
	config_require_valid
	job_load "$1" || die "$E_NOJOB" "job inconnu : $1"
	case $J_protocol in ssh | sftp) ;; *) die "$E_USAGE" "keygen concerne les jobs ssh et sftp" ;; esac
	command -v ssh-keygen >/dev/null 2>&1 || die "$E_DEPS" "ssh-keygen introuvable (voir '$PROG deps')"
	ensure_dirs
	CUR_JOB=$1
	mkdir -p "$LOG_DIR/jobs/$1"
	RUN_LOG=$LOG_DIR/jobs/$1/$(date '+%Y%m%d-%H%M%S')-$$.keygen.log
	WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/vaultsync.XXXXXX") || die "$E_GENERIC" "mktemp impossible"
	trap cleanup EXIT
	keygen_deploy || exit $?
}

# --- Page web (SPEC §12) ---------------------------------------------------------------
# web start|stop|status : serveur python3 (http.server) authentifié, écoute
#   sur web_bind:web_port (jamais toutes les interfaces).
# web passwd [user]     : crée ou change un compte (PBKDF2-SHA256, fichier 600).
# web static            : page HTML statique (repli sans python3), fichier 600,
#   non servie sur le réseau (elle ne peut pas porter d'authentification).

PYTHON=${VAULTSYNC_PYTHON:-python3}
has_python() { command -v "$PYTHON" >/dev/null 2>&1; }

web_paths() {
	WEB_DIR=$STATE_DIR/web
	WEB_PID=$WEB_DIR/server.pid
	WEB_PY=$WEB_DIR/server.py
	WEB_STATIC=$WEB_DIR/index.html
	WEB_PASSWD=${VAULTSYNC_WEB_PASSWD:-$(dirname -- "$CONFIG_FILE")/web.passwd}
}

html_escape() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'; }

web_static() {
	web_paths
	mkdir -p "$WEB_DIR"
	_tmp=$WEB_STATIC.tmp.$$
	{
		printf '<!DOCTYPE html>\n<html lang="fr"><head><meta charset="utf-8"><title>%s</title>\n' "$PROG"
		printf '<style>body{font-family:sans-serif;margin:2em}table{border-collapse:collapse}td,th{border:1px solid #ccc;padding:4px 8px}.failure{color:#b00}.success{color:#070}pre{background:#f4f4f4;padding:8px;overflow:auto}</style>\n'
		printf '</head><body><h1>%s : état des jobs</h1>\n<p>Page statique générée le %s (python3 absent : pas de pilotage).</p>\n' "$PROG" "$(now_iso)"
		printf '<table><tr><th>Job</th><th>Actif</th><th>Protocole</th><th>Planification</th><th>Dernière exécution</th><th>Résultat</th><th>Code</th><th>Cron</th><th>En cours</th></tr>\n'
		cmd_list --porcelain 2>/dev/null | html_escape | awk -F '\t' '{
			printf "<tr><td>%s</td><td>%s</td><td>%s</td><td>%s</td><td>%s</td><td class=\"%s\">%s</td><td>%s</td><td>%s</td><td>%s</td></tr>\n",
				$1, $2, $3, $4, $5, $6, $6, $7, $8, $9 }'
		printf '</table>\n'
		cmd_list --porcelain 2>/dev/null | while IFS='	' read -r _j _ _ _ _ _ _ _ _ _lg _; do
			[ -f "$_lg" ] || continue
			printf '<h2>%s : fin du dernier log</h2>\n<pre>' "$(printf '%s' "$_j" | html_escape)"
			tail -n 30 "$_lg" | html_escape
			printf '</pre>\n'
		done
		printf '</body></html>\n'
	} >"$_tmp" && chmod 600 "$_tmp" && mv -f "$_tmp" "$WEB_STATIC"
	printf '%s\n' "$WEB_STATIC"
}

web_running() { # affiche le PID du serveur s'il tourne
	[ -f "$WEB_PID" ] || return 1
	_wp=$(cat "$WEB_PID" 2>/dev/null)
	[ -n "$_wp" ] && kill -0 "$_wp" 2>/dev/null || return 1
	ps -o args= -p "$_wp" 2>/dev/null | grep -q 'server\.py' || return 1
	printf '%s\n' "$_wp"
}

web_passwd() { # [utilisateur]
	has_python || die "$E_DEPS" "python3 requis pour la page web (voir '$PROG deps')"
	_wu=${1:-}
	[ -n "$_wu" ] || ask _wu "Identifiant" admin v_name
	_p1=""; _p2=""
	v_name "$_wu" || exit "$E_USAGE"
	while :; do
		ask_secret _p1 "Mot de passe pour $_wu (12 caractères minimum)"
		if [ "${#_p1}" -lt 12 ]; then printf '  trop court\n' >&2; continue; fi
		ask_secret _p2 "Confirmation"
		[ "$_p1" = "$_p2" ] && break
		printf '  les mots de passe diffèrent\n' >&2
	done
	# le mot de passe passe par stdin (printf est interne : absent de ps)
	_h=$(printf '%s' "$_p1" | "$PYTHON" -I -c '
import hashlib, os, sys
pw = sys.stdin.buffer.read(); salt = os.urandom(16); it = 600000
print("pbkdf2_sha256$%d$%s$%s" % (it, salt.hex(), hashlib.pbkdf2_hmac("sha256", pw, salt, it).hex()))') ||
		die "$E_GENERIC" "calcul du hachage impossible"
	mkdir -p "$(dirname -- "$WEB_PASSWD")"
	_tmp=$WEB_PASSWD.tmp.$$
	{
		[ -f "$WEB_PASSWD" ] && grep -v "^$_wu:" "$WEB_PASSWD"
		printf '%s:%s\n' "$_wu" "$_h"
	} >"$_tmp" || die "$E_GENERIC" "écriture de $WEB_PASSWD impossible"
	{ chmod 600 "$_tmp" && mv -f "$_tmp" "$WEB_PASSWD"; } || die "$E_GENERIC" "écriture de $WEB_PASSWD impossible"
	log INFO "web : compte $_wu enregistré"
	printf 'compte %s enregistré dans %s\n' "$_wu" "$WEB_PASSWD"
}

web_start() {
	config_require_valid
	ensure_dirs
	web_paths
	if ! has_python; then
		_st=$(web_static)
		die "$E_DEPS" "python3 absent : page statique générée (consultation locale) : $_st"
	fi
	[ -s "$WEB_PASSWD" ] || die "$E_CONFIG" "aucun compte : lancez d'abord '$PROG web passwd'"
	if _wp=$(web_running); then
		printf 'déjà démarré (PID %s) : http://%s:%s/\n' "$_wp" "$G_web_bind" "$G_web_port"
		return 0
	fi
	mkdir -p "$WEB_DIR"
	web_server_code >"$WEB_PY"
	_wl0=$(wc -l <"$LOG_DIR/web.log" 2>/dev/null || echo 0)
	chmod 600 "$WEB_PY"
	VS_SCRIPT=$(self_path) VS_CONFIG=$(abs_path "$CONFIG_FILE") VS_PASSWD=$WEB_PASSWD \
		VS_LOG_DIR=$LOG_DIR VS_BIND=$G_web_bind VS_PORT=$G_web_port \
		VAULTSYNC_LOG_DIR=$LOG_DIR VAULTSYNC_STATE_DIR=$STATE_DIR \
		nohup "$PYTHON" -I "$WEB_PY" >>"$LOG_DIR/web.log" 2>&1 </dev/null &
	printf '%s\n' "$!" >"$WEB_PID"
	_i=0
	while [ "$_i" -lt 20 ]; do
		sleep 1
		if tail -n +"$((_wl0 + 1))" "$LOG_DIR/web.log" 2>/dev/null | grep -q "^vaultsync-web listening" && web_running >/dev/null; then
			log INFO "web : démarré sur $G_web_bind:$G_web_port"
			printf 'page web : http://%s:%s/ (PID %s)\n' "$G_web_bind" "$G_web_port" "$(cat "$WEB_PID")"
			return 0
		fi
		web_running >/dev/null || break
		_i=$((_i + 1))
	done
	tail -n 5 "$LOG_DIR/web.log" >&2
	rm -f "$WEB_PID"
	die "$E_GENERIC" "le serveur web n'a pas démarré (voir $LOG_DIR/web.log)"
}

# Démarrage au boot : ligne « @reboot » marquée « # vaultsync:web ». Les
# lignes des jobs (vaultsync:job=) n'y sont pas mêlées : uninstall l'ignore.
WEB_MARKER='vaultsync:web'
web_boot_line() {
	_env=''
	for _ev in VAULTSYNC_LOG_DIR VAULTSYNC_STATE_DIR VAULTSYNC_WEB_PASSWD; do
		eval "_evv=\${$_ev:-}"
		[ -n "$_evv" ] && _env="$_env$_ev=$(squote "$_evv") "
	done
	_cl="@reboot ${_env}/bin/sh $(squote "$(self_path)") -q -c $(squote "$(abs_path "$CONFIG_FILE")") web start --boot >/dev/null 2>&1 # $WEB_MARKER"
	case $_cl in
	*%*) warn "le caractère % est interdit dans les chemins (cron l'interprète)"; return 1 ;;
	esac
	printf '%s\n' "$_cl"
}

web_boot_marked() { awk -v m="$WEB_MARKER" '!/^[ \t]*#/ && $(NF - 1) == "#" && $NF == m'; }
web_boot_unmarked() { awk -v m="$WEB_MARKER" '!(!/^[ \t]*#/ && $(NF - 1) == "#" && $NF == m)'; }

web_boot() { # enable|disable
	command -v crontab >/dev/null 2>&1 || die "$E_DEPS" "crontab introuvable (installez cron)"
	_cur=$(mktemp) || die "$E_GENERIC" "mktemp impossible"
	crontab_read >"$_cur"
	_old=$(web_boot_marked <"$_cur")
	if [ "$1" = enable ]; then
		config_require_valid
		has_python || { rm -f "$_cur"; die "$E_DEPS" "python3 requis pour la page web"; }
		[ -s "$WEB_PASSWD" ] || { rm -f "$_cur"; die "$E_CONFIG" "aucun compte : lancez d'abord '$PROG web passwd'"; }
		_line=$(web_boot_line) || { rm -f "$_cur"; exit "$E_CONFIG"; }
		if [ "$_old" = "$_line" ]; then
			rm -f "$_cur"; printf 'démarrage au boot déjà actif\n'; return 0
		fi
		[ -n "$_old" ] && printf 'remplace : %s\n' "$_old"
		printf 'ajoute   : %s\n' "$_line"
	else
		if [ -z "$_old" ]; then
			rm -f "$_cur"; printf 'démarrage au boot non actif\n'; return 0
		fi
		printf 'retire : %s\n' "$_old"
	fi
	if ! confirm "Modifier le crontab de $(id -un) ?"; then
		rm -f "$_cur"; printf 'crontab inchangé\n'; exit "$E_GENERIC"
	fi
	web_boot_unmarked <"$_cur" >"$_cur.new"
	[ "$1" = enable ] && printf '%s\n' "$_line" >>"$_cur.new"
	crontab_write "$_cur.new" || { rm -f "$_cur" "$_cur.new"; die "$E_GENERIC" "écriture du crontab impossible"; }
	rm -f "$_cur" "$_cur.new"
	log INFO "web : démarrage au boot ${1}d"
	printf 'crontab mis à jour\n'
}

web_boot_active() {
	command -v crontab >/dev/null 2>&1 || return 1
	crontab_read | web_boot_marked | grep -q .
}

# Au boot, le réseau (adresse web_bind) peut ne pas être prêt : on réessaie
# pendant VAULTSYNC_BOOT_WAIT secondes (180 par défaut).
web_start_boot() {
	_bw=${VAULTSYNC_BOOT_WAIT:-180}
	_t=0
	while :; do
		(web_start) && return 0
		_rc=$?
		case $_rc in "$E_CONFIG" | "$E_DEPS") exit "$_rc" ;; esac
		[ "$_t" -lt "$_bw" ] || exit "$_rc"
		sleep 10
		_t=$((_t + 10))
	done
}

cmd_web() {
	web_paths
	case ${1:-} in
	start)
		if [ "${2:-}" = --boot ]; then web_start_boot; else web_start; fi
		;;
	enable | disable) web_boot "$1" ;;
	stop)
		if _wp=$(web_running); then
			kill "$_wp" && rm -f "$WEB_PID"
			log INFO "web : arrêté"
			printf 'arrêté\n'
		else
			rm -f "$WEB_PID"
			printf 'pas démarré\n'
		fi
		;;
	status)
		global_load
		if _wp=$(web_running); then
			printf 'démarré (PID %s) : http://%s:%s/\n' "$_wp" "$G_web_bind" "$G_web_port"
			if web_boot_active; then printf 'démarrage au boot : actif\n'; fi
		else
			printf 'arrêté\n'
			if web_boot_active; then printf 'démarrage au boot : actif\n'; fi
			exit "$E_GENERIC"
		fi
		;;
	passwd) web_passwd "${2:-}" ;;
	static)
		config_require_valid
		web_static
		;;
	*) die "$E_USAGE" "usage : $PROG web start|stop|status|enable|disable|passwd [user]|static" ;;
	esac
}

web_server_code() {
	cat <<'PYEOF'
# vaultsync-web : serveur de consultation et de pilotage (généré par vaultsync.sh)
import hashlib, hmac, html, http.server, os, re, secrets, subprocess, threading, time, urllib.parse

SCRIPT = os.environ["VS_SCRIPT"]
CONFIG = os.environ["VS_CONFIG"]
PASSWD = os.environ["VS_PASSWD"]
LOG_DIR = os.environ["VS_LOG_DIR"]
BIND = os.environ["VS_BIND"]
PORT = int(os.environ["VS_PORT"])
SESSION_IDLE, SESSION_MAX = 1800, 43200
MAX_FAILS, FAIL_WINDOW, LOCKOUT = 5, 900, 900
NAME_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$")
LOGFILE_RE = re.compile(r"^[0-9]{8}-[0-9]{6}-[0-9]+(\.[a-z-]+)?\.log$")
LEVELS = ("", "INFO", "WARN", "ERROR")
ACTIONS = {
    # action -> (argv, libellé, synchrone)
    "dry-run": (["dry-run"], "dry-run", True),
    "run": (["run"], "exécution", False),
    "test-success": (["test-hook", None, "success"], "test du hook on_success", True),
    "test-failure": (["test-hook", None, "failure"], "test du hook on_failure", True),
    "enable": (["enable"], "activation", True),
    "disable": (["disable"], "désactivation", True),
    "install-preview": (["install"], "aperçu de l'installation cron", True),
    "install": (["-y", "install"], "installation cron", True),
    "uninstall-preview": (["uninstall"], "aperçu du retrait cron", True),
    "uninstall": (["-y", "uninstall"], "retrait cron", True),
}
SECRET_RE = re.compile(r"((?:pass(?:word)?|pwd|token|secret|api[_-]?key)\s*[=:]\s*)\S+", re.I)
sessions, fails, lock = {}, {}, threading.Lock()
CSS = """body{font-family:system-ui,sans-serif;margin:0;color:#222;background:#fafafa}
header{background:#234;color:#fff;padding:.6em 1.5em;display:flex;justify-content:space-between;align-items:center}
header a{color:#fff;margin-right:1em}main{padding:1em 1.5em}table{border-collapse:collapse;background:#fff}
td,th{border:1px solid #ddd;padding:4px 8px;text-align:left}.failure{color:#b00;font-weight:bold}
.success{color:#070}pre{background:#fff;border:1px solid #ddd;padding:8px;overflow:auto;max-height:40em}
form.inline{display:inline}button{margin:2px}.err{color:#b00}.box{background:#fff;border:1px solid #ddd;padding:1em;max-width:22em}"""


def vs(args, timeout=900):
    try:
        p = subprocess.run(["/bin/sh", SCRIPT, "-c", CONFIG] + args, stdin=subprocess.DEVNULL,
                           capture_output=True, text=True, timeout=timeout)
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired:
        return 124, "", "délai dépassé"


def jobs():
    rc, out, _ = vs(["list", "--porcelain"], timeout=60)
    keys = ("name", "enabled", "protocol", "schedule", "last_end", "last_status", "last_rc", "cron", "running", "last_log", "mode")
    return [dict(zip(keys, l.split("\t"))) for l in out.splitlines() if l.count("\t") >= 10] if rc == 0 else []


def check_password(user, pw):
    found = None
    try:
        with open(PASSWD, encoding="utf-8") as f:
            for line in f:
                u, _, h = line.rstrip("\n").partition(":")
                if u == user:
                    found = h
    except OSError:
        pass
    algo, it, salt, digest = (found or "pbkdf2_sha256$600000$00$00").split("$")
    calc = hashlib.pbkdf2_hmac("sha256", pw.encode(), bytes.fromhex(salt), int(it)).hex()
    return found is not None and hmac.compare_digest(calc, digest)


def esc(s):
    return html.escape(str(s), quote=True)


class Handler(http.server.BaseHTTPRequestHandler):
    server_version = "vaultsync-web"
    sys_version = ""

    def log_message(self, fmt, *args):
        print("%s %s %s" % (time.strftime("%Y-%m-%dT%H:%M:%S"), self.client_address[0], fmt % args), flush=True)

    # --- réponses ---
    def send(self, code, body, ctype="text/html; charset=utf-8", headers=()):
        data = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Content-Security-Policy",
                         "default-src 'none'; style-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'")
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def redirect(self, to, headers=()):
        self.send(303, "", headers=[("Location", to)] + list(headers))

    def page(self, title, body, sess=None, code=200):
        nav = ""
        if sess:
            nav = ('<nav><a href="/">Jobs</a><a href="/logs">Log global</a></nav>'
                   '<form class="inline" method="post" action="/logout">%s<button>Déconnexion (%s)</button></form>'
                   % (self.csrf_field(sess), esc(sess["user"])))
        self.send(code, '<!DOCTYPE html><html lang="fr"><head><meta charset="utf-8"><title>vaultsync : %s</title>'
                        '<link rel="stylesheet" href="/style.css"></head><body><header><strong>vaultsync</strong>%s</header>'
                        '<main><h1>%s</h1>%s</main></body></html>' % (esc(title), nav, esc(title), body))

    def csrf_field(self, sess):
        return '<input type="hidden" name="csrf" value="%s">' % esc(sess["csrf"])

    # --- session ---
    def session(self):
        cookie = self.headers.get("Cookie", "")
        m = re.search(r"(?:^|;\s*)vs_session=([A-Za-z0-9_-]+)", cookie)
        if not m:
            return None
        with lock:
            s = sessions.get(m.group(1))
            now = time.time()
            if not s or now - s["last"] > SESSION_IDLE or now - s["created"] > SESSION_MAX:
                sessions.pop(m.group(1), None)
                return None
            s["last"] = now
            s["token"] = m.group(1)
            return s

    def form(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n > 16384:
            return None
        return {k: v[0] for k, v in urllib.parse.parse_qs(self.rfile.read(n).decode("utf-8", "replace")).items()}

    def same_origin(self):
        origin = self.headers.get("Origin")
        return origin is None or origin == "http://%s" % self.headers.get("Host", "")

    # --- GET ---
    def do_GET(self):
        url = urllib.parse.urlsplit(self.path)
        q = {k: v[0] for k, v in urllib.parse.parse_qs(url.query).items()}
        if url.path == "/style.css":
            return self.send(200, CSS, "text/css; charset=utf-8")
        if url.path == "/login":
            return self.login_page()
        sess = self.session()
        if not sess:
            return self.redirect("/login")
        if url.path == "/":
            return self.dashboard(sess)
        if url.path == "/job":
            return self.job_page(sess, q.get("name", ""))
        if url.path == "/log":
            return self.log_page(sess, q)
        if url.path == "/logs":
            return self.global_log(sess, q)
        self.page("Introuvable", "<p>Page inconnue.</p>", sess, 404)

    def login_page(self, msg="", code=200):
        self.page("Connexion", '%s<form class="box" method="post" action="/login">'
                  '<p><label>Identifiant<br><input name="user" autocomplete="username" required></label></p>'
                  '<p><label>Mot de passe<br><input name="password" type="password" autocomplete="current-password" required></label></p>'
                  '<button>Se connecter</button></form>' % ('<p class="err">%s</p>' % esc(msg) if msg else ""), code=code)

    def dashboard(self, sess):
        rows = "".join(
            '<tr><td><a href="/job?name={n}">{n}</a></td><td>{en}</td><td>{p}</td><td>{sc}</td><td>{le}</td>'
            '<td class="{st}">{st}</td><td>{rc}</td><td>{cr}</td><td>{ru}</td></tr>'.format(
                n=esc(j["name"]), en=esc(j["enabled"]), p=esc(j["protocol"]), sc=esc(j["schedule"]),
                le=esc(j["last_end"]), st=esc(j["last_status"]), rc=esc(j["last_rc"]), cr=esc(j["cron"]), ru=esc(j["running"]))
            for j in jobs())
        self.page("Jobs", '<table><tr><th>Job</th><th>Actif</th><th>Protocole</th><th>Planification</th>'
                  '<th>Dernière exécution</th><th>Résultat</th><th>Code</th><th>Cron</th><th>En cours</th></tr>%s</table>'
                  % (rows or '<tr><td colspan="9">Aucun job</td></tr>'), sess)

    def find_job(self, name):
        if not NAME_RE.match(name or ""):
            return None
        return next((j for j in jobs() if j["name"] == name), None)

    def action_button(self, sess, job, action, label):
        return ('<form class="inline" method="post" action="/action">%s<input type="hidden" name="job" value="%s">'
                '<input type="hidden" name="action" value="%s"><button>%s</button></form>'
                % (self.csrf_field(sess), esc(job), esc(action), esc(label)))

    def job_page(self, sess, name):
        j = self.find_job(name)
        if not j:
            return self.page("Job inconnu", "<p>Ce job n'existe pas.</p>", sess, 404)
        _, conf, err = vs(["show", name], timeout=30)
        conf = SECRET_RE.sub(r"\1****", conf)
        buttons = [("dry-run", "Dry-run"), ("run", "Lancer maintenant"), ("test-success", "Tester on_success"),
                   ("test-failure", "Tester on_failure"),
                   ("disable", "Désactiver") if j["enabled"] == "oui" else ("enable", "Activer"),
                   ("uninstall-preview", "Retirer la tâche cron") if j["cron"] == "oui" else ("install-preview", "Installer la tâche cron")]
        logs = self.job_logs(name)[:50]
        loglist = "".join('<li><a href="/log?job=%s&amp;file=%s">%s</a></li>' % (esc(name), esc(f), esc(f)) for f in logs)
        self.page("Job %s" % name,
                  '<p>%s</p><h2>Paramètres</h2><pre>%s</pre><h2>Exécutions récentes</h2><ul>%s</ul>'
                  % (" ".join(self.action_button(sess, name, a, l) for a, l in buttons), esc(conf or err),
                     loglist or "<li>aucune</li>"), sess)

    def job_logs(self, name):
        d = os.path.join(LOG_DIR, "jobs", name)
        try:
            return sorted((f for f in os.listdir(d) if LOGFILE_RE.match(f)), reverse=True)
        except OSError:
            return []

    def filtered(self, path, q, limit):
        level, text = q.get("level", ""), q.get("q", "")
        if level not in LEVELS:
            level = ""
        out = []
        try:
            with open(path, encoding="utf-8", errors="replace") as f:
                for line in f:
                    if level and "[%s]" % level not in line:
                        continue
                    if text and text.lower() not in line.lower():
                        continue
                    out.append(line)
        except OSError:
            return None
        return SECRET_RE.sub(r"\1****", "".join(out[-limit:]))

    def filter_form(self, hidden, q):
        opts = "".join('<option value="%s"%s>%s</option>' % (l, " selected" if q.get("level") == l else "", l or "tous niveaux") for l in LEVELS)
        return ('<form method="get">%s<select name="level">%s</select> <input name="q" value="%s" placeholder="texte">'
                ' <button>Filtrer</button></form>' % (hidden, opts, esc(q.get("q", ""))))

    def log_page(self, sess, q):
        name, f = q.get("job", ""), q.get("file", "")
        if not NAME_RE.match(name) or not LOGFILE_RE.match(f) or f not in self.job_logs(name):
            return self.page("Log introuvable", "<p>Log introuvable.</p>", sess, 404)
        text = self.filtered(os.path.join(LOG_DIR, "jobs", name, f), q, 5000)
        hidden = '<input type="hidden" name="job" value="%s"><input type="hidden" name="file" value="%s">' % (esc(name), esc(f))
        self.page("Log %s" % f, '<p><a href="/job?name=%s">retour au job</a></p>%s<pre>%s</pre>'
                  % (esc(name), self.filter_form(hidden, q), esc(text or "")), sess)

    def global_log(self, sess, q):
        job = q.get("job", "")
        if job and not NAME_RE.match(job):
            job = ""
        text = self.filtered(os.path.join(LOG_DIR, "vaultsync.log"), q, 2000) or ""
        if job:
            text = "".join(l for l in text.splitlines(True) if "[%s]" % job in l)
        hidden = '<input name="job" value="%s" placeholder="job">' % esc(job)
        self.page("Log global", "%s<pre>%s</pre>" % (self.filter_form(hidden, q), esc(text)), sess)

    # --- POST ---
    def do_POST(self):
        path = urllib.parse.urlsplit(self.path).path
        if not self.same_origin():
            return self.send(403, "origine refusée", "text/plain; charset=utf-8")
        data = self.form()
        if data is None:
            return self.send(413, "requête trop grande", "text/plain; charset=utf-8")
        if path == "/login":
            return self.do_login(data)
        sess = self.session()
        if not sess:
            return self.redirect("/login")
        if not hmac.compare_digest(data.get("csrf", ""), sess["csrf"]):
            return self.send(403, "jeton CSRF invalide", "text/plain; charset=utf-8")
        if path == "/logout":
            with lock:
                sessions.pop(sess["token"], None)
            return self.redirect("/login", [("Set-Cookie", "vs_session=; Max-Age=0; Path=/; HttpOnly; SameSite=Strict")])
        if path == "/action":
            return self.do_action(sess, data)
        self.send(404, "inconnu", "text/plain; charset=utf-8")

    def do_login(self, data):
        ip, now = self.client_address[0], time.time()
        with lock:
            recent = [t for t in fails.get(ip, []) if now - t < max(FAIL_WINDOW, LOCKOUT)]
            fails[ip] = recent
            locked = len(recent) >= MAX_FAILS and now - recent[-1] < LOCKOUT
        if locked:
            self.log_message("connexion refusée : %s verrouillée", ip)
            return self.login_page("Trop de tentatives : réessayez dans 15 minutes.", 429)
        user = data.get("user", "")
        if not check_password(user, data.get("password", "")):
            with lock:
                fails.setdefault(ip, []).append(now)
            self.log_message("échec de connexion pour %r", user[:64])
            time.sleep(1)
            return self.login_page("Identifiant ou mot de passe incorrect.", 401)
        with lock:
            fails.pop(ip, None)
            token = secrets.token_urlsafe(32)
            sessions[token] = {"user": user, "csrf": secrets.token_urlsafe(32), "created": now, "last": now}
        self.log_message("connexion de %r", user)
        self.redirect("/", [("Set-Cookie", "vs_session=%s; Path=/; HttpOnly; SameSite=Strict" % token)])

    def do_action(self, sess, data):
        name, action = data.get("job", ""), data.get("action", "")
        j = self.find_job(name)
        if not j or action not in ACTIONS:
            return self.page("Action refusée", "<p>Job ou action inconnu.</p>", sess, 400)
        argv, label, sync = ACTIONS[action]
        if action in ("enable", "disable"):
            args = ["enable" if action == "enable" else "disable", name]
        elif argv[0] == "test-hook":
            args = ["test-hook", name, argv[2]]
        else:
            args = argv + [name]
        self.log_message("action %s sur %s par %r", action, name, sess["user"])
        back = '<p><a href="/job?name=%s">retour au job</a></p>' % esc(name)
        if not sync:
            subprocess.Popen(["/bin/sh", SCRIPT, "-q", "-c", CONFIG] + args, stdin=subprocess.DEVNULL,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
            return self.page("%s lancée" % label.capitalize(), "<p>Le job %s a été lancé en arrière-plan.</p>%s" % (esc(name), back), sess)
        rc, out, err = vs(args)
        confirm = ""
        if action in ("install-preview", "uninstall-preview"):
            real = action.replace("-preview", "")
            changes = [l for l in out.splitlines() if l.startswith(("ajoute", "remplace", "retire"))]
            if changes:
                confirm = "<p>Confirmer la modification du crontab ?</p>" + self.action_button(sess, name, real, "Confirmer")
            elif "déjà à jour" in out:
                confirm = "<p>La tâche cron est déjà à jour.</p>"
            else:
                confirm = '<p class="err">Rien à confirmer (voir la sortie ci-dessus).</p>'
        text = SECRET_RE.sub(r"\1****", out + err)
        status = "succès" if rc == 0 or action.endswith("-preview") else "échec (code %d)" % rc
        self.page("%s : %s" % (label.capitalize(), name), "<p>Résultat : %s</p><pre>%s</pre>%s%s"
                  % (esc(status), esc(text), confirm, back), sess)


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True


if __name__ == "__main__":
    srv = Server((BIND, PORT), Handler)
    print("vaultsync-web listening on %s:%d" % (BIND, PORT), flush=True)
    srv.serve_forever()
PYEOF
}

not_yet() { die "$E_NOTIMPL" "'$1' sera disponible à l'étape $2"; }

usage() {
	cat <<EOF
Usage : $PROG [options] <commande> [arguments]

Commandes :
  setup                 assistant interactif (création / modification d'un job)
  keygen <job>          génère une clé SSH, la déploie (ssh-copy-id) et l'enregistre
  install [-f] [job]    dry-run puis installe la tâche cron du job (ou de tous
                        les jobs actifs) ; -f installe même si le dry-run échoue
  uninstall [job]       retire les lignes cron marquées par $PROG
  run <job>             exécute un job (appelé par cron)
  dry-run <job>         simule un job sans rien copier ni supprimer
  list [--porcelain]    liste les jobs (--porcelain : format machine)
  status [job]          liste les jobs ou détaille un job
  check                 valide la configuration
  test-hook <job> [success|failure]
                        exécute le hook du job avec des variables de test
  deps [--check]        vérifie (et installe après confirmation) les dépendances
  web start|stop|status page web de consultation et de pilotage (python3)
  web enable|disable    démarre (ou non) la page web au démarrage du serveur
  web passwd [user]     crée ou change un compte de la page web
  web static            génère la page HTML statique (repli sans python3)
  enable|disable <job>  active ou désactive un job
  show <job>            affiche les paramètres du job (secrets masqués)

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
	list) [ $# -le 1 ] || die "$E_USAGE" "usage : $PROG list [--porcelain]"; cmd_list "$@" ;;
	status)
		[ $# -le 1 ] || die "$E_USAGE" "usage : $PROG status [job]"
		cmd_status "$@"
		;;
	check) cmd_check ;;
	test-hook) cmd_test_hook "$@" ;;
	setup) cmd_setup "$@" ;;
	keygen) cmd_keygen "$@" ;;
	install) cmd_install "$@" ;;
	uninstall) cmd_uninstall "$@" ;;
	deps) cmd_deps "$@" ;;
	web) cmd_web "$@" ;;
	enable | disable)
		{ [ $# -eq 1 ] && valid_name "$1"; } || die "$E_USAGE" "usage : $PROG $_cmd <job>"
		if [ "$_cmd" = enable ]; then cmd_enable "$1" yes; else cmd_enable "$1" no; fi
		;;
	show)
		{ [ $# -eq 1 ] && valid_name "$1"; } || die "$E_USAGE" "usage : $PROG show <job>"
		cmd_show "$1"
		;;
	help) usage ;;
	*) die "$E_USAGE" "commande inconnue : $_cmd (voir $PROG -h)" ;;
	esac
}


# VAULTSYNC_LIB=1 : charge les fonctions sans exécuter (tests unitaires)
[ "${VAULTSYNC_LIB:-0}" = 1 ] || main "$@"
