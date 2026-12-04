# vaultsync-web : serveur de consultation et de pilotage (lancé par vaultsync web start)
import datetime, hashlib, hmac, html, http.server, os, re, secrets, subprocess, threading, time, urllib.parse

SCRIPT = os.environ["VS_SCRIPT"]
CONFIG = os.environ["VS_CONFIG"]
PASSWD = os.environ["VS_PASSWD"]
LOG_DIR = os.environ["VS_LOG_DIR"]
BIND = os.environ["VS_BIND"]
PORT = int(os.environ["VS_PORT"])
SESSION_IDLE, SESSION_MAX = 1800, 43200
MAX_FAILS, FAIL_WINDOW, LOCKOUT = 5, 900, 900
NAME_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$")
LOGFILE_RE = re.compile(r"^[0-9]{8}-[0-9]{6}-[0-9]+(\.[a-z-]+)?\.log$")
LEVELS = ("", "INFO", "WARN", "ERROR")
ACTIONS = {
    # action -> (argv, libellé, synchrone)
    "dry-run": (["dry-run"], "dry-run", True),
    "run": (["run"], "exécution", False),
    "test-success": (["test-hook", None, "success"], "test du hook on_success", True),
    "test-failure": (["test-hook", None, "failure"], "test du hook on_failure", True),
    "enable": (["enable"], "activation", True),
    "disable": (["disable"], "désactivation", True),
    "install-preview": (["install"], "aperçu de l'installation cron", True),
    "install": (["-y", "install"], "installation cron", True),
    "uninstall-preview": (["uninstall"], "aperçu du retrait cron", True),
    "uninstall": (["-y", "uninstall"], "retrait cron", True),
}
SECRET_RE = re.compile(r"((?:pass(?:word)?|pwd|token|secret|api[_-]?key)\s*[=:]\s*)\S+", re.I)
sessions, fails, lock = {}, {}, threading.Lock()
# sous-commandes lancées sans terminal : aucune question (ex. proposition de clé SSH)
ENV = dict(os.environ, VAULTSYNC_NONINTERACTIVE="1")
# Feuille de style (voir style.css) : copiée à côté de
# server.py par « vaultsync web start » ; repli minimal si elle manque.
try:
    with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "style.css"), encoding="utf-8") as _f:
        CSS = _f.read()
except OSError:
    CSS = "body{font-family:system-ui,sans-serif;margin:1em}table{border-collapse:collapse}td,th{border:1px solid #ccc;padding:4px}"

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
    "logout": '<path d="M10 4H5v16h5M15 8l4 4-4 4M19 12H9"/>',
    "brand": '<circle cx="12" cy="12" r="8.5"/><circle cx="12" cy="12" r="3"/><path d="M12 3.5V9M19.4 16.2 14.6 13.5M4.6 16.2l4.8-2.7"/>',
}
PROTOCOLS = {"ssh": "SSH", "sftp": "SFTP", "ftp": "FTP", "ftps": "FTPS", "smb": "SMB"}
DAYS = {"mon": "lundi", "tue": "mardi", "wed": "mercredi", "thu": "jeudi", "fri": "vendredi", "sat": "samedi", "sun": "dimanche",
        "1": "lundi", "2": "mardi", "3": "mercredi", "4": "jeudi", "5": "vendredi", "6": "samedi", "7": "dimanche"}


def vs(args, timeout=900):
    try:
        p = subprocess.run(["/bin/sh", SCRIPT, "-c", CONFIG] + args, stdin=subprocess.DEVNULL,
                           capture_output=True, text=True, timeout=timeout, env=ENV)
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired:
        return 124, "", "délai dépassé"


def jobs():
    rc, out, _ = vs(["list", "--porcelain"], timeout=60)
    keys = ("name", "enabled", "protocol", "schedule", "last_end", "last_status", "last_rc", "cron", "running", "last_log", "mode")
    return [dict(zip(keys, l.split("\t"))) for l in out.splitlines() if l.count("\t") >= 10] if rc == 0 else []


def check_password(user, pw):
    found = None
    try:
        with open(PASSWD, encoding="utf-8") as f:
            for line in f:
                u, _, h = line.rstrip("\n").partition(":")
                if u == user:
                    found = h
    except OSError:
        pass
    algo, it, salt, digest = (found or "pbkdf2_sha256$600000$00$00").split("$")
    calc = hashlib.pbkdf2_hmac("sha256", pw.encode(), bytes.fromhex(salt), int(it)).hex()
    return found is not None and hmac.compare_digest(calc, digest)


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


class Handler(http.server.BaseHTTPRequestHandler):
    server_version = "vaultsync-web"
    sys_version = ""
    timeout = 30  # connexion inactive : libérée

    def log_request(self, code="-", size="-"):
        # seules les actions et les erreurs sont journalisées (web.log reste petit)
        if self.command == "POST" or int(code) >= 400:
            super().log_request(code, size)

    def log_message(self, fmt, *args):
        print("%s %s %s" % (time.strftime("%Y-%m-%dT%H:%M:%S"), self.client_address[0],
                           re.sub(r"[\x00-\x1f\x7f]", "?", fmt % args)), flush=True)

    # --- réponses ---
    def send(self, code, body, ctype="text/html; charset=utf-8", headers=()):
        data = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "same-origin")
        self.send_header("Content-Security-Policy",
                         "default-src 'none'; style-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'")
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def redirect(self, to, headers=()):
        self.send(303, "", headers=[("Location", to)] + list(headers))

    def page(self, title, body, sess=None, code=200, subtitle_html="", actions_html=""):
        brand = '<a href="/" class="brand">%s vaultsync</a>' % icon("brand")
        side = ""
        if sess:
            cur = urllib.parse.urlsplit(self.path).path
            cur = {"/job": "/", "/log": "/", "/action": "/", "/dest-test": "/dests"}.get(cur, cur)
            links = "".join('<a class="nav-link" href="%s"%s>%s%s</a>' % (href, ' aria-current="page"' if cur == href else "", icon(ic), label)
                            for href, ic, label in (("/", "jobs", "Jobs"), ("/dests", "dests", "Destinations"), ("/logs", "logs", "Journal")))
            side = ('<aside class="side">%s<nav class="nav">%s</nav><form class="side-foot" method="post" action="/logout">%s'
                    '<span class="side-user">%s</span><button class="nav-link">%sDéconnexion</button></form></aside>'
                    % (brand, links, self.csrf_field(sess), esc(sess["user"]), icon("logout")))
        self.send(code,
                  '<!DOCTYPE html><html lang="fr"><head><meta charset="utf-8">'
                  '<meta name="viewport" content="width=device-width, initial-scale=1"><meta name="color-scheme" content="light dark">'
                  '<title>%s - vaultsync</title><link rel="stylesheet" href="/style.css"></head><body class="%s">%s<main class="main">%s'
                  '<div class="page-head"><div class="min-w-0"><h1>%s</h1>%s</div>%s</div>%s</main></body></html>'
                  % (esc(title), "app" if sess else "guest", side, "" if sess else brand, esc(title), subtitle_html,
                     '<div class="flex flex-wrap gap-2">%s</div>' % actions_html if actions_html else "", body))

    def csrf_field(self, sess):
        return '<input type="hidden" name="csrf" value="%s">' % esc(sess["csrf"])

    # --- session ---
    def session(self):
        cookie = self.headers.get("Cookie", "")
        m = re.search(r"(?:^|;\s*)vs_session=([A-Za-z0-9_-]+)", cookie)
        if not m:
            return None
        with lock:
            s = sessions.get(m.group(1))
            now = time.time()
            if not s or now - s["last"] > SESSION_IDLE or now - s["created"] > SESSION_MAX:
                sessions.pop(m.group(1), None)
                return None
            s["last"] = now
            s["token"] = m.group(1)
            return s

    def form(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n > 16384:
            return None
        return {k: v[0] for k, v in urllib.parse.parse_qs(self.rfile.read(n).decode("utf-8", "replace")).items()}

    def same_origin(self):
        # https : page placée derrière un reverse proxy TLS
        origin, host = self.headers.get("Origin"), self.headers.get("Host", "")
        return origin is None or origin in ("http://" + host, "https://" + host)

    # --- GET ---
    def do_GET(self):
        url = urllib.parse.urlsplit(self.path)
        q = {k: v[0] for k, v in urllib.parse.parse_qs(url.query).items()}
        if url.path == "/style.css":
            return self.send(200, CSS, "text/css; charset=utf-8")
        if url.path == "/login":
            return self.login_page()
        sess = self.session()
        if not sess:
            return self.redirect("/login")
        if url.path == "/":
            return self.dashboard(sess)
        if url.path == "/job":
            return self.job_page(sess, q.get("name", ""))
        if url.path == "/log":
            return self.log_page(sess, q)
        if url.path == "/logs":
            return self.global_log(sess, q)
        if url.path == "/dests":
            return self.dests_page(sess)
        self.page("Introuvable", "<p>Page inconnue.</p>", sess, 404)

    def login_page(self, msg="", code=200):
        field = '<label class="field"><span>%s</span><input class="input" %s required></label>'
        self.page("Connexion",
                  '%s<form class="card stack p-6" method="post" action="/login">%s%s<button class="%s">Se connecter</button></form>'
                  % (result_box(False, msg) if msg else "",
                     field % ("Identifiant", 'name="user" autocomplete="username" autofocus'),
                     field % ("Mot de passe", 'name="password" type="password" autocomplete="current-password"'),
                     btn_class("primary")), code=code)

    def dashboard(self, sess):
        rc, _, err = vs(["check"], timeout=60)
        if rc != 0:
            return self.page("Configuration invalide", result_box(False, "Les jobs ne peuvent pas être affichés : corrigez la configuration sur le serveur.")
                             + card("Erreurs", pre(err)), sess)
        js = sorted(jobs(), key=lambda j: state(j) != "failure")  # les échecs d'abord
        count = {k: sum(state(j) == k for j in js) for k in ("success", "failure", "running", "-")}
        if not js:
            title = "Aucune sauvegarde configurée"
        elif count["failure"]:
            title = "%d sauvegarde%s en échec" % (count["failure"], "s" if count["failure"] > 1 else "")
        elif count["success"] == len(js):
            title = "Toutes les sauvegardes ont réussi"
        else:
            title = "Aucune sauvegarde en échec"
        targets = {}  # job -> noms de ses destinations
        for d in self.dests() if any(j["protocol"] == "multi" for j in js) else []:
            for n in d["jobs"].split(","):
                targets.setdefault(n, []).append(d["name"])
        # une case par job, cliquable
        bar = "".join('<a class="seg seg-%s" href="/job?name=%s" title="%s" aria-label="%s"></a>'
                      % (BADGES.get(state(j), ("idle",))[0], esc(j["name"]), esc(j["name"]), esc(j["name"])) for j in js)
        legend = "".join('<li><span class="dot dot-%s"></span>%s <strong>%d</strong></li>' % (v, l, count[k]) for k, v, l in (
            ("failure", "bad", "En échec"), ("success", "ok", "Réussies"), ("running", "run", "En cours"), ("-", "idle", "Jamais lancées")))
        rows = "".join(
            '<li class="job"><div class="min-w-0"><a class="job-name" href="/job?name=%s">%s</a><p class="sub">%s%s</p></div>'
            '<div><p>%s</p>%s</div><div class="job-last">%s<span class="sub">%s</span></div>%s</li>' % (
                esc(j["name"]), esc(j["name"]), esc("vers " + ", ".join(targets.get(j["name"], ["plusieurs destinations"])) if j["protocol"] == "multi" else PROTOCOLS.get(j["protocol"], j["protocol"])),
                "" if j["enabled"] == "oui" else ", désactivé", esc(schedule_text(j["schedule"])),
                '<p class="sub text-warn">Tâche cron non installée</p>' if j["cron"] != "oui" and j["schedule"] != "-" and j["enabled"] == "oui" else "",
                badge(state(j)), ago(j["last_end"]), self.action_button(sess, j["name"], "run", "Lancer"))
            for j in js)
        self.page(title, '%s%s' % (
            '<div class="health"><div class="bar">%s</div><ul class="legend">%s</ul></div>' % (bar, legend) if js else "",
            card("Jobs", '<ul class="rows">%s</ul>' % (rows or '<li class="empty">Créez la première avec <code>vaultsync setup</code> sur le serveur.</li>'))), sess)

    def find_job(self, name):
        if not NAME_RE.match(name or ""):
            return None
        return next((j for j in jobs() if j["name"] == name), None)

    def action_button(self, sess, job, action, label, kind="secondary"):
        return ('<form class="inline" method="post" action="/action">%s<input type="hidden" name="job" value="%s">'
                '<input type="hidden" name="action" value="%s"><button class="%s">%s</button></form>'
                % (self.csrf_field(sess), esc(job), esc(action), btn_class(kind), esc(label)))

    def job_page(self, sess, name):
        j = self.find_job(name)
        if not j:
            return self.page("Job inconnu", result_box(False, "Ce job n'existe pas."), sess, 404)
        _, conf, err = vs(["show", name], timeout=30)
        conf = SECRET_RE.sub(r"\1****", conf)
        params = "".join('<div><dt>%s</dt><dd>%s</dd></div>' % (esc(k), esc(v)) for k, _, v in (l.partition("=") for l in conf.splitlines()) if k)
        on, cron = j["enabled"] == "oui", j["cron"] == "oui"
        settings = (
            ("Job", "actif" if on else "désactivé", ("disable", "Désactiver", "secondary") if on else ("enable", "Activer", "primary")),
            ("Tâche cron", "installée" if cron else "non installée",
             ("uninstall-preview", "Retirer la tâche cron", "danger") if cron else ("install-preview", "Installer la tâche cron", "secondary")),
            ("Alerte de succès", "on_success", ("test-success", "Tester", "secondary")),
            ("Alerte d'échec", "on_failure", ("test-failure", "Tester", "secondary")))
        manage = "".join('<li class="setting"><div><p>%s</p><p class="sub">%s</p></div>%s</li>'
                         % (esc(t), esc(d), self.action_button(sess, name, *b)) for t, d, b in settings)
        loglist = "".join('<li><a class="row-link" href="/log?job=%s&amp;file=%s">%s</a></li>'
                          % (esc(name), esc(f), esc(log_name(f))) for f in self.job_logs(name)[:50])
        summary = '<p class="summary">%s %s <span>%s</span></p>' % (badge(state(j)), ago(j["last_end"]), esc(schedule_text(j["schedule"])))
        self.page(name,
                  '<div class="split"><div class="stack">%s%s%s</div><div class="stack">%s</div></div>'
                  % (self.targets_table(j),
                     card("Exécutions récentes", '<ul class="rows scroll">%s</ul>' % (loglist or '<li class="empty">Aucune exécution pour le moment.</li>')),
                     card("Paramètres", '<dl class="params">%s</dl>' % params if params else pre(err)),
                     card("Gestion", '<ul class="rows">%s</ul>' % manage)),
                  sess, subtitle_html=summary,
                  actions_html=self.action_button(sess, name, "dry-run", "Simuler") + self.action_button(sess, name, "run", "Lancer maintenant", "primary"))

    def targets_table(self, j):
        """Détail par destination d'un job à destinations multiples (vide sinon)."""
        if j["protocol"] != "multi":
            return ""
        rc, out, _ = vs(["status", j["name"], "--porcelain"], timeout=60)
        keys = ("dest", "path", "mode", "protocol", "server", "status", "rc", "end")
        rows = [dict(zip(keys, l.split("\t"))) for l in out.splitlines() if l.count("\t") >= 7] if rc == 0 else []
        body = "".join(
            '<li class="target"><div class="min-w-0">%s<p class="sub">%s, %s</p></div><div class="min-w-0"><code>%s</code><p class="sub">%s</p></div>'
            '<div class="job-last">%s<span class="sub">%s%s</span></div></li>' % (
                link("/dests#%s" % r["dest"], r["dest"]), esc(PROTOCOLS.get(r["protocol"], r["protocol"])), esc(r["server"]),
                esc(r["path"]), esc(r["mode"]), badge(r["status"]), "code %s, " % esc(r["rc"]) if r["status"] == "failure" else "", ago(r["end"]))
            for r in rows)
        return card("Destinations", '<ul class="rows">%s</ul>' % (body or '<li class="empty">Aucune destination lisible.</li>'))

    def dests(self):
        rc, out, _ = vs(["dest", "list", "--porcelain"], timeout=60)
        keys = ("name", "protocol", "server", "jobs", "encrypt", "fingerprint")
        return [dict(zip(keys, l.split("\t"))) for l in out.splitlines() if l.count("\t") >= 5] if rc == 0 else []

    def dests_page(self, sess):
        cards = []
        for d in self.dests():
            jl = ", ".join(link("/job?name=%s" % n, n) for n in d["jobs"].split(",") if NAME_RE.match(n))
            cards.append('<section class="card dest" id="%s"><div class="card-head"><div class="min-w-0"><h2>%s</h2><p class="sub">%s, %s</p></div>%s</div>'
                         '<dl class="params"><div><dt>Jobs</dt><dd>%s</dd></div><div><dt>Archives</dt><dd>%s</dd></div>'
                         '<div><dt>Empreinte</dt><dd><code>%s</code></dd></div></dl></section>' % (
                             esc(d["name"]), esc(d["name"]), esc(PROTOCOLS.get(d["protocol"], d["protocol"])), esc(d["server"]),
                             self.dest_button(sess, d["name"]), jl or "aucun",
                             badge("oui", "chiffrées") if d["encrypt"] == "gpg" else "non chiffrées", esc(d["fingerprint"])))
        self.page("Destinations", '<div class="grid-cards">%s</div>' % "".join(cards) if cards else card("", '<p class="empty">Aucune destination pour le moment.</p>'),
                  sess, subtitle_html='<p class="summary"><span>Pour en ajouter une : <code>vaultsync dest add &lt;nom&gt;</code> sur le serveur.</span></p>')

    def dest_button(self, sess, name):
        return ('<form class="inline" method="post" action="/dest-test">%s<input type="hidden" name="dest" value="%s">'
                '<button class="%s">Tester la connexion</button></form>' % (self.csrf_field(sess), esc(name), btn_class()))

    def do_dest_test(self, sess, data):
        name = data.get("dest", "")
        if not NAME_RE.match(name) or not any(d["name"] == name for d in self.dests()):
            return self.page("Action refusée", result_box(False, "Destination inconnue."), sess, 400)
        self.log_message("test de la destination %s par %r", name, sess["user"])
        rc, out, err = vs(["dest", "test", name], timeout=120)
        text = SECRET_RE.sub(r"\1****", out + err)
        status = "succès" if rc == 0 else "échec (code %d)" % rc
        self.page("Test de connexion : %s" % name, "%s%s<p>%s</p>" % (
            result_box(rc == 0, "Résultat : %s" % status), card("Sortie", pre(text)), link("/dests", "← retour aux destinations")), sess)

    def job_logs(self, name):
        d = os.path.join(LOG_DIR, "jobs", name)
        try:
            return sorted((f for f in os.listdir(d) if LOGFILE_RE.match(f)), reverse=True)
        except OSError:
            return []

    def filtered(self, path, q, limit):
        level, text = q.get("level", ""), q.get("q", "")
        if level not in LEVELS:
            level = ""
        out = []
        try:
            with open(path, encoding="utf-8", errors="replace") as f:
                for line in f:
                    if level and "[%s]" % level not in line:
                        continue
                    if text and text.lower() not in line.lower():
                        continue
                    out.append(line)
        except OSError:
            return None
        return SECRET_RE.sub(r"\1****", "".join(out[-limit:]))

    INPUT = "input"

    def filter_form(self, hidden, q):
        opts = "".join('<option value="%s"%s>%s</option>' % (l, " selected" if q.get("level") == l else "", l or "tous niveaux") for l in LEVELS)
        return ('<form method="get" class="filters">%s<select class="%s" name="level" aria-label="Niveau">%s</select>'
                '<input class="%s grow" name="q" aria-label="Texte à chercher" value="%s" placeholder="texte à chercher">'
                '<button class="%s">Filtrer</button></form>'
                % (hidden, self.INPUT, opts, self.INPUT, esc(q.get("q", "")), btn_class("primary")))

    def log_page(self, sess, q):
        name, f = q.get("job", ""), q.get("file", "")
        if not NAME_RE.match(name) or not LOGFILE_RE.match(f) or f not in self.job_logs(name):
            return self.page("Log introuvable", result_box(False, "Log introuvable."), sess, 404)
        text = self.filtered(os.path.join(LOG_DIR, "jobs", name, f), q, 5000)
        hidden = '<input type="hidden" name="job" value="%s"><input type="hidden" name="file" value="%s">' % (esc(name), esc(f))
        self.page("%s, %s" % (name, log_name(f)), "<p>%s</p>" % link("/job?name=%s" % name, "← retour au job") + card("", self.filter_form(hidden, q))
                  + card("", pre(text or "")), sess)

    def global_log(self, sess, q):
        job = q.get("job", "")
        if job and not NAME_RE.match(job):
            job = ""
        text = self.filtered(os.path.join(LOG_DIR, "vaultsync.log"), q, 2000) or ""
        if job:
            text = "".join(l for l in text.splitlines(True) if "[%s]" % job in l)
        hidden = '<input class="%s" name="job" aria-label="Job" value="%s" placeholder="job">' % (self.INPUT, esc(job))
        self.page("Journal", card("", self.filter_form(hidden, q)) + card("", pre(text)), sess)

    # --- POST ---
    def do_POST(self):
        path = urllib.parse.urlsplit(self.path).path
        if not self.same_origin():
            return self.send(403, "origine refusée", "text/plain; charset=utf-8")
        data = self.form()
        if data is None:
            return self.send(413, "requête trop grande", "text/plain; charset=utf-8")
        if path == "/login":
            return self.do_login(data)
        sess = self.session()
        if not sess:
            return self.redirect("/login")
        if not hmac.compare_digest(data.get("csrf", ""), sess["csrf"]):
            return self.send(403, "jeton CSRF invalide", "text/plain; charset=utf-8")
        if path == "/logout":
            with lock:
                sessions.pop(sess["token"], None)
            return self.redirect("/login", [("Set-Cookie", "vs_session=; Max-Age=0; Path=/; HttpOnly; SameSite=Strict")])
        if path == "/action":
            return self.do_action(sess, data)
        if path == "/dest-test":
            return self.do_dest_test(sess, data)
        self.send(404, "inconnu", "text/plain; charset=utf-8")

    def do_login(self, data):
        ip, now = self.client_address[0], time.time()
        with lock:
            recent = [t for t in fails.get(ip, []) if now - t < max(FAIL_WINDOW, LOCKOUT)]
            fails[ip] = recent
            locked = len(recent) >= MAX_FAILS and now - recent[-1] < LOCKOUT
            if not locked:
                recent.append(now)  # compté avant la vérification : pas d'essais en parallèle
        if locked:
            self.log_message("connexion refusée : %s verrouillée", ip)
            return self.login_page("Trop de tentatives : réessayez dans 15 minutes.", 429)
        user = data.get("user", "")
        if not check_password(user, data.get("password", "")):
            self.log_message("échec de connexion pour %r", user[:64])
            time.sleep(1)
            return self.login_page("Identifiant ou mot de passe incorrect.", 401)
        with lock:
            fails.pop(ip, None)
            token = secrets.token_urlsafe(32)
            sessions[token] = {"user": user, "csrf": secrets.token_urlsafe(32), "created": now, "last": now}
        self.log_message("connexion de %r", user)
        self.redirect("/", [("Set-Cookie", "vs_session=%s; Path=/; HttpOnly; SameSite=Strict" % token)])

    def do_action(self, sess, data):
        name, action = data.get("job", ""), data.get("action", "")
        j = self.find_job(name)
        if not j or action not in ACTIONS:
            return self.page("Action refusée", result_box(False, "Job ou action inconnu."), sess, 400)
        argv, label, sync = ACTIONS[action]
        if action in ("enable", "disable"):
            args = ["enable" if action == "enable" else "disable", name]
        elif argv[0] == "test-hook":
            args = ["test-hook", name, argv[2]]
        else:
            args = argv + [name]
        self.log_message("action %s sur %s par %r", action, name, sess["user"])
        back = "<p>%s</p>" % link("/job?name=%s" % name, "← retour au job")
        if not sync:
            subprocess.Popen(["/bin/sh", SCRIPT, "-q", "-c", CONFIG] + args, stdin=subprocess.DEVNULL, env=ENV,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
            return self.page("%s lancée" % label.capitalize(), result_box(True, "Le job %s a été lancé en arrière-plan." % name) + back, sess)
        rc, out, err = vs(args)
        confirm = ""
        if action in ("install-preview", "uninstall-preview"):
            real = action.replace("-preview", "")
            changes = [l for l in out.splitlines() if l.startswith(("ajoute", "remplace", "retire"))]
            if changes:
                confirm = card("Confirmer la modification du crontab ?", '<div class="p-4">%s</div>' % self.action_button(sess, name, real, "Confirmer", "danger" if real == "uninstall" else "primary"))
            elif "déjà à jour" in out:
                confirm = result_box(True, "La tâche cron est déjà à jour.")
            else:
                confirm = result_box(False, "Rien à confirmer (voir la sortie ci-dessus).")
        text = SECRET_RE.sub(r"\1****", out + err)
        if action.endswith("-preview"):
            # sans terminal, install/uninstall s'arrêtent à la confirmation (code 1) : c'est attendu
            ok = bool(confirm) and "Rien à confirmer" not in confirm
            status = "aperçu prêt" if ok else "échec (code %d)" % rc
        else:
            ok = rc == 0
            status = "succès" if ok else "échec (code %d)" % rc
        self.page("%s : %s" % (label.capitalize(), name), "%s%s%s%s"
                  % (result_box(ok, "Résultat : %s" % status), card("Sortie", pre(text)), confirm, back), sess)


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True


if __name__ == "__main__":
    srv = Server((BIND, PORT), Handler)
    print("vaultsync-web listening on %s:%d" % (BIND, PORT), flush=True)
    srv.serve_forever()
