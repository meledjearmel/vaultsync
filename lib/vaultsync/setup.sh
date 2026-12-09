# shellcheck shell=sh
# vaultsync : assistant interactif et clé SSH
# Chargé par bin/vaultsync ; ne pas exécuter directement.

# --- setup : assistant interactif (SPEC §16.2-3) ---------------------------------
# Les questions vont sur stderr, les réponses sont lues sur stdin (un terminal,
# ou un flux pour l'automatisation). Réponse vide = valeur proposée entre [].

ask() { # variable question défaut validateur
	while :; do
		if [ -n "$3" ]; then printf '%s [%s] : ' "$2" "$3" >&2; else printf '%s : ' "$2" >&2; fi
		IFS= read -r _a || die "$E_USAGE" "setup interrompu (fin de l'entrée)"
		[ -n "$_a" ] || _a=$3
		if "$4" "$_a"; then
			eval "$1=\$_a"
			return 0
		fi
	done
}

ask_yn() { # question défaut(o|n) -> 0 si oui
	while :; do
		if [ "$2" = o ]; then printf '%s [O/n] : ' "$1" >&2; else printf '%s [o/N] : ' "$1" >&2; fi
		IFS= read -r _a || die "$E_USAGE" "setup interrompu (fin de l'entrée)"
		[ -n "$_a" ] || _a=$2
		case $_a in
		o | O | oui | y | Y | yes) return 0 ;;
		n | N | non | no) return 1 ;;
		esac
		printf '  répondez o ou n\n' >&2
	done
}

ask_secret() { # variable question (saisie masquée sur un terminal)
	printf '%s : ' "$2" >&2
	if [ -t 0 ]; then
		trap 'stty echo 2>/dev/null' EXIT
		stty -echo 2>/dev/null
	fi
	IFS= read -r _a || { stty echo 2>/dev/null; die "$E_USAGE" "setup interrompu"; }
	if [ -t 0 ]; then
		stty echo 2>/dev/null
		trap - EXIT
		printf '\n' >&2
	fi
	eval "$1=\$_a"
}

bad() { printf '  %s\n' "$*" >&2; return 1; }
v_any() { return 0; }
v_name() { valid_name "$1" || bad "nom invalide : lettres, chiffres, _ et - (64 max), « global » réservé"; }
v_proto() { case $1 in ssh | sftp | ftp | ftps | smb) ;; *) bad "choix : ssh, sftp, ftp, ftps, smb" ;; esac; }
v_host() { case $1 in '' | -* | *[!A-Za-z0-9._:-]*) bad "hôte invalide" ;; esac; }
v_user() {
	case $1 in
	*\\*) bad "utilisateur sans le domaine (il est demandé ensuite)"; return 1 ;;
	esac
	user_ok "$1" || bad "utilisateur invalide"
}
v_port() {
	[ -z "$1" ] && return 0
	{ is_uint "$1" && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; } || bad "port entre 1 et 65535 (vide = port par défaut)"
}
v_abs() { case $1 in /*) ;; *) bad "chemin absolu attendu" ;; esac; }
v_abs_opt() { case $1 in '' | /*) ;; *) bad "chemin absolu attendu (ou vide)" ;; esac; }
v_source() {
	v_abs "$1" || return 1
	[ -r "$1" ] || printf '  attention : %s est absent ou illisible pour le moment\n' "$1" >&2
	return 0
}
v_dest() {
	case $1 in
	'' | / | . | .. | -* | ../* | */../* | */.. | */) bad "destination refusée (vide, racine, .. ou / final)" ;;
	esac
}
v_mode() { mode_spec_valid "$1" || bad "ex. incremental, full, archive, incremental@mon-sat,archive@sun"; }
v_uint() { is_uint "$1" || bad "nombre entier attendu"; }
v_smbkind() { case $1 in 1 | 2 | 3) ;; *) bad "choix : 1, 2 ou 3" ;; esac; }

# SMB : montage automatique, partage déjà monté (fstab) ou smbclient
ask_smb() { # nom du job ou de la destination (point de montage par défaut)
	printf '  Accès au partage :\n' >&2
	printf '    1) vaultsync le monte pendant la sauvegarde (incrémental possible, root requis)\n' >&2
	printf '    2) déjà monté sur ce serveur (fstab)\n' >&2
	printf '    3) sans montage, avec smbclient (archive ou full seulement)\n' >&2
	_sk=1
	if smb_manual; then _sk=2; elif [ -z "$J_smb_mount" ] && [ -n "$J_smb_share" ]; then _sk=3; fi
	ask _sk "Choix" "$_sk" v_smbkind
	case $_sk in
	1)
		ask J_smb_share "Nom du partage" "$J_smb_share" v_share
		smb_manual && J_smb_mount=''
		J_smb_mount=${J_smb_mount:-/mnt/vaultsync/$1}
		;;
	2)
		ask J_smb_mount "Point de montage" "$J_smb_mount" v_abs
		J_smb_share=''; J_host=''; J_user=''; J_port=''; J_secrets_file=''
		;;
	3)
		J_smb_mount=''
		ask J_smb_share "Nom du partage" "$J_smb_share" v_share
		;;
	esac
}
v_share() { share_ok "$1" || bad "nom du partage seul, sans serveur ni dossier (ex. backup pour //nas/backup)"; }
v_sched_kind() { case $1 in hourly | daily | weekly | monthly | cron | aucune) ;; *) bad "choix : hourly, daily, weekly, monthly, cron, aucune" ;; esac; }
v_hhmm() { hhmm_ok "$1" || bad "heure HH:MM attendue"; }
v_minute() { { is_uint "$1" && [ "$1" -le 59 ]; } || bad "minute entre 0 et 59"; }
v_day() { day_num "$1" >/dev/null || bad "jour : mon tue wed thu fri sat sun"; }
v_dom() { { is_uint "$1" && [ "$1" -ge 1 ] && [ "$1" -le 28 ]; } || bad "jour du mois entre 1 et 28"; }
v_cron() { schedule_to_cron "cron $1" >/dev/null || bad "5 champs cron attendus, ex. */15 * * * *"; }
v_gpg() { [ -n "$1" ] || bad "destinataire gpg (identifiant ou e-mail de la clé publique)"; }
v_targets() {
	[ "$1" = aucune ] && return 0
	_vt=$(targets_of "$1" 2>&1) || { bad "$(printf '%s' "$_vt" | head -n 1)"; return 1; }
	[ -n "$_vt" ] || { bad "au moins une destination (ou « aucune »)"; return 1; }
	for _vn in $(printf '%s\n' "$_vt" | cut -f1); do
		dest_exists "$_vn" || { bad "destination inconnue : $_vn (créez-la avec '$PROG dest add $_vn')"; return 1; }
	done
	_vm=$(targets_modes_bad "$1" '')
	[ -z "$_vm" ] || { bad "$_vm"; return 1; }
}

# Premier mode impossible des destinations (message), vide si tout convient.
# MODE : mode du job, pour les destinations qui n'en précisent pas.
targets_modes_bad() ( # destinations mode
	targets_of "$1" 2>/dev/null | while IFS='	' read -r _mn _mp _mm; do
		_mm=,${_mm:-$2}
		dest_load "$_mn"
		case $_mm in
		*,incremental*)
			if [ "$J_protocol" = smb ] && [ -z "$J_smb_mount" ]; then
				printf '%s\n' "$_mn (SMB sans montage) : incremental impossible, choisissez archive ou full"
				break
			fi
			;;
		esac
		case $_mm in
		*,incremental* | *,full*)
			if [ "$D_encrypt" = gpg ]; then
				printf '%s\n' "$_mn (chiffrée) : seul le mode archive est possible"
				break
			fi
			;;
		esac
	done
)

setup_schedule() {
	# job existant sans planification : « aucune » proposé ; nouveau job : daily
	if [ -n "$J_schedule" ]; then _cur=$J_schedule
	elif [ "${SETUP_NEW:-1}" -eq 1 ]; then _cur='daily 02:00'
	else _cur=aucune; fi
	_kind=${_cur%% *}
	_min=''; _hm=''; _d=''; _c=''
	# valeurs actuelles proposées si la fréquence ne change pas
	set -f
	# shellcheck disable=SC2086
	set -- $_cur
	set +f
	_a2=${2:-}; _a3=${3:-}
	_cx=${_cur#cron }
	ask _kind "Fréquence (hourly, daily, weekly, monthly, cron, aucune)" "$_kind" v_sched_kind
	case $_kind in
	aucune) J_schedule='' ;;
	hourly)
		ask _min "Minute de chaque heure" "$(dflt hourly "$_a2" 0)" v_minute
		J_schedule="hourly $_min"
		;;
	daily)
		ask _hm "Heure (HH:MM)" "$(dflt daily "$_a2" 02:00)" v_hhmm
		J_schedule="daily $_hm"
		;;
	weekly)
		ask _d "Jour (mon..sun)" "$(dflt weekly "$_a2" sun)" v_day
		ask _hm "Heure (HH:MM)" "$(dflt weekly "$_a3" 03:00)" v_hhmm
		J_schedule="weekly $_d $_hm"
		;;
	monthly)
		ask _d "Jour du mois (1-28)" "$(dflt monthly "$_a2" 1)" v_dom
		ask _hm "Heure (HH:MM)" "$(dflt monthly "$_a3" 04:00)" v_hhmm
		J_schedule="monthly $_d $_hm"
		;;
	cron)
		ask _c "Expression cron (5 champs)" "$(dflt cron "$_cx" '0 2 * * *')" v_cron
		J_schedule="cron $_c"
		;;
	esac
}

setup_secret() { # demande le mot de passe et écrit secrets_file (chmod 600)
	_sf=${J_secrets_file:-$(dirname -- "$CONFIG_FILE")/$J_name.secret}
	if [ -f "$_sf" ]; then
		ask_secret _pw "Mot de passe (vide = conserver celui de $_sf)"
	else
		_pw=''
		while [ -z "$_pw" ]; do ask_secret _pw "Mot de passe de $J_user"; done
	fi
	_dom=''
	[ "$J_protocol" = smb ] && ask _dom "Domaine SMB (vide si aucun)" '' v_any
	if [ -n "$_pw" ]; then
		mkdir -p "$(dirname -- "$_sf")"
		(
			umask 077
			printf 'password=%s\n' "$_pw" >"$_sf"
			[ -n "$_dom" ] && printf 'domain=%s\n' "$_dom" >>"$_sf"
		)
		chmod 600 "$_sf"
		printf '  secret enregistré dans %s (chmod 600)\n' "$_sf" >&2
	fi
	J_secrets_file=$_sf
}

# Test de connexion ; sur échec d'authentification SSH, propose la clé
setup_connection_test() {
	ensure_dirs
	CUR_JOB=$J_name
	RUN_LOG=$LOG_DIR/jobs/$J_name/$(date '+%Y%m%d-%H%M%S')-$$.setup.log
	mkdir -p "$LOG_DIR/jobs/$J_name"
	backend_setup
	WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/vaultsync.XXXXXX") || return 1
	trap cleanup EXIT
	if [ -n "$J_secrets_file" ] && [ -r "$J_secrets_file" ]; then
		SECRET_PASSWORD=$(secret_get password)
	fi
	[ "$ENGINE" = smb ] && smb_auth_write
	printf 'Test de connexion...\n' >&2
	for _dep in $(engine_deps); do
		command -v "$_dep" >/dev/null 2>&1 && continue
		printf '  %s n'"'"'est pas installé : lancez « %s deps »\n' "$_dep" "$PROG" >&2
		ERR_CODE=$E_DEPS
		return 1
	done
	if "check_$ENGINE" 2>/dev/null; then
		printf '  connexion réussie\n' >&2
		return 0
	fi
	printf '  connexion en échec (détail : %s)\n' "$RUN_LOG" >&2
	sed -n 's/.*\[ERROR\] \[[^]]*\] /  /p' "$RUN_LOG" | tail -n 1 >&2
	[ "$ENGINE" = smb ] && smb_hint "$WORK_DIR/err" >&2
	case $J_protocol in
	ssh | sftp)
		if [ "$ERR_CODE" -eq "$E_AUTH" ] && [ "${VAULTSYNC_NONINTERACTIVE:-0}" != 1 ] && ask_yn "Authentification refusée : générer et déployer une clé SSH ?" o; then
			keygen_deploy && return 0
		fi
		;;
	esac
	return 1
}

cmd_setup() {
	[ $# -le 1 ] || die "$E_USAGE" "usage : $PROG setup [job]"
	if [ -f "$CONFIG_FILE" ]; then
		config_perm_check
		config_syntax_check || die "$E_CONFIG" "corrigez d'abord la configuration : $CONFIG_FILE"
	fi
	printf '== %s setup : configuration %s ==\n' "$PROG" "$CONFIG_FILE" >&2
	_n=${1:-}
	[ -n "$_n" ] && { v_name "$_n" || exit "$E_USAGE"; }
	[ -n "$_n" ] || ask _n "Nom du job" '' v_name
	if [ -f "$CONFIG_FILE" ] && job_load "$_n"; then
		printf '  le job %s existe : ses valeurs sont proposées par défaut\n' "$_n" >&2
		SETUP_NEW=0
	else
		job_load "$_n" 2>/dev/null
		J_name=$_n
		SETUP_NEW=1
	fi

	_dl=$(config_dests | tr '\n' ' ')
	if [ -n "$_dl" ]; then
		printf '  destinations enregistrées : %s\n' "$_dl" >&2
		ask _dsp "Destinations (ex. nas:/serveurs/web, offsite:/web:archive ; aucune = connexion propre au job)" "${J_destinations:-aucune}" v_targets
		if [ "$_dsp" = aucune ]; then J_destinations=''; else J_destinations=$_dsp; fi
	fi
	if [ -n "$J_destinations" ]; then
		for _ck in $CONN_KEYS; do eval "J_$_ck=''"; done
		J_tls_verify=yes
	else
		ask J_protocol "Protocole (ssh, sftp, ftp, ftps, smb)" "${J_protocol:-ssh}" v_proto
		if [ "$J_protocol" = smb ]; then
			ask_smb "$J_name"
		else
			J_smb_mount=''; J_smb_share=''
		fi
		if ! smb_manual; then
			ask J_host "Serveur de destination" "$J_host" v_host
			ask J_user "Utilisateur distant" "${J_user:-vaultsync}" v_user
			ask J_port "Port (vide = défaut)" "$J_port" v_port
		fi
		case $J_protocol in
		ssh | sftp)
			ask J_ssh_key "Clé SSH privée (vide = clés par défaut de ssh)" "$J_ssh_key" v_abs_opt
			J_secrets_file=''
			;;
		ftp | ftps | smb)
			smb_manual || setup_secret
			J_ssh_key=''
			;;
		esac
		if [ "$J_protocol" = ftps ]; then
			if ask_yn "Vérifier le certificat TLS du serveur ?" "$(yesno "$J_tls_verify")"; then J_tls_verify=yes; else J_tls_verify=no; fi
		fi
	fi

	ask J_source "Source à sauvegarder (chemin absolu)" "$J_source" v_source
	if [ -z "$J_destinations" ]; then
		ask J_destination "Dossier de destination sur le serveur" "${J_destination:-backups/$J_name}" v_dest
	fi
	_dm=$J_mode
	if [ "$J_protocol" = smb ] && [ -z "$J_smb_mount" ]; then
		printf '  smbclient : modes full et archive uniquement\n' >&2
		case $_dm in *incremental*) _dm=archive ;; esac
	fi
	if [ -n "$J_destinations" ] && [ -n "$(targets_modes_bad "$J_destinations" "$_dm")" ]; then
		_dm=archive
	fi
	while :; do
		ask J_mode "Mode (incremental, full, archive ; combinable : incremental@mon-sat,archive@sun)" "$_dm" v_mode
		if [ "$J_protocol" = smb ] && [ -z "$J_smb_mount" ]; then
			case $J_mode in *incremental*) bad "incremental impossible avec smbclient"; continue ;; esac
		fi
		if [ -n "$J_destinations" ]; then
			_vm=$(targets_modes_bad "$J_destinations" "$J_mode")
			[ -z "$_vm" ] || { bad "$_vm"; continue; }
		fi
		break
	done
	setup_schedule
	ask J_retention_days "Rétention en jours (0 = aucune suppression)" "${J_retention_days:-14}" v_uint
	if ask_yn "Supprimer sur la destination les fichiers supprimés à la source (miroir) ?" "$(yesno "$J_delete")"; then J_delete=yes; else J_delete=no; fi
	ask J_exclude "Exclusions (motifs séparés par des virgules, vide = aucune)" "$J_exclude" v_any
	if ask_yn "Chiffrer les archives avec gpg ?" "$(yesno "$J_gpg")"; then
		J_gpg=yes
		ask J_gpg_recipient "Destinataire gpg" "$J_gpg_recipient" v_gpg
	else
		J_gpg=no; J_gpg_recipient=''
	fi
	ask J_retries "Nombre de réessais en cas d'échec réseau" "$J_retries" v_uint
	ask J_retry_delay "Délai entre réessais (secondes)" "$J_retry_delay" v_uint
	if ask_yn "Doubler le délai à chaque réessai ?" "$(yesno "$J_retry_backoff")"; then J_retry_backoff=yes; else J_retry_backoff=no; fi
	ask J_job_timeout "Durée maximale du job en secondes (0 = illimitée)" "$J_job_timeout" v_uint
	ask J_on_success "Commande à lancer en cas de succès (vide = aucune)" "$J_on_success" v_any
	ask J_on_failure "Commande à lancer en cas d'échec (vide = aucune)" "$J_on_failure" v_any
	J_enabled=${J_enabled:-yes}

	_blk=$(mktemp) || die "$E_GENERIC" "mktemp impossible"
	job_block >"$_blk"
	printf '\n--- job à enregistrer ---\n' >&2
	cat "$_blk" >&2
	printf -- '-------------------------\n' >&2
	if ! ask_yn "Enregistrer dans $CONFIG_FILE ?" o; then
		rm -f "$_blk"
		printf 'configuration inchangée\n' >&2
		exit "$E_GENERIC"
	fi
	if ! config_put_job "$_blk"; then
		rm -f "$_blk"
		die "$E_CONFIG" "job refusé par la validation : configuration inchangée"
	fi
	rm -f "$_blk"
	printf 'job %s enregistré\n' "$J_name" >&2
	log INFO "setup : job $J_name enregistré"

	global_load
	if ask_yn "Tester la connexion maintenant ?" o; then
		if [ -n "$J_destinations" ]; then
			_tok=0
			for _td in $(targets_of "$J_destinations" | cut -f1 | awk '!seen[$0]++'); do
				printf '[destination %s]\n' "$_td" >&2
				( dest_connection_test "$_td" ) || _tok=1
			done
			if [ "$_tok" -eq 0 ]; then
				printf '\nÉtapes suivantes : %s dry-run %s, puis %s install %s\n' "$PROG" "$J_name" "$PROG" "$J_name" >&2
			else
				printf '\nConnexion à corriger (%s dest test <nom>), puis : %s dry-run %s\n' "$PROG" "$PROG" "$J_name" >&2
				exit "$E_PRECHECK"
			fi
		elif setup_connection_test; then
			printf '\nÉtapes suivantes : %s dry-run %s, puis %s run %s, puis %s install %s\n' \
				"$PROG" "$J_name" "$PROG" "$J_name" "$PROG" "$J_name" >&2
		else
			printf '\nConnexion à corriger, puis : %s dry-run %s\n' "$PROG" "$J_name" >&2
			exit "$E_PRECHECK"
		fi
	fi
}

# --- Clé SSH (SPEC §4, §16.3) ------------------------------------------------------
# Génère une clé ed25519 sans phrase de passe (utilisable par cron), la
# déploie avec ssh-copy-id (mot de passe distant demandé une seule fois) et
# l'enregistre dans le job (ssh_key).
key_ensure() { # fichier : clé réutilisée ou générée
	if [ -f "$1" ]; then
		printf 'clé existante réutilisée : %s\n' "$1" >&2
		return 0
	fi
	mkdir -p "$(dirname -- "$1")"
	ssh-keygen -q -t ed25519 -N '' -C "vaultsync@$(uname -n)" -f "$1" ||
		{ warn "ssh-keygen en échec"; return "$E_GENERIC"; }
	printf 'clé générée : %s\n' "$1" >&2
}

keygen_deploy() { # job chargé dans J_*
	_key=${J_ssh_key:-$HOME/.ssh/vaultsync_ed25519}
	key_ensure "$_key" || return
	printf 'déploiement sur %s@%s (le mot de passe distant peut être demandé)...\n' "$J_user" "$J_host" >&2
	set -- -i "$_key.pub"
	[ -n "$J_port" ] && set -- "$@" -p "$J_port"
	_pin=$(ssh_pin_opts)
	# shellcheck disable=SC2086 # options -o séparées volontairement
	[ -n "$_pin" ] && set -- "$@" $_pin
	if command -v "${VAULTSYNC_SSH_COPY_ID:-ssh-copy-id}" >/dev/null 2>&1; then
		"${VAULTSYNC_SSH_COPY_ID:-ssh-copy-id}" "$@" "$J_user@$J_host" || { warn "déploiement de la clé en échec"; return "$E_AUTH"; }
	else
		_p=''
		[ -n "$J_port" ] && _p="-p $J_port"
		# shellcheck disable=SC2086
		${VAULTSYNC_SSH:-ssh} $_p $_pin "$J_user@$J_host" \
			'umask 077; mkdir -p ~/.ssh && cat >>~/.ssh/authorized_keys' <"$_key.pub" ||
			{ warn "déploiement de la clé en échec"; return "$E_AUTH"; }
	fi
	if [ "$J_ssh_key" != "$_key" ]; then
		config_set_key "${KEY_SECTION:-$J_name}" ssh_key "$_key" || { warn "impossible d'enregistrer ssh_key"; return "$E_CONFIG"; }
		J_ssh_key=$_key
		printf 'ssh_key=%s enregistré dans le job %s\n' "$_key" "$J_name" >&2
	fi
	backend_setup
	if "check_$ENGINE" 2>/dev/null; then
		printf 'connexion par clé réussie\n' >&2
		log INFO "clé SSH déployée et vérifiée ($_key)"
		return 0
	fi
	warn "la connexion par clé échoue encore (voir $RUN_LOG)"
	return "$E_AUTH"
}

cmd_keygen() {
	[ $# -eq 1 ] || die "$E_USAGE" "usage : $PROG keygen <job>"
	config_require_valid
	job_load "$1" || die "$E_NOJOB" "job inconnu : $1"
	[ -z "$J_destinations" ] || die "$E_USAGE" "le job $1 utilise des destinations : $PROG dest keygen <destination>"
	case $J_protocol in ssh | sftp) ;; *) die "$E_USAGE" "keygen concerne les jobs ssh et sftp" ;; esac
	command -v ssh-keygen >/dev/null 2>&1 || die "$E_DEPS" "ssh-keygen introuvable (voir '$PROG deps')"
	ensure_dirs
	CUR_JOB=$1
	mkdir -p "$LOG_DIR/jobs/$1"
	RUN_LOG=$LOG_DIR/jobs/$1/$(date '+%Y%m%d-%H%M%S')-$$.keygen.log
	WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/vaultsync.XXXXXX") || die "$E_GENERIC" "mktemp impossible"
	trap cleanup EXIT
	keygen_deploy || exit $?
}

