# shellcheck shell=sh
# vaultsync : test de restauration (les sauvegardes sont-elles relisibles ?)
# Chargé par bin/vaultsync ; ne pas exécuter directement.
#
# verify=JOUR HH:MM dans [global] (ex. sun 05:00) : une ligne cron marquée
# « # vaultsync:verify » lance chaque semaine « verify --send ».
# Pour chaque job et chaque destination, sur le point le plus récent :
#   copie (incremental/..., full/..., current) : quelques fichiers inchangés depuis la sauvegarde
#     sont téléchargés et comparés octet par octet à l'original ;
#   archive : téléchargée, somme sha256 contrôlée, déchiffrée si besoin,
#     extraite, puis même comparaison ;
#   exports de bases (.sql.gz) : intégrité gzip en plus.
# Rien n'est écrit hors d'un dossier temporaire, supprimé à la fin.
# Résultat : ok, failure, ou skipped (rien de comparable, clé gpg absente).

VERIFY_MARKER='vaultsync:verify'
VERIFY_SAMPLES=${VAULTSYNC_VERIFY_SAMPLES:-3}

verify_ok() { # valeur -> 0 si « JOUR HH:MM »
	case $1 in *[!a-z0-9:\ ]*) return 1 ;; esac
	# shellcheck disable=SC2086 # découpage voulu en jour et heure
	set -- $1
	[ $# -eq 2 ] && day_num "$1" >/dev/null 2>&1 && hhmm_ok "$2"
}

verify_cron_line() { # -> ligne cron (vide si verify non réglé)
	verify_ok "$G_verify" || return 0
	_vd=$(($(day_num "${G_verify%% *}") % 7)); _vt=${G_verify#* }
	printf '%s %s * * %s %s verify --send >/dev/null # %s\n' "$(strip0 "${_vt#*:}")" "$(strip0 "${_vt%:*}")" \
		"$_vd" "$(cron_cmd_prefix)" "$VERIFY_MARKER"
}

# Fichiers de la source inchangés depuis le début de la dernière sauvegarde,
# hors exclusions, tirés au hasard (chemins relatifs)
verify_sample() { # epoch_debut
	_vm=$WORK_DIR/marker
	if [ -n "$J_db_type" ]; then
		# exports : réécrits à chaque sauvegarde, puis inchangés
		(cd "$J_source" && find . -maxdepth 1 -type f \( -name '*.sql.gz' -o -name '*.dump' \))
	else
		touch -d "@$1" "$_vm" 2>/dev/null || return 0
		(cd "$J_source" && find . -type f ! -newer "$_vm" 2>/dev/null)
	fi | sed 's|^\./||' | grep -v "$(printf '\t')" | while IFS= read -r _vf; do
		_vb=${_vf##*/}
		_vx=0
		while IFS= read -r _vp; do
			[ -n "$_vp" ] || continue
			# shellcheck disable=SC2254 # motif d'exclusion voulu
			case $_vb in $_vp) _vx=1 ;; esac
			# shellcheck disable=SC2254
			case $_vf in $_vp | ${_vp%/}/* | */${_vp%/}/*) _vx=1 ;; esac
		done <"$WORK_DIR/excludes"
		[ "$_vx" -eq 0 ] && printf '%s\n' "$_vf"
	done | awk 'BEGIN { srand() } { print rand() "\t" $0 }' | sort | head -n "$VERIFY_SAMPLES" | cut -f2-
}

# Une destination (déjà chargée), dans un sous-shell : 0 ok, 1 échec, 3 non vérifiable.
# Dernière ligne de sortie : le détail.
verify_target() { # epoch_debut
	trap cleanup EXIT
	restore_open
	printf '%s\n' "$J_exclude" | tr ',' '\n' | sed -e 's/^[ \t]*//' -e 's/[ \t]*$//' -e '/^$/d' >"$WORK_DIR/excludes"
	restore_points >"$WORK_DIR/points"
	# point le plus récent : dernier incrémental, sinon current (ancien), sinon le premier
	_vpt=$(grep -m 1 "^incremental/" "$WORK_DIR/points")
	[ -z "$_vpt" ] && grep -qx current "$WORK_DIR/points" && _vpt=current
	[ -z "$_vpt" ] && _vpt=$(head -n 1 "$WORK_DIR/points")
	if [ -z "$_vpt" ]; then
		printf 'aucune sauvegarde trouvée sur la destination\n'
		return 1
	fi
	log INFO "test de restauration : point $_vpt"
	_vd=$WORK_DIR/v
	mkdir -p "$_vd"
	_vroot=$_vd
	case $_vpt in
	archives/*.gpg)
		if [ -z "$(gpg --batch --list-secret-keys 2>/dev/null)" ]; then
			printf '%s : chiffrée, clé privée gpg absente de ce serveur (non vérifiable ici)\n' "${_vpt#archives/}"
			return 3
		fi
		;;
	esac
	case $_vpt in
	archives/*)
		restore_archive "$_vpt" "$_vd" || { printf 'archive %s illisible (voir le log)\n' "${_vpt#archives/}"; return 1; }
		_vroot=$_vd/$(basename -- "$J_source")
		;;
	esac
	verify_sample "$1" >"$WORK_DIR/sample"
	_vn=0
	while IFS= read -r _vf; do
		case $_vpt in
		archives/*) _vgot=$_vroot/$_vf ;;
		*)
			_vt=$WORK_DIR/f$_vn
			mkdir -p "$_vt"
			if ! restore_point_file "$_vpt" "$_vf" "$_vt" >>"$RUN_LOG" 2>&1; then
				printf 'fichier %s introuvable dans la sauvegarde (%s)\n' "$_vf" "$_vpt"
				return 1
			fi
			_vgot=$_vt/${_vf##*/}
			;;
		esac
		if ! cmp -s -- "$J_source/$_vf" "$_vgot"; then
			# modifié pendant ce test ? alors ce n'est pas une erreur de la sauvegarde
			if [ -z "$J_db_type" ] && [ "$J_source/$_vf" -nt "$WORK_DIR/marker" ]; then continue; fi
			printf 'fichier %s différent de l original (%s)\n' "$_vf" "$_vpt"
			return 1
		fi
		case $_vf in
		*.sql.gz) gzip -t "$_vgot" 2>/dev/null || { printf 'export %s corrompu (gzip)\n' "$_vf"; return 1; } ;;
		esac
		log INFO "relu et identique : $_vf"
		_vn=$((_vn + 1))
	done <"$WORK_DIR/sample"
	if [ "$_vn" -eq 0 ]; then
		case $_vpt in
		archives/*) printf 'archive %s lisible (aucun fichier inchangé à comparer)\n' "${_vpt#archives/}"; return 0 ;;
		esac
		printf 'aucun fichier inchangé depuis la sauvegarde : rien à comparer\n'
		return 3
	fi
	printf '%s fichier(s) relu(s) et identique(s) (%s)\n' "$_vn" "$_vpt"
	return 0
}

# Un job : toutes ses destinations ; renvoie ok|failure|skipped dans VERIFY_ST
verify_job() { # job
	_vj=$1
	job_load "$_vj"
	_vstart=$(status_get "$_vj" last_start_epoch) || _vstart=''
	_vlast=$(status_get "$_vj" last_status) || _vlast=''
	mkdir -p "$LOG_DIR/jobs/$_vj"
	RUN_LOG=$LOG_DIR/jobs/$_vj/$(date '+%Y%m%d-%H%M%S')-$$.verify.log
	CUR_JOB=$_vj
	VERIFY_ST=ok; VERIFY_MSG=''
	if [ -z "$_vstart" ] || [ "$_vlast" != success ]; then
		VERIFY_ST=skipped; VERIFY_MSG="aucune sauvegarde réussie à tester"
	elif lock_holder "$LOCK_DIR/job.$_vj" >/dev/null; then
		VERIFY_ST=skipped; VERIFY_MSG="sauvegarde en cours : test reporté"
	else
		_vtl=$(restore_targets)
		while IFS='	' read -r _vrd _vrp; do
			[ -n "$_vrp" ] || continue
			_vout=$(
				restore_apply "$_vj" "$_vrd" "$_vrp" || { echo "destination $_vrd introuvable"; exit 1; }
				verify_target "$_vstart"
			)
			_vrc=$?
			_vout=$(printf '%s\n' "$_vout" | tail -n 1)
			_vname=${_vrd#-}
			_vline="${_vname:+$_vname : }$_vout"
			case $_vrc in
			0) log INFO "test de restauration réussi : $_vline" ;;
			3) log WARN "test de restauration impossible : $_vline"; [ "$VERIFY_ST" = ok ] && VERIFY_ST=skipped ;;
			*) log ERROR "test de restauration en échec : $_vline"; VERIFY_ST=failure ;;
			esac
			VERIFY_MSG="${VERIFY_MSG:+$VERIFY_MSG ; }$_vline"
		done <<EOF
$_vtl
EOF
	fi
	status_write "$_vj" "verify_end=$(now_iso)" "verify_status=$VERIFY_ST" \
		"verify_msg=$(printf '%s' "$VERIFY_MSG" | tr '\n' ' ')" "verify_log=$RUN_LOG"
}

cmd_verify() { # [--send] [job] | --last <job>
	if [ "${1:-}" = --last ]; then
		# dernier résultat enregistré : statut<TAB>date<TAB>détail
		[ $# -eq 2 ] || die "$E_USAGE" "usage : $PROG verify --last <job>"
		config_require_job "$2"
		_vls=$(status_get "$2" verify_status) || _vls=''
		[ -n "$_vls" ] || return 0
		printf '%s	%s	%s
' "$_vls" "$(status_get "$2" verify_end)" "$(status_get "$2" verify_msg)"
		return 0
	fi
	_vsend=0
	if [ "${1:-}" = --send ]; then _vsend=1; shift; fi
	[ $# -le 1 ] || die "$E_USAGE" "usage : $PROG verify [--send] [job]"
	config_perm_check
	global_load
	config_require_valid
	ensure_dirs
	if [ $# -eq 1 ]; then
		config_require_job "$1"
		_vjobs=$1
	else
		_vjobs=$(config_jobs)
	fi
	_vbad=0; _vrep=''
	for _vj in $_vjobs; do
		job_load "$_vj"
		[ $# -eq 1 ] || is_true "$J_enabled" || continue
		verify_job "$_vj"
		case $VERIFY_ST in
		ok) _vs="OK" ;;
		skipped) _vs="non vérifié" ;;
		*) _vs="ÉCHEC"; _vbad=$((_vbad + 1)) ;;
		esac
		printf '%s : %s - %s\n' "$_vj" "$_vs" "$VERIFY_MSG"
		_vrep="$_vrep$_vj : $_vs - $VERIFY_MSG
"
	done
	if [ "$_vsend" -eq 1 ] && [ -n "$G_notify_url$G_notify_email" ] && { [ "$_vbad" -gt 0 ] || [ "$G_notify_on" = always ]; }; then
		_vh=$(hostname 2>/dev/null || uname -n)
		if [ "$_vbad" -gt 0 ]; then
			_vt="vaultsync sur $_vh : $_vbad sauvegarde(s) non restaurable(s)"; _vtag=failure
		else
			_vt="vaultsync sur $_vh : test de restauration réussi"; _vtag=success
		fi
		RUN_LOG=$LOG_DIR/vaultsync.log
		notify_deliver "$_vt" "vaultsync : test de restauration" "$_vtag" "$_vt
$_vrep"
	fi
	[ "$_vbad" -eq 0 ] || return "$E_TRANSFER"
}
