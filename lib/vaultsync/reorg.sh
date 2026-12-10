# shellcheck shell=sh
# vaultsync : rangement des sauvegardes sur les destinations
# Chargé par bin/vaultsync ; ne pas exécuter directement.
#
# Sur chaque destination, les sauvegardes de fichiers vont sous fichiers/ et
# celles de bases de données sous bases/ :
#   dossier vide (implicite)   -> fichiers/JOB   ou bases/JOB
#   /backup/web                -> /backup/fichiers/web
#   web                        -> fichiers/web
# Un chemin qui contient déjà un élément fichiers ou bases n'est pas touché.
# « reorganize » déplace les sauvegardes existantes et met la configuration
# à jour ; sans --apply, il montre seulement ce qui serait fait.

job_kind() { if [ -n "$J_db_type" ]; then printf bases; else printf fichiers; fi; }

reorg_path() { # chemin genre -> chemin rangé
	case /$1/ in */fichiers/* | */bases/*) printf '%s' "$1"; return ;; esac
	case $1 in
	*/*) printf '%s/%s/%s' "${1%/*}" "$2" "${1##*/}" ;;
	*) printf '%s/%s' "$2" "$1" ;;
	esac
}

# reorg_move ANCIEN NOUVEAU (chemins sur la destination chargée)
# 0 déplacé, 2 rien à déplacer, 3 le nouveau dossier existe déjà, autre : échec
reorg_move() {
	case $ENGINE in
	rsync)
		_rq1=$(squote "$1") _rq2=$(squote "$2")
		remote_sh "[ -e $_rq1 ] || exit 20; [ -e $_rq2 ] && exit 21; mkdir -p -- \$(dirname -- $_rq2) && mv -- $_rq1 $_rq2"
		case $? in 0) return 0 ;; 20) return 2 ;; 21) return 3 ;; *) return 1 ;; esac
		;;
	lftp)
		printf 'cls -d %s\n' "$(lq "$1")" | lftp_run || return 2
		printf 'cls -d %s\n' "$(lq "$2")" | lftp_run && return 3
		{
			case $2 in */*) printf 'mkdir -p -f %s\n' "$(lq "${2%/*}")" ;; esac
			printf 'mv %s %s\n' "$(lq "$1")" "$(lq "$2")"
		} | lftp_run || return 1
		;;
	smb)
		smb_run "ls \"$1\"" >/dev/null 2>&1 || return 2
		smb_run "ls \"$2\"" >/dev/null 2>&1 && return 3
		_mk=''
		case $2 in */*) _mk=$(smb_mkdirs "${2%/*}") ;; esac
		smb_run "$_mk rename \"$1\" \"$2\"" || return 1
		;;
	esac
	return 0
}

# Déplace une sauvegarde d'une destination ; 0 si la configuration peut suivre
reorg_target() { # job destination(-) ancien nouveau
	if [ "$2" = - ]; then job_load "$1"; else target_apply "$1" "$2" "$3" '' || return 1; fi
	J_destination=$4
	backend_setup
	_rnew=$DEST_PATH
	J_destination=$3
	backend_setup
	_rold=$DEST_PATH
	WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/vaultsync.XXXXXX") || return 1
	_rrc=0
	if [ -n "$J_secrets_file" ]; then
		secrets_perm_ok "$J_secrets_file" >&2 || _rrc=1
		SECRET_PASSWORD=$(secret_get password)
	fi
	[ "$ENGINE" = smb ] && smb_auth_write
	if [ "$_rrc" -eq 0 ] && ! "check_$ENGINE" >/dev/null 2>&1; then
		warn "$1 / $2 : destination injoignable, rien n'est déplacé"
		_rrc=1
	fi
	if [ "$_rrc" -eq 0 ]; then
		reorg_move "$_rold" "$_rnew"
		case $? in
		0) printf '  déplacé : %s -> %s\n' "$3" "$4"; log INFO "rangement : $1 / $2 : $3 -> $4" ;;
		2) printf '  rien à déplacer (%s absent), configuration mise à jour\n' "$3" ;;
		3) warn "$1 / $2 : $4 existe déjà sur la destination : rien n'est déplacé (rangez à la main, puis relancez)"; _rrc=1 ;;
		*) warn "$1 / $2 : déplacement en échec, voir $RUN_LOG"; _rrc=1 ;;
		esac
	fi
	smb_unmount_all
	rm -rf "$WORK_DIR"
	WORK_DIR=''
	return "$_rrc"
}

cmd_reorganize() { # [--apply] [job]
	_apply=0
	if [ "${1:-}" = --apply ]; then _apply=1; shift; fi
	[ $# -le 1 ] || die "$E_USAGE" "usage : $PROG reorganize [--apply] [job]"
	edit_config_ready
	ensure_dirs
	CUR_JOB=reorganize
	RUN_LOG=$LOG_DIR/reorganize.log
	if [ $# -eq 1 ]; then
		job_load "$1" 2>/dev/null || die "$E_NOJOB" "job inconnu : $1"
		_rjobs=$1
	else
		_rjobs=$(config_jobs)
	fi
	_todo=0 _fail=0
	# séparateur non blanc : un chemin vide (implicite) reste un champ
	_us=$(printf '')
	for _rj in $_rjobs; do
		job_load "$_rj"
		_kind=$(job_kind)
		_rdests=$J_destinations _rown=$J_destination
		if [ -n "$_rdests" ]; then
			_tl=$(TARGETS_RAW=1 targets_of "$_rdests" | tr '	' "$_us") || { _fail=1; continue; }
		else
			_tl="-$_us$_rown$_us"
		fi
		_plan=''
		while IFS=$_us read -r _tn _tp _tm; do
			[ -n "$_tn" ] || continue
			if [ -z "$_tp" ]; then _old=$_rj _new=$_kind/$_rj; else _old=$_tp _new=$(reorg_path "$_tp" "$_kind"); fi
			_plan="$_plan$_tn$_us$_tp$_us$_old$_us$_new$_us$_tm
"
			[ "$_old" = "$_new" ] && continue
			_todo=$((_todo + 1))
			printf '%s : %s : %s -> %s\n' "$_rj" "$([ "$_tn" = - ] && printf 'destination du job' || printf '%s' "$_tn")" "$_old" "$_new"
		done <<EOF
$_tl
EOF
		[ "$_apply" -eq 1 ] || continue
		printf '%s' "$_plan" | grep -q . || continue
		if ! lock_try "$LOCK_DIR/job.$_rj"; then
			warn "$_rj est en cours : réessayez après sa fin"
			_fail=1
			continue
		fi
		_spec='' _rchg=0
		while IFS=$_us read -r _tn _tp _old _new _tm <&3; do
			[ -n "$_tn" ] || continue
			_m=$(printf '%s' "$_tm" | tr ',' '+')
			_path=$_tp
			if [ "$_old" != "$_new" ]; then
				if reorg_target "$_rj" "$_tn" "$_old" "$_new"; then
					# écrit en clair, même s'il était implicite : le job est ainsi marqué rangé
					_rchg=1 _path=$_new
				else
					_fail=1
					# l'ancien chemin est écrit en clair : le job continue d'y écrire
					_path=$_old
					[ -z "$_tp" ] && _rchg=1
				fi
			fi
			if [ -n "$_m" ]; then _e="$_tn:$_path:$_m"; else _e="$_tn${_path:+:$_path}"; fi
			_spec="$_spec${_spec:+,}$_e"
			[ "$_tn" = - ] && _rownnew=$_path
		done 3<<EOF
$_plan
EOF
		if [ "$_rchg" -eq 1 ]; then
			if [ -n "$_rdests" ]; then
				config_set_key "$_rj" destinations "$_spec" || { warn "$_rj : configuration non mise à jour"; _fail=1; }
			else
				config_set_key "$_rj" destination "$_rownnew" || { warn "$_rj : configuration non mise à jour"; _fail=1; }
			fi
		fi
		lock_release "$LOCK_DIR/job.$_rj"
	done
	if [ "$_todo" -eq 0 ]; then
		printf 'Tout est déjà rangé (fichiers/ et bases/).\n'
	elif [ "$_apply" -eq 0 ]; then
		printf '\n%d dossier(s) à ranger. Pour le faire : %s reorganize --apply\n' "$_todo" "$PROG"
	fi
	[ "$_fail" -eq 0 ] || exit "$E_TRANSFER"
	return 0
}
