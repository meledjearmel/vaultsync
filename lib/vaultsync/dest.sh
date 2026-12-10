# shellcheck shell=sh
# vaultsync : destinations nommées ([dest:NOM]) et association aux jobs
# Chargé par bin/vaultsync ; ne pas exécuter directement.
#
# Une destination décrit une connexion (protocole, serveur, compte, secrets,
# clé d'hôte). Un job l'utilise avec son propre dossier :
#   destinations=nas:/serveurs/web, offsite:/web:archive@sun
# forme NOM[:CHEMIN[:MODE]] ; dans MODE, « + » sépare les parties
# (incremental@mon-sat+archive@sun) car « , » sépare les destinations ; entre
# deux jours, « + » garde son sens habituel (full@mon+thu+archive@sun).
#
# Sécurité :
# - aucun secret dans la configuration : fichier secrets/NOM (dossier 700,
#   fichier 600, appartenant à l'utilisateur), refusé sinon ;
# - ssh et sftp : clé d'hôte épinglée (host_key) obligatoire, vérifiée à
#   chaque connexion (StrictHostKeyChecking=yes) ;
# - ftp en clair refusé sauf allow_insecure=yes ;
# - encrypt=gpg : la destination ne reçoit que des archives chiffrées.

DEST_KEYS='protocol host user port ssh_key secrets_file smb_share smb_mount
tls_verify host_key allow_insecure encrypt gpg_recipient'

# Clés de connexion d'un job : interdites quand le job a des destinations
CONN_KEYS='protocol host user port destination ssh_key secrets_file smb_share smb_mount'

config_dests() {
	[ -f "$CONFIG_FILE" ] || return 0
	awk '
	{ sub(/\r$/, "") }
	/^[ \t]*\[dest:[A-Za-z0-9_-]+\][ \t]*$/ {
		s = $0; sub(/^[ \t]*\[dest:/, "", s); sub(/\][ \t]*$/, "", s); print s
	}' "$CONFIG_FILE"
}

dest_exists() { config_dests | grep -qx -- "$1"; }

secrets_default() { printf '%s/secrets/%s' "$(dirname -- "$CONFIG_FILE")" "$1"; }

# Charge la destination dans les champs de connexion J_* et dans D_*
dest_load() { # nom
	D_name=$1; D_host_key=''; D_allow_insecure=no; D_encrypt=no; D_gpg_recipient=''
	J_protocol=''; J_host=''; J_user=''; J_port=''; J_ssh_key=''; J_secrets_file=''
	J_smb_share=''; J_smb_mount=''; J_tls_verify=yes
	dest_exists "$1" || return 1
	while IFS= read -r _l; do
		[ -n "$_l" ] || continue
		_k=${_l%%=*}; _v=${_l#*=}
		case $_k in
		protocol) J_protocol=$_v ;;
		host) J_host=$_v ;;
		user) J_user=$_v ;;
		port) J_port=$_v ;;
		ssh_key) J_ssh_key=$_v ;;
		secrets_file) J_secrets_file=$_v ;;
		smb_share) J_smb_share=$_v ;;
		smb_mount) J_smb_mount=$_v ;;
		tls_verify) J_tls_verify=$_v ;;
		host_key) D_host_key=$_v ;;
		allow_insecure) D_allow_insecure=$_v ;;
		encrypt) D_encrypt=$_v ;;
		gpg_recipient) D_gpg_recipient=$_v ;;
		esac
	done <<EOF
$(config_dump "dest:$1")
EOF
	# secrets/NOM est utilisé s'il existe et qu'aucun fichier n'est indiqué
	if [ -z "$J_secrets_file" ] && [ -f "$(secrets_default "$1")" ]; then
		J_secrets_file=$(secrets_default "$1")
	fi
	return 0
}

# targets_of SPEC : une ligne « nom<TAB>chemin<TAB>mode » par destination ;
# chemin vide = nom du job, mode vide = mode du job. Code 1 si syntaxe invalide.
targets_of() {
	# dossier vide : fichiers/JOB ou bases/JOB (TARGETS_RAW=1 : laissé vide)
	printf '%s\n' "$1" | awk -v job="$J_name" -v kind="$(job_kind)" -v raw="${TARGETS_RAW:-0}" '
	BEGIN { RS = ","; bad = 0 }
	{
		gsub(/^[ \t\n]+|[ \t\n]+$/, "")
		if ($0 == "") next
		n = split($0, f, ":")
		if (n > 3) { print "destination invalide (trop de « : ») : " $0 > "/dev/stderr"; bad = 1; next }
		name = f[1]; path = (n >= 2 ? f[2] : ""); mode = (n >= 3 ? f[3] : "")
		if (name !~ /^[A-Za-z0-9_-]+$/) { print "nom de destination invalide : " name > "/dev/stderr"; bad = 1; next }
		if (path == "" && raw != 1) path = kind "/" job
		# « + » devant un mode sépare deux parties ; ailleurs il sépare des jours
		gsub(/\+incremental/, ",incremental", mode); gsub(/\+archive/, ",archive", mode); gsub(/\+full/, ",full", mode)
		printf "%s\t%s\t%s\n", name, path, mode
	}
	END { exit bad }'
}

# Prépare J_* pour une destination d'un job (le job est rechargé)
target_apply() { # job nom chemin mode
	job_load "$1"
	_tdests=$J_destinations
	dest_load "$2" || return 1
	J_destinations=$_tdests
	J_destination=$3
	[ -n "$4" ] && J_mode=$4
	if [ "$D_encrypt" = gpg ]; then
		J_gpg=yes
		[ -n "$D_gpg_recipient" ] && J_gpg_recipient=$D_gpg_recipient
	fi
	return 0
}

# --- Validation ----------------------------------------------------------------
# Nom de partage SMB : espaces et accents admis, ni chemin ni guillemet
share_ok() { case $1 in '' | -* | ' '* | *' ' | */* | *\\* | *'"'* | *';'* | *'	'*) return 1 ;; esac; }

# Compte distant ; les espaces ne sont admis qu'en SMB (comptes Windows)
user_ok() {
	_uo=$1
	[ "$J_protocol" = smb ] && _uo=$(printf '%s' "$1" | tr -d ' ')
	case $_uo in '' | -* | *[!A-Za-z0-9._@-]*) return 1 ;; esac
}

# Champs de connexion (J_*) : communs aux jobs classiques et aux destinations
conn_validate() {
	case $J_protocol in
	ssh | sftp | smb | ftp | ftps) ;;
	'') verr "protocol manquant (ssh, sftp, smb, ftp, ftps)" ;;
	*) verr "protocol inconnu : $J_protocol" ;;
	esac
	# smb monté (smb_mount seul) : ni hôte ni utilisateur, la destination est
	# locale ; smb_mount + host + smb_share : montage automatique par vaultsync
	if [ "$J_protocol" != smb ] || [ -z "$J_smb_mount" ] || [ -n "$J_host$J_smb_share" ]; then
		case $J_host in
		'') verr "host manquant" ;;
		-* | *[!A-Za-z0-9._:-]*) verr "host invalide : $J_host" ;;
		esac
		if [ -z "$J_user" ]; then
			verr "user manquant"
		elif ! user_ok "$J_user"; then
			verr "user invalide : $J_user"
		fi
	fi
	case $J_protocol in
	ftp | ftps)
		[ -n "$J_secrets_file" ] || verr "$J_protocol exige un fichier de secrets (password=...)"
		;;
	smb)
		if [ -n "$J_smb_mount" ]; then
			case $J_smb_mount in
			/ | /proc* | /sys* | /dev* | /etc* | /boot* | /usr* | /bin* | /sbin* | /lib*) verr "smb_mount refusé : $J_smb_mount" ;;
			/*) ;;
			*) verr "smb_mount doit être un chemin absolu" ;;
			esac
			if [ -n "$J_host$J_smb_share" ]; then
				share_ok "$J_smb_share" || verr "smb_share invalide (nom du partage seul, sans serveur ni dossier) : $J_smb_share"
				[ -n "$J_secrets_file" ] || verr "montage automatique : fichier de secrets requis (password=..., domain=...)"
			fi
		else
			if [ -z "$J_smb_share" ]; then
				verr "smb exige smb_share (nom du partage) ou smb_mount (partage monté)"
			elif ! share_ok "$J_smb_share"; then
				verr "smb_share invalide (nom du partage seul, sans serveur ni dossier) : $J_smb_share"
			fi
			[ -n "$J_secrets_file" ] || verr "smb (smbclient) exige un fichier de secrets (password=..., domain=...)"
		fi
		;;
	esac
	is_bool "$J_tls_verify" || verr "tls_verify doit valoir yes ou no"
	if [ -n "$J_port" ]; then
		{ is_uint "$J_port" && [ "$J_port" -ge 1 ] && [ "$J_port" -le 65535 ]; } || verr "port invalide : $J_port"
	fi
	case $J_ssh_key in *[[:space:]]*) verr "ssh_key ne doit pas contenir d'espace" ;; esac
	for _p in "$J_ssh_key" "$J_secrets_file"; do
		case $_p in '' | /*) ;; *) verr "chemin non absolu : $_p" ;; esac
	done
}

# Dossier et mode sur une connexion déjà chargée dans J_*
path_mode_validate() {
	case $J_destination in
	'') verr "destination manquante" ;;
	/ | . | .. | -* | ../* | */../* | */.. | */) verr "destination refusée (racine, .., ou / final) : $J_destination" ;;
	esac
	mode_spec_valid "$J_mode" || verr "mode invalide : $J_mode (ex. incremental@mon-sat,archive@sun)"
	if [ "$J_protocol" = smb ] && [ -z "$J_smb_mount" ]; then
		case ",$J_mode" in
		*,incremental*) verr "mode incremental impossible avec smbclient : utilisez smb_mount" ;;
		esac
		case "$J_source$J_destination" in
		*'"'* | *';'*) verr "guillemet ou ; interdits dans source et destination avec smbclient" ;;
		esac
	fi
}

dest_validate() { # nom
	CUR_JOB=dest:$1
	VALID_ERRS=0
	dest_load "$1"
	conn_validate
	case $J_protocol in
	ssh | sftp)
		[ -n "$D_host_key" ] || verr "host_key manquante : lancez '$PROG dest add $1' pour vérifier et épingler la clé du serveur"
		case $D_host_key in '' | ssh-* | ecdsa-* | sk-*) ;; *) verr "host_key invalide (attendu : type clé, ex. ssh-ed25519 AAAA...)" ;; esac
		;;
	ftp)
		is_true "$D_allow_insecure" || verr "ftp transmet le mot de passe en clair : utilisez ftps ou sftp, ou allow_insecure=yes"
		;;
	esac
	is_bool "$D_allow_insecure" || verr "allow_insecure doit valoir yes ou no"
	case $D_encrypt in
	no) ;;
	gpg) [ -n "$D_gpg_recipient" ] || verr "encrypt=gpg exige gpg_recipient" ;;
	*) verr "encrypt doit valoir no ou gpg" ;;
	esac
	CUR_JOB=''
	[ "$VALID_ERRS" -eq 0 ]
}

# Destinations d'un job (job chargé) ; restaure J_* à la fin
targets_validate() {
	_tvjob=$J_name
	for _ck in $CONN_KEYS; do
		eval "_cv=\${J_$_ck}"
		[ -n "$_cv" ] && verr "$_ck ne s'utilise pas avec destinations= (il appartient à la destination)"
	done
	if ! _tl=$(targets_of "$J_destinations" 2>&1); then
		verr "destinations invalide : $(printf '%s' "$_tl" | tr '\n' ' ')"
		return
	fi
	[ -n "$_tl" ] || { verr "destinations vide"; return; }
	_seen=' '
	while IFS='	' read -r _tn _tp _tm <&3; do
		if ! dest_exists "$_tn"; then
			verr "destination inconnue : $_tn (voir '$PROG dest list')"
			continue
		fi
		case $_tp in *,* | *:*) verr "chemin invalide pour $_tn : $_tp" ;; esac
		case $_seen in *" $_tn:$_tp "*) verr "destination en double : $_tn:$_tp" ;; esac
		_seen="$_seen$_tn:$_tp "
		target_apply "$_tvjob" "$_tn" "$_tp" "$_tm"
		CUR_JOB="$_tvjob -> $_tn"
		path_mode_validate
		if [ "$D_encrypt" = gpg ]; then
			case ",$J_mode" in
			*,incremental* | *,full*) verr "destination chiffrée : seul le mode archive est possible (ajoutez :archive)" ;;
			esac
		fi
		CUR_JOB=$_tvjob
	done 3<<EOF
$_tl
EOF
	job_load "$_tvjob"
}

# Deux jobs ne doivent pas écrire dans le même dossier d'une destination, ni
# l'un dans l'autre : la rétention de l'un supprimerait les fichiers de l'autre.
# Avec un nom de job, seuls les chevauchements qui le concernent comptent.
targets_overlap_check() { # [job]
	_all=''
	for _j in $(config_jobs); do
		job_load "$_j"
		if [ -n "$J_destinations" ]; then
			_tl=$(targets_of "$J_destinations" 2>/dev/null) || continue
		else
			_tl="-	$J_destination"
		fi
		while IFS='	' read -r _tn _tp _tm <&3; do
			[ -n "$_tn" ] || continue
			if [ "$_tn" != - ]; then dest_load "$_tn" || continue; fi
			# le serveur réel compte, pas le nom donné à la destination
			_all="$_all$_j	$J_user@$J_host${J_port:+:$J_port}$J_smb_mount${J_smb_share:+/$J_smb_share}	$_tp
"
		done 3<<EOF
$_tl
EOF
	done
	printf '%s' "$_all" | awk -F '	' -v only="${1:-}" '
	NF { j[NR] = $1; d[NR] = $2; p[NR] = $3; gsub("//+", "/", p[NR]); sub("^[.]/", "", p[NR]); n = NR }
	END {
		bad = 0
		for (a = 1; a <= n; a++) for (b = a + 1; b <= n; b++) {
			if (d[a] != d[b] || j[a] == j[b]) continue
			if (only != "" && j[a] != only && j[b] != only) continue
			if (p[a] == p[b] || index(p[b], p[a] "/") == 1 || index(p[a], p[b] "/") == 1) {
				printf "vaultsync : config : jobs %s et %s : dossiers qui se chevauchent sur la destination %s (%s, %s)\n", j[a], j[b], d[a], p[a], p[b] > "/dev/stderr"
				bad = 1
			}
		}
		exit bad
	}'
}

# Fichier de secrets : appartient à l'utilisateur, ni groupe ni autres ;
# son dossier non plus s'il est le dossier secrets/ de vaultsync
secrets_perm_ok() { # fichier -> 0 si correct, sinon message sur stderr
	[ -f "$1" ] || { printf 'fichier de secrets introuvable : %s\n' "$1" >&2; return 1; }
	# shellcheck disable=SC2012
	set -- "$1" "$(ls -ldn -- "$1")"
	case $2 in
	????r* | ?????w* | ??????x* | ???????r* | ????????w* | ?????????x*)
		printf 'fichier de secrets accessible au groupe ou aux autres (chmod 600 exigé) : %s\n' "$1" >&2
		return 1
		;;
	esac
	_own=$(printf '%s\n' "$2" | awk '{ print $3 }')
	if [ "$_own" != "$(id -u)" ]; then
		printf 'fichier de secrets appartenant à un autre utilisateur (uid %s) : %s\n' "$_own" "$1" >&2
		return 1
	fi
	_sd=$(dirname -- "$1")
	if [ "$(basename -- "$_sd")" = secrets ]; then
		# shellcheck disable=SC2012
		case $(ls -ldn -- "$_sd" | cut -c1-10) in
		????r* | ?????w* | ??????x* | ???????r* | ????????w* | ?????????x*)
			printf 'dossier de secrets accessible au groupe ou aux autres (chmod 700 exigé) : %s\n' "$_sd" >&2
			return 1
			;;
		esac
	fi
	return 0
}

# --- Clé d'hôte épinglée -------------------------------------------------------
# Options ssh qui n'acceptent que la clé enregistrée dans host_key
ssh_pin_opts() {
	[ -n "${D_host_key:-}" ] || return 0
	case $J_protocol in ssh | sftp) ;; *) return 0 ;; esac
	_kd=$STATE_DIR/known_hosts
	mkdir -p "$_kd"
	printf 'vaultsync-%s %s\n' "$D_name" "$D_host_key" >"$_kd/$D_name"
	printf -- '-o StrictHostKeyChecking=yes -o UserKnownHostsFile=%s -o HostKeyAlias=vaultsync-%s' "$_kd/$D_name" "$D_name"
}

# Récupère la clé du serveur (ssh-keyscan) : « type clé », ed25519 de préférence
host_key_scan() { # hôte port
	_ks=$(${VAULTSYNC_SSH_KEYSCAN:-ssh-keyscan} -T "${VAULTSYNC_NET_TIMEOUT:-20}" -p "${2:-22}" -- "$1" 2>/dev/null |
		awk '!/^#/ && NF >= 3 { print $2 " " $3 }')
	[ -n "$_ks" ] || return 1
	for _t in ssh-ed25519 ecdsa-sha2-nistp256 rsa-sha2-512 ssh-rsa; do
		_k=$(printf '%s\n' "$_ks" | awk -v t="$_t" '$1 == t { print; exit }')
		[ -n "$_k" ] && { printf '%s\n' "$_k"; return 0; }
	done
	printf '%s\n' "$_ks" | head -n 1
}

host_key_fingerprint() { # « type clé »
	printf 'x %s\n' "$1" | ssh-keygen -lf - 2>/dev/null | awk '{ print $2 " " $NF }'
}

# --- Sous-commande dest ----------------------------------------------------------
dest_users() { # nom -> jobs qui l'utilisent
	for _j in $(config_jobs); do
		job_load "$_j"
		[ -n "$J_destinations" ] || continue
		targets_of "$J_destinations" 2>/dev/null | awk -F '\t' -v n="$1" '$1 == n { f = 1 } END { exit !f }' &&
			printf '%s\n' "$_j"
	done
	return 0
}

dest_block() {
	printf '[dest:%s]\n' "$D_name"
	for _k in protocol host user port ssh_key secrets_file smb_share smb_mount; do
		eval "_v=\${J_$_k}"
		# le fichier de secrets par défaut n'est pas écrit : il est implicite
		[ "$_k" = secrets_file ] && [ "$_v" = "$(secrets_default "$D_name")" ] && continue
		[ -n "$_v" ] && printf '%s=%s\n' "$_k" "$(cfg_quote "$_v")"
	done
	[ "$J_protocol" = ftps ] && printf 'tls_verify=%s\n' "$J_tls_verify"
	[ -n "$D_host_key" ] && printf 'host_key=%s\n' "$D_host_key"
	[ "$J_protocol" = ftp ] && printf 'allow_insecure=%s\n' "$D_allow_insecure"
	if [ "$D_encrypt" = gpg ]; then printf 'encrypt=gpg\ngpg_recipient=%s\n' "$(cfg_quote "$D_gpg_recipient")"; fi
	return 0
}

dest_prepare_log() { # nom
	ensure_dirs
	CUR_JOB=dest:$1
	mkdir -p "$LOG_DIR/dest/$1"
	RUN_LOG=$LOG_DIR/dest/$1/$(date '+%Y%m%d-%H%M%S')-$$.log
	KEY_SECTION=dest:$1
}

# Test de connexion d'une destination ; propose la clé SSH si refusée
dest_connection_test() { # nom
	dest_load "$1"
	J_name=dest-$1
	J_destination=.
	J_mode=archive
	dest_prepare_log "$1"
	setup_connection_test
}

cmd_dest() {
	_sub=${1:-}
	[ $# -gt 0 ] && shift
	case $_sub in
	list)
		# --porcelain : nom protocole serveur jobs(virgules) chiffrement empreinte
		_porc=0
		case ${1:-} in --porcelain) _porc=1 ;; '') ;; *) die "$E_USAGE" "usage : $PROG dest list [--porcelain]" ;; esac
		config_require_valid
		[ "$_porc" -eq 1 ] || printf '%-16s %-6s %-28s %s\n' DESTINATION PROTO SERVEUR JOBS
		for _d in $(config_dests); do
			dest_load "$_d"
			_srv=${J_host:-$J_smb_mount}${J_smb_share:+/$J_smb_share}
			if [ "$_porc" -eq 1 ]; then
				_u=$(dest_users "$_d" | paste -sd, -)
				_fp=-
				[ -n "$D_host_key" ] && _fp=$(host_key_fingerprint "$D_host_key")
				printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$_d" "$J_protocol" "${_srv:--}" "${_u:--}" "$D_encrypt" "${_fp:--}"
			else
				_u=$(dest_users "$_d" | tr '\n' ' ')
				printf '%-16s %-6s %-28s %s\n' "$_d" "$J_protocol" "$_srv" "${_u:--}"
			fi
		done
		;;
	show)
		[ $# -eq 1 ] || die "$E_USAGE" "usage : $PROG dest show <nom>"
		config_require_valid
		dest_exists "$1" || die "$E_NOJOB" "destination inconnue : $1"
		dest_load "$1"
		config_dump "dest:$1"
		[ -n "$J_secrets_file" ] && printf 'secrets : %s (contenu masqué)\n' "$J_secrets_file"
		if [ -n "$D_host_key" ]; then printf 'empreinte du serveur : %s\n' "$(host_key_fingerprint "$D_host_key")"; fi
		printf 'utilisée par : %s\n' "$(dest_users "$1" | tr '\n' ' ')"
		;;
	add) cmd_dest_add "$@" ;;
	put) cmd_dest_put "$@" ;;
	scan) # hôte [port] : « type clé<TAB>empreinte »
		[ "${1:-}" = -- ] && shift
		{ v_host "${1:-}" && v_port "${2:-}"; } || exit "$E_USAGE"
		_k=$(host_key_scan "$1" "${2:-}") || die "$E_PRECHECK" "serveur $1 injoignable en SSH : vérifiez l'adresse et le port"
		printf '%s\t%s\n' "$_k" "$(host_key_fingerprint "$_k")"
		;;
	pubkey)
		{ [ $# -eq 1 ] && dest_exists "$1"; } || die "$E_USAGE" "usage : $PROG dest pubkey <nom>"
		dest_load "$1"
		cat "${J_ssh_key:-$HOME/.ssh/vaultsync_ed25519}.pub"
		;;
	rm)
		[ $# -eq 1 ] || die "$E_USAGE" "usage : $PROG dest rm <nom>"
		config_require_valid
		dest_exists "$1" || die "$E_NOJOB" "destination inconnue : $1"
		_u=$(dest_users "$1" | tr '\n' ' ')
		[ -z "$_u" ] || die "$E_CONFIG" "destination $1 utilisée par : $_u(retirez-la d'abord de ces jobs)"
		confirm "Supprimer la destination $1 et son fichier de secrets ?" || { printf 'inchangé\n'; exit "$E_GENERIC"; }
		config_remove_section "dest:$1" || die "$E_GENERIC" "écriture de la configuration impossible"
		rm -f "$(secrets_default "$1")" "$STATE_DIR/known_hosts/$1"
		log INFO "destination $1 supprimée"
		printf 'destination %s supprimée\n' "$1"
		;;
	test)
		[ $# -eq 1 ] || die "$E_USAGE" "usage : $PROG dest test <nom>"
		config_require_valid
		dest_exists "$1" || die "$E_NOJOB" "destination inconnue : $1"
		dest_connection_test "$1" || exit "${ERR_CODE:-$E_PRECHECK}"
		;;
	keygen)
		[ $# -eq 1 ] || die "$E_USAGE" "usage : $PROG dest keygen <nom>"
		config_require_valid
		dest_exists "$1" || die "$E_NOJOB" "destination inconnue : $1"
		dest_load "$1"
		case $J_protocol in ssh | sftp) ;; *) die "$E_USAGE" "keygen concerne les destinations ssh et sftp" ;; esac
		command -v ssh-keygen >/dev/null 2>&1 || die "$E_DEPS" "ssh-keygen introuvable (voir '$PROG deps')"
		J_name=dest-$1; J_destination=.; J_mode=archive
		dest_prepare_log "$1"
		WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/vaultsync.XXXXXX") || die "$E_GENERIC" "mktemp impossible"
		trap cleanup EXIT
		keygen_deploy || exit $?
		;;
	*) die "$E_USAGE" "usage : $PROG dest list|show|add|rm|test|keygen [nom]" ;;
	esac
}

# Assistant : création ou modification d'une destination
cmd_dest_add() {
	[ $# -eq 1 ] || die "$E_USAGE" "usage : $PROG dest add <nom>"
	valid_name "$1" || die "$E_USAGE" "nom invalide : $1"
	if [ -f "$CONFIG_FILE" ]; then
		config_perm_check
		config_syntax_check || die "$E_CONFIG" "corrigez d'abord la configuration : $CONFIG_FILE"
	fi
	printf '== %s dest add : destination %s ==\n' "$PROG" "$1" >&2
	job_load '' 2>/dev/null
	if dest_load "$1"; then
		printf '  la destination %s existe : ses valeurs sont proposées par défaut\n' "$1" >&2
	fi
	J_name=dest-$1
	_old_key=$D_host_key

	ask J_protocol "Protocole (ssh, sftp, ftps, smb, ftp)" "${J_protocol:-sftp}" v_proto
	D_allow_insecure=no
	if [ "$J_protocol" = ftp ]; then
		printf '  attention : FTP transmet le mot de passe et les fichiers en clair\n' >&2
		ask_yn "Autoriser malgré tout le FTP non chiffré pour cette destination ?" n ||
			die "$E_USAGE" "choisissez ftps ou sftp"
		D_allow_insecure=yes
	fi
	if [ "$J_protocol" = smb ]; then
		ask_smb "$1"
	else
		J_smb_mount=''; J_smb_share=''
	fi
	if ! smb_manual; then
		ask J_host "Serveur" "$J_host" v_host
		ask J_user "Utilisateur distant" "${J_user:-vaultsync}" v_user
		ask J_port "Port (vide = défaut)" "$J_port" v_port
	fi
	D_host_key_new=''
	case $J_protocol in
	ssh | sftp)
		ask J_ssh_key "Clé SSH privée (vide = clé dédiée proposée au test de connexion)" "$J_ssh_key" v_abs_opt
		J_secrets_file=''
		printf 'Récupération de la clé du serveur %s...\n' "$J_host" >&2
		D_host_key_new=$(host_key_scan "$J_host" "$J_port") ||
			die "$E_PRECHECK" "serveur $J_host injoignable : sa clé ne peut pas être vérifiée"
		printf '  empreinte : %s\n' "$(host_key_fingerprint "$D_host_key_new")" >&2
		if [ -n "$_old_key" ] && [ "$_old_key" != "$D_host_key_new" ]; then
			printf '  ATTENTION : la clé du serveur a changé depuis l'"'"'enregistrement de la destination.\n' >&2
			printf '  Ancienne empreinte : %s\n' "$(host_key_fingerprint "$_old_key")" >&2
			printf '  Cela peut être une réinstallation du serveur... ou une interception.\n' >&2
			ask_yn "Accepter la nouvelle clé ?" n || die "$E_AUTH" "clé refusée : destination inchangée"
		elif [ -z "$_old_key" ]; then
			printf '  vérifiez-la sur le serveur : ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub\n' >&2
			ask_yn "Cette empreinte est-elle bien celle du serveur ?" o || die "$E_AUTH" "clé refusée : destination non enregistrée"
		fi
		D_host_key=$D_host_key_new
		;;
	ftp | ftps | smb)
		J_ssh_key=''
		if ! smb_manual; then
			J_secrets_file=${J_secrets_file:-$(secrets_default "$1")}
			mkdir -p "$(dirname -- "$J_secrets_file")"
			[ "$J_secrets_file" = "$(secrets_default "$1")" ] && chmod 700 "$(dirname -- "$J_secrets_file")"
			setup_secret
		fi
		D_host_key=''
		;;
	esac
	if [ "$J_protocol" = ftps ]; then
		if ask_yn "Vérifier le certificat TLS du serveur ?" "$(yesno "$J_tls_verify")"; then J_tls_verify=yes; else J_tls_verify=no; fi
	fi
	_enc=n
	[ "$D_encrypt" = gpg ] && _enc=o
	if ask_yn "Ne déposer sur cette destination que des archives chiffrées (gpg) ?" "$_enc"; then
		D_encrypt=gpg
		ask D_gpg_recipient "Destinataire gpg (clé publique importée)" "$D_gpg_recipient" v_gpg
	else
		D_encrypt=no; D_gpg_recipient=''
	fi

	_blk=$(mktemp) || die "$E_GENERIC" "mktemp impossible"
	dest_block >"$_blk"
	printf '\n--- destination à enregistrer ---\n' >&2
	cat "$_blk" >&2
	printf -- '---------------------------------\n' >&2
	if ! ask_yn "Enregistrer dans $CONFIG_FILE ?" o; then
		rm -f "$_blk"
		printf 'configuration inchangée\n' >&2
		exit "$E_GENERIC"
	fi
	if ! config_put_section "dest:$1" "$_blk" "dest_validate $1"; then
		rm -f "$_blk"
		die "$E_CONFIG" "destination refusée par la validation : configuration inchangée"
	fi
	rm -f "$_blk"
	printf 'destination %s enregistrée\n' "$1" >&2
	log INFO "destination $1 enregistrée"
	global_load
	if ask_yn "Tester la connexion maintenant ?" o; then
		if dest_connection_test "$1"; then
			printf '\nÉtape suivante : %s setup <job>, puis destinations=%s:/dossier\n' "$PROG" "$1" >&2
		else
			printf '\nConnexion à corriger, puis : %s dest test %s\n' "$PROG" "$1" >&2
			exit "$E_PRECHECK"
		fi
	fi
}
