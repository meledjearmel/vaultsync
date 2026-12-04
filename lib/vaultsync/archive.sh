# shellcheck shell=sh
# vaultsync : archives tar.gz (communes aux moteurs)
# Chargé par bin/vaultsync ; ne pas exécuter directement.

# --- Archive (commune aux moteurs) -------------------------------------------------
archive_size_check() {
	if [ "$ARCH_RSIZE" != "$ARCH_SIZE" ]; then
		log ERROR "taille distante (${ARCH_RSIZE:-?}) différente de la taille locale ($ARCH_SIZE)"
		TRANSIENT=1
		return "$E_TRANSFER"
	fi
	log INFO "intégrité vérifiée (taille)"
}

mode_archive() {
	ARCH_NAME=$J_name-$RUN_STAMP.tar.gz
	is_true "$J_gpg" && ARCH_NAME=$ARCH_NAME.gpg
	if [ "$DRY_RUN" -eq 1 ]; then
		_kb=$(du -sk -- "$J_source" 2>/dev/null | cut -f1)
		printf 'archive : créerait %s/archives/%s (source : %s Ko avant compression)\n' \
			"$DEST_PATH" "$ARCH_NAME" "${_kb:-?}"
		log INFO "dry-run archive : $ARCH_NAME (${_kb:-?} Ko avant compression)"
		return 0
	fi
	_tgz=$WORK_DIR/$J_name-$RUN_STAMP.tar.gz
	_parent=$(dirname -- "$J_source")
	_base=$(basename -- "$J_source")
	tar -C "$_parent" -X "$WORK_DIR/excludes" -czf "$_tgz" -- "$_base" 2>"$WORK_DIR/err"
	_trc=$?
	if [ "$_trc" -eq 1 ] && tar --version 2>/dev/null | grep -q 'GNU tar'; then
		# GNU tar, code 1 : des fichiers ont changé pendant la lecture (serveur actif)
		sed 's/^/[tar] /' "$WORK_DIR/err" >>"$RUN_LOG"
		log WARN "des fichiers ont changé pendant la création de l'archive (voir le log)"
		_trc=0
	fi
	if [ "$_trc" -ne 0 ]; then
		sed 's/^/[tar] /' "$WORK_DIR/err" >>"$RUN_LOG"
		log ERROR "création de l'archive impossible$(tail -n 1 "$WORK_DIR/err" | sed 's/^/ : /')"
		TRANSIENT=0
		return "$E_TRANSFER"
	fi
	if is_true "$J_gpg"; then
		if ! gpg --batch --yes --trust-model always -r "$J_gpg_recipient" \
			-o "$_tgz.gpg" -e "$_tgz" 2>"$WORK_DIR/err"; then
			sed 's/^/[gpg] /' "$WORK_DIR/err" >>"$RUN_LOG"
			log ERROR "chiffrement gpg impossible (destinataire $J_gpg_recipient)"
			TRANSIENT=0
			return "$E_PRECHECK"
		fi
		rm -f "$_tgz"
	fi
	ARCH_FILE=$WORK_DIR/$ARCH_NAME
	ARCH_SIZE=$(wc -c <"$ARCH_FILE" | tr -d ' ')
	log INFO "archive créée : $ARCH_NAME ($ARCH_SIZE octets)"
	if command -v sha256sum >/dev/null 2>&1; then
		(cd "$WORK_DIR" && sha256sum -- "$ARCH_NAME" >"$ARCH_NAME.sha256")
	elif command -v shasum >/dev/null 2>&1; then
		(cd "$WORK_DIR" && shasum -a 256 -- "$ARCH_NAME" >"$ARCH_NAME.sha256")
	fi
	ARCH_SHA=''
	[ -s "$ARCH_FILE.sha256" ] && ARCH_SHA=$ARCH_FILE.sha256
	"archive_upload_$ENGINE"
}

