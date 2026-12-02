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
			DEST_PATH=${J_smb_mount%/}/$J_destination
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
	smb) if [ -n "$J_smb_mount" ]; then printf '%s\n' "$RSYNC"; else printf '%s\n' smbclient; fi ;;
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

engine_fail() { # code contexte -> journalise et retourne le code vaultsync
	classify_err "$1" "$WORK_DIR/err"
	log ERROR "$2 (code $1)$(grep -v '^[[:space:]]*$' "$WORK_DIR/err" | tail -n 1 | sed 's/^/ : /')"
	return "$ERR_CODE"
}
remote_fail() { engine_fail "$@"; }

