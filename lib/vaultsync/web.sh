# shellcheck shell=sh
# vaultsync : page web : serveur, comptes, page statique, démarrage au boot
# Chargé par bin/vaultsync ; ne pas exécuter directement.

# --- Page web (SPEC §12) ---------------------------------------------------------------
# web start|stop|status : serveur python3 (http.server) authentifié, écoute
#   sur web_bind:web_port (jamais toutes les interfaces).
# web passwd [user] [--role R] : crée ou change un compte (PBKDF2-SHA256, fichier 600).
# web users | role <user> <rôle> | rm <user> : comptes et rôles.
#   Rôles : lecture (consulter), operateur (+ lancer, restaurer, activer),
#   admin (+ modifier jobs, destinations, réglages, comptes). Ligne du fichier :
#   utilisateur:hachage[:rôle] ; sans rôle (versions antérieures) : admin.
# web static            : page HTML statique (repli sans python3), fichier 600,
#   non servie sur le réseau (elle ne peut pas porter d'authentification).

PYTHON=${VAULTSYNC_PYTHON:-python3}
has_python() { command -v "$PYTHON" >/dev/null 2>&1; }

web_paths() {
	WEB_DIR=$STATE_DIR/web
	WEB_PID=$WEB_DIR/server.pid
	WEB_PY=$WEB_DIR/server.py
	WEB_STATIC=$WEB_DIR/index.html
	WEB_PASSWD=${VAULTSYNC_WEB_PASSWD:-$(dirname -- "$CONFIG_FILE")/web.passwd}
}

html_escape() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'; }

web_static() {
	web_paths
	mkdir -p "$WEB_DIR"
	_tmp=$WEB_STATIC.tmp.$$
	{
		printf '<!DOCTYPE html>\n<html lang="fr"><head><meta charset="utf-8"><title>%s</title>\n' "$PROG"
		printf '<style>:root{color-scheme:light dark}body{font:15px/1.5 system-ui,sans-serif;max-width:72rem;margin:2rem auto;padding:0 1rem}table{border-collapse:collapse;width:100%%}td,th{border-bottom:1px solid #8884;padding:.6rem .75rem;text-align:left}th{font-weight:600;opacity:.7}.failure{color:#d64545;font-weight:600}.success{color:#2f9e6c;font-weight:600}pre{background:#12161d;color:#d9dee7;padding:1rem;border-radius:.5rem;overflow:auto}</style>\n'
		printf '</head><body><h1>%s : état des jobs</h1>\n<p>Page statique générée le %s (python3 absent : pas de pilotage).</p>\n' "$PROG" "$(now_iso)"
		printf '<table><tr><th>Job</th><th>Actif</th><th>Protocole</th><th>Planification</th><th>Dernière exécution</th><th>Résultat</th><th>Code</th><th>Cron</th><th>En cours</th></tr>\n'
		cmd_list --porcelain 2>/dev/null | html_escape | awk -F '\t' '{
			printf "<tr><td>%s</td><td>%s</td><td>%s</td><td>%s</td><td>%s</td><td class=\"%s\">%s</td><td>%s</td><td>%s</td><td>%s</td></tr>\n",
				$1, $2, $3, $4, $5, $6, $6, $7, $8, $9 }'
		printf '</table>\n'
		cmd_list --porcelain 2>/dev/null | while IFS='	' read -r _j _ _ _ _ _ _ _ _ _lg _; do
			[ -f "$_lg" ] || continue
			printf '<h2>%s : fin du dernier log</h2>\n<pre>' "$(printf '%s' "$_j" | html_escape)"
			tail -n 30 "$_lg" | html_escape
			printf '</pre>\n'
		done
		printf '</body></html>\n'
	} >"$_tmp" && chmod 600 "$_tmp" && mv -f "$_tmp" "$WEB_STATIC"
	printf '%s\n' "$WEB_STATIC"
}

web_running() { # affiche le PID du serveur s'il tourne
	[ -f "$WEB_PID" ] || return 1
	_wp=$(cat "$WEB_PID" 2>/dev/null)
	[ -n "$_wp" ] && kill -0 "$_wp" 2>/dev/null || return 1
	ps -o args= -p "$_wp" 2>/dev/null | grep -q 'server\.py' || return 1
	printf '%s\n' "$_wp"
}

WEB_ROLES='lecture operateur admin'

v_role() {
	case " $WEB_ROLES " in *" $1 "*) [ -n "$1" ] && return 0 ;; esac
	printf 'rôle attendu : lecture, operateur ou admin\n' >&2
	return 1
}

web_users() { # -> utilisateur rôle
	[ -f "$WEB_PASSWD" ] || return 0
	awk -F: 'NF >= 2 && $1 != "" { print $1, ($3 == "" ? "admin" : $3) }' "$WEB_PASSWD"
}

web_role_of() { web_users | awk -v u="$1" '$1 == u { print $2 }'; }

# Réécrit le compte : ligne remplacée (hachage vide : garder), ou retirée (rôle « - »)
web_account_write() { # utilisateur hachage rôle
	mkdir -p "$(dirname -- "$WEB_PASSWD")"
	_tmp=$WEB_PASSWD.tmp.$$
	{
		[ -f "$WEB_PASSWD" ] && awk -F: -v u="$1" -v h="$2" -v r="$3" '
			$1 == u { if (r != "-") print u ":" (h == "" ? $2 : h) ":" r; done = 1; next }
			{ print }
			END { if (!done && r != "-" && h != "") print u ":" h ":" r }' "$WEB_PASSWD"
		[ -f "$WEB_PASSWD" ] || printf '%s:%s:%s\n' "$1" "$2" "$3"
	} >"$_tmp" || die "$E_GENERIC" "écriture de $WEB_PASSWD impossible"
	{ chmod 600 "$_tmp" && mv -f "$_tmp" "$WEB_PASSWD"; } || die "$E_GENERIC" "écriture de $WEB_PASSWD impossible"
}

# Il reste toujours au moins un admin
web_last_admin() { # utilisateur -> 0 si c'est le seul admin
	[ "$(web_role_of "$1")" = admin ] && [ "$(web_users | awk '$2 == "admin"' | wc -l)" -le 1 ]
}

web_role() { # utilisateur rôle
	{ [ $# -eq 2 ] && v_name "$1" && v_role "$2"; } || die "$E_USAGE" "usage : $PROG web role <utilisateur> lecture|operateur|admin"
	[ -n "$(web_role_of "$1")" ] || die "$E_NOJOB" "compte inconnu : $1"
	[ "$2" = admin ] || ! web_last_admin "$1" || die "$E_CONFIG" "$1 est le seul admin : nommez d'abord un autre admin"
	web_account_write "$1" '' "$2"
	log INFO "web : compte $1 -> rôle $2"
}

web_rm() { # utilisateur
	{ [ $# -eq 1 ] && v_name "$1"; } || die "$E_USAGE" "usage : $PROG web rm <utilisateur>"
	[ -n "$(web_role_of "$1")" ] || die "$E_NOJOB" "compte inconnu : $1"
	! web_last_admin "$1" || die "$E_CONFIG" "$1 est le seul admin : il ne peut pas être supprimé"
	confirm "Supprimer le compte $1 (ses sessions sont fermées) ?" || exit "$E_GENERIC"
	web_account_write "$1" '' -
	log INFO "web : compte $1 supprimé"
}

web_passwd() { # [utilisateur] [--role rôle]
	has_python || die "$E_DEPS" "python3 requis pour la page web (voir '$PROG deps')"
	_wu=''; _wr=''
	while [ $# -gt 0 ]; do
		case $1 in
		--role) _wr=${2:-}; shift 2 || die "$E_USAGE" "--role exige une valeur" ;;
		*) _wu=$1; shift ;;
		esac
	done
	[ -z "$_wr" ] || v_role "$_wr" || exit "$E_USAGE"
	[ -n "$_wu" ] || ask _wu "Identifiant" admin v_name
	_p1=""; _p2=""
	v_name "$_wu" || exit "$E_USAGE"
	# rôle : celui donné, sinon celui du compte, sinon admin pour le premier compte
	_cur=$(web_role_of "$_wu")
	if [ -z "$_wr" ]; then
		_wr=${_cur:-lecture}
		[ -n "$(web_users)" ] || _wr=admin
	elif [ "$_wr" != admin ] && web_last_admin "$_wu"; then
		die "$E_CONFIG" "$_wu est le seul admin : nommez d'abord un autre admin"
	fi
	while :; do
		ask_secret _p1 "Mot de passe pour $_wu (12 caractères minimum)"
		if [ "${#_p1}" -lt 12 ]; then printf '  trop court\n' >&2; continue; fi
		ask_secret _p2 "Confirmation"
		[ "$_p1" = "$_p2" ] && break
		printf '  les mots de passe diffèrent\n' >&2
	done
	# le mot de passe passe par stdin (printf est interne : absent de ps)
	_h=$(printf '%s' "$_p1" | "$PYTHON" -I -c '
import hashlib, os, sys
pw = sys.stdin.buffer.read(); salt = os.urandom(16); it = 600000
print("pbkdf2_sha256$%d$%s$%s" % (it, salt.hex(), hashlib.pbkdf2_hmac("sha256", pw, salt, it).hex()))') ||
		die "$E_GENERIC" "calcul du hachage impossible"
	web_account_write "$_wu" "$_h" "$_wr"
	log INFO "web : compte $_wu enregistré (rôle $_wr)"
	printf 'compte %s (%s) enregistré dans %s\n' "$_wu" "$_wr" "$WEB_PASSWD"
}

# Adresse de la page : HTTPS dès qu'elle est ouverte au réseau
web_url() {
	case $G_web_bind in
	127.* | localhost | ::1) _ws=http ;;
	*) if command -v openssl >/dev/null 2>&1; then _ws=https; else _ws=http; fi ;;
	esac
	printf '%s://%s:%s/' "$_ws" "$G_web_bind" "$G_web_port"
}

# Certificat auto-signé de l'adresse web_bind (créé une fois) ; affiche son chemin
web_cert() {
	case $(web_url) in https*) ;; *) return 0 ;; esac
	_wcf=$WEB_DIR/tls-$G_web_bind.pem
	if [ ! -s "$_wcf" ]; then
		case $G_web_bind in *[!0-9.]*) _san=DNS ;; *) _san=IP ;; esac
		case $G_web_bind in *:*) _san=IP ;; esac
		openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=$G_web_bind" \
			-addext "subjectAltName=$_san:$G_web_bind" -keyout "$_wcf.key" -out "$_wcf.crt" 2>/dev/null &&
			cat "$_wcf.key" "$_wcf.crt" >"$_wcf"
		rm -f "$_wcf.key" "$_wcf.crt"
		[ -s "$_wcf" ] || { rm -f "$_wcf"; return 1; }
	fi
	printf '%s' "$_wcf"
}

# Ouvre la page sur une adresse du serveur, puis la redémarre si elle tourne
web_bind() { # adresse
	[ -n "$1" ] || die "$E_USAGE" "usage : $PROG web bind <adresse IP du serveur> (127.0.0.1 : cette machine seulement)"
	v_host "$1" || exit "$E_USAGE"
	printf 'web_bind=%s\n' "$1" | cmd_global put || exit "$E_CONFIG"
	global_load
	if _wp=$(web_running); then
		kill "$_wp"
		sleep 1
		rm -f "$WEB_PID"
		web_start
	else
		printf 'enregistré ; lancez : %s web start\n' "$PROG"
	fi
}

web_start() {
	if [ ! -f "$CONFIG_FILE" ]; then
		# premier démarrage : tout peut être créé depuis la page
		mkdir -p "$(dirname -- "$CONFIG_FILE")" && : >"$CONFIG_FILE"
	fi
	config_require_valid
	ensure_dirs
	web_paths
	if ! has_python; then
		_st=$(web_static)
		die "$E_DEPS" "python3 absent : page statique générée (consultation locale) : $_st"
	fi
	[ -s "$WEB_PASSWD" ] || die "$E_CONFIG" "aucun compte : lancez d'abord '$PROG web passwd'"
	if _wp=$(web_running); then
		printf 'déjà démarré (PID %s) : %s\n' "$_wp" "$(web_url)"
		return 0
	fi
	mkdir -p "$WEB_DIR"
	[ -f "$SHARE_DIR/web/server.py" ] || die "$E_DEPS" "serveur web introuvable : $SHARE_DIR/web/server.py (VAULTSYNC_SHAREDIR)"
	cp "$SHARE_DIR"/web/*.py "$WEB_DIR/"
	_tls=$(web_cert) || die "$E_GENERIC" "création du certificat HTTPS impossible"
	cp "$SHARE_DIR/web/style.css" "$WEB_DIR/style.css" 2>/dev/null || warn "style.css absent : page web sans mise en forme"
	_wl0=$(wc -l 2>/dev/null <"$LOG_DIR/web.log" || echo 0)
	chmod 600 "$WEB_DIR"/*.py
	VS_SCRIPT=$(self_path) VS_CONFIG=$(abs_path "$CONFIG_FILE") VS_PASSWD=$WEB_PASSWD \
		VS_LOG_DIR=$LOG_DIR VS_BIND=$G_web_bind VS_PORT=$G_web_port VS_TLS=$_tls \
		VAULTSYNC_LOG_DIR=$LOG_DIR VAULTSYNC_STATE_DIR=$STATE_DIR \
		nohup "$PYTHON" -I "$WEB_PY" >>"$LOG_DIR/web.log" 2>&1 </dev/null &
	printf '%s\n' "$!" >"$WEB_PID"
	_i=0
	while [ "$_i" -lt 20 ]; do
		sleep 1
		if tail -n +"$((_wl0 + 1))" "$LOG_DIR/web.log" 2>/dev/null | grep -q "^vaultsync-web listening" && web_running >/dev/null; then
			log INFO "web : démarré sur $G_web_bind:$G_web_port"
			printf 'page web : %s (PID %s)\n' "$(web_url)" "$(cat "$WEB_PID")"
			case $G_web_bind in
			127.* | localhost | ::1)
				printf 'accessible depuis cette machine seulement ; pour le réseau local : %s web bind ADRESSE_IP_DU_SERVEUR\n' "$PROG"
				;;
			*)
				if [ -n "$_tls" ]; then
					printf 'certificat auto-signé (le navigateur affichera un avertissement) :\n  %s\n' \
						"$(openssl x509 -noout -fingerprint -sha256 -in "$_tls")"
				else
					warn "openssl absent : la page est servie en HTTP, les mots de passe circulent en clair"
				fi
				;;
			esac
			return 0
		fi
		web_running >/dev/null || break
		_i=$((_i + 1))
	done
	tail -n 5 "$LOG_DIR/web.log" >&2
	rm -f "$WEB_PID"
	die "$E_GENERIC" "le serveur web n'a pas démarré (voir $LOG_DIR/web.log)"
}

# Démarrage au boot : ligne « @reboot » marquée « # vaultsync:web ». Les
# lignes des jobs (vaultsync:job=) n'y sont pas mêlées : uninstall l'ignore.
WEB_MARKER='vaultsync:web'
web_boot_line() {
	_env=''
	for _ev in VAULTSYNC_LOG_DIR VAULTSYNC_STATE_DIR VAULTSYNC_WEB_PASSWD; do
		eval "_evv=\${$_ev:-}"
		[ -n "$_evv" ] && _env="$_env$_ev=$(squote "$_evv") "
	done
	_cl="@reboot ${_env}/bin/sh $(squote "$(self_path)") -q -c $(squote "$(abs_path "$CONFIG_FILE")") web start --boot >/dev/null 2>&1 # $WEB_MARKER"
	case $_cl in
	*%*) warn "le caractère % est interdit dans les chemins (cron l'interprète)"; return 1 ;;
	esac
	printf '%s\n' "$_cl"
}

web_boot_marked() { awk -v m="$WEB_MARKER" '!/^[ \t]*#/ && $(NF - 1) == "#" && $NF == m'; }
web_boot_unmarked() { awk -v m="$WEB_MARKER" '!(!/^[ \t]*#/ && $(NF - 1) == "#" && $NF == m)'; }

web_boot() { # enable|disable
	command -v crontab >/dev/null 2>&1 || die "$E_DEPS" "crontab introuvable (installez cron)"
	_cur=$(mktemp) || die "$E_GENERIC" "mktemp impossible"
	crontab_read >"$_cur"
	_old=$(web_boot_marked <"$_cur")
	if [ "$1" = enable ]; then
		config_require_valid
		has_python || { rm -f "$_cur"; die "$E_DEPS" "python3 requis pour la page web"; }
		[ -s "$WEB_PASSWD" ] || { rm -f "$_cur"; die "$E_CONFIG" "aucun compte : lancez d'abord '$PROG web passwd'"; }
		_line=$(web_boot_line) || { rm -f "$_cur"; exit "$E_CONFIG"; }
		if [ "$_old" = "$_line" ]; then
			rm -f "$_cur"; printf 'démarrage au boot déjà actif\n'; return 0
		fi
		[ -n "$_old" ] && printf 'remplace : %s\n' "$_old"
		printf 'ajoute   : %s\n' "$_line"
	else
		if [ -z "$_old" ]; then
			rm -f "$_cur"; printf 'démarrage au boot non actif\n'; return 0
		fi
		printf 'retire : %s\n' "$_old"
	fi
	if ! confirm "Modifier le crontab de $(id -un) ?"; then
		rm -f "$_cur"; printf 'crontab inchangé\n'; exit "$E_GENERIC"
	fi
	web_boot_unmarked <"$_cur" >"$_cur.new"
	[ "$1" = enable ] && printf '%s\n' "$_line" >>"$_cur.new"
	crontab_write "$_cur.new" || { rm -f "$_cur" "$_cur.new"; die "$E_GENERIC" "écriture du crontab impossible"; }
	rm -f "$_cur" "$_cur.new"
	log INFO "web : démarrage au boot ${1}d"
	printf 'crontab mis à jour\n'
}

web_boot_active() {
	command -v crontab >/dev/null 2>&1 || return 1
	crontab_read | web_boot_marked | grep -q .
}

# Au boot, le réseau (adresse web_bind) peut ne pas être prêt : on réessaie
# pendant VAULTSYNC_BOOT_WAIT secondes (180 par défaut).
web_start_boot() {
	_bw=${VAULTSYNC_BOOT_WAIT:-180}
	_t=0
	while :; do
		(web_start) && return 0
		_rc=$?
		case $_rc in "$E_CONFIG" | "$E_DEPS") exit "$_rc" ;; esac
		[ "$_t" -lt "$_bw" ] || exit "$_rc"
		sleep 10
		_t=$((_t + 10))
	done
}

cmd_web() {
	web_paths
	case ${1:-} in
	start)
		if [ "${2:-}" = --boot ]; then web_start_boot; else web_start; fi
		;;
	enable | disable) web_boot "$1" ;;
	stop)
		if _wp=$(web_running); then
			kill "$_wp" && rm -f "$WEB_PID"
			log INFO "web : arrêté"
			printf 'arrêté\n'
		else
			rm -f "$WEB_PID"
			printf 'pas démarré\n'
		fi
		;;
	status)
		global_load
		if _wp=$(web_running); then
			printf 'démarré (PID %s) : %s\n' "$_wp" "$(web_url)"
			if web_boot_active; then printf 'démarrage au boot : actif\n'; fi
		else
			printf 'arrêté\n'
			if web_boot_active; then printf 'démarrage au boot : actif\n'; fi
			exit "$E_GENERIC"
		fi
		;;
	passwd) shift; web_passwd "$@" ;;
	users) web_users ;;
	role) shift; web_role "$@" ;;
	rm) shift; web_rm "$@" ;;
	bind) web_bind "${2:-}" ;;
	static)
		config_require_valid
		web_static
		;;
	*) die "$E_USAGE" "usage : $PROG web start|stop|status|enable|disable|bind <adresse>|passwd [user] [--role R]|users|role <user> <rôle>|rm <user>|static" ;;
	esac
}

