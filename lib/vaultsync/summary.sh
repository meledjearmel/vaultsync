# shellcheck shell=sh
# vaultsync : résumé quotidien de toutes les sauvegardes
# Chargé par bin/vaultsync ; ne pas exécuter directement.
#
# summary_time=HH:MM dans [global] : une ligne cron marquée « # vaultsync:summary »
# lance « summary --send », qui envoie le résumé par notify_url et notify_email.
# Une sauvegarde qui n'a pas tourné depuis trop longtemps (cron arrêté,
# machine éteinte) y apparaît « en retard », même sans échec.

SUMMARY_MARKER='vaultsync:summary'


# Minutes au-delà desquelles un job planifié est « en retard » (vide : pas de contrôle)
summary_late_min() { # schedule
	case $1 in
	hourly*) printf 120 ;;
	daily*) printf 1560 ;;
	weekly*) printf 11000 ;;
	monthly*) printf 46000 ;;
	esac
}

# Corps du résumé ; SUM_TOTAL, SUM_BAD (échecs + retards) pour le titre
summary_text() {
	SUM_TOTAL=0; SUM_BAD=0
	for _j in $(config_jobs); do
		job_load "$_j"
		SUM_TOTAL=$((SUM_TOTAL + 1))
		_st=$(status_get "$_j" last_status) || _st=''
		_end=$(status_get "$_j" last_end) || _end=''
		_when=$(printf '%s' "$_end" | sed -n 's/^\([0-9-]*\)T\([0-9][0-9]:[0-9][0-9]\).*/\1 \2/p')
		if ! is_true "$J_enabled"; then
			_line="désactivé"
		elif [ -z "$_st" ]; then
			_line="jamais lancé"
			[ -n "$J_schedule" ] && SUM_BAD=$((SUM_BAD + 1))
		elif [ "$_st" = failure ]; then
			_line="ÉCHEC (code $(status_get "$_j" last_rc)) le $_when"
			SUM_BAD=$((SUM_BAD + 1))
		else
			_line="réussi le $_when"
			_late=$(summary_late_min "$J_schedule")
			if [ -n "$_late" ] && [ -n "$(find "$STATUS_DIR/$_j" -mmin +"$_late" 2>/dev/null)" ]; then
				_line="EN RETARD : dernier passage le $_when"
				SUM_BAD=$((SUM_BAD + 1))
			fi
		fi
		printf -- '- %s : %s\n' "$_j" "$_line"
	done
}

cmd_summary() { # [--send]
	case ${1:-} in '' | --send) ;; *) die "$E_USAGE" "usage : $PROG summary [--send]" ;; esac
	config_perm_check
	config_syntax_check || die "$E_CONFIG" "configuration invalide : $CONFIG_FILE"
	global_load
	ensure_dirs
	RUN_LOG=$LOG_DIR/vaultsync.log
	_sf=$(mktemp) || die "$E_GENERIC" "mktemp impossible"
	summary_text >"$_sf" # pas de $(...) : SUM_TOTAL et SUM_BAD doivent rester visibles
	_body=$(cat "$_sf")
	rm -f "$_sf"
	_host=$(hostname 2>/dev/null || uname -n)
	if [ "$SUM_TOTAL" -eq 0 ]; then
		_title="vaultsync sur $_host : aucune sauvegarde configurée"
	elif [ "$SUM_BAD" -eq 0 ]; then
		_title="vaultsync sur $_host : tout va bien ($SUM_TOTAL sauvegarde(s))"
	else
		_title="vaultsync sur $_host : $SUM_BAD problème(s) sur $SUM_TOTAL sauvegarde(s)"
	fi
	if [ -z "${1:-}" ]; then
		printf '%s\n%s\n' "$_title" "$_body"
		return 0
	fi
	[ -n "$G_notify_url$G_notify_email" ] || die "$E_CONFIG" "aucune notification réglée (notify_url ou notify_email)"
	if [ "$SUM_BAD" -eq 0 ]; then _tag=white_check_mark; else _tag=warning; fi
	notify_deliver "$_title" "vaultsync : résumé" "$_tag" "$_title
$_body" || die "$E_GENERIC" "envoi du résumé impossible : voir $RUN_LOG"
	printf 'résumé envoyé\n'
}
