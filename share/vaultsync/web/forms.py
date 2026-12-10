# vaultsync-web : formulaires (jobs, destinations, réglages)
# Les champs inutiles sont masqués en CSS selon le choix fait (pas de JavaScript).
import re

from ui import DAYS, btn_class, esc, result_box

MODES = (("incremental", "Incrémental : seuls les changements"), ("archive", "Archive compressée"),
         ("full", "Copie complète"), ("incremental@mon-sat,archive@sun", "Incrémental, et archive le dimanche"))
FREQS = (("daily", "Une fois, les jours cochés"), ("hourly", "Toutes les heures, les jours cochés"),
         ("monthly", "Une fois par mois"), ("cron", "Expression cron (avancé)"), ("none", "Jamais : lancement manuel"))
JOB_DEFAULTS = {"mode": "incremental", "schedule": "daily 02:00", "retention_days": "30", "delete": "no", "retries": "3",
                "retry_delay": "300", "retry_backoff": "no", "job_timeout": "0", "min_free_mb": "100", "gpg": "no"}


# --- champs ---
def field(label, control_html, hint="", cls=""):
    return '<label class="field %s"><span>%s</span>%s%s</label>' % (
        cls, esc(label), control_html, '<small class="sub">%s</small>' % esc(hint) if hint else "")


def text(name, value="", attrs=""):
    return '<input class="input" name="%s" value="%s" %s>' % (name, esc(value), attrs)


def select(name, options, value, attrs=""):
    if value not in [o[0] for o in options]:
        options = tuple(options) + ((value, value),)
    return '<select class="input" name="%s" %s>%s</select>' % (name, attrs, "".join(
        '<option value="%s"%s>%s</option>' % (esc(v), " selected" if v == value else "", esc(l)) for v, l in options))


def check(name, label, on):
    return '<label class="check"><input type="checkbox" name="%s" value="yes"%s>%s</label>' % (name, " checked" if on else "", esc(label))


def form(action, hidden_html, body_html, button, cancel):
    return ('<form class="card stack p-6 form" method="post" action="%s">%s%s<div class="flex flex-wrap gap-2"><button class="%s">%s</button>'
            '<a class="%s" href="%s">Annuler</a></div></form>') % (action, hidden_html, body_html, btn_class("primary"), esc(button), btn_class(), esc(cancel))


def yes(data, key):
    return "yes" if data.get(key) == "yes" else "no"


# --- planification ---
def schedule_fields(s):
    w = s.split()
    freq = w[0] if w else "none"
    hour = w[-1] if freq in ("daily", "weekly", "monthly") else "02:00"
    freqs = FREQS + ((("weekly", "Une fois par semaine (ancien réglage)"),) if freq == "weekly" else ())
    return ('<fieldset class="field"><legend>Lancement</legend><div class="fields">' + field("Quand", select("freq", freqs, freq)) +
            field("Jour", select("weekday", [(d, DAYS[d]) for d in ("mon", "tue", "wed", "thu", "fri", "sat", "sun")],
                                 w[1] if freq == "weekly" else "sun"), cls="if-weekly") +
            field("Jour du mois", text("monthday", w[1] if freq == "monthly" else "1", 'type="number" min="1" max="28"'), cls="if-monthly") +
            field("Heure de lancement", text("hour", hour.zfill(5), 'type="time"'), cls="if-time") +
            field("Minute", text("minute", w[1] if freq == "hourly" and len(w) > 1 else "0", 'type="number" min="0" max="59"'), cls="if-hourly") +
            field("Expression cron", text("cron", " ".join(w[1:]) if freq == "cron" else "0 2 * * *"), cls="if-cron") + "</div>"
            '<small class="sub">Les jours et le type de sauvegarde viennent de la grille ci-dessus : un jour sans case cochée, '
            'le lancement ne fait rien. « Une fois par mois » et « cron » ne tournent que si le jour tombe sur une case cochée.</small></fieldset>')


def schedule_from(d):
    freq, hour = d.get("freq", ""), d.get("hour", "")
    return {"daily": "daily " + hour, "weekly": "weekly %s %s" % (d.get("weekday", ""), hour),
            "monthly": "monthly %s %s" % (d.get("monthday", ""), hour), "hourly": "hourly " + d.get("minute", "0"),
            "cron": "cron " + d.get("cron", "")}.get(freq, "")


# --- modes par jour : une ligne par type de sauvegarde, une case par jour ---
MODE_KINDS = (("incremental", "Incrémental", "seuls les fichiers modifiés"), ("full", "Copie complète", "dossier complet daté"),
              ("archive", "Archive", "fichier .tar.gz compressé"))
DAY_KEYS = ("mon", "tue", "wed", "thu", "fri", "sat", "sun")
DAY_SHORT = ("Lun", "Mar", "Mer", "Jeu", "Ven", "Sam", "Dim")


def day_index(d):
    if d in DAY_KEYS:
        return DAY_KEYS.index(d)
    return int(d) - 1 if d in ("1", "2", "3", "4", "5", "6", "7") else None


def mode_days(spec):
    """mode -> ensemble des jours (0 = lundi) ; None si la valeur n'est pas représentable."""
    out = {m[0]: set() for m in MODE_KINDS}
    for e in filter(None, (x.strip() for x in spec.split(","))):
        m, _, days = e.partition("@")
        if m not in out:
            return None
        if not days:
            out[m].update(range(7))
            continue
        for part in days.split("+"):
            a, _, b = part.partition("-")
            ia, ib = day_index(a), day_index(b or a)
            if ia is None or ib is None:
                return None
            i = ia
            while True:
                out[m].add(i)
                if i == ib:
                    break
                i = (i + 1) % 7
    return out


def days_spec(idx):
    """[0, 1, 2, 4] -> mon-wed+fri"""
    runs, start = [], None
    for i in range(8):
        if i < 7 and i in idx:
            start = i if start is None else start
        elif start is not None:
            runs.append(DAY_KEYS[start] if start == i - 1 else "%s-%s" % (DAY_KEYS[start], DAY_KEYS[i - 1]))
            start = None
    return "+".join(runs)


def mode_grid(spec, prefix):
    md = mode_days(spec) or {m[0]: set() for m in MODE_KINDS}
    head = "".join('<th scope="col">%s</th>' % d for d in DAY_SHORT)
    rows = ""
    for m, label, hint in MODE_KINDS:
        cells = "".join('<td><input type="checkbox" name="%s_%s_%s" value="yes"%s aria-label="%s le %s"></td>'
                        % (prefix, m, k, " checked" if i in md[m] else "", esc(label), DAYS[k]) for i, k in enumerate(DAY_KEYS))
        rows += '<tr><th scope="row">%s<small class="sub">%s</small></th>%s</tr>' % (esc(label), esc(hint), cells)
    return ('<input type="hidden" name="%s_form" value="1"><div class="mode-wrap"><table class="modes"><thead><tr><td></td>%s</tr></thead>'
            '<tbody>%s</tbody></table></div>') % (prefix, head, rows)


def mode_fields(spec):
    md = mode_days(spec)
    if md is None:
        return field("Mode", text("mode", spec, "required"), "Forme : incremental@mon-sat,archive@sun")
    return ('<fieldset class="field"><legend>Type de sauvegarde selon le jour</legend>%s'
            '<small class="sub">Coche un ou plusieurs types par jour : ils sont faits l’un après l’autre à chaque passage. '
            'Exemple : incrémental du lundi au samedi, archive le dimanche. Un jour sans case cochée : pas de sauvegarde ce jour-là. '
            'Vers un partage SMB sans montage : archive ou copie complète uniquement.</small></fieldset>') % mode_grid(spec, "md")


def mode_from(d, prefix="md", default=None):
    if prefix + "_form" not in d:
        return d.get("mode", "") if default is None else default
    parts = []
    for m, _, _ in MODE_KINDS:
        idx = [i for i, k in enumerate(DAY_KEYS) if d.get("%s_%s_%s" % (prefix, m, k)) == "yes"]
        if idx:
            parts.append(m if len(idx) == 7 else "%s@%s" % (m, days_spec(idx)))
    return ",".join(parts)


# --- destinations d'un job : nom:dossier:mode, séparées par des virgules ---
def targets_parse(spec):
    """dict nom -> (dossier, mode), ou None si une destination y figure deux fois."""
    out = {}
    for part in filter(None, (p.strip() for p in spec.split(","))):
        name, path, mode = (part.split(":") + ["", ""])[:3]
        if name in out:
            return None
        out[name] = (path, re.sub(r"\+(?=incremental|archive|full)", ",", mode))
    return out


def targets_fields(spec, dests):
    cur = targets_parse(spec)
    if cur is None:
        return field("Destinations", text("destinations", spec), "Forme : nom:dossier:mode, séparées par des virgules")
    rows = ""
    for d in dests:
        n = d["name"]
        path, mode = cur.get(n, ("", ""))
        if mode_days(mode) is None:  # valeur écrite à la main, non représentable en grille
            own_mode = select("m_" + n, (("", "Mode du job"),) + MODES, mode, 'aria-label="Mode pour %s"' % esc(n))
        else:
            own_mode = ('<details class="own-mode"%s><summary>Type de sauvegarde propre à %s</summary>%s%s</details>'
                        % (" open" if mode else "", esc(n), check("mo_" + n, "Ne pas suivre le type du job", bool(mode)), mode_grid(mode, "mt_" + n)))
        rows += '<div class="target-row">%s%s%s</div>' % (
            check("d_" + n, n, n in cur), text("p_" + n, path, 'placeholder="Dossier (vide : fichiers/ ou bases/ + nom du job)" aria-label="Dossier sur %s"' % esc(n)), own_mode)
    return '<fieldset class="field"><legend>Destinations</legend>%s</fieldset>' % rows


def targets_from(d, dests):
    if "destinations" in d:
        return d["destinations"]
    out = []
    for n in (x["name"] for x in dests):
        if d.get("d_" + n) == "yes":
            m = (mode_from(d, "mt_" + n, "") if d.get("mo_" + n) == "yes" else "") if "mt_%s_form" % n in d else d.get("m_" + n, "")
            part = [n, d.get("p_" + n, ""), m.replace(",", "+")]
            while part[-1] == "":
                part.pop()
            out.append(":".join(part))
    return ", ".join(out)


# --- job ---
# Deux formulaires : « files » (un dossier du serveur) et « db » (des bases de
# données, exportées une par une dans un dossier propre au job).
def job_form(hidden, name, v, dests, new, own, kind="files", dbs=None, probe=None):
    """own : job avec sa propre connexion ; dbs : bases chargées par « Tester la connexion » ;
    probe : (réussite, message) du dernier test"""
    v = dict(JOB_DEFAULTS if new else dict(JOB_DEFAULTS, schedule="", retention_days="0"), **v)
    body = '<input type="hidden" name="kind" value="%s">' % kind
    body += field("Nom", text("name", name, 'required pattern="[A-Za-z0-9_][A-Za-z0-9_-]{0,63}" autofocus'), "Lettres, chiffres, _ et -") if new else \
        '<input type="hidden" name="name" value="%s">' % esc(name)
    if kind == "db":
        body += db_fields(v, dbs, probe)
    else:
        body += field("Dossier à sauvegarder", text("source", v.get("source", ""), 'required pattern="/.*" placeholder="/var/www/site"'), "Chemin complet sur ce serveur")
    body += '<p class="sub">Ce job a sa propre connexion : elle se modifie avec vaultsync setup.</p>' if own else targets_fields(v.get("destinations", ""), dests)
    body += mode_fields(v["mode"])
    body += schedule_fields(v["schedule"])
    body += field("Conserver pendant (jours)", text("retention_days", v["retention_days"], 'type="number" min="0" required'), "0 : ne jamais supprimer")
    if kind != "db":
        body += field("Exclure", text("exclude", v.get("exclude", ""), 'placeholder="*.tmp, cache/"'), "Motifs séparés par des virgules")
        body += check("delete", "Supprimer aussi de la copie les fichiers supprimés ici", v["delete"] in ("yes", "true", "on", "1"))
    num = 'type="number" min="0" required'
    body += ('<details><summary>Réglages avancés</summary><div class="stack pt-4"><div class="fields">%s%s%s%s</div>%s%s%s</div></details>' % (
        field("Réessais", text("retries", v["retries"], num)), field("Délai entre réessais (s)", text("retry_delay", v["retry_delay"], num)),
        field("Durée maximale (s)", text("job_timeout", v["job_timeout"], num), "0 : illimitée"),
        field("Espace libre exigé (Mo)", text("min_free_mb", v["min_free_mb"], num)),
        check("retry_backoff", "Doubler le délai à chaque réessai", v["retry_backoff"] in ("yes", "true", "on", "1")),
        check("gpg", "Chiffrer les archives (gpg)", v["gpg"] in ("yes", "true", "on", "1")),
        field("Destinataire gpg", text("gpg_recipient", v.get("gpg_recipient", "")))))
    body += '<p class="sub">Les alertes exécutent des commandes : elles se règlent sur le serveur, avec vaultsync setup.</p>'
    return form("/job/save", hidden + ('<input type="hidden" name="new" value="1">' if new else ""), body, "Enregistrer",
                "/" if new else "/job?name=" + name)


DB_TYPES = (("mysql", "MariaDB / MySQL"), ("postgres", "PostgreSQL"))
DB_NAME_RE = re.compile(r"^[A-Za-z0-9_.-]{1,64}$")


def db_fields(v, dbs=None, probe=None):
    saved = [n.strip() for n in v.get("db_names", "").split(",") if n.strip() and n.strip() != "all"]
    every = v.get("db_names", "") in ("", "all")
    names = [n for n in (dbs if dbs is not None else saved) if DB_NAME_RE.match(n)]
    for n in saved:  # une base cochée mais absente du serveur reste visible
        if n not in names and DB_NAME_RE.match(n):
            names.append(n)
    conn = ('<div class="fields">%s</div><div class="fields">%s%s</div><div class="fields">%s%s</div>') % (
        field("Type", select("db_type", DB_TYPES, v.get("db_type") or "mysql")),
        field("Serveur", text("db_host", v.get("db_host", ""), 'placeholder="ce serveur"'), "Vide : ce serveur"),
        field("Port", text("db_port", v.get("db_port", ""), 'type="number" min="1" max="65535" placeholder="par défaut"')),
        field("Utilisateur", text("db_user", v.get("db_user", ""), 'autocomplete="off"'), "Vide : administrateur local (root ou postgres)"),
        field("Mot de passe", text("db_password", v.get("db_password", ""), 'type="password" autocomplete="new-password"'),
              "Vide : garder celui enregistré" if v.get("db_secrets_file") else ""))
    test = '<div><button class="%s" formaction="/job/db-probe" formnovalidate>Tester la connexion et charger les bases</button></div>' % btn_class()
    msg = ""
    if probe:
        msg = result_box(*probe)
    if names:
        picks = "".join(check("dbn_" + n, n, every or n in saved) for n in names)
        listing = ('<input type="hidden" name="db_listed" value="%s">%s<div class="db-picks">%s</div>'
                   '<small class="sub">Chaque base cochée est exportée dans son propre fichier et se restaure seule.</small>') % (
            esc(",".join(names)), check("db_all", "Toutes les bases, y compris celles créées plus tard", every), picks)
    else:
        listing = ('<input type="hidden" name="db_listed" value="">%s<small class="sub">Teste la connexion pour choisir les bases une par une.</small>'
                   % check("db_all", "Toutes les bases, y compris celles créées plus tard", True))
    return ('<fieldset class="field"><legend>Connexion à la base de données</legend><div class="stack">%s%s%s</div></fieldset>'
            '<fieldset class="field"><legend>Bases à sauvegarder</legend><div class="stack">%s</div></fieldset>') % (conn, test, msg, listing)


def db_names_from(d):
    """'all', liste séparée par des virgules, ou '' si rien n'est coché"""
    if d.get("db_all") == "yes":
        return "all"
    listed = [n for n in d.get("db_listed", "").split(",") if DB_NAME_RE.match(n)]
    return ",".join(n for n in listed if d.get("dbn_" + n) == "yes")


def job_values(d, dests, own):
    keys = ["mode", "retention_days", "retries", "retry_delay", "job_timeout", "min_free_mb", "gpg_recipient"]
    if d.get("kind") == "db":
        keys += ["db_type", "db_host", "db_port", "db_user", "db_password"]
    else:
        keys += ["source", "exclude"]
    v = {k: d.get(k, "") for k in keys}
    v.update({k: yes(d, k) for k in ("retry_backoff", "gpg")}, schedule=schedule_from(d), mode=mode_from(d))
    if d.get("kind") == "db":
        v["db_names"] = db_names_from(d)
    else:
        v["delete"] = yes(d, "delete")
    if not own:
        v["destinations"] = targets_from(d, dests)
    return v


# --- destination ---
def dest_form(hidden, name, v, new):
    v = dict({"protocol": "ssh", "tls_verify": "yes", "encrypt": "no"}, **v)
    body = field("Nom", text("name", name, 'required pattern="[A-Za-z0-9_][A-Za-z0-9_-]{0,63}" autofocus placeholder="nas"'), "Lettres, chiffres, _ et -") if new else \
        '<input type="hidden" name="name" value="%s">' % esc(name)
    body += field("Type de connexion", select("protocol", (("ssh", "SSH (rsync)"), ("smb", "Partage Windows ou NAS (SMB)"), ("sftp", "SFTP"), ("ftps", "FTPS")), v["protocol"]))
    body += '<div class="fields">%s%s</div>' % (
        field("Serveur", text("host", v.get("host", ""), 'required placeholder="192.168.1.20"'), "Adresse IP ou nom, sans // ni dossier"),
        field("Port", text("port", v.get("port", ""), 'type="number" min="1" max="65535" placeholder="par défaut"')))
    body += field("Nom du partage", text("smb_share", v.get("smb_share", ""), 'placeholder="backup"'), "Seulement le nom : backup pour //nas/backup", "if-smb")
    auto = v.get("smb_automount") or ("yes" if new or v.get("smb_mount") else "no")
    body += '<div class="if-smb">%s<small class="sub">Le serveur monte le partage le temps de la sauvegarde, puis le démonte : '        'les sauvegardes incrémentales deviennent possibles. Décoché : envoi par smbclient, archive ou full seulement.</small></div>' %         check("smb_automount", "Monter le partage pendant la sauvegarde (recommandé)", auto == "yes")
    body += field("Utilisateur", text("user", v.get("user", ""), 'required autocomplete="off"'), "Compte sur le serveur de destination")
    body += field("Mot de passe", text("password", "", 'type="password" autocomplete="new-password"'),
                  "" if new else "Vide : garder le mot de passe enregistré", "if-password")
    body += field("Domaine Windows", text("domain", ""), "Vide si aucun", "if-smb")
    body += '<div class="if-ftps">%s</div>' % check("tls_verify", "Vérifier le certificat du serveur", v["tls_verify"] == "yes")
    body += check("encrypt", "N'y déposer que des archives chiffrées (gpg)", v["encrypt"] == "gpg")
    body += field("Destinataire gpg", text("gpg_recipient", v.get("gpg_recipient", "")), cls="if-encrypt")
    return form("/dest/save", hidden + ('<input type="hidden" name="new" value="1">' if new else ""), body, "Enregistrer", "/dests")


def dest_values(d):
    v = {k: d.get(k, "") for k in ("protocol", "host", "port", "user", "smb_share", "gpg_recipient", "password", "domain")}
    v["tls_verify"] = yes(d, "tls_verify") if v["protocol"] == "ftps" else "yes"
    v["encrypt"] = "gpg" if d.get("encrypt") == "yes" else "no"
    if v["protocol"] == "smb":
        v["smb_automount"] = yes(d, "smb_automount")
    return v
