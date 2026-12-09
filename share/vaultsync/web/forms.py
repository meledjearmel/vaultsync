# vaultsync-web : formulaires (jobs, destinations, réglages)
# Les champs inutiles sont masqués en CSS selon le choix fait (pas de JavaScript).
from ui import DAYS, btn_class, esc

MODES = (("incremental", "Incrémental : seuls les changements"), ("archive", "Archive compressée"),
         ("full", "Copie complète"), ("incremental@mon-sat,archive@sun", "Incrémental, et archive le dimanche"))
FREQS = (("daily", "Chaque jour"), ("weekly", "Chaque semaine"), ("monthly", "Chaque mois"), ("hourly", "Chaque heure"),
         ("cron", "Expression cron"), ("none", "Jamais (lancement manuel)"))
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
    return ('<div class="fields">' + field("Fréquence", select("freq", FREQS, freq)) +
            field("Jour", select("weekday", [(d, DAYS[d]) for d in ("mon", "tue", "wed", "thu", "fri", "sat", "sun")],
                                 w[1] if freq == "weekly" else "sun"), cls="if-weekly") +
            field("Jour du mois", text("monthday", w[1] if freq == "monthly" else "1", 'type="number" min="1" max="28"'), cls="if-monthly") +
            field("Heure", text("hour", hour.zfill(5), 'type="time"'), cls="if-time") +
            field("Minute", text("minute", w[1] if freq == "hourly" and len(w) > 1 else "0", 'type="number" min="0" max="59"'), cls="if-hourly") +
            field("Expression cron", text("cron", " ".join(w[1:]) if freq == "cron" else "0 2 * * *"), cls="if-cron") + "</div>")


def schedule_from(d):
    freq, hour = d.get("freq", ""), d.get("hour", "")
    return {"daily": "daily " + hour, "weekly": "weekly %s %s" % (d.get("weekday", ""), hour),
            "monthly": "monthly %s %s" % (d.get("monthday", ""), hour), "hourly": "hourly " + d.get("minute", "0"),
            "cron": "cron " + d.get("cron", "")}.get(freq, "")


# --- destinations d'un job : nom:dossier:mode, séparées par des virgules ---
def targets_parse(spec):
    """dict nom -> (dossier, mode), ou None si une destination y figure deux fois."""
    out = {}
    for part in filter(None, (p.strip() for p in spec.split(","))):
        name, path, mode = (part.split(":") + ["", ""])[:3]
        if name in out:
            return None
        out[name] = (path, mode.replace("+", ","))
    return out


def targets_fields(spec, dests):
    cur = targets_parse(spec)
    if cur is None:
        return field("Destinations", text("destinations", spec), "Forme : nom:dossier:mode, séparées par des virgules")
    rows = ""
    for d in dests:
        n = d["name"]
        path, mode = cur.get(n, ("", ""))
        rows += '<div class="target-row">%s%s%s</div>' % (
            check("d_" + n, n, n in cur), text("p_" + n, path, 'placeholder="Dossier (vide : nom du job)" aria-label="Dossier sur %s"' % esc(n)),
            select("m_" + n, (("", "Mode du job"),) + MODES, mode, 'aria-label="Mode pour %s"' % esc(n)))
    return '<fieldset class="field"><legend>Destinations</legend>%s</fieldset>' % rows


def targets_from(d, dests):
    if "destinations" in d:
        return d["destinations"]
    out = []
    for n in (x["name"] for x in dests):
        if d.get("d_" + n) == "yes":
            part = [n, d.get("p_" + n, ""), d.get("m_" + n, "").replace(",", "+")]
            while part[-1] == "":
                part.pop()
            out.append(":".join(part))
    return ", ".join(out)


# --- job ---
def job_form(hidden, name, v, dests, new, own):
    """own : job avec sa propre connexion, gérée sur le serveur"""
    v = dict(JOB_DEFAULTS if new else dict(JOB_DEFAULTS, schedule="", retention_days="0"), **v)
    body = field("Nom", text("name", name, 'required pattern="[A-Za-z0-9_][A-Za-z0-9_-]{0,63}" autofocus'), "Lettres, chiffres, _ et -") if new else \
        '<input type="hidden" name="name" value="%s">' % esc(name)
    body += field("Dossier à sauvegarder", text("source", v.get("source", ""), 'required pattern="/.*" placeholder="/var/www/site"'), "Chemin complet sur ce serveur")
    body += '<p class="sub">Ce job a sa propre connexion : elle se modifie avec vaultsync setup.</p>' if own else targets_fields(v.get("destinations", ""), dests)
    body += field("Mode", select("mode", MODES, v["mode"]), "Vers un partage SMB : archive ou copie complète uniquement")
    body += schedule_fields(v["schedule"])
    body += field("Conserver pendant (jours)", text("retention_days", v["retention_days"], 'type="number" min="0" required'), "0 : ne jamais supprimer")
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
    body += db_fields(v)
    body += '<p class="sub">Les alertes exécutent des commandes : elles se règlent sur le serveur, avec vaultsync setup.</p>'
    return form("/job/save", hidden + ('<input type="hidden" name="new" value="1">' if new else ""), body, "Enregistrer",
                "/" if new else "/job?name=" + name)


DB_TYPES = (("", "Aucune : sauvegarder un dossier"), ("mysql", "MariaDB / MySQL"), ("postgres", "PostgreSQL"))


def db_fields(v):
    has = bool(v.get("db_type"))
    return ('<details%s><summary>Base de données</summary><div class="stack pt-4">'
            '<p class="sub">Les bases sont exportées dans le « Dossier à sauvegarder » juste avant chaque sauvegarde '
            '(choisissez un dossier réservé à ces exports, par exemple /var/backups/bases). '
            'Sans utilisateur : connexion locale en administrateur.</p>%s%s<div class="fields">%s%s</div><div class="fields">%s%s</div></div></details>') % (
        " open" if has else "",
        field("Type", select("db_type", DB_TYPES, v.get("db_type", ""))),
        field("Bases", text("db_names", v.get("db_names", ""), 'placeholder="all"'), "Noms séparés par des virgules ; vide : toutes"),
        field("Serveur", text("db_host", v.get("db_host", ""), 'placeholder="local"'), "Vide : ce serveur"),
        field("Port", text("db_port", v.get("db_port", ""), 'type="number" min="1" max="65535" placeholder="par défaut"')),
        field("Utilisateur", text("db_user", v.get("db_user", ""), 'autocomplete="off"')),
        field("Mot de passe", text("db_password", "", 'type="password" autocomplete="new-password"'),
              "Vide : garder celui enregistré" if v.get("db_secrets_file") else ""))


def job_values(d, dests, own):
    v = {k: d.get(k, "") for k in ("source", "mode", "retention_days", "exclude", "retries", "retry_delay", "job_timeout", "min_free_mb", "gpg_recipient",
                                   "db_type", "db_names", "db_host", "db_port", "db_user", "db_password")}
    v.update({k: yes(d, k) for k in ("delete", "retry_backoff", "gpg")}, schedule=schedule_from(d))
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
