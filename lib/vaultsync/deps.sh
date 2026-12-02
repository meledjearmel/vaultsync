# shellcheck shell=sh
# vaultsync : dépendances et gestionnaire de paquets
# Chargé par bin/vaultsync ; ne pas exécuter directement.

# --- deps (SPEC §4, §16.1) -------------------------------------------------------
# Commandes requises selon les jobs configurés (toutes s'il n'y a pas de
# configuration), avec python3 pour la page web.
deps_needed() {
	printf '%s\n' tar gzip awk crontab python3
	if [ ! -r "$CONFIG_FILE" ]; then
		printf '%s\n' rsync ssh gpg lftp smbclient
		return 0
	fi
	for _j in $(config_jobs); do
		job_load "$_j"
		case $J_protocol in
		ssh) printf '%s\n' rsync ssh ;;
		sftp) printf '%s\n' lftp ssh ;;
		ftp | ftps) printf '%s\n' lftp ;;
		smb)
			if [ -n "$J_smb_mount" ]; then printf '%s\n' rsync mount.cifs; else printf '%s\n' smbclient; fi
			;;
		esac
		is_true "$J_gpg" && printf '%s\n' gpg
	done
	for _d in $(config_dests); do
		dest_load "$_d"
		case $J_protocol in
		ssh) printf '%s\n' rsync ssh ;;
		sftp) printf '%s\n' lftp ssh ;;
		ftp | ftps) printf '%s\n' lftp ;;
		smb)
			if [ -n "$J_smb_mount" ]; then printf '%s\n' rsync mount.cifs; else printf '%s\n' smbclient; fi
			;;
		esac
		[ "$D_encrypt" = gpg ] && printf '%s\n' gpg
	done
	return 0
}

has_cmd() {
	# VAULTSYNC_DEPS_HIDE : commandes à considérer absentes (tests)
	case " ${VAULTSYNC_DEPS_HIDE:-} " in *" $1 "*) return 1 ;; esac
	command -v "$1" >/dev/null 2>&1 && return 0
	[ "$1" = mount.cifs ] && { [ -x /sbin/mount.cifs ] || [ -x /usr/sbin/mount.cifs ]; }
}

pkg_manager() {
	for _pm in apt-get dnf yum apk pacman zypper; do
		command -v "$_pm" >/dev/null 2>&1 && { printf '%s\n' "$_pm"; return 0; }
	done
	return 1
}

pkg_name() { # commande gestionnaire -> paquet
	case $1 in
	rsync | lftp | tar | gzip) printf '%s' "$1" ;;
	awk) printf 'gawk' ;;
	mount.cifs) printf 'cifs-utils' ;;
	ssh)
		case $2 in
		apt-get | apk) printf 'openssh-client' ;;
		pacman) printf 'openssh' ;;
		*) printf 'openssh-clients' ;;
		esac
		;;
	crontab) if [ "$2" = apt-get ]; then printf 'cron'; else printf 'cronie'; fi ;;
	gpg)
		case $2 in
		dnf | yum) printf 'gnupg2' ;;
		zypper) printf 'gpg2' ;;
		*) printf 'gnupg' ;;
		esac
		;;
	smbclient) case $2 in apt-get | pacman) printf 'smbclient' ;; *) printf 'samba-client' ;; esac ;;
	python3) if [ "$2" = pacman ]; then printf 'python'; else printf 'python3'; fi ;;
	*) printf '%s' "$1" ;;
	esac
}

cmd_deps() {
	_check_only=0
	case ${1:-} in
	--check) _check_only=1 ;;
	'') ;;
	*) die "$E_USAGE" "usage : $PROG deps [--check]" ;;
	esac
	_pm=$(pkg_manager) || _pm=''
	_missing=''
	_pkgs=''
	printf '%-12s %-8s %s\n' COMMANDE ETAT PAQUET
	for _c in $(deps_needed | awk '!seen[$0]++'); do
		_pk=$(pkg_name "$_c" "${_pm:-apt-get}")
		if has_cmd "$_c"; then
			printf '%-12s %-8s %s\n' "$_c" ok "$_pk"
		else
			printf '%-12s %-8s %s\n' "$_c" absent "$_pk"
			_missing="$_missing $_c"
			case " $_pkgs " in *" $_pk "*) ;; *) _pkgs="$_pkgs $_pk" ;; esac
		fi
	done
	if [ -z "$_missing" ]; then
		printf 'toutes les dépendances sont présentes\n'
		return 0
	fi
	[ "$_check_only" -eq 1 ] && exit "$E_DEPS"
	[ -n "$_pm" ] || die "$E_DEPS" "aucun gestionnaire de paquets reconnu (apt, dnf, yum, apk, pacman, zypper) : installez$_pkgs à la main"
	case $_pm in
	apt-get) _ic="apt-get update && apt-get install -y$_pkgs" ;;
	dnf | yum) _ic="$_pm install -y$_pkgs" ;;
	apk) _ic="apk add$_pkgs" ;;
	pacman) _ic="pacman -S --needed --noconfirm$_pkgs" ;;
	zypper) _ic="zypper --non-interactive install$_pkgs" ;;
	esac
	if [ "$(id -u)" -eq 0 ]; then
		_run=''
	elif command -v sudo >/dev/null 2>&1; then
		_run='sudo '
	else
		die "$E_DEPS" "droits root nécessaires : lancez en root « $_ic »"
	fi
	printf 'commande : %ssh -c %s\n' "$_run" "$(squote "$_ic")"
	confirm "Installer les paquets manquants ($_pkgs ) ?" || { printf 'rien installé\n'; exit "$E_DEPS"; }
	if [ -n "$_run" ]; then sudo sh -c "$_ic"; else sh -c "$_ic"; fi || die "$E_DEPS" "installation en échec"
	log INFO "deps : installé$_pkgs"
	_still=''
	for _c in $_missing; do has_cmd "$_c" || _still="$_still $_c"; done
	[ -z "$_still" ] || die "$E_DEPS" "toujours absent après installation :$_still"
	printf 'dépendances installées\n'
}

