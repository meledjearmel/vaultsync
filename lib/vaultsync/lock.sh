# shellcheck shell=sh
# vaultsync : verrous par job et places globales
# Chargé par bin/vaultsync ; ne pas exécuter directement.

# --- Verrous (SPEC §13, §18) -------------------------------------------------
# Verrou = répertoire créé atomiquement par mkdir, contenant le PID.
lock_try() {
	if mkdir "$1" 2>/dev/null; then
		printf '%s\n' "$$" >"$1/pid"
		return 0
	fi
	_pid=$(cat "$1/pid" 2>/dev/null)
	# PID absent : le détenteur est en train de l'écrire, verrou considéré tenu
	[ -n "$_pid" ] || return 1
	kill -0 "$_pid" 2>/dev/null && return 1
	# verrou orphelin (processus disparu) : on le reprend
	rm -rf "$1"
	if mkdir "$1" 2>/dev/null; then
		printf '%s\n' "$$" >"$1/pid"
		return 0
	fi
	return 1
}

lock_release() {
	[ -n "$1" ] || return 0
	[ "$(cat "$1/pid" 2>/dev/null)" = "$$" ] && rm -rf "$1"
	return 0
}

lock_holder() { # affiche le PID vivant qui tient le verrou
	_pid=$(cat "$1/pid" 2>/dev/null) || return 1
	[ -n "$_pid" ] && kill -0 "$_pid" 2>/dev/null && printf '%s\n' "$_pid"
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
	[ -n "$WORK_DIR" ] && rm -rf "$WORK_DIR"
	WORK_DIR=''
	lock_release "$LOCK_SLOT"; LOCK_SLOT=''
	lock_release "$LOCK_JOB"; LOCK_JOB=''
}

