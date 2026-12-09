# shellcheck shell=sh
# vaultsync : maintenance : export/import de la configuration, mise à jour
# Chargé par bin/vaultsync ; ne pas exécuter directement.
#
# config export [fichier] : la configuration, sans aucun mot de passe (ceux-ci
#   sont dans des fichiers à part, listés en commentaire pour les recréer).
# config import <fichier> : validée d'abord ; la configuration actuelle est
#   gardée en .bak-DATE ; les tâches cron déjà installées suivent.
# self-update [--check]   : met à jour depuis le dépôt git d'où vaultsync a été
#   installé (noté par install.sh dans SHARE_DIR/source), réinstalle au même
#   endroit et relance la page web si elle tourne.

config_secret_paths() { # fichier -> chemins de secrets référencés
	sed -n 's/^[ \t]*\(secrets_file\|db_secrets_file\)[ \t]*=[ \t]*//p' "$1" | sed "s/^['\"]//; s/['\"]$//" | sort -u
}

config_export_text() {
	printf '# vaultsync : configuration exportée le %s depuis %s\n' "$(now_iso)" "$(hostname 2>/dev/null || uname -n)"
	printf '# Aucun mot de passe ici. À recréer sur le nouveau serveur (password=..., mode 600) :\n'
	config_secret_paths "$CONFIG_FILE" | sed 's/^/#   /'
	printf '# (ou ressaisir les mots de passe dans la page web)\n\n'
	# en-tête d'un export précédent : pas répété
	awk 'h == 0 && /^# (vaultsync : configuration exportée|Aucun mot de passe ici|  |\(ou ressaisir)/ { next } { h = 1; print }' "$CONFIG_FILE"
}

# Valide un autre fichier de configuration (à appeler dans un sous-shell)
config_validate_file() { # fichier
	CONFIG_FILE=$1
	config_syntax_check && global_load && global_validate && config_require_valid
}

cmd_config() {
	case ${1:-} in
	export)
		[ $# -le 2 ] || die "$E_USAGE" "usage : $PROG config export [fichier]"
		[ -f "$CONFIG_FILE" ] || die "$E_CONFIG" "aucune configuration : $CONFIG_FILE"
		config_perm_check
		_out=${2:--}
		if [ "$_out" = - ]; then
			config_export_text
		else
			case $_out in /*) ;; *) _out=$(pwd)/$_out ;; esac
			[ ! -e "$_out" ] || die "$E_USAGE" "$_out existe déjà : choisissez un autre nom"
			(umask 077 && config_export_text >"$_out") || die "$E_GENERIC" "écriture de $_out impossible"
			printf 'configuration exportée dans %s (sans mot de passe)\n' "$_out"
		fi
		;;
	import)
		[ $# -eq 2 ] || die "$E_USAGE" "usage : $PROG config import <fichier>"
		[ -f "$2" ] && [ -r "$2" ] || die "$E_USAGE" "fichier illisible : $2"
		mkdir -p "$(dirname -- "$CONFIG_FILE")"
		_imp=$CONFIG_FILE.import.$$
		(umask 077 && cp "$2" "$_imp") || die "$E_GENERIC" "copie impossible vers $_imp"
		chmod 600 "$_imp"
		if ! (config_validate_file "$_imp") >/dev/null; then
			rm -f "$_imp"
			die "$E_CONFIG" "configuration importée invalide (voir ci-dessus) : rien n'est changé"
		fi
		_old_jobs=''
		if [ -f "$CONFIG_FILE" ]; then
			_old_jobs=$(config_jobs)
			_bak=$CONFIG_FILE.bak-$(date '+%Y%m%d-%H%M%S')
			cp -p "$CONFIG_FILE" "$_bak" || { rm -f "$_imp"; die "$E_GENERIC" "sauvegarde de l'ancienne configuration impossible"; }
		fi
		mv -f "$_imp" "$CONFIG_FILE" || { rm -f "$_imp"; die "$E_GENERIC" "remplacement de $CONFIG_FILE impossible"; }
		log INFO "configuration importée depuis $2${_bak:+ (ancienne : $_bak)}"
		global_load
		_new_jobs=$(config_jobs)
		# tâches cron : les jobs disparus sont retirés, les autres mis à jour
		for _j in $_old_jobs; do
			case " $(printf '%s ' $_new_jobs) " in *" $_j "*) ;; *) cron_refresh "$_j" drop || warn "ligne cron de $_j non retirée" ;; esac
		done
		for _j in $_new_jobs; do cron_refresh "$_j" || warn "ligne cron de $_j non mise à jour"; done
		cron_extras_refresh || true
		printf 'configuration importée : %s job(s)\n' "$(printf '%s\n' "$_new_jobs" | grep -c .)"
		[ -n "${_bak:-}" ] && printf 'ancienne configuration gardée : %s\n' "$_bak"
		_miss=0
		for _s in $(config_secret_paths "$CONFIG_FILE"); do
			[ -f "$_s" ] && continue
			[ "$_miss" -eq 1 ] || printf 'mots de passe à recréer (password=..., chmod 600), ou à ressaisir dans la page web :\n'
			_miss=1
			printf '  %s\n' "$_s"
		done
		printf 'les tâches cron des nouveaux jobs s'"'"'installent avec : %s install <job>\n' "$PROG"
		;;
	*) die "$E_USAGE" "usage : $PROG config export [fichier] | config import <fichier>" ;;
	esac
}

# --- Mise à jour ----------------------------------------------------------------
update_git() { # args git... : en tant que propriétaire du dépôt
	if [ "$(id -u)" -eq 0 ] && [ "$UPD_OWNER" != root ] && command -v runuser >/dev/null 2>&1; then
		runuser -u "$UPD_OWNER" -- git -C "$UPD_SRC" "$@"
	else
		git -C "$UPD_SRC" "$@"
	fi
}

cmd_self_update() { # [--check]
	_uck=0
	case ${1:-} in --check) _uck=1 ;; '') ;; *) die "$E_USAGE" "usage : $PROG self-update [--check]" ;; esac
	ensure_dirs
	RUN_LOG=$LOG_DIR/vaultsync.log
	[ -f "$SHARE_DIR/source" ] || die "$E_CONFIG" "origine inconnue : réinstallez une fois avec « sh install.sh » depuis le dossier git"
	UPD_SRC=$(cut -f1 "$SHARE_DIR/source")
	[ -d "$UPD_SRC/.git" ] || die "$E_CONFIG" "$UPD_SRC n'est pas un dépôt git : mettez à jour à la main"
	command -v git >/dev/null 2>&1 || die "$E_DEPS" "git n'est pas installé"
	# shellcheck disable=SC2012 # propriétaire d'un dossier
	UPD_OWNER=$(ls -ld "$UPD_SRC" | awk '{ print $3 }')
	update_git fetch --quiet 2>"${TMPDIR:-/tmp}/vs-upd.$$" || {
		_e=$(head -n 3 "${TMPDIR:-/tmp}/vs-upd.$$"); rm -f "${TMPDIR:-/tmp}/vs-upd.$$"
		die "$E_TRANSFER" "dépôt distant injoignable : $_e"
	}
	rm -f "${TMPDIR:-/tmp}/vs-upd.$$"
	_uh=$(update_git rev-parse --short HEAD) || die "$E_GENERIC" "dépôt illisible : $UPD_SRC"
	_uu=$(update_git rev-parse --short '@{u}' 2>/dev/null) || die "$E_CONFIG" "la branche de $UPD_SRC ne suit aucune branche distante"
	_un=$(update_git rev-list --count 'HEAD..@{u}')
	_inst=$(cut -f2 "$SHARE_DIR/source")
	if [ "$_un" -eq 0 ]; then
		if [ "$_inst" = "$_uh" ] || [ "$_uck" -eq 1 ]; then
			printf 'à jour (version %s)\n' "${_inst:-$_uh}"
			return 0
		fi
	else
		printf '%s mise(s) à jour disponible(s) (installée : %s, disponible : %s) :\n' "$_un" "${_inst:-?}" "$_uu"
		update_git log --format='  %h %s' 'HEAD..@{u}' | head -n 20
	fi
	[ "$_uck" -eq 0 ] || return 0
	if [ -n "$(update_git status --porcelain --untracked-files=no)" ]; then
		die "$E_PRECHECK" "modifications locales dans $UPD_SRC : rien n'est fait (git status)"
	fi
	if [ "$_un" -gt 0 ]; then
		update_git pull --ff-only --quiet || die "$E_GENERIC" "git pull impossible dans $UPD_SRC"
	fi
	sh "$UPD_SRC/install.sh" --prefix "$VS_PREFIX" >/dev/null || die "$E_GENERIC" "réinstallation en échec"
	_new=$(update_git rev-parse --short HEAD)
	log INFO "mise à jour : $_inst -> $_new"
	printf 'vaultsync mis à jour : %s -> %s\n' "${_inst:-?}" "$_new"
	# page web : relancée avec le nouveau code
	web_paths
	if web_running >/dev/null; then
		"$VS_PREFIX/bin/vaultsync" -q -c "$CONFIG_FILE" web stop >/dev/null 2>&1
		"$VS_PREFIX/bin/vaultsync" -q -c "$CONFIG_FILE" web start >/dev/null 2>&1 &&
			printf 'page web relancée\n' || warn "page web non relancée : vaultsync web start"
	fi
	return 0
}
