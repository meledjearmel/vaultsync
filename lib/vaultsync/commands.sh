# shellcheck shell=sh
# vaultsync : sous-commandes list, enable, show, status, check
# Chargé par bin/vaultsync ; ne pas exécuter directement.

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
		_pr=$J_protocol
		[ -n "$J_destinations" ] && _pr=multi
		if [ "$_porc" -eq 1 ]; then
			_lrc=$(status_get "$_j" last_rc) || _lrc=''
			_llog=$(status_get "$_j" last_log) || _llog=''
			printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$_j" "$_en" "$_pr" \
				"${J_schedule:--}" "${_last:--}" "${_res:--}" "${_lrc:--}" "$_cr" "$_run" "${_llog:--}" "$J_mode"
		else
			printf '%-20s %-6s %-6s %-25s %-8s %-5s %s\n' "$_j" "$_en" "$_pr" "${_last:--}" "${_res:--}" "$_cr" "$_run"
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

# Une ligne par destination du job chargé, champs séparés par des tabulations :
# destination dossier mode protocole serveur statut code fin
# (statut, code et fin : « - » si la destination n'a pas encore tourné)
target_status_lines() {
	_sti=0
	_stn=$(status_get "$J_name" targets) || _stn=0
	_stmode=$J_mode
	targets_of "$J_destinations" | while IFS='	' read -r _sd _sp _sm; do
		_sti=$((_sti + 1))
		_ss=-; _sc=-; _se=-
		if [ "$_sti" -le "${_stn:-0}" ] && [ "$(status_get "$J_name" "target_$_sti")" = "$_sd:$_sp" ]; then
			_ss=$(status_get "$J_name" "target_${_sti}_status")
			_sc=$(status_get "$J_name" "target_${_sti}_rc")
			_se=$(status_get "$J_name" "target_${_sti}_end")
		fi
		dest_load "$_sd"
		_srv=${J_host:-$J_smb_mount}${J_smb_share:+/$J_smb_share}
		printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$_sd" "$_sp" "${_sm:-$_stmode}" "${J_protocol:--}" "${_srv:--}" \
			"${_ss:--}" "${_sc:--}" "${_se:--}"
	done
}

cmd_status() {
	[ $# -eq 0 ] && { cmd_list; return; }
	config_require_valid
	job_load "$1" || die "$E_NOJOB" "job inconnu : $1"
	if [ "${2:-}" = --porcelain ]; then
		[ -z "$J_destinations" ] || target_status_lines
		return 0
	fi
	[ -z "${2:-}" ] || die "$E_USAGE" "usage : $PROG status [job [--porcelain]]"
	_sched=-
	[ -n "$J_schedule" ] && _sched="$J_schedule ($(schedule_to_cron "$J_schedule"))"
	printf 'job            : %s\n' "$1"
	printf 'actif          : %s\n' "$J_enabled"
	if [ -n "$J_destinations" ]; then
		printf 'destinations   :\n'
		target_status_lines | while IFS='	' read -r _sd _sp _sm _spr _ssv _ss _sc _se; do
			_sr=-
			[ "$_ss" != - ] && _sr="$_ss (code $_sc, $_se)"
			printf '  %-12s %-28s %-24s dernier : %s\n' "$_sd" "$_sp" "$_sm" "$_sr"
		done
	else
		printf 'protocole      : %s\n' "$J_protocol"
		printf 'cible          : %s@%s:%s\n' "$J_user" "$J_host" "$J_destination"
	fi
	printf 'source         : %s\n' "$J_source"
	printf 'mode           : %s\n' "$J_mode"
	printf 'planification  : %s\n' "$_sched"
	if cron_active "$1"; then _cr=oui; else _cr=non; fi
	printf 'cron installé  : %s\n' "$_cr"
	_pid=$(lock_holder "$LOCK_DIR/job.$1" 2>/dev/null) || _pid=''
	printf 'en cours       : %s\n' "$(if [ -n "$_pid" ]; then printf 'oui (PID %s)' "$_pid"; else printf non; fi)"
	for _k in last_start last_end last_status last_rc last_duration last_log; do
		_v=$(status_get "$1" "$_k") || _v=''
		printf '%-15s: %s\n' "$_k" "${_v:--}"
	done
}

cmd_check() {
	config_require_valid
	printf 'configuration valide : %s (%s job(s))\n' "$CONFIG_FILE" "$(config_jobs | wc -l | tr -d ' ')"
}

