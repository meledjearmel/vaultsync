# shellcheck shell=sh
# vaultsync : récapitulatif horodaté de chaque exécution et historique
# Chargé par bin/vaultsync ; ne pas exécuter directement.
#
# Chaque lancement d'un job écrit, à côté de son journal détaillé
# (jobs/JOB/STAMP-PID.log), un récapitulatif lisible (STAMP-PID.recap.txt) :
# en-tête (job, poste, compte, déclencheur), étapes horodatées (export des
# bases, destinations avec début/fin/durée, fichiers transférés, rétention,
# erreurs), puis un bilan (destinations réussies, fichiers non copiés avec la
# raison) et la fin (statut, code, durée). Une ligne par exécution est
# ajoutée à l'index history.tsv (lu par « vaultsync history » et la page web).

RECAP_FILE=''
RECAP_FAILS=''
RECAP_OK=0
RECAP_KO=0
RECAP_TARGETS=''   # destinations traitées : « - » (job simple) ou « nom TAB dossier TAB mode »

recap_ts() { date '+%d/%m/%Y %H:%M:%S'; }

recap_line() { # texte : ligne horodatée dans le récapitulatif
	[ -n "$RECAP_FILE" ] || return 0
	printf '[%s] %s\n' "$(recap_ts)" "$*" >>"$RECAP_FILE" 2>/dev/null || :
}

step() { # message : étape importante (journal + récapitulatif)
	log INFO "$@"
	recap_line "$*"
}

recap_rule() { [ -n "$RECAP_FILE" ] && printf '%s\n' '------------------------------------------------------------' >>"$RECAP_FILE"; }

dur_text() { # secondes -> « 1 h 12 min 7 s »
	awk -v s="$1" 'BEGIN {
		h = int(s / 3600); m = int(s % 3600 / 60); r = s % 60
		if (h) printf "%d h %d min %d s", h, m, r
		else if (m) printf "%d min %d s", m, r
		else printf "%d s", r
	}'
}

recap_trigger() {
	if [ -n "${VAULTSYNC_TRIGGER:-}" ]; then printf '%s' "$VAULTSYNC_TRIGGER"
	elif [ "$AUTO_RUN" -eq 1 ]; then printf 'automatique (cron)'
	else printf 'manuel (ligne de commande)'; fi
}

recap_start() { # job
	RECAP_FILE=${RUN_LOG%.log}.recap.txt
	RECAP_FAILS=$RECAP_FILE.fails
	RECAP_OK=0; RECAP_KO=0
	: >"$RECAP_FAILS" 2>/dev/null
	_rh=$(hostname 2>/dev/null || uname -n)
	_ru=$(id -un 2>/dev/null || printf '%s' "${USER:-?}")
	if [ "$DRY_RUN" -eq 1 ]; then _rk="SIMULATION (dry-run) : rien n'est envoyé"; else _rk="sauvegarde"; fi
	{
		printf '%s\n' '============================================================'
		printf 'VAULTSYNC : RÉCAPITULATIF D'"'"'EXÉCUTION\n'
		printf 'Job          : %s (%s)\n' "$1" "$_rk"
		printf 'Poste        : %s - compte : %s\n' "$_rh" "$_ru"
		printf 'Déclencheur  : %s\n' "$(recap_trigger)"
		printf 'Mode(s)      : %s\n' "$J_mode"
		printf 'Source       : %s\n' "${J_db_type:+bases $J_db_type ${J_db_names:-toutes} -> }$J_source"
		printf 'Destination  : %s\n' "${J_destinations:-$J_protocol${J_host:+ $J_host} $J_destination}"
		printf 'Détail       : %s\n' "$RUN_LOG"
		printf '%s\n' '============================================================'
	} >"$RECAP_FILE" 2>/dev/null || { RECAP_FILE=''; return 0; }
	recap_line "DÉBUT"
}

# Fichiers que rsync n'a pas pu copier (stderr de rsync) -> liste du bilan
recap_rsync_fails() { # fichier_stderr
	[ -n "$RECAP_FAILS" ] || return 0
	sed -n \
		-e 's/^file has vanished: "\(.*\)"$/\1	disparu pendant la copie/p' \
		-e 's/^rsync: \[[a-z]*\] \(.*\)$/rsync: \1/' \
		-e 's/^rsync: [^"]*"\([^"]*\)"[^:]*: \(.*\) ([0-9]*)$/\1	\2/p' \
		"$1" | while IFS='	' read -r _fp _fr; do
		printf '%s\t%s\t%s\n' "$_fp" "$_fr" "$(recap_ts)"
	done >>"$RECAP_FAILS" 2>/dev/null
}

recap_target_end() { # destination code durée
	if [ "$2" -eq 0 ]; then
		RECAP_OK=$((RECAP_OK + 1))
		recap_line "[$1] OK - durée $(dur_text "$3")"
	else
		RECAP_KO=$((RECAP_KO + 1))
		recap_line "[$1] [ÉCHEC] code $2 - durée $(dur_text "$3")"
	fi
}

recap_finish() { # statut code durée début_epoch
	[ -n "$RECAP_FILE" ] || return 0
	recap_rule
	_rn=$((RECAP_OK + RECAP_KO))
	if [ "$_rn" -eq 0 ]; then
		if [ "$2" -eq 0 ]; then recap_line "BILAN : terminé sans erreur"; else recap_line "BILAN : arrêt avant l'envoi (code $2)"; fi
	else
		recap_line "BILAN : $RECAP_OK destination(s) réussie(s), $RECAP_KO en erreur"
	fi
	if [ -s "$RECAP_FAILS" ]; then
		_nfl=$(cut -f1 "$RECAP_FAILS" | sort -u | grep -c .)
		recap_line "ATTENTION : $_nfl fichier(s) non copié(s) :"
		awk -F'\t' '!seen[$1]++ { printf "    - %s : %s (%s)\n", $1, $2, $3 }' "$RECAP_FAILS" >>"$RECAP_FILE"
	fi
	if [ "$1" = success ]; then _rs=RÉUSSI; else _rs=ÉCHEC; fi
	recap_line "FIN : $_rs - code $2 - durée totale $(dur_text "$3")"
	# index : début, fin, job, statut, code, durée, déclencheur, fichiers non copiés, récap
	_nfl=0
	[ -s "$RECAP_FAILS" ] && _nfl=$(cut -f1 "$RECAP_FAILS" | sort -u | grep -c .)
	if [ "$DRY_RUN" -eq 1 ]; then _rst=dry-run; else _rst=$1; fi
	printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(date -d "@$4" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || printf '%s' "$4")" \
		"$(date '+%Y-%m-%d %H:%M:%S')" "$CUR_JOB" "$_rst" "$2" "$3" "$(recap_trigger)" "$_nfl" "$RECAP_FILE" \
		>>"$LOG_DIR/history.tsv" 2>/dev/null
	rm -f "$RECAP_FAILS"
	RECAP_FAILS=''
	history_prune
	[ "$DRY_RUN" -eq 1 ] && recap_close
	return 0
}

recap_close() { [ -n "$RECAP_FILE" ] && printf '%s\n' '============================================================' >>"$RECAP_FILE"; }

# Copie le récapitulatif et le journal détaillé dans DEST/journaux/ de chaque
# destination traitée : la trace suit la sauvegarde (disque, NAS) et en suit
# la rétention. Un échec de copie est signalé sans changer le statut du job.
journal_ship() {
	[ "$DRY_RUN" -eq 0 ] && [ -n "$RECAP_FILE" ] && [ -n "$RECAP_TARGETS" ] || { recap_close; return 0; }
	# job_timeout dépassé : la destination bloque, on ne prolonge pas l'exécution
	if [ "$TIMED_OUT" -eq 1 ]; then
		recap_line "[ATTENTION] journaux non copiés sur la destination (job_timeout dépassé)"
		recap_close
		return 0
	fi
	_jrecap=$RECAP_FILE
	RECAP_FILE='' # les étapes de la copie restent dans les journaux, pas dans le récap copié
	_jok='' _jko=''
	while IFS='	' read -r _jd _jp _jm <&4; do
		[ -n "$_jd" ] || continue
		if [ "$_jd" = - ]; then
			job_load "$CUR_JOB"
			_jn=${J_destination##*/}
		else
			target_apply "$CUR_JOB" "$_jd" "$_jp" "$_jm" || continue
			_jn=$_jd
		fi
		backend_setup
		if target_open && "check_$ENGINE" && "journal_upload_$ENGINE" "$RUN_LOG" "$_jrecap"; then
			log INFO "journaux copiés : $DEST_PATH/journaux"
			_jok="$_jok $_jn"
		else
			log WARN "journaux non copiés sur la destination $_jn"
			_jko="$_jko $_jn"
		fi
		smb_unmount_all
		[ -n "$WORK_DIR" ] && rm -rf "$WORK_DIR"
		WORK_DIR=''
	done 4<<EOF
$RECAP_TARGETS
EOF
	RECAP_FILE=$_jrecap
	[ -n "$_jok" ] && recap_line "journaux copiés dans journaux/ sur :$_jok"
	[ -n "$_jko" ] && recap_line "[ATTENTION] journaux NON copiés sur :$_jko (voir le journal détaillé)"
	recap_close
	return 0
}

# Garde l'index à une taille raisonnable (les récaps suivent log_retention_days)
history_prune() {
	_hf=$LOG_DIR/history.tsv
	[ -f "$_hf" ] || return 0
	[ "$(wc -l <"$_hf" | tr -d ' ')" -gt 5000 ] || return 0
	tail -n 4000 "$_hf" >"$_hf.tmp.$$" && mv -f "$_hf.tmp.$$" "$_hf"
}

# --- Commandes -----------------------------------------------------------------------------
cmd_history() { # [job] [-n N]
	_hn=20; _hj=''
	while [ $# -gt 0 ]; do
		case $1 in
		-n) is_uint "${2:-}" || die "$E_USAGE" "usage : $PROG history [job] [-n N]"; _hn=$2; shift 2 ;;
		-*) die "$E_USAGE" "usage : $PROG history [job] [-n N]" ;;
		*) _hj=$1; shift ;;
		esac
	done
	_hf=$LOG_DIR/history.tsv
	if [ ! -s "$_hf" ]; then printf 'aucune exécution enregistrée\n'; return 0; fi
	printf '%-19s  %-8s  %-16s  %-8s  %4s  %-12s  %s\n' DÉBUT DURÉE JOB STATUT CODE ÉCHECS DÉCLENCHEUR
	awk -F'\t' -v j="$_hj" 'j == "" || $3 == j' "$_hf" | tail -n "$_hn" |
		while IFS='	' read -r _b _e _j _s _c _d _t _f _r; do
			case $_s in success) _s=réussi ;; failure) _s=ÉCHEC ;; dry-run) _s=simul. ;; esac
			_fx='-'; [ "${_f:-0}" -gt 0 ] 2>/dev/null && _fx="$_f fichier(s)"
			printf '%-19s  %-8s  %-16s  %-8s  %4s  %-12s  %s\n' "$_b" "$(dur_text "$_d" | sed 's/ //g')" "$_j" "$_s" "$_c" "$_fx" "$_t"
		done
}

cmd_recap() { # job [N] : N-ième récapitulatif en partant du plus récent (1 par défaut)
	[ $# -ge 1 ] && [ $# -le 2 ] || die "$E_USAGE" "usage : $PROG recap <job> [N]"
	valid_name "$1" || die "$E_USAGE" "nom de job invalide : $1"
	_rn=${2:-1}
	is_uint "$_rn" && [ "$_rn" -ge 1 ] || die "$E_USAGE" "N doit être un entier >= 1"
	# shellcheck disable=SC2012 # noms maîtrisés (STAMP-PID.recap.txt)
	_rf=$(ls -1 "$LOG_DIR/jobs/$1/" 2>/dev/null | grep '\.recap\.txt$' | sort -r | sed -n "${_rn}p")
	[ -n "$_rf" ] || die "$E_NOJOB" "aucun récapitulatif pour le job $1"
	cat "$LOG_DIR/jobs/$1/$_rf"
}
