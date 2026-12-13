# shellcheck shell=sh
# vaultsync : rétention
# Chargé par bin/vaultsync ; ne pas exécuter directement.

# --- Rétention (SPEC §6) ------------------------------------------------------
retention_apply() {
	if [ "$J_retention_days" -eq 0 ]; then
		log INFO "rétention : désactivée (retention_days=0)"
		return 0
	fi
	_cut=$(epoch_to_stamp $(($(now_epoch) - J_retention_days * 86400)))
	_list=$("list_$ENGINE") || { engine_fail $? "rétention : lecture de la destination impossible"; return; }
	# Sélection stricte : seuls les noms créés par vaultsync ; on garde toujours
	# la copie complète et l'archive les plus récentes. Les journaux copiés
	# (journaux/STAMP-PID.log, .recap.txt) suivent la même limite.
	# incremental/ : avec rsync chaque dossier est autonome ; avec lftp (fichiers
	# STAMP.base) une chaîne base + jours suivants n'est supprimée qu'entière,
	# quand son dernier jour dépasse la limite, et jamais la chaîne en cours.
	_victims=$(printf '%s\n' "$_list" | LC_ALL=C sort | awk -v cut="$_cut" -v job="$J_name" -v cur="$RUN_STAMP" \
		-v d8="$D8" -v d6="$D6" '
	BEGIN { st = "^" d8 "-" d6 "$"; pa = "^" d8 "-" d6 "\\.partial$"
		mk = "^" d8 "-" d6 "\\.(base|deleted)$"
		ar = "^" d8 "-" d6 "\\.tar\\.gz(\\.gpg)?(\\.sha256)?$" }
	{
		i = index($0, "/"); if (!i) next
		dir = substr($0, 1, i - 1); n = substr($0, i + 1)
		if (dir == "incremental" && n ~ st) { inc[++ni] = n; have[n] = 1 }
		else if (dir == "incremental" && n ~ pa) { if (substr(n, 1, 15) != cur) print $0 }
		else if (dir == "incremental" && n ~ mk) {
			s = substr(n, 1, 15); marks[s] = marks[s] " " $0
			if (n ~ /\.base$/) { base[s] = 1; nb++ }
		}
		else if (dir == "history" && n ~ st) { if (n < cut) print $0 }
		else if (dir == "full" && n ~ st) { full[++nf] = n; if (n > nfull) nfull = n }
		else if (dir == "full" && n ~ pa) { if (substr(n, 1, 15) != cur) print $0 }
		else if (dir == "journaux" && substr(n, 1, 15) ~ st) { if (substr(n, 1, 15) < cut) print $0 }
		else if (dir == "archives" && index(n, job "-") == 1) {
			r = substr(n, length(job) + 2)
			if (r ~ ar) { s = substr(r, 1, 15); arc[$0] = s; if (s > narc) narc = s }
		}
	}
	END {
		if (!nb) {
			for (k = 1; k < ni; k++) if (inc[k] < cut) print "incremental/" inc[k]
		} else {
			# chaînes : chacune commence à une base ; c = numéro de chaîne de inc[k]
			c = 0
			for (k = 1; k <= ni; k++) { if (base[inc[k]] || k == 1) c++; ch[k] = c; last[c] = inc[k] }
			for (k = 1; k <= ni; k++) if (ch[k] < c && last[ch[k]] < cut) {
				print "incremental/" inc[k]
				m = marks[inc[k]]; gsub(/^ /, "", m); gsub(/ /, "\n", m); if (m != "") print m
			}
		}
		# marqueurs sans dossier (dossier déjà supprimé)
		for (s in marks) if (!(s in have) && s < cut && s != cur) {
			m = marks[s]; gsub(/^ /, "", m); gsub(/ /, "\n", m); print m
		}
		for (k = 1; k <= nf; k++) if (full[k] < cut && full[k] != nfull) print "full/" full[k]
		for (k in arc) if (arc[k] < cut && arc[k] != narc) print k
	}' | sort -u)
	if [ -z "$_victims" ]; then
		step "rétention : rien à supprimer (limite $J_retention_days jours, avant $_cut UTC)"
		return 0
	fi
	if [ "$DRY_RUN" -eq 1 ]; then
		printf '%s\n' "$_victims" | sed "s|^|rétention : supprimerait $DEST_PATH/|"
		log INFO "dry-run rétention : $(printf '%s\n' "$_victims" | wc -l | tr -d ' ') élément(s) à supprimer"
		return 0
	fi
	for _v in $_victims; do step "rétention : suppression de $DEST_PATH/$_v"; done
	# shellcheck disable=SC2086 # noms validés par l'expression ci-dessus
	"rm_$ENGINE" $_victims || { engine_fail $? "rétention : suppression impossible"; return; }
}

