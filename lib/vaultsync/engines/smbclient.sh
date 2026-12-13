# shellcheck shell=sh
# vaultsync : moteur smbclient
# Chargé par bin/vaultsync ; ne pas exécuter directement.

# --- Moteur smbclient ---------------------------------------------------------------------
# Les erreurs smbclient (NT_STATUS_*) ne changent pas toujours le code de
# retour : elles sont recherchées dans la sortie. NAME_COLLISION (mkdir
# d'un dossier existant) est ignorée.
smb_run() { # commandes smbclient séparées par ;
	set -- "//$J_host/$J_smb_share" -A "$WORK_DIR/smbauth" -c "$1"
	[ -n "$J_port" ] && set -- "$@" -p "$J_port"
	smbclient "$@" >"$WORK_DIR/out" 2>"$WORK_DIR/err" </dev/null
	_sr=$?
	cat "$WORK_DIR/out" >>"$RUN_LOG"
	sed 's/^/[smbclient] /' "$WORK_DIR/err" >>"$RUN_LOG"
	grep -h 'NT_STATUS_' "$WORK_DIR/out" >>"$WORK_DIR/err"
	if [ "$_sr" -eq 0 ] && grep -v 'NT_STATUS_OBJECT_NAME_COLLISION' "$WORK_DIR/err" | grep -q 'NT_STATUS_'; then
		_sr=1
	fi
	return "$_sr"
}

smb_mkdirs() { # chemin -> « mkdir "a"; mkdir "a/b"; ... »
	printf '%s\n' "$1" | awk -F/ '{
		p = ""
		for (i = 1; i <= NF; i++) {
			if ($i == "" || $i == ".") continue
			p = (p == "" ? $i : p "/" $i)
			printf "mkdir \"%s\"; ", p
		}
	}'
}

smb_auth_write() {
	{
		printf 'username=%s\npassword=%s\n' "$J_user" "$SECRET_PASSWORD"
		_dom=$(secret_get domain)
		[ -n "$_dom" ] && printf 'domain=%s\n' "$_dom"
	} >"$WORK_DIR/smbauth"
	chmod 600 "$WORK_DIR/smbauth"
}

# Explication des erreurs de connexion les plus courantes
smb_hint() { # fichier_erreurs
	case $(cat "$1") in
	*LOGON_FAILURE*) _hi="utilisateur, mot de passe ou domaine incorrect" ;;
	*BAD_NETWORK_NAME*) _hi="ce partage n'existe pas ; pour voir la liste : smbclient -L //$J_host -U $J_user" ;;
	*ACCESS_DENIED*) _hi="ce compte n'a pas accès au partage $J_smb_share" ;;
	*NT_STATUS_ACCOUNT_*) _hi="compte désactivé, verrouillé ou soumis à une restriction sur le serveur" ;;
	*CONNECTION_REFUSED* | *IO_TIMEOUT* | *UNREACHABLE*) _hi="serveur injoignable : vérifiez l'adresse et le port 445 (pare-feu)" ;;
	*NOT_FOUND* | *UNSUCCESSFUL*) _hi="nom de serveur introuvable : essayez son adresse IP" ;;
	*CONNECTION_DISCONNECTED* | *CONNECTION_RESET* | *NOT_SUPPORTED*) _hi="le serveur ne propose peut-être que SMB1 : activez SMB2 ou SMB3 dans ses réglages" ;;
	*) return 0 ;;
	esac
	printf '  → %s\n' "$_hi"
}

check_smb() {
	smb_run 'du' >/dev/null || engine_fail $? "partage injoignable (//$J_host/$J_smb_share)"
}

free_kb_smb() {
	smb_run 'du' || return 1
	awk '/blocks of size/ { s = $5; sub(/\.$/, "", s); print int($6 * s / 1024) }' "$WORK_DIR/out" | tail -n 1
}

mode_incremental_smb() {
	log ERROR "mode incremental impossible avec smbclient : utilisez smb_mount (partage monté)"
	return "$E_CONFIG"
}

mode_full_smb() {
	_p=$DEST_PATH/full/$RUN_STAMP
	if [ "$DRY_RUN" -eq 1 ]; then
		_n=$(find "$J_source" -type f 2>/dev/null | wc -l | tr -d ' ')
		_kb=$(du -sk -- "$J_source" 2>/dev/null | cut -f1)
		printf 'full : copierait %s fichier(s) (%s Ko) vers //%s/%s/%s\n' "$_n" "${_kb:-?}" "$J_host" "$J_smb_share" "$_p"
		return 0
	fi
	[ -s "$WORK_DIR/excludes" ] && log WARN "exclude n'est pas pris en charge par smbclient : ignoré"
	if [ -d "$J_source" ]; then
		_c="$(smb_mkdirs "$_p.partial")prompt off; recurse on; lcd \"$J_source\"; cd \"$_p.partial\"; mput *"
	else
		_c="$(smb_mkdirs "$_p.partial")put \"$J_source\" \"$_p.partial/$(basename -- "$J_source")\""
	fi
	smb_run "$_c" || { engine_fail $? "copie complète SMB en échec"; return; }
	step "fichiers transférés : $(grep -c '^putting file' "$WORK_DIR/out")"
	smb_run "rename \"$_p.partial\" \"$_p\"" || { engine_fail $? "finalisation de la copie complète impossible"; return; }
	step "copie complète : //$J_host/$J_smb_share/$_p"
}

archive_upload_smb() {
	_a=$DEST_PATH/archives
	_c="$(smb_mkdirs "$_a")put \"$ARCH_FILE\" \"$_a/$ARCH_NAME\""
	[ -n "$ARCH_SHA" ] && _c="$_c; put \"$ARCH_SHA\" \"$_a/$ARCH_NAME.sha256\""
	smb_run "$_c" || { engine_fail $? "envoi de l'archive en échec"; return; }
	smb_run "ls \"$_a/$ARCH_NAME\"" || { engine_fail $? "archive introuvable après envoi"; return; }
	ARCH_RSIZE=$(awk -v n="$ARCH_NAME" '$1 == n { print $3 }' "$WORK_DIR/out")
	archive_size_check
}

journal_upload_smb() { # fichiers -> DEST/journaux/
	_c=$(smb_mkdirs "$DEST_PATH/journaux")
	for _f in "$@"; do _c="$_c put \"$_f\" \"$DEST_PATH/journaux/${_f##*/}\";"; done
	smb_run "$_c"
}

list_smb() {
	for _d in incremental history full archives journaux; do
		smb_run "ls \"$DEST_PATH/$_d/*\"" >/dev/null 2>&1 || continue
		awk -v d="$_d" '$1 != "." && $1 != ".." && NF >= 3 && $2 ~ /^[A-Z]+$/ { print d "/" $1 }' "$WORK_DIR/out"
	done
	return 0
}

rm_smb() {
	_c=''
	for _v in "$@"; do
		case $_v in
		archives/* | journaux/*) _c="$_c del \"$DEST_PATH/$_v\";" ;;
		*) _c="$_c deltree \"$DEST_PATH/$_v\";" ;;
		esac
	done
	smb_run "$_c"
}

