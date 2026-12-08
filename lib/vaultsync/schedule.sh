# shellcheck shell=sh
# vaultsync : jours, modes par jour, planification
# Chargé par bin/vaultsync ; ne pas exécuter directement.

# --- Jours, modes, planification --------------------------------------------
day_num() { # mon..sun ou 1..7 -> 1..7
	case $1 in
	mon | 1) echo 1 ;; tue | 2) echo 2 ;; wed | 3) echo 3 ;; thu | 4) echo 4 ;;
	fri | 5) echo 5 ;; sat | 6) echo 6 ;; sun | 7) echo 7 ;;
	*) return 1 ;;
	esac
}

# days_match LISTE JOUR(1..7) ; LISTE = jour|jour-jour, séparés par +
days_match() {
	printf '%s\n' "$1" | tr '+' '\n' | {
		_hit=1
		while IFS= read -r _d; do
			case $_d in
			*-*)
				_a=$(day_num "${_d%-*}") || exit 2
				_b=$(day_num "${_d#*-}") || exit 2
				if [ "$_a" -le "$_b" ]; then
					[ "$2" -ge "$_a" ] && [ "$2" -le "$_b" ] && _hit=0
				else
					{ [ "$2" -ge "$_a" ] || [ "$2" -le "$_b" ]; } && _hit=0
				fi
				;;
			*)
				_a=$(day_num "$_d") || exit 2
				[ "$_a" -eq "$2" ] && _hit=0
				;;
			esac
		done
		exit "$_hit"
	}
}

# mode = entrée[,entrée] ; entrée = incremental|archive|full[@jours]
mode_spec_valid() {
	printf '%s\n' "$1" | tr ',' '\n' | {
		_any=0
		while IFS= read -r _e; do
			_any=1
			case ${_e%%@*} in incremental | archive | full) ;; *) exit 1 ;; esac
			case $_e in
			*@*) days_match "${_e#*@}" 1; [ $? -eq 2 ] && exit 1 ;;
			esac
		done
		[ "$_any" -eq 1 ]
	}
}

# Modes à exécuter pour le jour donné (1..7), un par ligne, sans doublon
modes_for_day() {
	printf '%s\n' "$1" | tr ',' '\n' | while IFS= read -r _e; do
		case $_e in
		*@*) days_match "${_e#*@}" "$2" && printf '%s\n' "${_e%%@*}" ;;
		*) printf '%s\n' "$_e" ;;
		esac
	done | awk '!seen[$0]++'
}

strip0() { # retire les zéros de tête : 08 -> 8, 00 -> 0
	_s=$1
	while [ "${#_s}" -gt 1 ] && [ "${_s#0}" != "$_s" ]; do _s=${_s#0}; done
	printf '%s' "$_s"
}

hhmm_ok() {
	case $1 in [0-9]:[0-9][0-9] | [0-9][0-9]:[0-9][0-9]) ;; *) return 1 ;; esac
	[ "${1%%:*}" -le 23 ] && [ "${1#*:}" -le 59 ]
}

hm_min() { # HH:MM -> minutes depuis minuit
	printf '%s' "$(($(strip0 "${1%%:*}") * 60 + $(strip0 "${1#*:}")))"
}

quiet_ok() { # HH:MM-HH:MM, début et fin différents
	case $1 in *-*) ;; *) return 1 ;; esac
	hhmm_ok "${1%-*}" && hhmm_ok "${1#*-}" && [ "$(hm_min "${1%-*}")" -ne "$(hm_min "${1#*-}")" ]
}

# in_quiet PLAGE [HH:MM] : 0 si l'heure (maintenant par défaut) est dans la
# plage ; une plage peut passer minuit (22:00-06:00)
in_quiet() {
	_qs=$(hm_min "${1%-*}") _qe=$(hm_min "${1#*-}")
	_qt=$(hm_min "${2:-$(date '+%H:%M')}")
	if [ "$_qs" -lt "$_qe" ]; then
		[ "$_qt" -ge "$_qs" ] && [ "$_qt" -lt "$_qe" ]
	else
		[ "$_qt" -ge "$_qs" ] || [ "$_qt" -lt "$_qe" ]
	fi
}

# schedule (SPEC §7) -> expression cron 5 champs
#   hourly [MM] | daily HH:MM | weekly JOUR HH:MM | monthly JJ HH:MM | cron F F F F F
schedule_to_cron() {
	set -f
	# shellcheck disable=SC2086
	set -- $1
	set +f
	case ${1:-} in
	hourly)
		[ $# -le 2 ] || return 1
		_m=${2:-0}
		is_uint "$_m" && [ "$_m" -le 59 ] || return 1
		printf '%s * * * *\n' "$(strip0 "$_m")"
		;;
	daily)
		[ $# -eq 2 ] && hhmm_ok "$2" || return 1
		printf '%s %s * * *\n' "$(strip0 "${2#*:}")" "$(strip0 "${2%%:*}")"
		;;
	weekly)
		[ $# -eq 3 ] && hhmm_ok "$3" || return 1
		_d=$(day_num "$2") || return 1
		printf '%s %s * * %s\n' "$(strip0 "${3#*:}")" "$(strip0 "${3%%:*}")" "$((_d % 7))"
		;;
	monthly)
		[ $# -eq 3 ] && hhmm_ok "$3" && is_uint "$2" || return 1
		[ "$2" -ge 1 ] && [ "$2" -le 28 ] || return 1
		printf '%s %s %s * *\n' "$(strip0 "${3#*:}")" "$(strip0 "${3%%:*}")" "$(strip0 "$2")"
		;;
	cron)
		shift
		[ $# -eq 5 ] || return 1
		for _f in "$@"; do
			case $_f in *[!0-9A-Za-z*/,-]*) return 1 ;; esac
		done
		printf '%s\n' "$*"
		;;
	*) return 1 ;;
	esac
}

