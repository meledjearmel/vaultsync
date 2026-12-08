# shellcheck shell=sh
# vaultsync : espace occupé par chaque sauvegarde sur chaque destination
# Chargé par bin/vaultsync ; ne pas exécuter directement.
#
# Après chaque passage réussi, la taille du dossier du job sur la destination
# (et la place libre quand le protocole la donne) est ajoutée à
# STATE_DIR/usage/JOB : « epoch destination taille_ko libre_ko ».
# Une mesure impossible n'a jamais d'effet sur le résultat du job.

usage_kb_rsync() {
	remote_sh "du -sk -- $QD 2>/dev/null | cut -f1"
}

usage_kb_lftp() {
	printf 'du -s -k %s\n' "$(lq "$DEST_PATH")" | lftp_run || return 1
	awk 'NF >= 2 && $1 ~ /^[0-9]+$/ { k = $1 } END { if (k != "") print k }' "$WORK_DIR/out"
}

usage_kb_smb() {
	# le « du » de smbclient ne descend pas dans les sous-dossiers : somme des
	# tailles d'un listage récursif. Ligne de fichier : « nom ATTR taille
	# Jjj Mmm JJ HH:MM:SS AAAA » (les dossiers ont l'attribut D).
	smb_run "recurse on; ls \"$DEST_PATH/*\"" >/dev/null 2>&1
	grep -q 'blocks of size' "$WORK_DIR/out" || return 1
	# une ligne : taille_ko libre_ko (« blocks available » dans la même sortie)
	awk '/blocks of size/ { s = $5; sub(/\.$/, "", s); f = int($6 * s / 1024); next }
		NF >= 7 && $(NF - 5) ~ /^[0-9]+$/ && $NF ~ /^[0-9][0-9][0-9][0-9]$/ && $(NF - 6) !~ /D/ { t += $(NF - 5) }
		END { print int((t + 1023) / 1024), (f != "" ? f : "-") }' "$WORK_DIR/out"
}

usage_record() { # destination (- : connexion du job)
	# usage_kb_<moteur> : « taille_ko [libre_ko] » ; sinon free_kb_<moteur>
	read -r _uk _uf <<EOF
$("usage_kb_$ENGINE" 2>/dev/null | tail -n 1)
EOF
	is_uint "$_uk" || { log WARN "espace utilisé : mesure impossible sur la destination"; return 0; }
	if ! is_uint "$_uf" && command -v "free_kb_$ENGINE" >/dev/null 2>&1; then
		_uf=$("free_kb_$ENGINE" 2>/dev/null | tail -n 1)
	fi
	is_uint "$_uf" || _uf=-
	mkdir -p "$STATE_DIR/usage"
	_uff=$STATE_DIR/usage/$J_name
	printf '%s %s %s %s\n' "$(now_epoch)" "$1" "$_uk" "$_uf" >>"$_uff"
	# historique borné : les 2000 dernières mesures
	if [ "$(wc -l <"$_uff")" -gt 2000 ]; then
		tail -n 2000 "$_uff" >"$_uff.t" && mv -f "$_uff.t" "$_uff"
	fi
	log INFO "espace utilisé sur la destination : $_uk Ko (libre : $_uf Ko)"
}

human_kb() { # Ko -> texte lisible
	awk -v k="$1" 'BEGIN {
		if (k == "-" || k == "") { print "-"; exit }
		split("Ko Mo Go To", u, " "); i = 1
		while (k >= 1024 && i < 4) { k /= 1024; i++ }
		printf (i == 1 ? "%d %s\n" : "%.1f %s\n"), k, u[i]
	}'
}

# usage [--porcelain] [job] : dernière mesure de chaque couple job/destination et
# évolution sur 7 jours. --porcelain : job, destination, taille_ko, libre_ko,
# évolution_ko (- si pas d'historique), epoch de la mesure (tabulations).
cmd_usage() {
	_up=0
	[ "${1:-}" = --porcelain ] && { _up=1; shift; }
	[ $# -le 1 ] || die "$E_USAGE" "usage : $PROG usage [--porcelain] [job]"
	if [ $# -eq 1 ]; then
		valid_name "$1" || die "$E_USAGE" "nom de job invalide : $1"
		_ujobs=$1
	else
		config_syntax_check || die "$E_CONFIG" "configuration invalide : $CONFIG_FILE"
		_ujobs=$(config_jobs)
	fi
	[ "$_up" -eq 1 ] || printf '%-20s %-12s %10s %10s %12s  %s\n' JOB DESTINATION TAILLE LIBRE '7 JOURS' MESURE
	_now=$(now_epoch)
	for _j in $_ujobs; do
		[ -f "$STATE_DIR/usage/$_j" ] || continue
		awk -v j="$_j" -v now="$_now" '
			NF == 4 {
				d = $2; last[d] = $0; if (!(d in first)) first[d] = $0
				if ($1 <= now - 7 * 86400) ref[d] = $3
			}
			END {
				for (d in last) {
					split(last[d], l, " "); split(first[d], f, " ")
					base = (d in ref) ? ref[d] : f[3]
					delta = (first[d] == last[d] && !(d in ref)) ? "-" : l[3] - base
					printf "%s\t%s\t%s\t%s\t%s\t%s\n", j, d, l[3], l[4], delta, l[1]
				}
			}' "$STATE_DIR/usage/$_j" | sort -t '	' -k2,2
	done | while IFS='	' read -r _a _b _c _d _e _f; do
		if [ "$_up" -eq 1 ]; then
			printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$_a" "$_b" "$_c" "$_d" "$_e" "$_f"
		else
			case $_e in -) _ev=- ;; -*) _ev="-$(human_kb "${_e#-}")" ;; *) _ev="+$(human_kb "$_e")" ;; esac
			printf '%-20s %-12s %10s %10s %12s  %s\n' "$_a" "$_b" "$(human_kb "$_c")" "$(human_kb "$_d")" "$_ev" \
				"$(date -d "@$_f" '+%Y-%m-%d %H:%M' 2>/dev/null || printf '%s' "$_f")"
		fi
	done
}
