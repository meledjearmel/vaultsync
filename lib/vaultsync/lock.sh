# shellcheck shell=sh
# vaultsync : verrous par job et places globales
# Chargé par bin/vaultsync ; ne pas exécuter directement.

# --- Verrous (SPEC §13, §18) -------------------------------------------------
# Verrou = répertoire créé atomiquement par mkdir, contenant le PID et
# l'identité du processus : après un redémarrage, le même PID peut désigner un
# tout autre programme, et le job resterait bloqué.
proc_id() { # PID -> démarrage de la machine + heure de départ du processus
	[ -r "/proc/$1/stat" ] || return 0
	printf '%s %s\n' "$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)" \
		"$(sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | cut -d' ' -f20)"
}

lock_take() {
	mkdir "$1" 2>/dev/null || return 1
	proc_id "$$" >"$1/id"
	printf '%s\n' "$$" >"$1/pid"
}

lock_alive() { # le détenteur du verrou existe-t-il encore ? (_pid = son PID)
	_pid=$(cat "$1/pid" 2>/dev/null)
	if [ -z "$_pid" ]; then
		# en cours d'écriture, ou fichier vidé par une coupure de courant
		[ -d "$1" ] && [ -z "$(find "$1" -prune -mmin +1 2>/dev/null)" ]
		return
	fi
	kill -0 "$_pid" 2>/dev/null || return 1
	_lid=$(cat "$1/id" 2>/dev/null)
	[ -z "$_lid" ] || [ "$_lid" = "$(proc_id "$_pid")" ]
}

lock_try() {
	lock_take "$1" && return 0
	lock_alive "$1" && return 1
	# verrou orphelin (processus disparu) : on le reprend
	rm -rf "$1"
	lock_take "$1"
}

lock_release() {
	[ -n "$1" ] || return 0
	[ "$(cat "$1/pid" 2>/dev/null)" = "$$" ] && rm -rf "$1"
	return 0
}

lock_holder() { # affiche le PID vivant qui tient le verrou
	[ -d "$1" ] && lock_alive "$1" && [ -n "$_pid" ] && printf '%s\n' "$_pid"
}

# Attend un créneau global (max_parallel) au plus queue_timeout secondes
slot_acquire() {
	_deadline=$(($(now_epoch) + G_queue_timeout))
	_said=0
	while :; do
		_i=1
		while [ "$_i" -le "$G_max_parallel" ]; do
			if lock_try "$LOCK_DIR/global.$_i"; then
				LOCK_SLOT=$LOCK_DIR/global.$_i
				return 0
			fi
			_i=$((_i + 1))
		done
		if [ "$_said" -eq 0 ]; then
			log INFO "en attente du verrou global (max_parallel=$G_max_parallel, queue_timeout=${G_queue_timeout}s)"
			_said=1
		fi
		[ "$(now_epoch)" -lt "$_deadline" ] || return 1
		sleep "${VAULTSYNC_POLL:-5}"
	done
}

cleanup() {
	smb_unmount_all
	[ -n "$WORK_DIR" ] && rm -rf "$WORK_DIR"
	WORK_DIR=''
	lock_release "$LOCK_SLOT"; LOCK_SLOT=''
	lock_release "$LOCK_JOB"; LOCK_JOB=''
	[ -n "${DB_WORK:-}" ] && rm -rf "$DB_WORK"
	DB_WORK=
}

