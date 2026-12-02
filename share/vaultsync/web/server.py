# vaultsync-web : serveur de consultation et de pilotage (lancé par vaultsync web start)
import hashlib, hmac, html, http.server, os, re, secrets, subprocess, threading, time, urllib.parse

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
# Feuille de style (utilitaires Tailwind, voir style.css) : copiée à côté de
# server.py par « vaultsync web start » ; repli minimal si elle manque.
try:
    with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "style.css"), encoding="utf-8") as _f:
        CSS = _f.read()
except OSError:
    CSS = "body{font-family:system-ui,sans-serif;margin:1em}table{border-collapse:collapse}td,th{border:1px solid #ccc;padding:4px}"

BADGES = {
    # valeur -> classes de la pastille
    "success": "bg-emerald-100 text-emerald-800", "oui": "bg-emerald-100 text-emerald-800",
    "failure": "bg-red-100 text-red-800", "non": "bg-slate-100 text-slate-600",
    "multi": "bg-sky-100 text-sky-800", "-": "bg-slate-100 text-slate-500",
}
BTN = {
    "primary": "bg-sky-600 text-white hover:bg-sky-700",
    "secondary": "bg-white text-slate-700 ring-1 ring-inset ring-slate-300 hover:bg-slate-50",
    "danger": "bg-red-600 text-white hover:bg-red-700",
}
TABLE = "w-full text-sm text-left"
THEAD = "bg-slate-50 text-xs uppercase tracking-wide text-slate-500"
TH, TD = "px-4 py-3 font-semibold whitespace-nowrap", "px-4 py-3 whitespace-nowrap"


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
def badge(value, label=None):
    cls = BADGES.get(value, "bg-slate-100 text-slate-600")
    return ('<span class="inline-flex items-center rounded-full px-2 py-0.5 text-xs font-medium %s">%s</span>'
            % (cls, esc(value if label is None else label)))


def btn_class(kind="secondary"):
    return "inline-flex items-center rounded-lg px-3 py-1.5 text-sm font-medium shadow-sm transition " + BTN[kind]


def card(title, body_html, extra_html=""):
    head = ('<div class="flex items-center justify-between gap-2 px-4 py-3 bg-slate-50">'
            '<h2 class="text-base font-semibold text-slate-900">%s</h2>%s</div>' % (esc(title), extra_html)) if title else ""
    return '<section class="bg-white rounded-xl shadow-sm ring-1 ring-slate-200 overflow-hidden">%s%s</section>' % (head, body_html)


def table(headers, rows_html, empty):
    th = "".join('<th class="%s">%s</th>' % (TH, esc(h)) for h in headers)
    body = rows_html or '<tr><td class="%s text-slate-500" colspan="%d">%s</td></tr>' % (TD, len(headers), esc(empty))
    return ('<div class="overflow-x-auto"><table class="%s"><thead class="%s"><tr>%s</tr></thead>'
            '<tbody class="divide-y divide-slate-100">%s</tbody></table></div>' % (TABLE, THEAD, th, body))


def td(content_html, extra=""):
    return '<td class="%s %s">%s</td>' % (TD, extra, content_html)


def link(href, text):
    return '<a class="font-medium text-sky-700 hover:underline" href="%s">%s</a>' % (esc(href), esc(text))


def pre(text):
    return ('<pre class="font-mono text-xs bg-slate-900 text-slate-100 p-4 overflow-auto max-h-96 whitespace-pre-wrap break-all">%s</pre>'
            % esc(text))


def result_box(ok, text):
    cls = "bg-emerald-50 text-emerald-800 ring-emerald-200" if ok else "bg-red-50 text-red-800 ring-red-200"
    return '<p class="rounded-lg px-4 py-3 text-sm font-medium ring-1 %s">%s</p>' % (cls, esc(text))


class Handler(http.server.BaseHTTPRequestHandler):
    server_version = "vaultsync-web"
    sys_version = ""

    def log_message(self, fmt, *args):
        print("%s %s %s" % (time.strftime("%Y-%m-%dT%H:%M:%S"), self.client_address[0], fmt % args), flush=True)

    # --- réponses ---
    def send(self, code, body, ctype="text/html; charset=utf-8", headers=()):
        data = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Content-Security-Policy",
                         "default-src 'none'; style-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'")
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def redirect(self, to, headers=()):
        self.send(303, "", headers=[("Location", to)] + list(headers))

    def page(self, title, body, sess=None, code=200, subtitle_html=""):
        nav = ""
        if sess:
            cur = urllib.parse.urlsplit(self.path).path
            items = (("/", "Jobs"), ("/dests", "Destinations"), ("/logs", "Log global"))
            links = "".join(
                '<a class="rounded-md px-3 py-2 text-sm font-medium transition %s" href="%s">%s</a>'
                % ("bg-slate-800 text-white" if cur == href or (href == "/" and cur == "/job") else "text-slate-300 hover:bg-slate-800 hover:text-white",
                   href, label) for href, label in items)
            nav = ('<nav class="flex flex-wrap items-center gap-1">%s</nav>'
                   '<form class="inline" method="post" action="/logout">%s'
                   '<button class="rounded-md px-3 py-2 text-sm font-medium text-slate-300 transition hover:bg-slate-800 hover:text-white">'
                   'Déconnexion <span class="hidden sm:inline">(%s)</span></button></form>'
                   % (links, self.csrf_field(sess), esc(sess["user"])))
        self.send(code,
                  '<!DOCTYPE html><html lang="fr"><head><meta charset="utf-8">'
                  '<meta name="viewport" content="width=device-width, initial-scale=1">'
                  '<title>vaultsync : %s</title><link rel="stylesheet" href="/style.css"></head>'
                  '<body class="min-h-screen bg-slate-50 text-slate-800 antialiased">'
                  '<header class="bg-slate-900 shadow"><div class="max-w-6xl mx-auto px-4 md:px-6 py-3 flex flex-wrap items-center justify-between gap-3">'
                  '<a href="/" class="flex items-center gap-2 text-lg font-semibold tracking-tight text-white">'
                  '<span class="inline-flex items-center justify-center rounded-lg bg-sky-600 px-2 text-sm font-bold">vs</span>vaultsync</a>%s'
                  '</div></header>'
                  '<main class="max-w-6xl mx-auto px-4 md:px-6 py-6 space-y-6">'
                  '<div><h1 class="text-2xl font-bold tracking-tight text-slate-900">%s</h1>%s</div>%s</main></body></html>'
                  % (esc(title), nav, esc(title), subtitle_html, body))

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
        origin = self.headers.get("Origin")
        return origin is None or origin == "http://%s" % self.headers.get("Host", "")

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
        field = ('<label class="block"><span class="text-sm font-medium text-slate-700">%s</span>'
                 '<input class="mt-1 block w-full rounded-lg border border-slate-300 px-3 py-2 text-sm focus:border-sky-500 focus:outline-none" %s required></label>')
        self.page("Connexion",
                  '<div class="max-w-sm space-y-4">%s<form class="bg-white rounded-xl shadow-sm ring-1 ring-slate-200 p-6 space-y-4" method="post" action="/login">'
                  '%s%s<button class="%s w-full justify-center">Se connecter</button></form></div>'
                  % (result_box(False, msg) if msg else "",
                     field % ("Identifiant", 'name="user" autocomplete="username"'),
                     field % ("Mot de passe", 'name="password" type="password" autocomplete="current-password"'),
                     btn_class("primary")), code=code)

    def dashboard(self, sess):
        js = jobs()
        stats = (("Jobs", len(js), "text-slate-900"),
                 ("Dernier passage réussi", sum(j["last_status"] == "success" for j in js), "text-emerald-700"),
                 ("En échec", sum(j["last_status"] == "failure" for j in js), "text-red-700"),
                 ("En cours", sum(j["running"] == "oui" for j in js), "text-sky-700"))
        cards = "".join(
            '<div class="bg-white rounded-xl shadow-sm ring-1 ring-slate-200 p-4"><p class="text-sm text-slate-500">%s</p>'
            '<p class="mt-1 text-3xl font-semibold tracking-tight %s">%d</p></div>' % (esc(label), cls, n)
            for label, n, cls in stats)
        rows = "".join(
            '<tr class="hover:bg-slate-50">%s%s%s%s%s%s%s%s%s</tr>' % (
                td(link("/job?name=%s" % j["name"], j["name"])), td(badge(j["enabled"])), td(badge(j["protocol"]) if j["protocol"] == "multi" else esc(j["protocol"])),
                td(esc(j["schedule"]), "font-mono text-xs"), td(esc(j["last_end"]), "text-slate-500"), td(badge(j["last_status"])),
                td(esc(j["last_rc"])), td(badge(j["cron"])), td(badge(j["running"]) if j["running"] == "oui" else badge("-", "non")))
            for j in js)
        self.page("Jobs", '<div class="grid grid-cols-2 md:grid-cols-4 gap-4">%s</div>%s' % (
            cards, card("Sauvegardes", table(("Job", "Actif", "Protocole", "Planification", "Dernière exécution", "Résultat",
                                               "Code", "Cron", "En cours"), rows, "Aucun job : lancez « vaultsync setup ».")
                        )), sess)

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
        buttons = [("run", "Lancer maintenant", "primary"), ("dry-run", "Dry-run", "secondary"),
                   ("test-success", "Tester on_success", "secondary"), ("test-failure", "Tester on_failure", "secondary"),
                   ("disable", "Désactiver", "secondary") if j["enabled"] == "oui" else ("enable", "Activer", "primary"),
                   ("uninstall-preview", "Retirer la tâche cron", "danger") if j["cron"] == "oui"
                   else ("install-preview", "Installer la tâche cron", "secondary")]
        logs = self.job_logs(name)[:50]
        loglist = "".join('<li class="px-4 py-2 hover:bg-slate-50 font-mono text-xs">'
                          '<a class="text-sky-700 hover:underline" href="/log?job=%s&amp;file=%s">%s</a></li>'
                          % (esc(name), esc(f), esc(f)) for f in logs)
        summary = ('<div class="mt-2 flex flex-wrap items-center gap-2 text-sm text-slate-600">'
                   'Actif %s · Dernier résultat %s · Cron %s · <span class="font-mono text-xs">%s</span></div>'
                   % (badge(j["enabled"]), badge(j["last_status"]), badge(j["cron"]), esc(j["schedule"])))
        self.page("Job %s" % name,
                  '%s%s<div class="grid grid-cols-1 md:grid-cols-2 gap-6">%s%s</div>'
                  % (card("Actions", '<div class="p-4 flex flex-wrap gap-2">%s</div>'
                          % "".join(self.action_button(sess, name, a, l, k) for a, l, k in buttons)),
                     self.targets_table(j),
                     card("Paramètres", pre(conf or err)),
                     card("Exécutions récentes", '<ul class="divide-y divide-slate-100 max-h-96 overflow-auto">%s</ul>'
                          % (loglist or '<li class="px-4 py-3 text-sm text-slate-500">aucune</li>'))),
                  sess, subtitle_html=summary)

    def targets_table(self, j):
        """Détail par destination d'un job à destinations multiples (vide sinon)."""
        if j["protocol"] != "multi":
            return ""
        rc, out, _ = vs(["status", j["name"], "--porcelain"], timeout=60)
        keys = ("dest", "path", "mode", "protocol", "server", "status", "rc", "end")
        rows = [dict(zip(keys, l.split("\t"))) for l in out.splitlines() if l.count("\t") >= 7] if rc == 0 else []
        body = "".join(
            '<tr class="hover:bg-slate-50">%s%s%s%s%s%s%s%s</tr>' % (
                td(link("/dests#%s" % r["dest"], r["dest"])), td(esc(r["path"]), "font-mono text-xs"),
                td(esc(r["mode"]), "font-mono text-xs"), td(esc(r["protocol"])), td(esc(r["server"])),
                td(badge(r["status"])), td(esc(r["rc"])), td(esc(r["end"]), "text-slate-500"))
            for r in rows)
        return card("Destinations", table(("Destination", "Dossier", "Mode", "Protocole", "Serveur", "Dernier résultat",
                                           "Code", "Fin"), body, "Aucune destination lisible"))

    def dests(self):
        rc, out, _ = vs(["dest", "list", "--porcelain"], timeout=60)
        keys = ("name", "protocol", "server", "jobs", "encrypt", "fingerprint")
        return [dict(zip(keys, l.split("\t"))) for l in out.splitlines() if l.count("\t") >= 5] if rc == 0 else []

    def dests_page(self, sess):
        rows = []
        for d in self.dests():
            jl = ", ".join(link("/job?name=%s" % n, n) for n in d["jobs"].split(",") if NAME_RE.match(n))
            rows.append('<tr id="%s" class="hover:bg-slate-50">%s%s%s%s%s%s%s</tr>' % (
                esc(d["name"]), td('<span class="font-semibold text-slate-900">%s</span>' % esc(d["name"])),
                td(esc(d["protocol"])), td(esc(d["server"])), td(jl or '<span class="text-slate-400">aucun</span>'),
                td(badge("oui", "archives chiffrées") if d["encrypt"] == "gpg" else badge("-", "non")),
                td('<code class="font-mono text-xs text-slate-600 break-all">%s</code>' % esc(d["fingerprint"]), "whitespace-normal min-w-48"),
                td(self.dest_button(sess, d["name"]))))
        self.page("Destinations",
                  card("Serveurs de destination", table(("Destination", "Protocole", "Serveur", "Jobs", "Chiffrement",
                                                         "Empreinte du serveur", ""), "".join(rows), "Aucune destination")) +
                  '<p class="text-sm text-slate-500">Création et modification : <code class="font-mono text-xs bg-slate-100 rounded-md px-2 py-0.5">'
                  'vaultsync dest add &lt;nom&gt;</code> sur le serveur : la clé du serveur doit être vérifiée par une personne.</p>', sess)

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

    INPUT = "rounded-lg border border-slate-300 bg-white px-3 py-1.5 text-sm focus:border-sky-500 focus:outline-none"

    def filter_form(self, hidden, q):
        opts = "".join('<option value="%s"%s>%s</option>' % (l, " selected" if q.get("level") == l else "", l or "tous niveaux") for l in LEVELS)
        return ('<form method="get" class="p-4 flex flex-wrap items-center gap-2">%s<select class="%s" name="level">%s</select>'
                '<input class="%s flex-1" name="q" value="%s" placeholder="texte à chercher">'
                '<button class="%s">Filtrer</button></form>'
                % (hidden, self.INPUT, opts, self.INPUT, esc(q.get("q", "")), btn_class("primary")))

    def log_page(self, sess, q):
        name, f = q.get("job", ""), q.get("file", "")
        if not NAME_RE.match(name) or not LOGFILE_RE.match(f) or f not in self.job_logs(name):
            return self.page("Log introuvable", result_box(False, "Log introuvable."), sess, 404)
        text = self.filtered(os.path.join(LOG_DIR, "jobs", name, f), q, 5000)
        hidden = '<input type="hidden" name="job" value="%s"><input type="hidden" name="file" value="%s">' % (esc(name), esc(f))
        self.page("Log %s" % f, card("Filtrer", self.filter_form(hidden, q), link("/job?name=%s" % name, "← retour au job"))
                  + card("Contenu", pre(text or "")), sess)

    def global_log(self, sess, q):
        job = q.get("job", "")
        if job and not NAME_RE.match(job):
            job = ""
        text = self.filtered(os.path.join(LOG_DIR, "vaultsync.log"), q, 2000) or ""
        if job:
            text = "".join(l for l in text.splitlines(True) if "[%s]" % job in l)
        hidden = '<input class="%s" name="job" value="%s" placeholder="job">' % (self.INPUT, esc(job))
        self.page("Log global", card("Filtrer", self.filter_form(hidden, q)) + card("Contenu", pre(text)), sess)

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
        if locked:
            self.log_message("connexion refusée : %s verrouillée", ip)
            return self.login_page("Trop de tentatives : réessayez dans 15 minutes.", 429)
        user = data.get("user", "")
        if not check_password(user, data.get("password", "")):
            with lock:
                fails.setdefault(ip, []).append(now)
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
