# shellcheck shell=sh
# vaultsync : constantes, codes de retour, utilitaires, chemins, logs
# Chargé par bin/vaultsync ; ne pas exécuter directement.

VERSION='0.1.0'
PROG='vaultsync'
MARKER_PREFIX='vaultsync:job='

# --- Codes de retour -------------------------------------------------------
E_OK=0           # succès
E_GENERIC=1      # erreur générique
E_USAGE=2        # mauvaise utilisation (arguments)
E_CONFIG=3       # configuration absente ou invalide
E_NOJOB=4        # job inconnu
E_DISABLED=5     # job désactivé
E_LOCKED=6       # job déjà en cours (verrou du job tenu)
E_QUEUE=7        # délai d'attente du verrou global dépassé
E_PRECHECK=8     # pré-contrôle en échec (source, destination...)
E_TRANSFER=9     # échec du transfert
E_AUTH=10        # échec d'authentification
E_DISK=11        # espace disque insuffisant
E_DEPS=12        # dépendance manquante
E_TIMEOUT=13     # job_timeout dépassé
E_NOTIMPL=20     # fonctionnalité pas encore disponible

JOB_KEYS='enabled protocol host user port source destination mode schedule
retention_days full_every_days delete exclude gpg gpg_recipient ssh_key secrets_file
on_success on_failure retries retry_delay retry_backoff job_timeout min_free_mb
smb_share smb_mount tls_verify destinations
db_type db_names db_host db_port db_user db_secrets_file'
GLOBAL_KEYS='max_parallel queue_timeout log_max_kb log_keep log_retention_days
web_bind web_port notify_url notify_email notify_on summary_time catchup bwlimit quiet_hours verify'

VERBOSE=0
QUIET=0
ASSUME_YES=0
CUR_JOB=''
RUN_LOG=''
LOCK_JOB=''
LOCK_SLOT=''
WORK_DIR=''
DRY_RUN=0
AUTO_RUN=0        # 1 : lancement automatique (cron, rattrapage) : heures calmes respectées

# --- Utilitaires ------------------------------------------------------------
die() { # code message...
	_dc=$1; shift
	printf '%s: %s\n' "$PROG" "$*" >&2
	exit "$_dc"
}

warn() { printf '%s: %s\n' "$PROG" "$*" >&2; }

is_uint() {
	case ${1:-} in '' | *[!0-9]*) return 1 ;; esac
	return 0
}

is_bool() {
	case ${1:-} in yes | no | true | false | on | off | 1 | 0) return 0 ;; esac
	return 1
}

is_true() {
	case ${1:-} in yes | true | on | 1) return 0 ;; esac
	return 1
}

valid_name() {
	case ${1:-} in '' | -* | *[!A-Za-z0-9_-]*) return 1 ;; esac
	[ "$1" != global ] && [ "${#1}" -le 64 ]
}

now_iso() { date '+%Y-%m-%dT%H:%M:%S%z'; }
now_epoch() { date '+%s'; }

# --- Chemins (SPEC §9) -------------------------------------------------------
init_paths() {
	if [ "$(id -u)" -eq 0 ]; then
		_cfgdir=/etc/vaultsync
		_logdir=/var/log/vaultsync
		_statedir=/var/lib/vaultsync
	else
		: "${HOME:?HOME non défini}"
		_cfgdir=${XDG_CONFIG_HOME:-$HOME/.config}/vaultsync
		_logdir=${XDG_STATE_HOME:-$HOME/.local/state}/vaultsync
		_statedir=$_logdir
	fi
	CONFIG_FILE=${VAULTSYNC_CONFIG:-$_cfgdir/vaultsync.conf}
	LOG_DIR=${VAULTSYNC_LOG_DIR:-$_logdir}
	STATE_DIR=${VAULTSYNC_STATE_DIR:-$_statedir}
	GLOBAL_LOG=$LOG_DIR/vaultsync.log
	LOCK_DIR=$STATE_DIR/locks
	STATUS_DIR=$STATE_DIR/status
}

ensure_dirs() {
	mkdir -p "$LOG_DIR/jobs" "$LOCK_DIR" "$STATUS_DIR" ||
		die "$E_GENERIC" "impossible de créer $LOG_DIR ou $STATE_DIR"
}

# --- Logs (SPEC §10) ---------------------------------------------------------
glog_rotate() {
	[ -f "$GLOBAL_LOG" ] || return 0
	_sz=$(wc -c <"$GLOBAL_LOG" 2>/dev/null | tr -d ' ')
	is_uint "$_sz" || return 0
	[ "$_sz" -gt $((G_log_max_kb * 1024)) ] || return 0
	_n=$G_log_keep
	rm -f "$GLOBAL_LOG.$_n"
	while [ "$_n" -gt 1 ]; do
		_p=$((_n - 1))
		[ -f "$GLOBAL_LOG.$_p" ] && mv -f "$GLOBAL_LOG.$_p" "$GLOBAL_LOG.$_n"
		_n=$_p
	done
	mv -f "$GLOBAL_LOG" "$GLOBAL_LOG.1"
}

# log NIVEAU message... : journal du run + journal global (+ stderr)
log() {
	_lv=$1; shift
	_line="$(now_iso) [$_lv] [${CUR_JOB:--}] $*"
	if [ -n "$RUN_LOG" ]; then
		printf '%s\n' "$_line" >>"$RUN_LOG" 2>/dev/null || :
	fi
	if mkdir -p "$LOG_DIR" 2>/dev/null; then
		glog_rotate
		printf '%s\n' "$_line" >>"$GLOBAL_LOG" 2>/dev/null || :
	fi
	# erreurs et avertissements : aussi dans le récapitulatif de l'exécution
	if [ -n "${RECAP_FILE:-}" ]; then
		case $_lv in
		ERROR) printf '[%s] [ERREUR] %s\n' "$(date '+%d/%m/%Y %H:%M:%S')" "$*" >>"$RECAP_FILE" 2>/dev/null ;;
		WARN) printf '[%s] [ATTENTION] %s\n' "$(date '+%d/%m/%Y %H:%M:%S')" "$*" >>"$RECAP_FILE" 2>/dev/null ;;
		esac
	fi
	case $_lv in
	ERROR | WARN) printf '%s\n' "$_line" >&2 ;;
	*)
		if [ "$QUIET" -eq 0 ] && { [ "$VERBOSE" -ge 1 ] || [ -t 2 ]; }; then
			printf '%s\n' "$_line" >&2
		fi
		;;
	esac
}

confirm() { # question
	[ "$ASSUME_YES" -eq 1 ] && return 0
	if [ ! -t 0 ]; then
		warn "confirmation impossible sans terminal : relancez avec -y pour confirmer"
		return 1
	fi
	printf '%s [o/N] ' "$1" >&2
	read -r _ans || return 1
	case $_ans in o | O | oui | y | Y | yes) return 0 ;; esac
	return 1
}

self_path() { # chemin absolu du script
	case $0 in
	/*) _sp=$0 ;;
	*) _sp=$(cd "$(dirname -- "$0")" && pwd)/$(basename -- "$0") ;;
	esac
	printf '%s' "$_sp"
}

abs_path() {
	case $1 in
	/*) printf '%s' "$1" ;;
	*) printf '%s/%s' "$(cd "$(dirname -- "$1")" && pwd)" "$(basename -- "$1")" ;;
	esac
}

# Ligne cron du job chargé dans J_* (aucun secret : seulement des chemins)

# --- Outils communs aux transferts ------------------------------------------
# Arborescence gérée sur la destination D (périmètre du job, SPEC §6 et §13) :
#   D/incremental/STAMP/    incrémental, un dossier par exécution. rsync : dossier
#                           complet (fichiers inchangés en liens durs). lftp :
#                           nouveaux et modifiés seulement, chaîne partant d'une
#                           base (STAMP.base), suppressions listées dans STAMP.deleted
#   D/current/, D/history/  ancienne organisation de l'incrémental (lue, plus écrite)
#   D/full/STAMP/           copies complètes (fichiers identiques en liens durs)
#   D/archives/JOB-STAMP.tar.gz[.gpg][.sha256]
# STAMP = AAAAMMJJ-HHMMSS en UTC. La rétention ne touche qu'à ces noms.

D8='[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]'
D6='[0-9][0-9][0-9][0-9][0-9][0-9]'

squote() { # protège une valeur pour le shell distant
	printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

utc_stamp() { date -u '+%Y%m%d-%H%M%S'; }

epoch_to_stamp() { # secondes epoch -> STAMP UTC (calcul pur, sans date -d)
	awk -v t="$1" 'BEGIN {
		d = int(t / 86400); s = t - d * 86400; z = d + 719468
		era = int((z >= 0 ? z : z - 146096) / 146097); doe = z - era * 146097
		yoe = int((doe - int(doe / 1460) + int(doe / 36524) - int(doe / 146096)) / 365)
		y = yoe + era * 400; doy = doe - (365 * yoe + int(yoe / 4) - int(yoe / 100))
		mp = int((5 * doy + 2) / 153); dd = doy - int((153 * mp + 2) / 5) + 1
		m = mp < 10 ? mp + 3 : mp - 9; if (m <= 2) y++
		printf "%04d%02d%02d-%02d%02d%02d\n", y, m, dd, int(s / 3600), int(s % 3600 / 60), s % 60
	}'
}

