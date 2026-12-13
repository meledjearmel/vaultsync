# shellcheck shell=sh
# vaultsync : lecture, validation et écriture de la configuration
# Chargé par bin/vaultsync ; ne pas exécuter directement.

# --- Configuration (SPEC §14) ------------------------------------------------
# Format : sections [global] et [nom_du_job], lignes cle=valeur,
# commentaires # ou ; en début de ligne, guillemets externes retirés.

config_perm_check() {
	[ -f "$CONFIG_FILE" ] || die "$E_CONFIG" "configuration introuvable : $CONFIG_FILE (lancez '$PROG setup')"
	[ -r "$CONFIG_FILE" ] || die "$E_CONFIG" "configuration illisible : $CONFIG_FILE"
	# shellcheck disable=SC2012
	_perm=$(ls -ldn -- "$CONFIG_FILE")
	_own=$(printf '%s\n' "$_perm" | awk '{ print $3 }')
	case $_own in
	0 | "$(id -u)") ;;
	*) die "$E_CONFIG" "$CONFIG_FILE appartient à un autre utilisateur (uid $_own) : refusé, les hooks y sont exécutés" ;;
	esac
	_perm=$(printf '%s\n' "$_perm" | cut -c1-10)
	case $_perm in
	?????w???? | ????????w?)
		die "$E_CONFIG" "$CONFIG_FILE est modifiable par le groupe ou les autres (chmod 600 conseillé) : refusé, les hooks y sont exécutés"
		;;
	esac
}

# Liste des sections de jobs, dans l'ordre du fichier
config_jobs() {
	awk '
	{ sub(/\r$/, "") }
	/^[ \t]*\[[A-Za-z0-9_-]+\][ \t]*$/ {
		s = $0; sub(/^[ \t]*\[/, "", s); sub(/\][ \t]*$/, "", s)
		if (s != "global") print s
	}' "$CONFIG_FILE"
}

# Affiche cle=valeur de la section (valeurs nettoyées)
config_dump() {
	awk -v want="$1" '
	function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
	{ sub(/\r$/, "") }
	/^[ \t]*([#;]|$)/ { next }
	/^[ \t]*\[/ { s = $0; sub(/^[ \t]*\[/, "", s); sub(/\][ \t]*$/, "", s); cur = s; next }
	cur == want {
		i = index($0, "="); if (!i) next
		k = trim(substr($0, 1, i - 1)); v = trim(substr($0, i + 1))
		if (v ~ /^".*"$/ || v ~ /^\047.*\047$/) v = substr(v, 2, length(v) - 2)
		print k "=" v
	}' "$CONFIG_FILE"
}

# Contrôle syntaxique : sections, clés connues, doublons
config_syntax_check() {
	awk -v jk="$JOB_KEYS" -v gk="$GLOBAL_KEYS" -v dk="$DEST_KEYS" -v f="$CONFIG_FILE" '
	function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
	function err(m) { printf "%s:%d: %s\n", f, NR, m > "/dev/stderr"; n++ }
	BEGIN {
		c = split(jk, a, /[ \t\n]+/); for (i = 1; i <= c; i++) if (a[i] != "") J[a[i]] = 1
		c = split(gk, a, /[ \t\n]+/); for (i = 1; i <= c; i++) if (a[i] != "") G[a[i]] = 1
		c = split(dk, a, /[ \t\n]+/); for (i = 1; i <= c; i++) if (a[i] != "") D[a[i]] = 1
	}
	{ sub(/\r$/, "") }
	/^[ \t]*([#;]|$)/ { next }
	/^[ \t]*\[/ {
		if ($0 !~ /^[ \t]*\[(dest:)?[A-Za-z0-9_-]+\][ \t]*$/) { err("section invalide (lettres, chiffres, _ et - uniquement ; dest:NOM pour une destination)"); cur = "!"; next }
		s = $0; sub(/^[ \t]*\[/, "", s); sub(/\][ \t]*$/, "", s)
		if (length(s) > 64) err("nom de section trop long")
		if (s in seen) err("section [" s "] en double")
		seen[s] = 1; cur = s; next
	}
	{
		i = index($0, "=")
		if (!i) { err("ligne invalide (attendu cle=valeur)"); next }
		k = trim(substr($0, 1, i - 1))
		if (cur == "") { err("clé \"" k "\" hors de toute section"); next }
		if (cur == "!") next
		if (cur == "global") { if (!(k in G)) err("clé globale inconnue : " k) }
		else if (cur ~ /^dest:/) { if (!(k in D)) err("clé inconnue dans [" cur "] : " k) }
		else if (!(k in J)) err("clé inconnue dans [" cur "] : " k)
		if ((cur SUBSEP k) in ks) err("clé \"" k "\" en double dans [" cur "]")
		ks[cur SUBSEP k] = 1
	}
	END { exit (n > 0) }' "$CONFIG_FILE"
}

global_defaults() {
	G_max_parallel=1
	G_queue_timeout=7200
	G_log_max_kb=1024
	G_log_keep=5
	G_log_retention_days=30
	G_web_bind=127.0.0.1
	G_web_port=8765
	G_notify_url=''
	G_notify_email=''
	G_notify_on=failure
	G_summary_time=''
	G_catchup=yes
	G_bwlimit=0
	G_quiet_hours=''
	G_verify=''
}

global_load() {
	global_defaults
	[ -f "$CONFIG_FILE" ] || return 0
	while IFS= read -r _l; do
		[ -n "$_l" ] || continue
		_k=${_l%%=*}; _v=${_l#*=}
		case $_k in
		max_parallel) G_max_parallel=$_v ;;
		queue_timeout) G_queue_timeout=$_v ;;
		log_max_kb) G_log_max_kb=$_v ;;
		log_keep) G_log_keep=$_v ;;
		log_retention_days) G_log_retention_days=$_v ;;
		web_bind) G_web_bind=$_v ;;
		web_port) G_web_port=$_v ;;
		notify_url) G_notify_url=$_v ;;
		notify_email) G_notify_email=$_v ;;
		notify_on) G_notify_on=$_v ;;
		summary_time) G_summary_time=$_v ;;
		catchup) G_catchup=$_v ;;
		bwlimit) G_bwlimit=$_v ;;
		quiet_hours) G_quiet_hours=$_v ;;
		verify) G_verify=$_v ;;
		esac
	done <<EOF
$(config_dump global)
EOF
}

# Charge un job dans les variables J_* ; retourne 1 si le job n'existe pas
job_load() {
	J_name=$1
	J_enabled=yes; J_protocol=''; J_host=''; J_user=''; J_port=''
	J_source=''; J_destination=''; J_mode=incremental; J_schedule=''
	J_retention_days=0; J_full_every_days=7; J_delete=no; J_exclude=''; J_gpg=no; J_gpg_recipient=''
	J_ssh_key=''; J_secrets_file=''; J_on_success=''; J_on_failure=''
	J_retries=3; J_retry_delay=300; J_retry_backoff=no; J_job_timeout=0; J_min_free_mb=100
	J_smb_share=""; J_smb_mount=""; J_tls_verify=yes; J_destinations=''
	J_db_type=''; J_db_names=''; J_db_host=''; J_db_port=''; J_db_user=''; J_db_secrets_file=''
	D_name=''; D_host_key=''; D_allow_insecure=no; D_encrypt=no; D_gpg_recipient=''
	config_jobs | grep -qx -- "$1" || return 1
	while IFS= read -r _l; do
		[ -n "$_l" ] || continue
		_k=${_l%%=*}; _v=${_l#*=}
		case $_k in
		enabled) J_enabled=$_v ;;
		protocol) J_protocol=$_v ;;
		host) J_host=$_v ;;
		user) J_user=$_v ;;
		port) J_port=$_v ;;
		source) J_source=$_v ;;
		destination) J_destination=$_v ;;
		mode) J_mode=$_v ;;
		schedule) J_schedule=$_v ;;
		retention_days) J_retention_days=$_v ;;
		full_every_days) J_full_every_days=$_v ;;
		delete) J_delete=$_v ;;
		exclude) J_exclude=$_v ;;
		gpg) J_gpg=$_v ;;
		gpg_recipient) J_gpg_recipient=$_v ;;
		ssh_key) J_ssh_key=$_v ;;
		secrets_file) J_secrets_file=$_v ;;
		on_success) J_on_success=$_v ;;
		on_failure) J_on_failure=$_v ;;
		retries) J_retries=$_v ;;
		retry_delay) J_retry_delay=$_v ;;
		retry_backoff) J_retry_backoff=$_v ;;
		job_timeout) J_job_timeout=$_v ;;
		min_free_mb) J_min_free_mb=$_v ;;
		smb_share) J_smb_share=$_v ;;
		smb_mount) J_smb_mount=$_v ;;
		tls_verify) J_tls_verify=$_v ;;
		destinations) J_destinations=$_v ;;
		db_type) J_db_type=$_v ;;
		db_names) J_db_names=$_v ;;
		db_host) J_db_host=$_v ;;
		db_port) J_db_port=$_v ;;
		db_user) J_db_user=$_v ;;
		db_secrets_file) J_db_secrets_file=$_v ;;
		esac
	done <<EOF
$(config_dump "$1")
EOF
	return 0
}

# --- Validation sémantique --------------------------------------------------
VALID_ERRS=0
verr() { warn "config [$CUR_JOB]: $*"; VALID_ERRS=$((VALID_ERRS + 1)); }

job_validate() { # suppose job_load déjà fait
	CUR_JOB=$J_name
	VALID_ERRS=0
	is_bool "$J_enabled" || verr "enabled doit valoir yes ou no"
	case $J_source in
	'') verr "source manquante" ;;
	/*) ;;
	*) verr "source doit être un chemin absolu" ;;
	esac
	if [ -n "$J_destinations" ]; then
		# connexions décrites par les sections [dest:NOM] (dest.sh)
		mode_spec_valid "$J_mode" || verr "mode invalide : $J_mode (ex. incremental@mon-sat,archive@sun)"
		targets_validate
	else
		conn_validate
		path_mode_validate
	fi
	if [ -n "$J_schedule" ]; then
		schedule_to_cron "$J_schedule" >/dev/null || verr "schedule invalide : $J_schedule"
		_sh=$(printf '%s\n' "$J_schedule" | awk '$1 ~ /^(daily|weekly|monthly)$/ { print $NF }')
		if [ -n "$_sh" ] && [ -n "$G_quiet_hours" ] && quiet_ok "$G_quiet_hours" && hhmm_ok "$_sh" && in_quiet "$G_quiet_hours" "$_sh"; then
			verr "schedule à $_sh : pendant les heures calmes ($G_quiet_hours), le job ne partirait jamais"
		fi
	fi
	is_uint "$J_retention_days" || verr "retention_days doit être un entier"
	is_uint "$J_full_every_days" || verr "full_every_days doit être un entier (jours, 0 = jamais de nouvelle base)"
	is_bool "$J_delete" || verr "delete doit valoir yes ou no"
	is_bool "$J_gpg" || verr "gpg doit valoir yes ou no"
	if is_true "$J_gpg" && [ -z "$J_gpg_recipient" ]; then
		verr "gpg=yes exige gpg_recipient"
	fi
	is_uint "$J_retries" || verr "retries doit être un entier"
	is_uint "$J_retry_delay" || verr "retry_delay doit être un entier (secondes)"
	is_bool "$J_retry_backoff" || verr "retry_backoff doit valoir yes ou no"
	is_uint "$J_job_timeout" || verr "job_timeout doit être un entier (secondes, 0 = illimité)"
	is_uint "$J_min_free_mb" || verr "min_free_mb doit être un entier (Mo, 0 = pas de contrôle)"
	db_validate
	CUR_JOB=''
	[ "$VALID_ERRS" -eq 0 ]
}

global_validate() {
	_ge=0
	for _kv in "max_parallel:$G_max_parallel" "queue_timeout:$G_queue_timeout" \
		"log_max_kb:$G_log_max_kb" "log_keep:$G_log_keep" \
		"log_retention_days:$G_log_retention_days" "web_port:$G_web_port"; do
		is_uint "${_kv#*:}" || { warn "config [global]: ${_kv%%:*} doit être un entier"; _ge=1; }
	done
	if is_uint "$G_max_parallel" && [ "$G_max_parallel" -lt 1 ]; then
		warn "config [global]: max_parallel doit être >= 1"; _ge=1
	fi
	if is_uint "$G_log_keep" && [ "$G_log_keep" -lt 1 ]; then
		warn "config [global]: log_keep doit être >= 1"; _ge=1
	fi
	case $G_web_bind in
	0 | 0.0.0.0 | '::' | '::0' | '*' | '') warn "config [global]: web_bind ne peut pas écouter sur toutes les interfaces"; _ge=1 ;;
	esac
	if [ -n "$G_notify_url" ] && ! v_notify_url "$G_notify_url"; then
		warn "config [global]: notify_url doit être une adresse http(s)://… sans espace (ex. https://ntfy.sh/mon-sujet)"; _ge=1
	fi
	if [ -n "$G_notify_email" ] && ! v_email "$G_notify_email"; then
		warn "config [global]: notify_email doit être une adresse e-mail"; _ge=1
	fi
	case $G_notify_on in failure | always) ;; *) warn "config [global]: notify_on doit valoir failure ou always"; _ge=1 ;; esac
	if [ -n "$G_summary_time" ] && ! hhmm_ok "$G_summary_time"; then
		warn "config [global]: summary_time doit être une heure HH:MM (ex. 08:00)"; _ge=1
	fi
	case $G_catchup in yes | no) ;; *) warn "config [global]: catchup doit valoir yes ou no"; _ge=1 ;; esac
	is_uint "$G_bwlimit" || { warn "config [global]: bwlimit doit être un entier (Ko/s, 0 = illimité)"; _ge=1; }
	if [ -n "$G_quiet_hours" ] && ! quiet_ok "$G_quiet_hours"; then
		warn "config [global]: quiet_hours attendu sous la forme HH:MM-HH:MM (ex. 08:00-18:00)"; _ge=1
	fi
	if [ -n "$G_verify" ] && ! verify_ok "$G_verify"; then
		warn "config [global]: verify attendu sous la forme JOUR HH:MM (ex. sun 05:00)"; _ge=1
	fi
	return "$_ge"
}

# Charge et valide toute la configuration ; quitte avec E_CONFIG si invalide
config_require_valid() {
	config_perm_check
	config_syntax_check || die "$E_CONFIG" "configuration invalide : $CONFIG_FILE"
	global_load
	global_validate || die "$E_CONFIG" "configuration invalide : $CONFIG_FILE"
	_bad=0
	for _d in $(config_dests); do
		dest_validate "$_d" || _bad=1
	done
	for _j in $(config_jobs); do
		job_load "$_j"
		job_validate || _bad=1
	done
	targets_overlap_check || _bad=1
	[ "$_bad" -eq 0 ] || die "$E_CONFIG" "configuration invalide : $CONFIG_FILE"
}

# Comme config_require_valid, mais limité à un job et à ses destinations : une
# erreur dans un autre job n'arrête pas les sauvegardes.
config_require_job() { # job
	config_syntax_check || die "$E_CONFIG" "configuration invalide : $CONFIG_FILE"
	global_validate || die "$E_CONFIG" "configuration invalide : $CONFIG_FILE"
	job_load "$1" || die "$E_NOJOB" "job inconnu : $1"
	_bad=0
	job_validate || _bad=1
	for _d in $(targets_of "$J_destinations" 2>/dev/null | cut -f1 | sort -u); do
		dest_exists "$_d" || continue
		dest_validate "$_d" || _bad=1
	done
	targets_overlap_check "$1" || _bad=1
	[ "$_bad" -eq 0 ] || die "$E_CONFIG" "job $1 : configuration invalide ($CONFIG_FILE)"
}

v_notify_url() {
	case $1 in http://?* | https://?*) ;; *) return 1 ;; esac
	case $1 in *[!A-Za-z0-9._~:/?#=\&%+@,-]*) return 1 ;; esac
	[ ${#1} -le 500 ]
}

v_email() {
	case $1 in [A-Za-z0-9]*@?*.?*) ;; *) return 1 ;; esac
	case $1 in *[!A-Za-z0-9._%+@-]* | *@*@*) return 1 ;; esac
	[ ${#1} -le 254 ]
}

yesno() { if is_true "$1"; then printf o; else printf n; fi; }

# valeur protégée pour le fichier de configuration (guillemets externes ou espaces)
cfg_quote() {
	case $1 in
	\"*\" | \'*\' | ' '* | *' ' | '	'* | *'	') printf "'%s'" "$1" ;;
	*) printf '%s' "$1" ;;
	esac
}

job_block() { # section [J_name] à partir des variables J_*
	printf '[%s]\n' "$J_name"
	for _k in $JOB_KEYS; do
		eval "_v=\${J_$_k}"
		[ -n "$_v" ] && printf '%s=%s\n' "$_k" "$(cfg_quote "$_v")"
	done
	return 0
}

# Copie de la configuration sans la section donnée ; les commentaires placés
# juste avant la section suivante lui appartiennent et sont conservés
config_without_section() { # section
	awk -v s="$1" '
		/^[ \t]*\[/ {
			t = $0; sub(/^[ \t]*\[/, "", t); sub(/\][ \t]*$/, "", t)
			if (skip) printf "%s", buf
			buf = ""; skip = (t == s)
		}
		skip && /^[ \t]*([#;]|$)/ { buf = buf $0 "\n"; next }
		skip { buf = ""; next }
		{ print }' "$CONFIG_FILE" | awk 'NF { for (; blank > 0; blank--) print ""; print; next } { blank++ }'
}

config_put_job() { # fichier_bloc
	config_put_section "$J_name" "$1" "job_load $J_name && job_validate && targets_overlap_check"
}

# Remplace (ou ajoute) une section, après validation du fichier complet
config_put_section() { # section fichier_bloc commande_de_validation
	_cdir=$(dirname -- "$CONFIG_FILE")
	# créé en 700 (umask 077) ; un dossier existant (/etc...) n'est jamais modifié
	mkdir -p "$_cdir"
	_new=$(mktemp "$CONFIG_FILE.XXXXXX") || die "$E_GENERIC" "mktemp impossible dans $_cdir"
	if [ -f "$CONFIG_FILE" ]; then
		config_without_section "$1" >"$_new"
		[ -s "$_new" ] && printf '\n' >>"$_new"
	fi
	cat "$2" >>"$_new"
	chmod 600 "$_new"
	_saved=$CONFIG_FILE
	CONFIG_FILE=$_new
	_valid=1
	config_syntax_check && eval "$3" && _valid=0
	CONFIG_FILE=$_saved
	if [ "$_valid" -ne 0 ]; then
		rm -f "$_new"
		return 1
	fi
	mv -f "$_new" "$CONFIG_FILE"
}

config_remove_section() { # section
	_new=$(mktemp "$CONFIG_FILE.XXXXXX") || return 1
	config_without_section "$1" >"$_new" && chmod 600 "$_new" && mv -f "$_new" "$CONFIG_FILE"
}

config_set_key() { # section clé valeur
	_new=$(mktemp "$CONFIG_FILE.XXXXXX") || return 1
	awk -v s="$1" -v k="$2" -v v="$(cfg_quote "$3")" '
		function flush() { if (insec && !done) { print k "=" v; done = 1 } }
		/^[ \t]*\[/ {
			flush()
			t = $0; sub(/^[ \t]*\[/, "", t); sub(/\][ \t]*$/, "", t); insec = (t == s)
			print; next
		}
		insec && !done {
			i = index($0, "=")
			if (i) { kk = substr($0, 1, i - 1); gsub(/^[ \t]+|[ \t]+$/, "", kk)
				if (kk == k) { print k "=" v; done = 1; next } }
		}
		{ print }
		END { flush() }' "$CONFIG_FILE" >"$_new" && chmod 600 "$_new" && mv -f "$_new" "$CONFIG_FILE"
}

# dflt type valeur_actuelle repli : valeur actuelle si le type est inchangé
dflt() { if [ "${_cur%% *}" = "$1" ] && [ -n "$2" ]; then printf "%s" "$2"; else printf "%s" "$3"; fi; }

