# shellcheck shell=sh
# vaultsync : outils communs aux moteurs de transfert
# Chargé par bin/vaultsync ; ne pas exécuter directement.

# --- Moteurs de transfert (SPEC §4) ---------------------------------------------
# ENGINE=rsync : ssh (rsync sur ssh) et smb monté (smb_mount : destination locale)
# ENGINE=lftp  : sftp, ftp, ftps (FTPS explicite, AUTH TLS)
# ENGINE=smb   : smbclient (modes full et archive uniquement)
# Chaque moteur fournit : check_<e>, mode_incremental_<e>, mode_full_<e>,
# archive_upload_<e>, list_<e> (pour la rétention) et rm_<e>.

backend_setup() {
	RSYNC=${VAULTSYNC_RSYNC:-rsync}
	LOCAL_DEST=0
	SECRET_PASSWORD=''
	SSH_E="${VAULTSYNC_SSH:-ssh} -o BatchMode=yes -o ConnectTimeout=${VAULTSYNC_NET_TIMEOUT:-20}"
	[ -n "$J_port" ] && SSH_E="$SSH_E -p $J_port"
	[ -n "$J_ssh_key" ] && SSH_E="$SSH_E -i $J_ssh_key"
	SSH_PIN=$(ssh_pin_opts)
	[ -n "$SSH_PIN" ] && SSH_E="$SSH_E $SSH_PIN"
	REMOTE="$J_user@$J_host"
	DEST_PATH=$J_destination
	case $J_protocol in
	ssh) ENGINE=rsync; RDEST="$REMOTE:$DEST_PATH" ;;
	smb)
		if [ -n "$J_smb_mount" ]; then
			ENGINE=rsync; LOCAL_DEST=1
			SMB_MNT=$J_smb_mount
			# montage automatique : point de montage propre au processus, pour
			# qu'un job ne démonte jamais le partage sous les pieds d'un autre
			smb_auto && SMB_MNT=${J_smb_mount%/}/$$-$(printf '%s' "$J_host/$J_smb_share" | cksum | cut -d ' ' -f 1)
			DEST_PATH=${SMB_MNT%/}/$J_destination
			RDEST=$DEST_PATH
		else
			ENGINE=smb
		fi
		;;
	sftp | ftp | ftps) ENGINE=lftp ;;
	esac
	QD=$(squote "$DEST_PATH")
}

engine_deps() { # commandes nécessaires au job chargé
	printf '%s\n' tar gzip awk
	case $J_protocol in
	ssh) printf '%s\n' "$RSYNC" "${VAULTSYNC_SSH:-ssh}" ;;
	sftp) printf '%s\n' lftp ssh ;;
	ftp | ftps) printf '%s\n' lftp ;;
	smb) if [ -n "$J_smb_mount" ]; then printf '%s\n' "$RSYNC"; else printf '%s\n' smbclient; fi
		smb_auto && printf '%s\n' mount umount
		;;
	esac
	is_true "$J_gpg" && printf '%s\n' gpg
	return 0
}

secret_get() { # clé -> valeur lue dans secrets_file (jamais journalisée)
	awk -v k="$1" '{ sub(/\r$/, "") } index($0, k "=") == 1 { v = substr($0, length(k) + 2) } END { if (v != "") print v }' "$J_secrets_file"
}

is_mounted() {
	[ "${VAULTSYNC_SKIP_MOUNTCHECK:-0}" = 1 ] && return 0
	if command -v mountpoint >/dev/null 2>&1; then
		mountpoint -q -- "$1"
	else
		awk -v m="${1%/}" '$2 == m { f = 1 } END { exit !f }' /proc/mounts 2>/dev/null
	fi
}

# --- Montage automatique du partage SMB ------------------------------------------
# smb_mount + host + smb_share : vaultsync monte //host/share (mount.cifs, root)
# le temps de la commande, puis le démonte. Le partage se comporte alors comme
# un disque local : rsync, donc incrémental possible.
smb_auto() { [ "$J_protocol" = smb ] && [ -n "$J_smb_mount" ] && [ -n "$J_host" ] && [ -n "$J_smb_share" ]; }

# partage monté par l'administrateur (fstab) : smb_mount seul
smb_manual() { [ "$J_protocol" = smb ] && [ -n "$J_smb_mount" ] && [ -z "$J_host$J_smb_share" ]; }

automount_list() { printf '%s/vaultsync-automount.%s' "${TMPDIR:-/tmp}" "$$"; }

# Points laissés par un processus disparu (kill -9, coupure) : démontés
smb_mount_stale() {
	for _sd in "${J_smb_mount%/}"/*-*; do
		[ -d "$_sd" ] || continue
		_sp=${_sd##*/}; _sp=${_sp%%-*}
		case $_sp in '' | *[!0-9]*) continue ;; esac
		[ "$_sp" = "$$" ] && continue
		kill -0 "$_sp" 2>/dev/null && continue
		is_mounted "$_sd" && umount -l -- "$_sd" 2>/dev/null
		rmdir -- "$_sd" 2>/dev/null
	done
	return 0
}

smb_automount() {
	is_mounted "$SMB_MNT" && return 0
	# VAULTSYNC_MOUNT_NOROOT=1 : réservé aux tests (faux mount)
	if [ "$(id -u)" -ne 0 ] && [ "${VAULTSYNC_MOUNT_NOROOT:-0}" != 1 ]; then
		log ERROR "montage de //$J_host/$J_smb_share impossible : vaultsync doit tourner en root (sudo)"
		TRANSIENT=0
		return "$E_PRECHECK"
	fi
	smb_mount_stale
	mkdir -p -- "$SMB_MNT" && chmod 700 "$SMB_MNT" || {
		log ERROR "point de montage impossible à créer : $SMB_MNT"; return "$E_PRECHECK"
	}
	_cred=$WORK_DIR/smbmount.cred
	(
		umask 077
		printf 'username=%s\npassword=%s\n' "$J_user" "$SECRET_PASSWORD"
		_dom=$(secret_get domain)
		[ -n "$_dom" ] && printf 'domain=%s\n' "$_dom"
	) >"$_cred"
	_mo="credentials=$_cred,iocharset=utf8,file_mode=0600,dir_mode=0700"
	[ -n "$J_port" ] && _mo="$_mo,port=$J_port"
	_mx=$(secret_get mount_options)
	case $_mx in *[!A-Za-z0-9=.,_-]*) log WARN "mount_options ignoré (caractères refusés)"; _mx='' ;; esac
	[ -n "$_mx" ] && _mo="$_mo,$_mx"
	mount -t cifs -o "$_mo" "//$J_host/$J_smb_share" "$SMB_MNT" >"$WORK_DIR/err" 2>&1
	_mr=$?
	rm -f "$_cred"
	if [ "$_mr" -ne 0 ]; then
		sed 's/^/[mount] /' "$WORK_DIR/err" >>"$RUN_LOG"
		rmdir -- "$SMB_MNT" 2>/dev/null
		grep -qiE 'permission denied|error\(13\)' "$WORK_DIR/err" && printf 'Authentication failed\n' >>"$WORK_DIR/err"
		engine_fail "$_mr" "montage de //$J_host/$J_smb_share en échec"
		return
	fi
	printf '%s\n' "$SMB_MNT" >>"$(automount_list)"
	step "partage //$J_host/$J_smb_share monté sur $SMB_MNT"
	return 0
}

smb_unmount_all() { # appelé par cleanup
	_al=$(automount_list)
	[ -f "$_al" ] || return 0
	while IFS= read -r _mp; do
		[ -n "$_mp" ] || continue
		umount -- "$_mp" 2>/dev/null || umount -l -- "$_mp" 2>/dev/null
		rmdir -- "$_mp" 2>/dev/null
	done <"$_al"
	rm -f "$_al"
}

# Classe une erreur : ERR_CODE (code vaultsync) et TRANSIENT (1 = réessayable)
classify_err() { # code fichier_erreurs
	TRANSIENT=0
	if grep -qE 'Permission denied \((publickey|password|keyboard|gssapi|hostbased)|Permission denied, please|Host key verification failed|Authentication failed|Too many authentication failures|Login incorrect|Login failed|NT_STATUS_LOGON_FAILURE|NT_STATUS_ACCESS_DENIED|NT_STATUS_ACCOUNT_' "$2" 2>/dev/null; then
		ERR_CODE=$E_AUTH
	elif grep -qE 'No space left on device|Disk quota exceeded|NT_STATUS_DISK_FULL|^55[2] |^452 ' "$2" 2>/dev/null; then
		ERR_CODE=$E_DISK
	elif grep -qiE 'connection (timed out|refused|reset|closed|lost)|network is unreachable|no route to host|could not resolve hostname|temporary failure|broken pipe|timed out|timeout|max-retries exceeded|not connected|NT_STATUS_(IO_TIMEOUT|CONNECTION_REFUSED|CONNECTION_RESET|HOST_UNREACHABLE|NETWORK_UNREACHABLE)' "$2" 2>/dev/null; then
		ERR_CODE=$E_TRANSFER; TRANSIENT=1
	else
		ERR_CODE=$E_TRANSFER
		case $1 in 255 | 10 | 12 | 30 | 35) TRANSIENT=1 ;; esac
	fi
}

is_excluded() { # chemin relatif -> 0 s'il correspond à un motif de $WORK_DIR/excludes
	_xb=${1##*/}
	while IFS= read -r _xp; do
		[ -n "$_xp" ] || continue
		# shellcheck disable=SC2254 # motif d'exclusion voulu
		case $_xb in $_xp) return 0 ;; esac
		# shellcheck disable=SC2254
		case $1 in $_xp | ${_xp%/}/* | */${_xp%/}/*) return 0 ;; esac
	done <"$WORK_DIR/excludes"
	return 1
}

# État de la source : « chemin<TAB>taille<TAB>date », trié, exclusions appliquées
src_manifest() {
	if [ -d "$J_source" ]; then
		(cd "$J_source" && find . -type f -printf '%P\t%s\t%T@\n') || return
	elif [ -f "$J_source" ]; then
		find "$J_source" -maxdepth 0 -printf '%f\t%s\t%T@\n'
	else
		return 1
	fi | awk -F'\t' 'NF == 3' | if [ -s "$WORK_DIR/excludes" ]; then
		while IFS='	' read -r _mp _ms _mt; do
			is_excluded "$_mp" || printf '%s\t%s\t%s\n' "$_mp" "$_ms" "$_mt"
		done
	else
		cat
	fi | LC_ALL=C sort
}

engine_fail() { # code contexte -> journalise et retourne le code vaultsync
	classify_err "$1" "$WORK_DIR/err"
	log ERROR "$2 (code $1)$(grep -v '^[[:space:]]*$' "$WORK_DIR/err" | tail -n 1 | sed 's/^/ : /')"
	return "$ERR_CODE"
}
remote_fail() { engine_fail "$@"; }

