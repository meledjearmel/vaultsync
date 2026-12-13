# shellcheck shell=sh
# vaultsync : moteur lftp (sftp, ftp, ftps)
# Chargé par bin/vaultsync ; ne pas exécuter directement.

# --- Moteur lftp (sftp, ftp, ftps) ----------------------------------------------------
lq() { # protège une valeur pour un script lftp
	printf '"%s"' "$(printf '%s' "$1" | sed 's/[\\"]/\\&/g')"
}

lftp_header() {
	printf 'set cmd:fail-exit yes\nset net:max-retries 1\nset net:timeout %s\n' "${VAULTSYNC_NET_TIMEOUT:-20}"
	printf 'set net:reconnect-interval-base 5\nset xfer:clobber on\n'
	[ "${G_bwlimit:-0}" -gt 0 ] && printf 'set net:limit-rate %s\n' "$((G_bwlimit * 1024))"
	case $J_protocol in
	sftp)
		_cp="ssh -a -x -o ConnectTimeout=${VAULTSYNC_NET_TIMEOUT:-20}"
		[ -z "$SECRET_PASSWORD" ] && _cp="$_cp -o BatchMode=yes"
		[ -n "$J_ssh_key" ] && _cp="$_cp -i $J_ssh_key"
		[ -n "$SSH_PIN" ] && _cp="$_cp $SSH_PIN"
		printf 'set sftp:connect-program %s\n' "$(lq "$_cp")"
		_url=sftp
		;;
	ftp)
		printf 'set ftp:ssl-allow no\n'
		_url=ftp
		;;
	ftps)
		if is_true "$J_tls_verify"; then _tv=yes; else _tv=no; fi
		printf 'set ftp:ssl-force yes\nset ftp:ssl-protect-data yes\nset ssl:verify-certificate %s\n' "$_tv"
		_url=ftp
		;;
	esac
	_url="$_url://$J_host${J_port:+:$J_port}"
	if [ -n "$SECRET_PASSWORD" ]; then
		printf 'open --env-password -u %s %s\n' "$(lq "$J_user")" "$_url"
	else
		printf 'open -u %s %s\n' "$(lq "$J_user,")" "$_url"
	fi
}

# lftp_run : script lftp lu sur l'entrée standard ; mot de passe par
# l'environnement (LFTP_PASSWORD), jamais sur la ligne de commande
lftp_run() {
	{ lftp_header; cat; } >"$WORK_DIR/lftp.cmd"
	if [ -n "$SECRET_PASSWORD" ]; then
		LFTP_PASSWORD=$SECRET_PASSWORD lftp -f "$WORK_DIR/lftp.cmd" >"$WORK_DIR/out" 2>"$WORK_DIR/err" </dev/null
	else
		lftp -f "$WORK_DIR/lftp.cmd" >"$WORK_DIR/out" 2>"$WORK_DIR/err" </dev/null
	fi
	_lr=$?
	cat "$WORK_DIR/out" >>"$RUN_LOG"
	sed 's/^/[lftp] /' "$WORK_DIR/err" >>"$RUN_LOG"
	return "$_lr"
}

lftp_excludes() {
	while IFS= read -r _x; do
		printf ' -X %s' "$(lq "$_x")"
	done <"$WORK_DIR/excludes"
}

# commande de copie de la source vers DIR (mirror pour un dossier, put sinon)
lftp_copy() { # dossier_cible options_mirror
	if [ -d "$J_source" ]; then
		printf 'mirror -R --no-perms --no-umask -v%s%s %s %s\n' "$2" "$(lftp_excludes)" "$(lq "$J_source")" "$(lq "$1")"
	else
		printf 'mkdir -p -f %s\nput -O %s %s\n' "$(lq "$1")" "$(lq "$1")" "$(lq "$J_source")"
	fi
}

lftp_stats() {
	_nf=$(grep -c -e '^Transferring file' -e '^put ' "$WORK_DIR/out")
	step "fichiers transférés : $_nf"
}

check_lftp() {
	printf 'cls -1 >/dev/null\n' | lftp_run || engine_fail $? "destination injoignable ($J_protocol://$J_host)"
}

# Incrémental sans liens durs (sftp, ftp, ftps) : une chaîne de dossiers
# incremental/STAMP/. Le premier (la base, marqué par le fichier STAMP.base)
# contient tout ; les suivants seulement les fichiers nouveaux ou modifiés,
# et STAMP.deleted liste les fichiers supprimés de la source ce jour-là.
# Une nouvelle base est faite tous les full_every_days jours. L'état de la
# source au dernier envoi est gardé localement (STATE_DIR/incremental/).
incr_state() {
	printf '%s/incremental/%s.%s' "$STATE_DIR" "$J_name" \
		"$(printf '%s|%s|%s|%s' "$J_protocol" "$J_host" "$J_port" "$DEST_PATH" | cksum | cut -d' ' -f1)"
}

mode_incremental_lftp() {
	_inc=$DEST_PATH/incremental
	_p=$_inc/$RUN_STAMP
	_sf=$(incr_state)
	if [ -d "$J_source" ]; then _root=$J_source; else _root=$(dirname -- "$J_source"); fi
	src_manifest >"$WORK_DIR/new" || { log ERROR "lecture de la source impossible : $J_source"; return "$E_PRECHECK"; }
	_base=''
	[ -f "$_sf" ] && _base=$(sed -n '1s/^base	//p' "$_sf")
	if [ -n "$_base" ]; then
		list_lftp >"$WORK_DIR/inc" 2>/dev/null
		if ! grep -qx -e "incremental/$_base" "$WORK_DIR/inc" || ! grep -qx -e "incremental/$_base.base" "$WORK_DIR/inc"; then
			log INFO "base $_base absente de la destination : nouvelle copie complète"
			_base=''
		elif [ "$J_full_every_days" -gt 0 ] &&
			[ "$_base" \< "$(epoch_to_stamp $(($(now_epoch) - J_full_every_days * 86400 + 3600)))" ]; then
			log INFO "base $_base de plus de $J_full_every_days jours (full_every_days) : nouvelle copie complète"
			_base=''
		fi
	fi
	if [ -z "$_base" ]; then
		cp "$WORK_DIR/new" "$WORK_DIR/send"
		: >"$WORK_DIR/gone"
	else
		awk -F'\t' 'NR == FNR { if (FNR > 1) old[$1] = $2 "\t" $3; next }
			{ seen[$1] = 1; if (old[$1] != $2 "\t" $3) print }
			END { for (k in old) if (!(k in seen)) print k > "/dev/stderr" }' \
			"$_sf" "$WORK_DIR/new" >"$WORK_DIR/send" 2>"$WORK_DIR/gone.u"
		LC_ALL=C sort "$WORK_DIR/gone.u" >"$WORK_DIR/gone"
	fi
	_nc=$(wc -l <"$WORK_DIR/send" | tr -d ' ')
	_nd=$(wc -l <"$WORK_DIR/gone" | tr -d ' ')
	if [ "$DRY_RUN" -eq 1 ]; then
		if [ -z "$_base" ]; then
			printf 'incremental : première sauvegarde (copie complète) vers %s\n' "$_p"
		else
			printf 'incremental : depuis la base %s, vers %s\n' "$_base" "$_p"
		fi
		cut -f1 "$WORK_DIR/send" | sed 's/^/  enverrait : /'
		sed 's/^/  noterait supprimé : /' "$WORK_DIR/gone"
		printf 'incremental : %s fichier(s) à envoyer, %s supprimé(s)\n' "$_nc" "$_nd"
		return 0
	fi
	{
		printf 'mkdir -p -f %s\n' "$(lq "$_p.partial")"
		awk -F'\t' -v root="$_root" -v dst="$_p.partial" '
			function q(s) { gsub(/[\\"]/, "\\\\&", s); return "\"" s "\"" }
			{
				d = $1; if (!sub(/\/[^\/]*$/, "", d)) d = ""
				t = dst (d == "" ? "" : "/" d)
				if (d != "" && !(d in mk)) { mk[d] = 1; print "mkdir -p -f " q(t) }
				print "put -O " q(t) " " q(root "/" $1)
			}' "$WORK_DIR/send"
		printf 'mv %s %s\n' "$(lq "$_p.partial")" "$(lq "$_p")"
		if [ -z "$_base" ]; then
			printf 'copie complète de base de la chaîne incrémentale (vaultsync)\n' >"$WORK_DIR/$RUN_STAMP.base"
			printf 'put -O %s %s\n' "$(lq "$_inc")" "$(lq "$WORK_DIR/$RUN_STAMP.base")"
		fi
		if [ "$_nd" -gt 0 ]; then
			cp "$WORK_DIR/gone" "$WORK_DIR/$RUN_STAMP.deleted"
			printf 'put -O %s %s\n' "$(lq "$_inc")" "$(lq "$WORK_DIR/$RUN_STAMP.deleted")"
		fi
	} | lftp_run || { engine_fail $? "sauvegarde incrémentale $J_protocol en échec"; return; }
	mkdir -p "$STATE_DIR/incremental"
	{ printf 'base\t%s\n' "${_base:-$RUN_STAMP}"; cat "$WORK_DIR/new"; } >"$_sf.tmp" && mv "$_sf.tmp" "$_sf"
	step "fichiers transférés : $_nc"
	if [ -z "$_base" ]; then
		step "incrémental : $_p (copie complète, base de la chaîne)"
	else
		step "incrémental : $_p ($_nc nouveau(x) ou modifié(s), $_nd supprimé(s), base $_base)"
	fi
}

mode_full_lftp() {
	_p=$DEST_PATH/full/$RUN_STAMP
	if [ "$DRY_RUN" -eq 1 ]; then
		if [ -d "$J_source" ]; then
			lftp_copy "$_p" ' --dry-run' | lftp_run || { engine_fail $? "simulation lftp en échec"; return; }
			grep -v '^$' "$WORK_DIR/out"
		else
			printf 'full : enverrait %s vers %s\n' "$J_source" "$_p"
		fi
		return 0
	fi
	{
		printf 'mkdir -p -f %s\n' "$(lq "$DEST_PATH/full")"
		lftp_copy "$_p.partial" ''
		printf 'mv %s %s\n' "$(lq "$_p.partial")" "$(lq "$_p")"
	} | lftp_run || { engine_fail $? "copie complète $J_protocol en échec"; return; }
	lftp_stats
	step "copie complète : $_p"
}

archive_upload_lftp() {
	{
		printf 'mkdir -p -f %s\n' "$(lq "$DEST_PATH/archives")"
		printf 'put -O %s %s\n' "$(lq "$DEST_PATH/archives")" "$(lq "$ARCH_FILE")"
		[ -n "$ARCH_SHA" ] && printf 'put -O %s %s\n' "$(lq "$DEST_PATH/archives")" "$(lq "$ARCH_SHA")"
		printf 'cls -1 -s --block-size=1 %s\n' "$(lq "$DEST_PATH/archives/$ARCH_NAME")"
	} | lftp_run || { engine_fail $? "envoi de l'archive en échec"; return; }
	ARCH_RSIZE=$(grep -F "$ARCH_NAME" "$WORK_DIR/out" | tail -n 1 | awk '{ print $1 }')
	archive_size_check
}

journal_upload_lftp() { # fichiers -> DEST/journaux/
	{
		printf 'mkdir -p -f %s\n' "$(lq "$DEST_PATH/journaux")"
		for _f in "$@"; do printf 'put -O %s %s\n' "$(lq "$DEST_PATH/journaux")" "$(lq "$_f")"; done
	} | lftp_run
}

list_lftp() {
	{
		printf 'set cmd:fail-exit no\n'
		for _d in incremental history full archives journaux; do
			printf 'echo @@%s\ncls -1 %s\n' "$_d" "$(lq "$DEST_PATH/$_d/")"
		done
	} | lftp_run
	awk '/^@@/ { d = substr($0, 3); next }
		d != "" { n = $0; sub(/\/$/, "", n); sub(/.*\//, "", n); if (n != "") print d "/" n }' "$WORK_DIR/out"
}

rm_lftp() {
	for _v in "$@"; do
		printf 'rm -r -f %s\n' "$(lq "$DEST_PATH/$_v")"
	done | lftp_run
}

