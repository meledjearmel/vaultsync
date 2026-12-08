# vaultsync-web : composants HTML
import datetime, html, re, time

BADGES = {
    # valeur -> (variante, libellé)
    "success": ("ok", "réussi"), "failure": ("bad", "échec"), "running": ("run", "en cours"),
    "oui": ("ok", "oui"), "non": ("idle", "non"), "-": ("idle", "jamais lancé"),
}
# tracés 24x24, dessinés en ligne (la CSP interdit toute image)
ICONS = {
    "jobs": '<path d="M12 3 3 8l9 5 9-5-9-5Z"/><path d="m3 13 9 5 9-5"/>',
    "dests": '<rect x="3" y="4" width="18" height="7" rx="2"/><rect x="3" y="13" width="18" height="7" rx="2"/><path d="M7 7.5h.01M7 16.5h.01"/>',
    "logs": '<path d="M5 6h14M5 12h14M5 18h8"/>',
    "settings": '<path d="M4 7h9M17 7h3M4 17h3M11 17h9"/><circle cx="15" cy="7" r="2"/><circle cx="9" cy="17" r="2"/>',
    "logout": '<path d="M10 4H5v16h5M15 8l4 4-4 4M19 12H9"/>',
    "brand": '<circle cx="12" cy="12" r="8.5"/><circle cx="12" cy="12" r="3"/><path d="M12 3.5V9M19.4 16.2 14.6 13.5M4.6 16.2l4.8-2.7"/>',
}
PROTOCOLS = {"ssh": "SSH", "sftp": "SFTP", "ftp": "FTP", "ftps": "FTPS", "smb": "SMB"}
DAYS = {"mon": "lundi", "tue": "mardi", "wed": "mercredi", "thu": "jeudi", "fri": "vendredi", "sat": "samedi", "sun": "dimanche",
        "1": "lundi", "2": "mardi", "3": "mercredi", "4": "jeudi", "5": "vendredi", "6": "samedi", "7": "dimanche"}


def esc(s):
    return html.escape(str(s), quote=True)


# --- composants (le contenu est échappé ici ; les arguments *_html sont du HTML déjà sûr) ---
def icon(name):
    return ('<svg class="icon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" '
            'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">%s</svg>' % ICONS[name])


def badge(value, label=None):
    variant, text = BADGES.get(value, ("idle", value))
    return '<span class="badge badge-%s">%s</span>' % (variant, esc(text if label is None else label))


def state(j):
    return "running" if j["running"] == "oui" else j["last_status"]


def btn_class(kind="secondary"):
    return "btn btn-" + kind


def ago(value):
    """Date ISO -> « il y a 3 h », date exacte au survol."""
    try:
        t = datetime.datetime.strptime(value, "%Y-%m-%dT%H:%M:%S%z")
    except ValueError:
        return esc("" if value == "-" else value)
    s = max(0, int(time.time() - t.timestamp()))
    if s < 60:
        text = "à l'instant"
    elif s < 3600:
        text = "il y a %d min" % (s // 60)
    elif s < 86400:
        text = "il y a %d h" % (s // 3600)
    else:
        text = "il y a %d j" % (s // 86400)
    return '<time datetime="%s" title="%s">%s</time>' % (esc(value), esc(t.strftime("%d/%m/%Y à %H:%M:%S")), esc(text))


def schedule_text(s):
    """« weekly sun 03:00 » -> « Chaque dimanche à 03:00 » ; texte d'origine si la forme est inconnue."""
    w = s.split()
    if s == "-":
        return "Pas de planification"
    if w[0] == "hourly":
        return "Chaque heure" + (", à la minute %s" % w[1] if len(w) > 1 else "")
    if w[0] == "daily" and len(w) == 2:
        return "Chaque jour à %s" % w[1]
    if w[0] == "weekly" and len(w) == 3 and w[1] in DAYS:
        return "Chaque %s à %s" % (DAYS[w[1]], w[2])
    if w[0] == "monthly" and len(w) == 3:
        return "Le %s du mois à %s" % (w[1], w[2])
    return s


def log_name(f):
    """20261202-185454-12.log -> date lisible."""
    m = re.match(r"(\d{4})(\d\d)(\d\d)-(\d\d)(\d\d)(\d\d)-\d+(?:\.([a-z-]+))?\.log$", f)
    if not m:
        return f
    y, mo, d, h, mi, s, kind = m.groups()
    return "%s/%s/%s à %s:%s:%s%s" % (d, mo, y, h, mi, s, " (%s)" % kind if kind else "")


def human_kb(kb):
    """Ko -> texte lisible ; '-' si inconnu."""
    try:
        k = float(kb)
    except (TypeError, ValueError):
        return "-"
    for unit in ("Ko", "Mo", "Go"):
        if abs(k) < 1024:
            return ("%d %s" if unit == "Ko" else "%.1f %s") % (k, unit)
        k /= 1024
    return "%.1f To" % k


def card(title, body_html, extra_html=""):
    head = '<div class="card-head"><h2>%s</h2>%s</div>' % (esc(title), extra_html) if title else ""
    return '<section class="card">%s%s</section>' % (head, body_html)


def link(href, text):
    return '<a class="link" href="%s">%s</a>' % (esc(href), esc(text))


def pre(text):
    lines = []
    for l in text.splitlines():
        cls = "log-error" if "[ERROR]" in l else "log-warn" if "[WARN]" in l else ""
        lines.append('<span class="%s">%s</span>' % (cls, esc(l)) if cls else esc(l))
    return '<pre class="log" tabindex="0">%s</pre>' % ("\n".join(lines) or "Rien à afficher.")


def result_box(ok, text):
    return '<p class="notice notice-%s" role="status">%s</p>' % ("ok" if ok else "bad", esc(text))
