# shellcheck shell=sh
# vaultsync : restauration d'une sauvegarde dans un dossier neuf
# Chargé par bin/vaultsync ; ne pas exécuter directement.
#
# Rien n'est jamais écrasé : la restauration va dans un dossier qui n'existe
# pas encore (ou vide). On compare puis on recopie soi-même ce qu'il faut.
# Points de restauration : incremental/STAMP, full/STAMP, archives/NOM, et
# current (ancienne organisation de l'incrémental).

restore_targets() { # job déjà chargé -> « destination<TAB>dossier » (- : connexion du job)
	if [ -n "$J_destinations" ]; then
		targets_of "$J_destinations" | cut -f1,2
	else
		printf -- '-\t%s\n' "$J_destination"
	fi
}

restore_apply() { # job destination dossier
	if [ "$2" = - ]; then
		job_load "$1"
	else
		target_apply "$1" "$2" "$3" ''
	fi
}

restore_open() { # prépare la connexion de la destination chargée
	backend_setup
	WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/vaultsync.XXXXXX") || die "$E_GENERIC" "mktemp impossible"
	if [ -n "$J_secrets_file" ]; then
		secrets_perm_ok "$J_secrets_file" >&2 || exit "$E_PRECHECK"
		SECRET_PASSWORD=$(secret_get password)
	fi
	[ "$ENGINE" = smb ] && smb_auth_write
	for _dep in $(engine_deps); do
		command -v "$_dep" >/dev/null 2>&1 || die "$E_DEPS" "$_dep n'est pas installé : lancez « $PROG deps »"
	done
	# partage SMB monté par vaultsync : monté ici aussi (restauration, test de
	# restauration, rangement), démonté à la sortie par cleanup
	if [ "$ENGINE" = rsync ] && smb_auto; then
		smb_automount || die "$?" "partage //$J_host/$J_smb_share impossible à monter, voir le log"
	fi
	return 0
}

# Points de la destination chargée, du plus récent au plus ancien
restore_points() {
	"list_$ENGINE" 2>/dev/null | awk '
		/^(full|incremental)\/[0-9]{8}-[0-9]{6}$/ { print; next }
		/^archives\/[A-Za-z0-9_.-]+\.tar\.gz(\.gpg)?$/ { print }' | sort -r -t/ -k2
	case $ENGINE in
	rsync) remote_sh "test -d $QD/current" && printf 'current\n' ;;
	lftp) printf 'set cmd:fail-exit yes\ncls -d %s\n' "$(lq "$DEST_PATH/current")" | lftp_run && printf 'current\n' ;;
	esac
	return 0
}

restore_get_dir() { # point dossier_local
	case $ENGINE in
	rsync) rsync_run -a -s --stats "$RDEST/$1/" "$2/" ;;
	lftp) printf 'mirror --no-perms -v %s %s\n' "$(lq "$DEST_PATH/$1")" "$(lq "$2")" | lftp_run ||
		engine_fail $? "téléchargement en échec" ;;
	smb) smb_run "prompt off; recurse on; lcd \"$2\"; cd \"$DEST_PATH/$1\"; mget *" ||
		engine_fail $? "téléchargement en échec" ;;
	esac
}

# Chaîne incrémentale lftp menant au point : dossiers de la base au point, dans l'ordre
incr_chain() { # STAMP -> liste dans $WORK_DIR/chain (« STAMP » ou « STAMP deleted »)
	list_lftp >"$WORK_DIR/inc.list" 2>/dev/null
	LC_ALL=C sort "$WORK_DIR/inc.list" | awk -v s="$1" '
		/^incremental\/[0-9]{8}-[0-9]{6}$/ { n = substr($0, 13); if (n <= s) f[++k] = n; next }
		/^incremental\/[0-9]{8}-[0-9]{6}\.base$/ { b[substr($0, 13, 15)] = 1; next }
		/^incremental\/[0-9]{8}-[0-9]{6}\.deleted$/ { d[substr($0, 13, 15)] = 1 }
		END {
			for (i = k; i >= 1 && !b[f[i]]; i--) ;
			if (i < 1) exit 1
			for (; i <= k; i++) print f[i] (d[f[i]] ? " deleted" : "")
		}' >"$WORK_DIR/chain"
}

# lftp : chaque dossier d'une chaîne ne contient que les changements du jour
point_is_chain() { [ "$ENGINE" = lftp ] && case $1 in incremental/*) true ;; *) false ;; esac; }

# Restaure une chaîne : base, puis chaque jour par-dessus, suppressions comprises
restore_chain() { # incremental/STAMP dossier
	incr_chain "${1#incremental/}" || { log ERROR "chaîne incomplète : la copie de base de $1 est introuvable"; return "$E_PRECHECK"; }
	while read -r _cs _cd; do
		log INFO "application de incremental/$_cs"
		rm -rf "$WORK_DIR/day" && mkdir -p "$WORK_DIR/day"
		restore_get_dir "incremental/$_cs" "$WORK_DIR/day" || return
		cp -R "$WORK_DIR/day/." "$2/" || { log ERROR "copie dans $2 impossible"; return "$E_GENERIC"; }
		[ -n "$_cd" ] || continue
		restore_get_file "incremental/$_cs.deleted" "$WORK_DIR" || return
		while IFS= read -r _gf; do
			case /$_gf/ in //* | */../* | */./*) continue ;; esac
			rm -f -- "$2/$_gf"
		done <"$WORK_DIR/$_cs.deleted"
	done <"$WORK_DIR/chain"
	rm -rf "$WORK_DIR/day"
}

# Un fichier d'un point (chemin relatif au point) -> dossier local ; dans une
# chaîne lftp, cherché du jour du point vers la base
restore_point_file() { # point chemin dossier_local
	if ! point_is_chain "$1"; then
		restore_get_file "$1/$2" "$3"
		return
	fi
	incr_chain "${1#incremental/}" || return 1
	for _cs in $(cut -d' ' -f1 "$WORK_DIR/chain" | sort -r); do
		restore_get_file "incremental/$_cs/$2" "$3" 2>/dev/null && [ -f "$3/${2##*/}" ] && return 0
	done
	return 1
}

restore_get_file() { # chemin_relatif dossier_local
	case $ENGINE in
	rsync) rsync_run -s "$RDEST/$1" "$2/" ;;
	lftp) printf 'get -O %s %s\n' "$(lq "$2")" "$(lq "$DEST_PATH/$1")" | lftp_run ||
		engine_fail $? "téléchargement en échec" ;;
	smb) smb_run "get \"$DEST_PATH/$1\" \"$2/$(basename -- "$1")\"" || engine_fail $? "téléchargement en échec" ;;
	esac
}

restore_archive() { # archives/NOM cible
	_an=$(basename -- "$1")
	log INFO "téléchargement de $_an"
	restore_get_file "$1" "$WORK_DIR" || return
	if restore_get_file "$1.sha256" "$WORK_DIR" 2>/dev/null && [ -s "$WORK_DIR/$_an.sha256" ]; then
		if (cd "$WORK_DIR" && sha256sum -c -- "$_an.sha256") >>"$RUN_LOG" 2>&1; then
			log INFO "intégrité vérifiée (sha256)"
		else
			log ERROR "archive abîmée : la somme sha256 ne correspond pas"
			return "$E_TRANSFER"
		fi
	else
		log WARN "pas de somme sha256 : intégrité non vérifiée"
	fi
	_tgz=$WORK_DIR/$_an
	case $_an in
	*.gpg)
		_tgz=$WORK_DIR/${_an%.gpg}
		gpg --batch --yes -o "$_tgz" -d "$WORK_DIR/$_an" 2>"$WORK_DIR/err" || {
			sed 's/^/[gpg] /' "$WORK_DIR/err" >>"$RUN_LOG"
			log ERROR "déchiffrement impossible : la clé privée gpg doit être présente sur ce serveur"
			return "$E_PRECHECK"
		}
		;;
	esac
	tar -xzf "$_tgz" -C "$2" 2>"$WORK_DIR/err" || {
		sed 's/^/[tar] /' "$WORK_DIR/err" >>"$RUN_LOG"
		log ERROR "extraction de l'archive impossible"
		return "$E_TRANSFER"
	}
}

cmd_restore() {
	case ${1:-} in
	list)
		shift
		[ $# -eq 1 ] || die "$E_USAGE" "usage : $PROG restore list <job>"
		config_require_job "$1"
		ensure_dirs
		CUR_JOB=$1
		RUN_LOG=$LOG_DIR/vaultsync.log
		restore_targets | while IFS='	' read -r _rd _rp; do
			restore_apply "$1" "$_rd" "$_rp" || continue
			restore_open
			restore_points | sed "s|^|$_rd	|"
			rm -rf "$WORK_DIR"
		done
		return 0
		;;
	esac
	[ $# -ge 3 ] && [ $# -le 4 ] ||
		die "$E_USAGE" "usage : $PROG restore list <job> | restore <job> <destination|-> <point> [dossier]"
	_job=$1 _rd=$2 _pt=$3
	config_require_job "$_job"
	case $_pt in
	current | full/[0-9]*-[0-9]* | incremental/[0-9]*-[0-9]* | archives/*.tar.gz | archives/*.tar.gz.gpg) ;;
	*) die "$E_USAGE" "point invalide : $_pt (voir '$PROG restore list $_job')" ;;
	esac
	case $_pt in *..* | */*/* | *[!A-Za-z0-9_./-]*) die "$E_USAGE" "point invalide : $_pt" ;; esac
	_rp=$(restore_targets | awk -F'\t' -v d="$_rd" '$1 == d { print $2; exit }')
	[ -n "$_rp" ] || die "$E_USAGE" "destination inconnue pour $_job : $_rd"
	_dir=${4:-$STATE_DIR/restore/$_job-$(date '+%Y%m%d-%H%M%S')}
	case $_dir in /*) ;; *) die "$E_USAGE" "le dossier doit être un chemin absolu" ;; esac
	if [ -e "$_dir" ]; then
		[ -d "$_dir" ] && [ -z "$(ls -A -- "$_dir")" ] ||
			die "$E_USAGE" "$_dir existe déjà et n'est pas vide : choisissez un dossier neuf (rien n'est écrasé)"
	fi
	mkdir -p -- "$_dir" || die "$E_GENERIC" "création de $_dir impossible"
	ensure_dirs
	CUR_JOB=$_job
	mkdir -p "$LOG_DIR/jobs/$_job"
	RUN_LOG=$LOG_DIR/jobs/$_job/$(date '+%Y%m%d-%H%M%S')-$$.restore.log
	restore_apply "$_job" "$_rd" "$_rp" || die "$E_CONFIG" "destination $_rd introuvable"
	trap cleanup EXIT
	restore_open
	log INFO "restauration de $_pt depuis ${_rd#-} ($J_protocol $J_host) vers $_dir"
	restore_points >"$WORK_DIR/points"
	grep -qx -- "$_pt" "$WORK_DIR/points" || die "$E_USAGE" "point introuvable sur la destination : $_pt"
	case $_pt in
	archives/*) restore_archive "$_pt" "$_dir" ;;
	incremental/*) if point_is_chain "$_pt"; then restore_chain "$_pt" "$_dir"; else restore_get_dir "$_pt" "$_dir"; fi ;;
	*) restore_get_dir "$_pt" "$_dir" ;;
	esac
	_rrc=$?
	if [ "$_rrc" -eq 0 ]; then
		log INFO "restauration terminée : $_dir"
		printf 'restauré dans %s\n' "$_dir"
	else
		log ERROR "restauration en échec (code $_rrc) ; voir $RUN_LOG"
		printf 'restauration en échec (code %s), voir %s\n' "$_rrc" "$RUN_LOG" >&2
	fi
	return "$_rrc"
}
