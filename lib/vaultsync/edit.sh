# shellcheck shell=sh
# vaultsync : création et modification sans question (utilisées par la page web)
# Chargé par bin/vaultsync ; ne pas exécuter directement.
#
# Les valeurs arrivent sur l'entrée standard, une ligne cle=valeur par champ ;
# les clés absentes gardent leur valeur. Ne sont jamais modifiables par ici :
# les hooks (commandes exécutées), les chemins de clés SSH et les montages.

EDIT_JOB_KEYS='destinations source mode schedule retention_days full_every_days delete exclude gpg gpg_recipient retries retry_delay retry_backoff job_timeout min_free_mb db_type db_names db_host db_port db_user db_password'
EDIT_DEST_KEYS='protocol host user port smb_share smb_automount tls_verify host_key encrypt gpg_recipient password domain'
EDIT_GLOBAL_KEYS='max_parallel queue_timeout log_retention_days web_bind notify_url notify_email notify_on summary_time catchup bwlimit quiet_hours verify'

edit_read() { # clés_autorisées -> variables E_cle ; E_KEYS = clés reçues
	E_KEYS=''
	while IFS= read -r _el || [ -n "$_el" ]; do
		[ -n "$_el" ] || continue
		_ek=${_el%%=*}
		case $_ek in '' | *[!a-z_]*) die "$E_USAGE" "ligne invalide (attendu cle=valeur)" ;; esac
		case " $1 " in
		*" $_ek "*) ;;
		*) die "$E_USAGE" "champ non modifiable : $_ek" ;;
		esac
		eval "E_$_ek=\${_el#*=}"
		E_KEYS="$E_KEYS $_ek"
	done
}

edit_config_ready() {
	[ -f "$CONFIG_FILE" ] || return 0
	config_perm_check
	config_syntax_check || die "$E_CONFIG" "corrigez d'abord la configuration : $CONFIG_FILE"
}

# Met à jour la ligne cron d'un job déjà planifié (ou la retire)
cron_refresh() { # job [drop]
	cron_active "$1" || return 0
	SELF=$(self_path)
	CONFIG_ABS=$(abs_path "$CONFIG_FILE")
	_cr=$(mktemp) || return 1
	crontab_read | cron_unmarked "$1" >"$_cr"
	if [ "${2:-}" != drop ] && job_load "$1" && [ -n "$J_schedule" ]; then
		cron_line >>"$_cr" || { rm -f "$_cr"; return 1; }
	fi
	crontab_write "$_cr"
	_crc=$?
	rm -f "$_cr"
	return "$_crc"
}

# Dossier du nouveau job : le dernier élément est remplacé s'il porte le nom
# du job copié (backups/web -> backups/web2), sinon le nom est ajouté
# (backups/site -> backups/site-web2) : deux jobs n'écrivent jamais au même endroit
job_copy_path() { # chemin ancien nouveau
	case $1 in
	"$2") printf '%s' "$3" ;;
	*/"$2") printf '%s%s' "${1%"$2"}" "$3" ;;
	*) printf '%s-%s' "$1" "$3" ;;
	esac
}

# job copy SOURCE NOUVEAU : mêmes réglages, autre dossier, créé désactivé
job_copy() {
	{ [ $# -eq 2 ] && valid_name "$1" && valid_name "$2"; } ||
		die "$E_USAGE" "usage : $PROG job copy <job> <nouveau_job> (nom : lettres, chiffres, _ et -)"
	edit_config_ready
	job_load "$2" 2>/dev/null && die "$E_CONFIG" "le job $2 existe déjà"
	job_load "$1" 2>/dev/null || die "$E_NOJOB" "job inconnu : $1"
	J_name=$2
	J_enabled=no
	if [ -n "$J_destinations" ]; then
		_nd=''
		_tl=$(targets_of "$J_destinations") || die "$E_CONFIG" "destinations illisibles dans le job $1"
		while IFS='	' read -r _tn _tp _tm; do
			[ -n "$_tn" ] || continue
			_tm=$(printf '%s' "$_tm" | tr ',' '+')
			_nd="$_nd${_nd:+,}$_tn:$(job_copy_path "$_tp" "$1" "$2")${_tm:+:$_tm}"
		done <<EOF
$_tl
EOF
		J_destinations=$_nd
	else
		J_destination=$(job_copy_path "$J_destination" "$1" "$2")
	fi
	# les exports de bases vont dans la source : un dossier propre au nouveau job
	[ -n "$J_db_type" ] && J_source=$(job_copy_path "$J_source" "$1" "$2")
	_osf=$J_db_secrets_file _nsf=''
	if [ -n "$_osf" ]; then
		[ -r "$_osf" ] || die "$E_CONFIG" "fichier de secrets de la base illisible : $_osf"
		_nsf=$(secrets_default "db-$2")
		J_db_secrets_file=$_nsf
	fi
	_blk=$(mktemp) || die "$E_GENERIC" "mktemp impossible"
	job_block >"$_blk"
	config_put_job "$_blk" || { rm -f "$_blk"; die "$E_CONFIG" "copie refusée : configuration inchangée"; }
	rm -f "$_blk"
	if [ -n "$_nsf" ]; then
		mkdir -p "$(dirname -- "$_nsf")"
		(umask 077 && cp -- "$_osf" "$_nsf")
		chmod 600 "$_nsf"
	fi
	log INFO "job $2 créé par copie de $1 (désactivé)"
	printf 'job %s créé à partir de %s, désactivé.\n' "$2" "$1"
	if [ -n "$J_destinations" ]; then
		printf '  destinations : %s\n' "$J_destinations"
	else
		printf '  dossier      : %s\n' "$J_destination"
	fi
	printf '  source       : %s\n' "$J_source"
	printf 'Vérifiez la source et le dossier, puis : %s enable %s\n' "$PROG" "$2"
}

cmd_job() {
	_sub=${1:-}
	[ $# -gt 0 ] && shift
	if [ "$_sub" = copy ]; then job_copy "$@"; return; fi
	_create=0
	if [ "${1:-}" = --new ]; then _create=1; shift; fi
	{ [ $# -eq 1 ] && valid_name "$1"; } || die "$E_USAGE" "usage : $PROG job put [--new] <job> | job rm <job> (nom : lettres, chiffres, _ et -)"
	edit_config_ready
	case $_sub in
	put)
		if job_load "$1" 2>/dev/null; then
			[ "$_create" -eq 0 ] || die "$E_CONFIG" "le job $1 existe déjà"
		else
			[ "$_create" -eq 1 ] || die "$E_NOJOB" "job inconnu : $1"
		fi
		E_db_password=''
		edit_read "$EDIT_JOB_KEYS"
		for _ek in $E_KEYS; do
			[ "$_ek" = db_password ] || eval "J_$_ek=\$E_$_ek"
		done
		# sauvegarde de bases sans dossier choisi : dossier d'exports propre au job
		[ -n "$J_db_type" ] && [ -z "$J_source" ] && J_source=$STATE_DIR/db-exports/$1
		_dsf=''
		if [ -z "$J_db_type" ] || [ -z "$J_db_user" ]; then
			J_db_secrets_file=''
		elif [ -n "$E_db_password" ]; then
			_dsf=$(secrets_default "db-$1")
			J_db_secrets_file=$_dsf
		fi
		if [ -z "$J_destinations$J_protocol" ]; then
			die "$E_CONFIG" "choisissez au moins une destination"
		fi
		_blk=$(mktemp) || die "$E_GENERIC" "mktemp impossible"
		job_block >"$_blk"
		config_put_job "$_blk" || { rm -f "$_blk"; die "$E_CONFIG" "job refusé : configuration inchangée"; }
		if [ -n "$_dsf" ]; then
			mkdir -p "$(dirname -- "$_dsf")"
			(umask 077 && printf 'password=%s\n' "$E_db_password" >"$_dsf")
			chmod 600 "$_dsf"
		fi
		rm -f "$_blk"
		cron_refresh "$1" || warn "ligne cron non mise à jour : relancez '$PROG install $1'"
		log INFO "job $1 enregistré"
		;;
	rm)
		job_load "$1" 2>/dev/null || die "$E_NOJOB" "job inconnu : $1"
		lock_holder "$LOCK_DIR/job.$1" >/dev/null && die "$E_LOCKED" "le job $1 est en cours : attendez sa fin"
		confirm "Supprimer le job $1 (les sauvegardes déjà envoyées sont conservées) ?" || exit "$E_GENERIC"
		cron_refresh "$1" drop || die "$E_GENERIC" "écriture du crontab impossible : job conservé"
		config_remove_section "$1" || die "$E_GENERIC" "écriture de la configuration impossible"
		rm -f "$STATUS_DIR/$1"
		log INFO "job $1 supprimé"
		;;
	*) die "$E_USAGE" "usage : $PROG job put|rm <job>" ;;
	esac
}

cmd_dest_put() { # [--new] nom
	_create=0
	if [ "${1:-}" = --new ]; then _create=1; shift; fi
	{ [ $# -eq 1 ] && valid_name "$1"; } || die "$E_USAGE" "nom de destination invalide (lettres, chiffres, _ et -)"
	edit_config_ready
	job_load '' 2>/dev/null
	if dest_load "$1"; then
		[ "$_create" -eq 0 ] || die "$E_CONFIG" "la destination $1 existe déjà"
	else
		[ "$_create" -eq 1 ] || die "$E_NOJOB" "destination inconnue : $1"
	fi
	smb_manual && die "$E_CONFIG" "partage monté : modifiez-le avec '$PROG dest add $1'"
	_before="$J_protocol $J_host $J_port $J_user $J_tls_verify"
	E_password=''; E_domain=''; E_smb_automount=''
	edit_read "$EDIT_DEST_KEYS"
	for _ek in $E_KEYS; do
		case $_ek in
		password | domain | smb_automount) ;;
		host_key | encrypt | gpg_recipient) eval "D_$_ek=\$E_$_ek" ;;
		*) eval "J_$_ek=\$E_$_ek" ;;
		esac
	done
	_sf=''
	case $J_protocol in
	ssh | sftp)
		J_secrets_file=''; J_smb_share=''; J_smb_mount=''
		J_ssh_key=${J_ssh_key:-$HOME/.ssh/vaultsync_ed25519}
		key_ensure "$J_ssh_key" || exit "$E_GENERIC"
		;;
	ftps | smb)
		J_ssh_key=''; D_host_key=''
		[ "$J_protocol" = smb ] || J_smb_share=''
		# montage automatique : point de montage fixe, jamais choisi depuis la page web
		if [ "$J_protocol" != smb ]; then
			J_smb_mount=''
		elif [ -n "$E_smb_automount" ]; then
			J_smb_mount=''
			is_true "$E_smb_automount" && J_smb_mount=/mnt/vaultsync/$1
		fi
		_sf=${J_secrets_file:-$(secrets_default "$1")}
		J_secrets_file=$_sf
		if [ -z "$E_password" ]; then
			[ -f "$_sf" ] || die "$E_CONFIG" "mot de passe manquant"
			# sinon le mot de passe enregistré partirait vers un autre serveur
			[ "$_before" = "$J_protocol $J_host $J_port $J_user $J_tls_verify" ] ||
				die "$E_CONFIG" "connexion modifiée : saisissez à nouveau le mot de passe"
		else
			mkdir -p "$(dirname -- "$_sf")"
			rm -f "$_sf.old"
			[ -f "$_sf" ] && mv -f "$_sf" "$_sf.old"
			{
				printf 'password=%s\n' "$E_password"
				[ -n "$E_domain" ] && printf 'domain=%s\n' "$E_domain"
			} >"$_sf"
			chmod 600 "$_sf"
		fi
		;;
	*) die "$E_CONFIG" "protocole attendu : ssh, sftp, ftps ou smb" ;;
	esac
	_blk=$(mktemp) || die "$E_GENERIC" "mktemp impossible"
	dest_block >"$_blk"
	if ! config_put_section "dest:$1" "$_blk" "dest_validate $1"; then
		rm -f "$_blk"
		if [ -n "$E_password" ] && [ -n "$_sf" ]; then
			rm -f "$_sf"
			[ -f "$_sf.old" ] && mv -f "$_sf.old" "$_sf"
		fi
		die "$E_CONFIG" "destination refusée : configuration inchangée"
	fi
	rm -f "$_blk"
	[ -n "$_sf" ] && rm -f "$_sf.old"
	log INFO "destination $1 enregistrée"
}

cmd_global() {
	edit_config_ready
	global_load
	case ${1:-} in
	show)
		for _ek in $EDIT_GLOBAL_KEYS; do eval "printf '%s=%s\\n' $_ek \"\$G_$_ek\""; done
		;;
	put)
		edit_read "$EDIT_GLOBAL_KEYS"
		_blk=$(mktemp) || die "$E_GENERIC" "mktemp impossible"
		{
			printf '[global]\n'
			[ -f "$CONFIG_FILE" ] && config_dump global | awk -F= -v k="$E_KEYS " 'index(k, " " $1 " ") == 0'
			for _ek in $E_KEYS; do eval "printf '%s=%s\\n' $_ek \"\$E_$_ek\""; done
		} >"$_blk"
		config_put_section global "$_blk" global_put_check ||
			{ rm -f "$_blk"; die "$E_CONFIG" "réglages refusés : configuration inchangée"; }
		rm -f "$_blk"
		log INFO "réglages enregistrés"
		global_load
		cron_extras_refresh || warn "écriture du crontab impossible (résumé, rattrapage)"
		;;
	*) die "$E_USAGE" "usage : $PROG global show|put" ;;
	esac
}

# Réglages généraux valides, et sans effet de bord sur les jobs (ex. heures
# calmes qui couvriraient l'horaire d'un job)
global_put_check() {
	global_load && global_validate || return 1
	for _gj in $(config_jobs); do
		job_load "$_gj"
		job_validate || return 1
	done
	return 0
}
