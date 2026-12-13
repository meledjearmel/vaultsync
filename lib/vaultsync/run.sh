# shellcheck shell=sh
# vaultsync : exécution des jobs, reprises, délai maximal, hooks, statut
# Chargé par bin/vaultsync ; ne pas exécuter directement.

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
	# disque non monté : un miroir vide effacerait la sauvegarde courante
	if [ -d "$J_source" ] && [ -z "$(ls -A -- "$J_source" 2>/dev/null | head -n 1)" ]; then
		log ERROR "source vide (disque non monté ?) : $J_source ; rien n'est envoyé, la sauvegarde existante est conservée"
		return "$E_PRECHECK"
	fi
	if [ -n "$J_secrets_file" ]; then
		if ! _spm=$(secrets_perm_ok "$J_secrets_file" 2>&1); then
			log ERROR "$_spm"
			return "$E_PRECHECK"
		fi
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
		step "mode $_m : début"
		if [ "$_m" = archive ]; then mode_archive; else "mode_${_m}_$ENGINE"; fi
		_mrc=$?
		if [ "$_mrc" -ne 0 ]; then
			log ERROR "mode $_m : échec (code $_mrc)"
			return "$_mrc"
		fi
		step "mode $_m : terminé"
	done
	retention_apply
}

# Après backend_setup : dossier de travail, mot de passe, authentification smbclient
target_open() {
	WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/vaultsync.XXXXXX") || { log ERROR "mktemp impossible"; return "$E_GENERIC"; }
	if [ -n "$J_secrets_file" ]; then
		SECRET_PASSWORD=$(secret_get password)
		if [ -z "$SECRET_PASSWORD" ] && { [ "$ENGINE" = smb ] || smb_auto || [ "$J_protocol" = ftp ] || [ "$J_protocol" = ftps ]; }; then
			log ERROR "aucun « password= » dans $J_secrets_file"
			return "$E_PRECHECK"
		fi
	fi
	[ "$ENGINE" = smb ] && smb_auth_write
	return 0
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
	if [ "$G_bwlimit" -gt 0 ]; then
		if [ "$ENGINE" = smb ]; then
			log WARN "bwlimit ignoré : smbclient ne sait pas limiter le débit (montez le partage avec smb_mount)"
		else
			log INFO "débit limité à $G_bwlimit Ko/s"
		fi
	fi

	target_open || return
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
		if [ "$ATTEMPTS" -gt 1 ]; then step "tentative $ATTEMPTS/$_max"; else log INFO "tentative $ATTEMPTS/$_max"; fi
		job_attempt
		_arc=$?
		if [ "$_arc" -eq 0 ]; then
			[ "$DRY_RUN" -eq 1 ] || usage_record "${D_name:--}"
			return 0
		fi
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
		if [ "$AUTO_RUN" -eq 1 ] && [ -n "$G_quiet_hours" ] && date_ok &&
			in_quiet "$G_quiet_hours" "$(date -d "@$(($(now_epoch) + _delay))" '+%H:%M')"; then
			log ERROR "pas de réessai : il tomberait pendant les heures calmes ($G_quiet_hours)"
			return "$_arc"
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

# Job à plusieurs destinations : un passage complet par destination (modes,
# réessais, rétention), dans l'ordre. Un échec n'arrête pas les suivantes,
# sauf job_timeout ; le code rendu est celui du premier échec.
run_targets() {
	if [ -z "$J_destinations" ]; then
		_rtd=${D_name:-$J_protocol${J_host:+ $J_host}}
		_rts0=$(now_epoch)
		RECAP_TARGETS='-' 
		step "[$_rtd] envoi vers $J_protocol${J_host:+ $J_host} dossier $J_destination"
		job_execute
		_rtrc=$?
		recap_target_end "$_rtd" "$_rtrc" $(($(now_epoch) - _rts0))
		return "$_rtrc"
	fi
	_rtjob=$J_name
	_rtfirst=0; _rtatt=0; _rti=0
	_rtlist=$(targets_of "$J_destinations")
	_rtn=$(printf '%s\n' "$_rtlist" | grep -c .)
	while IFS='	' read -r _rtd _rtp _rtm <&3; do
		_rti=$((_rti + 1))
		if [ "$TIMED_OUT" -eq 1 ]; then
			log ERROR "destination $_rtd ($_rtp) : non traitée (job_timeout dépassé)"
			_rtrc=$E_TIMEOUT
		else
			target_apply "$_rtjob" "$_rtd" "$_rtp" "$_rtm"
			_rts0=$(now_epoch)
			RECAP_TARGETS="$RECAP_TARGETS
$_rtd	$_rtp	$_rtm"
			log INFO "== destination $_rti/$_rtn : $_rtd ($J_protocol${J_host:+ $J_host}) dossier $_rtp mode $J_mode =="
			recap_rule
			recap_line "[$_rtd] destination $_rti/$_rtn : $J_protocol${J_host:+ $J_host} dossier $_rtp mode $J_mode"
			job_execute </dev/null
			_rtrc=$?
			[ -n "$WORK_DIR" ] && rm -rf "$WORK_DIR"
			WORK_DIR=''
			_rtatt=$((_rtatt + ${ATTEMPTS:-0}))
		fi
		if [ "$_rtrc" -eq 0 ]; then _rts=success; else _rts=failure; fi
		log INFO "destination $_rtd : $_rts (code $_rtrc)"
		recap_target_end "$_rtd" "$_rtrc" $(($(now_epoch) - ${_rts0:-$(now_epoch)}))
		[ "$_rtrc" -ne 0 ] && [ "$_rtfirst" -eq 0 ] && _rtfirst=$_rtrc
		if [ "$DRY_RUN" -eq 0 ]; then
			status_write "$_rtjob" "target_$_rti=$_rtd:$_rtp" "target_${_rti}_status=$_rts" \
				"target_${_rti}_rc=$_rtrc" "target_${_rti}_end=$(now_iso)"
		fi
	done 3<<EOF
$_rtlist
EOF
	[ "$DRY_RUN" -eq 0 ] && status_write "$_rtjob" "targets=$_rtn"
	job_load "$_rtjob"
	ATTEMPTS=$_rtatt
	return "$_rtfirst"
}

# --- Hooks (SPEC §11) -------------------------------------------------------------
# run_hook success|failure code durée [test] : la commande reçoit les variables
# VAULTSYNC_JOB, _STATUS, _EXIT_CODE, _LOG, _DURATION, _ATTEMPTS, _TEST.
run_hook() {
	if [ "$1" = success ]; then _hk=$J_on_success; else _hk=$J_on_failure; fi
	[ -n "$_hk" ] || return 0
	step "hook on_$1 : exécution"
	VAULTSYNC_JOB=$J_name VAULTSYNC_STATUS=$1 VAULTSYNC_EXIT_CODE=$2 \
		VAULTSYNC_LOG=$RUN_LOG VAULTSYNC_DURATION=$3 VAULTSYNC_ATTEMPTS=${ATTEMPTS:-0} \
		VAULTSYNC_TEST=${4:-0} sh -c "$_hk" >>"$RUN_LOG" 2>&1 </dev/null
	_hrc=$?
	if [ "$_hrc" -eq 0 ]; then
		step "hook on_$1 : terminé"
	else
		log WARN "hook on_$1 : échec (code $_hrc)"
	fi
	return "$_hrc"
}

# --- Notifications (réglées dans [global], modifiables depuis la page web) ---------
# Aucune commande n'est exécutée : vaultsync envoie lui-même le message
# (POST vers notify_url avec curl, e-mail avec sendmail ou mail).
notify_post() { # url titre tags message : curl, sinon wget, sinon python3
	if command -v curl >/dev/null 2>&1; then
		curl -fsS -m 20 -H "Title: $2" -H "Tags: $3" --data-binary "$4" "$1"
	elif command -v wget >/dev/null 2>&1; then
		wget -q -O - -T 20 --header="Title: $2" --header="Tags: $3" --post-data="$4" "$1"
	elif command -v python3 >/dev/null 2>&1; then
		python3 -I -c 'import sys, urllib.request
urllib.request.urlopen(urllib.request.Request(sys.argv[1], sys.argv[4].encode(), {"Title": sys.argv[2], "Tags": sys.argv[3]}), timeout=20)' "$@"
	else
		printf 'curl, wget ou python3 requis\n' >&2
		return 1
	fi
}

notify_send() { # success|failure code durée [test]
	[ -n "$G_notify_url$G_notify_email" ] || return 0
	[ "$1" = failure ] || [ "$G_notify_on" = always ] || [ "${4:-0}" = 1 ] || return 0
	_nh=$(hostname 2>/dev/null || uname -n)
	if [ "$1" = success ]; then _ns="réussi"; else _ns="en échec (code $2)"; fi
	_nt="vaultsync : $J_name $_ns sur $_nh"
	[ "${4:-0}" = 1 ] && _nt="[test] $_nt"
	notify_deliver "$_nt" "vaultsync $J_name" "$1" "$_nt
durée : $3 s
log : $RUN_LOG"
}

notify_deliver() { # sujet titre tags message -> ntfy/webhook et e-mail réglés
	_nt=$1 _nm=$4
	_nrc=0
	if [ -n "$G_notify_url" ]; then
		if notify_post "$G_notify_url" "$2" "$3" "$_nm" >/dev/null 2>>"${RUN_LOG:-/dev/null}"; then
			step "notification envoyée ($G_notify_url)"
		else
			log WARN "notification : envoi vers $G_notify_url impossible"; _nrc=1
		fi
	fi
	if [ -n "$G_notify_email" ]; then
		_nsm=$(command -v sendmail 2>/dev/null || { [ -x /usr/sbin/sendmail ] && printf /usr/sbin/sendmail; })
		if [ -n "$_nsm" ]; then
			printf 'To: %s\nSubject: %s\nContent-Type: text/plain; charset=UTF-8\n\n%s\n' "$G_notify_email" "$_nt" "$_nm" | "$_nsm" -i "$G_notify_email"
		elif command -v mail >/dev/null 2>&1; then
			printf '%s\n' "$_nm" | mail -s "$_nt" "$G_notify_email"
		else
			false
		fi 2>>"${RUN_LOG:-/dev/null}"
		if [ $? -eq 0 ]; then
			step "e-mail envoyé à $G_notify_email"
		else
			log WARN "e-mail vers $G_notify_email impossible (sendmail ou mail requis)"; _nrc=1
		fi
	fi
	return "$_nrc"
}

cmd_notify_test() { # [job]
	config_perm_check
	global_load
	global_validate || die "$E_CONFIG" "réglages invalides"
	[ -n "$G_notify_url$G_notify_email" ] || die "$E_CONFIG" "aucune notification réglée (notify_url ou notify_email)"
	ensure_dirs
	J_name=${1:-test}
	RUN_LOG=$LOG_DIR/vaultsync.log
	if notify_send failure "$E_TRANSFER" 0 1; then
		printf 'notification de test envoyée\n'
	else
		die "$E_GENERIC" "envoi impossible : voir $RUN_LOG"
	fi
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

# Configuration invalide : le job ne tourne pas, mais l'échec est visible
# (journal, statut, alerte on_failure) au lieu de passer inaperçu sous cron.
run_job_invalid() { # job
	global_validate 2>/dev/null || global_defaults
	job_load "$1" || exit "$E_CONFIG"
	is_true "$J_enabled" || exit "$E_DISABLED"
	ensure_dirs
	CUR_JOB=$1
	mkdir -p "$LOG_DIR/jobs/$1"
	RUN_LOG=$LOG_DIR/jobs/$1/$(date '+%Y%m%d-%H%M%S')-$$.log
	_start=$(now_epoch)
	recap_start "$1"
	log ERROR "configuration invalide : job non exécuté (voir '$PROG check')"
	status_write "$1" "last_end=$(now_iso)" "last_status=failure" "last_rc=$E_CONFIG" "last_log=$RUN_LOG"
	run_hook failure "$E_CONFIG" 0
	notify_send failure "$E_CONFIG" 0
	recap_finish failure "$E_CONFIG" 0 "$_start"
	exit "$E_CONFIG"
}

# run_job JOB DRY(0|1)
run_job() {
	config_perm_check
	global_load
	(config_require_job "$1")
	_cvr=$?
	if [ "$_cvr" -ne 0 ]; then
		[ "$_cvr" -eq "$E_CONFIG" ] && [ "$2" -eq 0 ] && run_job_invalid "$1"
		exit "$_cvr"
	fi
	job_load "$1"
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
	if [ "$AUTO_RUN" -eq 1 ] && [ -n "$G_quiet_hours" ] && in_quiet "$G_quiet_hours"; then
		log INFO "heures calmes ($G_quiet_hours) : lancement automatique reporté au prochain horaire"
		exit "$E_OK"
	fi

	mkdir -p "$LOG_DIR/jobs/$1"
	_suffix=''
	[ "$DRY_RUN" -eq 1 ] && _suffix='.dry-run'
	RUN_LOG=$LOG_DIR/jobs/$1/$(date '+%Y%m%d-%H%M%S')-$$$_suffix.log
	_start=$(now_epoch)
	_start_iso=$(now_iso)
	recap_start "$1"
	log INFO "début : ${J_destinations:+destinations=$J_destinations }${J_protocol:+protocole=$J_protocol hote=$J_host }mode=$J_mode dry_run=$DRY_RUN log=$RUN_LOG"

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
		if [ -n "$J_db_type" ]; then
			db_dump_all
			_rc=$?
			db_cleanup
		fi
		if [ "$_rc" -eq 0 ]; then
			run_targets
			_rc=$?
		fi
		watchdog_stop
	fi

	_dur=$(($(now_epoch) - _start))
	if [ "$_rc" -eq 0 ]; then _st=success; else _st=failure; fi
	log INFO "fin : statut=$_st code=$_rc duree=${_dur}s tentatives=${ATTEMPTS:-0}"

	if [ "$DRY_RUN" -eq 0 ]; then
		status_write "$1" "last_start=$_start_iso" "last_start_epoch=$_start" "last_end=$(now_iso)" \
			"last_status=$_st" "last_rc=$_rc" "last_duration=$_dur" "last_log=$RUN_LOG" \
			"last_attempts=${ATTEMPTS:-0}"
		find "$LOG_DIR/jobs/$1" -type f \( -name '*.log' -o -name '*.recap.txt' \) -mtime +"$G_log_retention_days" -exec rm -f {} \; 2>/dev/null
	else
		status_write "$1" "last_dry_run=$(now_iso)" "last_dry_status=$_st" "last_dry_log=$RUN_LOG"
	fi
	# clôture : verrous libérés avant le hook (SPEC §17.8-9)
	cleanup
	if [ "$DRY_RUN" -eq 0 ]; then
		run_hook "$_st" "$_rc" "$_dur"
		notify_send "$_st" "$_rc" "$_dur"
		# sans python3 : page statique régénérée après chaque job (SPEC §12)
		has_python || web_static >/dev/null 2>&1
	fi
	recap_finish "$_st" "$_rc" "$(($(now_epoch) - _start))" "$_start"
	journal_ship
	exit "$_rc"
}

