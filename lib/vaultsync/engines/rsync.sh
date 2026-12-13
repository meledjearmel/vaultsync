# shellcheck shell=sh
# vaultsync : moteur rsync (ssh, SMB monté)
# Chargé par bin/vaultsync ; ne pas exécuter directement.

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
	[ "${G_bwlimit:-0}" -gt 0 ] && set -- "--bwlimit=$G_bwlimit" "$@"
	if [ "$LOCAL_DEST" -eq 1 ]; then
		"$RSYNC" "$@" >"$WORK_DIR/out" 2>"$WORK_DIR/err"
	else
		"$RSYNC" -e "$SSH_E" "$@" >"$WORK_DIR/out" 2>"$WORK_DIR/err"
	fi
	_rr=$?
	cat "$WORK_DIR/out" >>"$RUN_LOG"
	sed 's/^/[rsync] /' "$WORK_DIR/err" >>"$RUN_LOG"
	recap_rsync_fails "$WORK_DIR/err"
	if [ "$DRY_RUN" -eq 1 ]; then
		grep -v -e '^$' -e '^Number of' -e '^Total' -e '^Literal' -e '^Matched' \
			-e '^File list' -e '^sent ' -e '^total size' "$WORK_DIR/out"
	fi
	_nf=$(sed -n 's/^Number of regular files transferred: //p' "$WORK_DIR/out")
	_vol=$(sed -n 's/^Total transferred file size: //p' "$WORK_DIR/out")
	[ -n "$_nf" ] && step "fichiers transférés : $_nf, volume : ${_vol:-?}"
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
		if smb_auto; then smb_automount || return; fi
		is_mounted "$SMB_MNT" || {
			log ERROR "partage SMB non monté : $SMB_MNT (rien n'est copié sur le disque local)"
			TRANSIENT=0
			return "$E_PRECHECK"
		}
	fi
	remote_sh true || { remote_fail $? "destination injoignable ($REMOTE)"; return; }
}

free_kb_rsync() {
	remote_sh "d=$QD; while [ ! -e \"\$d\" ]; do d=\$(dirname -- \"\$d\"); done; df -Pk -- \"\$d\" | awk 'NR == 2 { print \$4 }'"
}

# Incrémental : un dossier par exécution, incremental/STAMP/. La première fois
# tout est copié ; ensuite seuls les fichiers nouveaux ou modifiés sont envoyés,
# les autres sont des liens durs vers le dossier précédent (aucune place en
# plus). Chaque dossier est donc complet et se restaure seul.
mode_incremental_rsync() {
	_prev='' _ld=''
	_prev=$(remote_sh "ls -1 -- $QD/incremental 2>/dev/null; exit 0" | grep -x -- "$D8-$D6" | sort | tail -n 1)
	if [ -n "$_prev" ]; then
		_ld=../$_prev
	elif remote_sh "test -d $QD/current"; then
		# ancienne organisation (current/) : on s'en sert comme base
		_prev=current _ld=../../current
	fi
	set -- -a -s --stats -i --exclude-from="$WORK_DIR/excludes"
	[ -n "$_ld" ] && set -- "$@" "--link-dest=$_ld"
	if [ "$DRY_RUN" -eq 1 ]; then
		set -- "$@" -n
		rsync_run "$@" "$(src_arg)" "$RDEST/incremental/$RUN_STAMP/"
		return
	fi
	remote_sh "mkdir -p -- $QD/incremental" || { remote_fail $? "création de $DEST_PATH/incremental impossible"; return; }
	rsync_run "$@" "$(src_arg)" "$RDEST/incremental/$RUN_STAMP.partial/" || return
	remote_sh "mv -- $QD/incremental/$RUN_STAMP.partial $QD/incremental/$RUN_STAMP" ||
		{ remote_fail $? "finalisation de la sauvegarde incrémentale impossible"; return; }
	if [ -n "$_prev" ]; then
		step "incrémental : $DEST_PATH/incremental/$RUN_STAMP (nouveaux et modifiés copiés, le reste en liens durs vers $_prev)"
	else
		step "incrémental : $DEST_PATH/incremental/$RUN_STAMP (première sauvegarde : copie complète)"
	fi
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
	step "copie complète : $DEST_PATH/full/$RUN_STAMP${_prev:+ (liens durs vers $_prev)}"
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

journal_upload_rsync() { # fichiers -> DEST/journaux/
	remote_sh "mkdir -p -- $QD/journaux" || return
	rsync_run -s "$@" "$RDEST/journaux/"
}

list_rsync() {
	remote_sh "cd -- $QD 2>/dev/null || exit 0
for d in incremental history full archives journaux; do [ -d \"\$d\" ] && ls -1A -- \"\$d\" | sed \"s|^|\$d/|\"; done
exit 0"
}

rm_rsync() { # chemins relatifs à la destination
	_rmargs=''
	for _v in "$@"; do _rmargs="$_rmargs $(squote "$_v")"; done
	remote_sh "cd -- $QD && rm -rf --$_rmargs"
}

