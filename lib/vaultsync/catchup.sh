# shellcheck shell=sh
# vaultsync : rattrapage des sauvegardes manquées, lignes cron annexes
# Chargé par bin/vaultsync ; ne pas exécuter directement.
#
# catchup=yes (par défaut) : au démarrage de la machine, une ligne « @reboot »
# lance « catchup », qui exécute une fois chaque job installé dont le dernier
# horaire prévu est passé sans exécution (machine éteinte, cron arrêté).
# Les planifications « cron » (expression libre) ne sont pas rattrapées.

CATCHUP_MARKER='vaultsync:catchup'

# Début commun des lignes cron : variables d'environnement utiles, puis vaultsync
cron_cmd_prefix() {
	_env=''
	for _ev in VAULTSYNC_LOG_DIR VAULTSYNC_STATE_DIR; do
		eval "_evv=\${$_ev:-}"
		[ -n "$_evv" ] && _env="$_env$_ev=$(squote "$_evv") "
	done
	printf '%s/bin/sh %s -q -c %s' "$_env" "$(squote "$(self_path)")" "$(squote "$(abs_path "$CONFIG_FILE")")"
}

# Lignes du résumé (summary_time) et du rattrapage (catchup), mises en accord
# avec les réglages : ajoutées, déplacées ou retirées.
cron_extras_refresh() {
	command -v crontab >/dev/null 2>&1 || return 0
	_xc=$(mktemp) || return 1
	crontab_read >"$_xc"
	awk -v a="$SUMMARY_MARKER" -v b="$CATCHUP_MARKER" -v c="$VERIFY_MARKER" \
		'!(!/^[ \t]*#/ && $(NF - 1) == "#" && ($NF == a || $NF == b || $NF == c))' "$_xc" >"$_xc.new"
	verify_cron_line >>"$_xc.new"
	if [ -n "$G_summary_time" ] && [ -n "$G_notify_url$G_notify_email" ] && hhmm_ok "$G_summary_time"; then
		printf '%s %s * * * %s summary --send >/dev/null # %s\n' "$(strip0 "${G_summary_time#*:}")" \
			"$(strip0 "${G_summary_time%:*}")" "$(cron_cmd_prefix)" "$SUMMARY_MARKER" >>"$_xc.new"
	fi
	# rattrapage : seulement si au moins un job est planifié dans ce crontab
	if [ "$G_catchup" = yes ] && cron_marked '' <"$_xc.new" | grep -q .; then
		printf '@reboot sleep %s; %s catchup >/dev/null # %s\n' "${VAULTSYNC_CATCHUP_DELAY:-120}" \
			"$(cron_cmd_prefix)" "$CATCHUP_MARKER" >>"$_xc.new"
	fi
	if grep -q '%' "$_xc.new" && ! grep -q '%' "$_xc"; then
		rm -f "$_xc" "$_xc.new"
		warn "le caractère % est interdit dans les chemins (cron l'interprète)"
		return 1
	fi
	if cmp -s "$_xc" "$_xc.new"; then
		rm -f "$_xc" "$_xc.new"
		return 0
	fi
	crontab_write "$_xc.new"
	_xr=$?
	rm -f "$_xc" "$_xc.new"
	[ "$_xr" -eq 0 ] && log INFO "crontab mis à jour (résumé, rattrapage, test de restauration)"
	return "$_xr"
}

# Date locale -> epoch, et epoch -> champs ; « date -d » (GNU, busybox)
date_ok() { [ "$(date -d @0 '+%s' 2>/dev/null)" = 0 ]; }

# Dernier horaire prévu (epoch) <= maintenant ; échec si non calculable
schedule_prev() { # schedule maintenant
	set -f
	# shellcheck disable=SC2086
	set -- $1 "$2"
	set +f
	case $1 in
	hourly)
		[ $# -eq 3 ] && _pm=$2 || _pm=0
		_now=$(eval "printf '%s' \"\${$#}\"")
		_pe=$(date -d "$(date -d "@$_now" '+%Y-%m-%d %H'):$(printf '%02d' "$(strip0 "$_pm")")" '+%s') || return 1
		[ "$_pe" -gt "$_now" ] && _pe=$((_pe - 3600))
		printf '%s\n' "$_pe"
		return 0
		;;
	daily) _pw=''; _pd=''; _ph=$2; _now=$3 ;;
	weekly) _pw=$(day_num "$2") || return 1; _pd=''; _ph=$3; _now=$4 ;;
	monthly) _pw=''; _pd=$(strip0 "$2"); _ph=$3; _now=$4 ;;
	*) return 1 ;;
	esac
	hhmm_ok "$_ph" || return 1
	_k=0
	while [ "$_k" -le 32 ]; do
		# shellcheck disable=SC2046
		set -- $(date -d "@$((_now - _k * 86400))" '+%Y-%m-%d %u %d')
		_k=$((_k + 1))
		[ -z "$_pw" ] || [ "$2" = "$_pw" ] || continue
		[ -z "$_pd" ] || [ "$(strip0 "$3")" = "$_pd" ] || continue
		_pe=$(date -d "$1 $_ph" '+%s') || return 1
		[ "$_pe" -le "$_now" ] || continue
		printf '%s\n' "$_pe"
		return 0
	done
	return 1
}

cmd_catchup() {
	[ $# -eq 0 ] || die "$E_USAGE" "usage : $PROG catchup"
	config_require_valid
	ensure_dirs
	RUN_LOG=$LOG_DIR/vaultsync.log
	[ "$G_catchup" = yes ] || { log INFO "rattrapage désactivé (catchup=no)"; return 0; }
	date_ok || { log WARN "rattrapage impossible : « date -d » non disponible"; return 0; }
	_now=$(now_epoch)
	_n=0
	for _j in $(config_jobs); do
		job_load "$_j"
		is_true "$J_enabled" && [ -n "$J_schedule" ] && cron_active "$_j" || continue
		_prev=$(schedule_prev "$J_schedule" "$_now") || continue
		_last=$(status_get "$_j" last_start_epoch) || _last=''
		if [ -z "$_last" ]; then
			# jamais lancé depuis cette version : rien à comparer, pas de rattrapage
			continue
		fi
		[ "$_last" -lt "$_prev" ] || continue
		log INFO "rattrapage : $_j n'a pas tourné à l'horaire prévu ($(date -d "@$_prev" '+%Y-%m-%d %H:%M')) : lancement"
		printf 'rattrapage : %s\n' "$_j"
		"${VAULTSYNC_SHELL:-/bin/sh}" "$(self_path)" -q -c "$(abs_path "$CONFIG_FILE")" run --auto "$_j" </dev/null
		_n=$((_n + 1))
	done
	[ "$_n" -gt 0 ] || printf 'rien à rattraper\n'
	return 0
}
