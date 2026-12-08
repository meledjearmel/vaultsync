# shellcheck shell=sh
# vaultsync : installation et retrait des tâches cron
# Chargé par bin/vaultsync ; ne pas exécuter directement.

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

cron_line() {
	_expr=$(schedule_to_cron "$J_schedule") || return 1
	_env=''
	for _ev in VAULTSYNC_LOG_DIR VAULTSYNC_STATE_DIR; do
		eval "_evv=\${$_ev:-}"
		[ -n "$_evv" ] && _env="$_env$_ev=$(squote "$_evv") "
	done
	_cl="$_expr ${_env}/bin/sh $(squote "$SELF") -q -c $(squote "$CONFIG_ABS") run --auto $J_name >/dev/null # $MARKER_PREFIX$J_name"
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
	cron_extras_refresh || warn "ligne de rattrapage non mise à jour"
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
	# plus aucun job planifié : la ligne de rattrapage part aussi
	global_load 2>/dev/null && cron_extras_refresh 2>/dev/null
	return 0
}

