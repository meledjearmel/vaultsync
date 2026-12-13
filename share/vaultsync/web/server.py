# vaultsync-web : serveur de consultation et de pilotage (lancé par vaultsync web start)
import hashlib, hmac, http.server, json, os, re, secrets, socket, ssl, subprocess, sys, tempfile, threading, time, urllib.parse

# python3 -I ignore le dossier du script : modules voisins chargés explicitement
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import forms
from ui import BADGES, PROTOCOLS, ago, human_kb, badge, btn_class, card, esc, icon, link, log_name, pre, result_box, schedule_text, state

SCRIPT = os.environ["VS_SCRIPT"]
CONFIG = os.environ["VS_CONFIG"]
PASSWD = os.environ["VS_PASSWD"]
LOG_DIR = os.environ["VS_LOG_DIR"]
BIND = os.environ["VS_BIND"]
PORT = int(os.environ["VS_PORT"])
TLS = os.environ.get("VS_TLS", "")  # certificat et clé (PEM) ; vide : HTTP
SECURE = "; Secure" if TLS else ""
HOST_KEY_RE = re.compile(r"^(ssh|ecdsa|sk)-[A-Za-z0-9@.-]+ [A-Za-z0-9+/=]+$")
SESSION_IDLE, SESSION_MAX = 1800, 43200
MAX_FAILS, FAIL_WINDOW, LOCKOUT = 5, 900, 900
NAME_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$")
LOGFILE_RE = re.compile(r"^[0-9]{8}-[0-9]{6}-[0-9]+(\.[a-z-]+)?\.log$")
LEVELS = ("", "INFO", "WARN", "ERROR")
ACTIONS = {
    # action -> (argv, libellé, synchrone)
    "dry-run": (["dry-run"], "dry-run", True),
    "run": (["run"], "exécution", False),
    "verify": (["verify"], "test de restauration", False),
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
# Sessions gardées sur disque (fichier 600) : un redémarrage de la page ne
# déconnecte personne. Seule l'empreinte SHA-256 du jeton y figure, jamais le
# jeton du cookie. Une session meurt si le mot de passe du compte change.
SESSION_FILE = os.environ.get("VS_SESSIONS") or os.path.join(os.path.dirname(os.path.abspath(__file__)), "sessions.json")


def token_key(token):
    return hashlib.sha256(token.encode()).hexdigest()


def password_stamp(user):
    """Empreinte courte du hachage enregistré : change avec le mot de passe."""
    try:
        with open(PASSWD, encoding="utf-8") as f:
            for line in f:
                u, _, h = line.rstrip("\n").partition(":")
                if u == user:
                    return hashlib.sha256(h.encode()).hexdigest()[:16]
    except OSError:
        pass
    return None


def sessions_save():
    """À appeler avec lock tenu."""
    tmp = SESSION_FILE + ".tmp"
    try:
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump({k: {x: s[x] for x in ("user", "csrf", "created", "last", "pw")} for k, s in sessions.items()}, f)
        os.replace(tmp, SESSION_FILE)
    except OSError as e:
        sys.stderr.write("sessions non enregistrées : %s\n" % e)


def sessions_load():
    now = time.time()
    try:
        with open(SESSION_FILE, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError):
        return
    for k, s in data.items() if isinstance(data, dict) else ():
        try:
            if (re.fullmatch(r"[0-9a-f]{64}", k) and now - s["last"] <= SESSION_IDLE and now - s["created"] <= SESSION_MAX
                    and s["pw"] == password_stamp(s["user"])):
                sessions[k] = {x: s[x] for x in ("user", "csrf", "created", "last", "pw")}
        except (KeyError, TypeError):
            continue
# sous-commandes lancées sans terminal : aucune question (ex. proposition de clé SSH)
ENV = dict(os.environ, VAULTSYNC_NONINTERACTIVE="1")
# Feuille de style (voir style.css) : copiée à côté de
# server.py par « vaultsync web start » ; repli minimal si elle manque.
try:
    with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "style.css"), encoding="utf-8") as _f:
        CSS = _f.read()
except OSError:
    CSS = "body{font-family:system-ui,sans-serif;margin:1em}table{border-collapse:collapse}td,th{border:1px solid #ccc;padding:4px}"

def vs(args, timeout=900, values=None):
    """Lance une commande vaultsync ; values (dict) est envoyé sur son entrée, une ligne cle=valeur par champ."""
    stdin = {"stdin": subprocess.DEVNULL} if values is None else {"input": "".join("%s=%s\n" % kv for kv in values.items())}
    return vs_raw(args, timeout, stdin)


def vs_raw(args, timeout, stdin):
    try:
        p = subprocess.run(["/bin/sh", SCRIPT, "-c", CONFIG] + args, **stdin,
                           capture_output=True, text=True, timeout=timeout, env=ENV)
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired:
        return 124, "", "délai dépassé"


def jobs():
    rc, out, _ = vs(["list", "--porcelain"], timeout=60)
    keys = ("name", "enabled", "protocol", "schedule", "last_end", "last_status", "last_rc", "cron", "running", "last_log", "mode")
    return [dict(zip(keys, l.split("\t"))) for l in out.splitlines() if l.count("\t") >= 10] if rc == 0 else []


def messages(err):
    """Messages d'erreur de vaultsync, sans leur préfixe."""
    return "\n".join(re.sub(r"^vaultsync\s?: (config \[[^]]*\]: )?", "", l) for l in err.splitlines() if l.strip())


# Rôles : lecture < operateur (lancer, restaurer, activer) < admin (tout modifier)
ROLES = {"lecture": 0, "operateur": 1, "admin": 2}
ROLE_LABELS = (("lecture", "Lecture : consulter"), ("operateur", "Opérateur : + lancer, restaurer, activer"),
               ("admin", "Admin : + modifier, comptes, réglages"))
OPERATOR_ACTIONS = ("run", "dry-run", "enable", "disable", "verify")
VERIFY_LABELS = {"ok": ("success", "relisible"), "failure": ("failure", "en échec"), "skipped": ("warn", "non vérifié")}


def accounts():
    """[(utilisateur, rôle)] ; sans rôle (anciens comptes) : admin"""
    out = []
    try:
        with open(PASSWD, encoding="utf-8") as f:
            for line in f:
                p = line.rstrip("\n").split(":")
                if len(p) >= 2 and p[0]:
                    out.append((p[0], p[2] if len(p) > 2 and p[2] in ROLES else "admin"))
    except OSError:
        pass
    return out


def role_of(user):
    return dict(accounts()).get(user)


def can(sess, need):
    r = role_of(sess["user"]) if sess else None
    return r is not None and ROLES[r] >= ROLES[need]


def check_password(user, pw):
    found = None
    try:
        with open(PASSWD, encoding="utf-8") as f:
            for line in f:
                u, _, h = line.rstrip("\n").partition(":")
                if u == user:
                    found = h.split(":")[0]
    except OSError:
        pass
    algo, it, salt, digest = (found or "pbkdf2_sha256$600000$00$00").split("$")
    calc = hashlib.pbkdf2_hmac("sha256", pw.encode(), bytes.fromhex(salt), int(it)).hex()
    return found is not None and hmac.compare_digest(calc, digest)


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
            cur = "/dests" if cur.startswith("/dest") else "/" if cur.startswith(("/job", "/log")) and cur != "/logs" or cur == "/action" else cur
            links = "".join('<a class="nav-link" href="%s"%s>%s%s</a>' % (href, ' aria-current="page"' if cur == href else "", icon(ic), label)
                            for href, ic, label in (("/", "jobs", "Jobs"), ("/dests", "dests", "Destinations"), ("/logs", "logs", "Journal"),
                                                    ("/settings", "settings", "Réglages")) + ((("/users", "settings", "Comptes"),) if can(sess, "admin") else ()))
            side = ('<aside class="side">%s<nav class="nav">%s</nav><form class="side-foot" method="post" action="/logout">%s'
                    '<span class="side-user">%s</span><button class="nav-link">%sDéconnexion</button></form></aside>'
                    % (brand, links, self.csrf_field(sess), esc("%s (%s)" % (sess["user"], role_of(sess["user"]))), icon("logout")))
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
        key = token_key(m.group(1))
        with lock:
            s = sessions.get(key)
            now = time.time()
            if not s or now - s["last"] > SESSION_IDLE or now - s["created"] > SESSION_MAX or s["pw"] != password_stamp(s["user"]):
                if sessions.pop(key, None):
                    sessions_save()
                return None
            if now - s["last"] > 60:  # écriture sur disque au plus une fois par minute
                s["last"] = now
                sessions_save()
            s["token"] = m.group(1)
            return s

    def form(self):
        big = urllib.parse.urlsplit(self.path).path == "/config/import"
        n = int(self.headers.get("Content-Length") or 0)
        if n > (524288 if big else 16384):
            return None
        data = {k: v[0] for k, v in urllib.parse.parse_qs(self.rfile.read(n).decode("utf-8", "replace")).items()}
        # un retour à la ligne ajouterait une clé à la configuration (sauf le fichier importé, validé en entier)
        return None if any(re.search(r"[\x00-\x1f\x7f]", v) for k, v in data.items()
                           if not (big and k == "config" and not re.search(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]", v))) else data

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
        need = "admin" if url.path in ("/job/new", "/job/edit", "/dest/new", "/dest/edit", "/users", "/config/export") else \
            "operateur" if url.path == "/job/restore" else "lecture"
        if not can(sess, need):
            return self.forbidden(sess)
        if url.path == "/users":
            return self.users_page(sess)
        if url.path == "/config/export":
            rc, out, err = vs(["config", "export"], 60)
            if rc:
                return self.settings(sess, messages(err))
            self.log_message("configuration exportée par %r", sess["user"])
            return self.send(200, out, "text/plain; charset=utf-8",
                             headers=[("Content-Disposition", 'attachment; filename="vaultsync-%s.conf"' % time.strftime("%Y%m%d"))])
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
        if url.path == "/job/new":
            if q.get("kind") not in ("files", "db"):
                return self.job_kind_page(sess)
            return self.job_edit(sess, "", {}, new=True, kind=q["kind"])
        if url.path == "/job/edit":
            return self.job_edit(sess, q.get("name", ""))
        if url.path == "/dest/new":
            return self.dest_edit(sess, "", {}, new=True)
        if url.path == "/dest/edit":
            return self.dest_edit(sess, q.get("name", ""), saved="saved" in q)
        if url.path == "/settings":
            return self.settings(sess)
        if url.path == "/job/restore":
            return self.restore_page(sess, q.get("name", ""))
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
            card("Jobs", '<ul class="rows">%s</ul>' % (rows or '<li class="empty">Ajoute une destination, puis crée ta première sauvegarde.</li>'))), sess,
                  actions_html='<a class="%s" href="/job/new">Nouvelle sauvegarde</a>' % btn_class("primary") if can(sess, "admin") else "")

    def find_job(self, name):
        if not NAME_RE.match(name or ""):
            return None
        return next((j for j in jobs() if j["name"] == name), None)

    def forbidden(self, sess):
        self.log_message("accès refusé à %s pour %r", urllib.parse.urlsplit(self.path).path, sess["user"])
        return self.page("Accès refusé", result_box(False, "Votre rôle (%s) ne permet pas cette action. Demandez à un admin." % role_of(sess["user"])), sess, 403)

    def action_button(self, sess, job, action, label, kind="secondary"):
        if not can(sess, "operateur" if action in OPERATOR_ACTIONS else "admin"):
            return ""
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
        runs = self.history(name, 50)
        seen = {r["file"] for r in runs}
        loglist = self.history_rows(runs, False) + "".join('<li><a class="row-link" href="/log?job=%s&amp;file=%s">%s</a></li>'
                          % (esc(name), esc(f), esc(log_name(f))) for f in self.job_logs(name)[:50] if f not in seen)
        summary = '<p class="summary">%s %s <span>%s</span></p>' % (badge(state(j)), ago(j["last_end"]), esc(schedule_text(j["schedule"])))
        self.page(name,
                  '<div class="split"><div class="stack">%s%s%s%s</div><div class="stack">%s</div></div>'
                  % (self.targets_table(j), self.usage_card(name) + self.verify_card(sess, name),
                     card("Exécutions récentes", '<ul class="rows scroll">%s</ul>' % (loglist or '<li class="empty">Aucune exécution pour le moment.</li>')),
                     card("Paramètres", '<dl class="params">%s</dl>' % params if params else pre(err)),
                     (card("Gestion", '<ul class="rows">%s</ul>' % manage, '<a class="link" href="/job/edit?name=%s">Modifier</a>' % esc(name))
                      + self.copy_box(sess, name)
                      + self.delete_box(sess, "/job/delete", name, "Supprimer ce job", "Le job et sa tâche cron seront supprimés. Les sauvegardes déjà envoyées sont conservées.")) if can(sess, "admin") else ""),
                  sess, subtitle_html=summary,
                  actions_html=('<a class="%s" href="/job/restore?name=%s">Restaurer</a>' % (btn_class(), esc(name)) if can(sess, "operateur") else "")
                  + self.action_button(sess, name, "dry-run", "Simuler") + self.action_button(sess, name, "run", "Lancer maintenant", "primary"))

    # --- restauration : toujours dans un dossier neuf, rien n'est écrasé ---
    def restore_page(self, sess, name, error=""):
        if not self.find_job(name):
            return self.page("Job inconnu", result_box(False, "Ce job n'existe pas."), sess, 404)
        rc, out, err = vs(["restore", "list", name], timeout=180)
        points = [l.split("\t", 1) for l in out.splitlines() if "\t" in l]
        if rc != 0 or not points:
            body = result_box(False, messages(err) or "Aucune sauvegarde trouvée sur les destinations de ce job.")
            return self.page("Restaurer " + name, body + "<p>%s</p>" % link("/job?name=%s" % name, "← retour au job"), sess, 400 if rc else 200)

        def label(p):
            if p == "current":
                return "Dernière copie (ancien incrémental, current/)"
            m = re.search(r"(\d{4})(\d\d)(\d\d)-(\d\d)(\d\d)", p)
            when = " du %s/%s/%s à %s:%s UTC" % (m.group(3), m.group(2), m.group(1), m.group(4), m.group(5)) if m else ""
            if p.startswith("incremental/"):
                return "Incrémentale" + when
            return ("Archive%s%s" % (when, " (chiffrée)" if p.endswith(".gpg") else "")) if p.startswith("archives/") else "Copie complète" + when
        rows = "".join('<label class="check"><input type="radio" name="point" value="%s|%s" required%s>%s <span class="sub">%s</span></label>'
                       % (esc(d), esc(p), " checked" if i == 0 else "", esc(label(p)), esc("sur " + d if d != "-" else p))
                       for i, (d, p) in enumerate(points))
        body = (forms.field("Sauvegarde à restaurer", '<div class="stack">%s</div>' % rows) +
                forms.field("Dossier de restauration", forms.text("dir", "", 'pattern="/.*" placeholder="vide : un dossier neuf dans le dossier d\'état"'),
                            "Doit être neuf ou vide : rien n'est écrasé. Compare ensuite, puis recopie ce dont tu as besoin."))
        hidden = self.csrf_field(sess) + '<input type="hidden" name="name" value="%s">' % esc(name)
        dbform = ""
        jv = self.show_values(["show", name]) or {}
        if jv.get("db_type"):
            names = jv.get("db_names", "") if jv.get("db_names", "all") != "all" else ""
            dbbody = (forms.field("Sauvegarde à utiliser", '<div class="stack">%s</div>' % rows) +
                      forms.field("Base à restaurer", forms.text("base", "", 'required pattern="[A-Za-z0-9_]{1,63}" autocomplete="off"'),
                                  "Nom de la base d'origine" + (" : " + names if names else "")) +
                      forms.field("Nouvelle base", forms.text("new", "", 'pattern="[A-Za-z0-9_]{1,63}" placeholder="vide : base_restauree_date"'),
                                  "Toujours une base neuve, qui ne doit pas exister : la base en service n'est jamais modifiée."))
            dbform = "<h2>Restaurer une base de données</h2>" + forms.form("/job/restore-db", hidden, dbbody, "Restaurer la base", "/job?name=" + name)
        self.page("Restaurer " + name, (result_box(False, error) if error else "") +
                  forms.form("/job/restore", hidden, body, "Restaurer les fichiers", "/job?name=" + name) + dbform, sess, 400 if error else 200)

    def restore_db_start(self, sess, data):
        name, (dest, _, point) = data.get("name", ""), data.get("point", "").partition("|")
        base, new = data.get("base", "").strip(), data.get("new", "").strip()
        if not self.find_job(name):
            return self.page("Job inconnu", result_box(False, "Ce job n'existe pas."), sess, 404)
        if not re.fullmatch(r"-|[A-Za-z0-9_-]{1,64}", dest) or not re.fullmatch(r"[A-Za-z0-9_./-]{1,200}", point) or ".." in point:
            return self.restore_page(sess, name, "Choisis une sauvegarde dans la liste.")
        if not re.fullmatch(r"[A-Za-z0-9_]{1,63}", base) or (new and not re.fullmatch(r"[A-Za-z0-9_]{1,63}", new)):
            return self.restore_page(sess, name, "Noms de base : lettres, chiffres et _ uniquement.")
        if new == base:
            return self.restore_page(sess, name, "La restauration va dans une base neuve : choisis un autre nom que la base d'origine.")
        self.log_message("restauration de la base %s du job %s (%s %s) par %r", base, name, dest, point, sess["user"])
        subprocess.Popen(["/bin/sh", SCRIPT, "-q", "-c", CONFIG, "restore-db", name, dest, point, base] + ([new] if new else []),
                         stdin=subprocess.DEVNULL, env=ENV, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        self.page("Restauration de la base lancée", result_box(True, "La base %s est importée en arrière-plan dans une nouvelle base. Le résultat et son nom "
                                                               "apparaissent dans « Exécutions récentes » (fichier .restore)." % base)
                  + "<p>%s</p>" % link("/job?name=%s" % name, "← retour au job"), sess)

    def restore_start(self, sess, data):
        name, (dest, _, point), target = data.get("name", ""), data.get("point", "").partition("|"), data.get("dir", "").strip()
        if not self.find_job(name):
            return self.page("Job inconnu", result_box(False, "Ce job n'existe pas."), sess, 404)
        if not re.fullmatch(r"-|[A-Za-z0-9_-]{1,64}", dest) or not re.fullmatch(r"[A-Za-z0-9_./-]{1,200}", point) or ".." in point:
            return self.restore_page(sess, name, "Choisis une sauvegarde dans la liste.")
        if target and (not target.startswith("/") or any(c in target for c in "\n\r\0") or "/../" in target + "/"):
            return self.restore_page(sess, name, "Le dossier doit être un chemin complet, par exemple /srv/restauration.")
        self.log_message("restauration de %s (%s %s) par %r", name, dest, point, sess["user"])
        subprocess.Popen(["/bin/sh", SCRIPT, "-q", "-c", CONFIG, "restore", name, dest, point] + ([target] if target else []),
                         stdin=subprocess.DEVNULL, env=ENV, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        self.page("Restauration lancée", result_box(True, "La restauration tourne en arrière-plan. Son déroulement et le dossier final apparaissent dans « Exécutions récentes » (fichier .restore)."
                                                    ) + "<p>%s</p>" % link("/job?name=%s" % name, "← retour au job"), sess)

    def usage(self, job=None):
        rc, out, _ = vs(["usage", "--porcelain"] + ([job] if job else []), timeout=60)
        keys = ("job", "dest", "size", "free", "delta", "at")
        return [dict(zip(keys, l.split("\t"))) for l in out.splitlines() if l.count("\t") >= 5] if rc == 0 else []

    def verify_card(self, sess, name):
        rc, out, _ = vs(["verify", "--last", name], timeout=60)
        p = out.rstrip("\n").split("\t") if rc == 0 and out.count("\t") >= 2 else None
        if p:
            kind, label = VERIFY_LABELS.get(p[0], ("warn", p[0]))
            body = '<div class="p-4 stack"><p>%s %s</p><p class="sub">%s</p></div>' % (badge(kind, label), ago(p[1]), esc(p[2]))
        else:
            body = '<p class="empty">Jamais testée : relit quelques fichiers de la dernière sauvegarde et les compare aux originaux.</p>'
        return card("Test de restauration", body, self.action_button(sess, name, "verify", "Tester maintenant"))

    def usage_card(self, name):
        rows = self.usage(name)
        if not rows:
            return ""
        def delta(d):
            if d in ("", "-"):
                return "première mesure"
            return ("+" if int(d) >= 0 else "−") + human_kb(abs(int(d))) + " en 7 jours"
        body = "".join('<li class="target"><div class="min-w-0"><p>%s</p><p class="sub">%s</p></div><div><p><strong>%s</strong></p><p class="sub">%s</p></div>'
                       '<div class="job-last"><span class="sub">%s</span></div></li>' % (
                           esc(r["dest"] if r["dest"] != "-" else "destination du job"), "libre : " + human_kb(r["free"]) if r["free"] != "-" else "",
                           human_kb(r["size"]), esc(delta(r["delta"])), ago(time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(int(r["at"])))))
                       for r in rows)
        return card("Espace utilisé", '<ul class="rows">%s</ul>' % body)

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
        cards, used, free = [], {}, {}
        for r in self.usage():
            used[r["dest"]] = used.get(r["dest"], 0) + int(r["size"])
            if r["free"] != "-":
                free[r["dest"]] = r["free"]
        for d in self.dests():
            jl = ", ".join(link("/job?name=%s" % n, n) for n in d["jobs"].split(",") if NAME_RE.match(n))
            cards.append('<section class="card dest" id="%s"><div class="card-head"><div class="min-w-0"><h2>%s</h2><p class="sub">%s, %s</p></div><div class="flex flex-wrap gap-2">%s</div></div>'
                         '<dl class="params"><div><dt>Jobs</dt><dd>%s</dd></div><div><dt>Archives</dt><dd>%s</dd></div>'
                         '<div><dt>Espace utilisé</dt><dd>%s</dd></div>'
                         '<div><dt>Empreinte</dt><dd><code>%s</code></dd></div></dl></section>' % (
                             esc(d["name"]), esc(d["name"]), esc(PROTOCOLS.get(d["protocol"], d["protocol"])), esc(d["server"]),
                             self.dest_button(sess, d["name"]) + '<a class="%s" href="/dest/edit?name=%s">Modifier</a>' % (btn_class(), esc(d["name"])) if can(sess, "admin") else "", jl or "aucun",
                             badge("oui", "chiffrées") if d["encrypt"] == "gpg" else "non chiffrées",
                             (human_kb(used[d["name"]]) + (", libre : " + human_kb(free[d["name"]]) if d["name"] in free else "")) if d["name"] in used else "pas encore mesuré",
                             esc(d["fingerprint"])))
        self.page("Destinations", '<div class="grid-cards">%s</div>' % "".join(cards) if cards else card("", '<p class="empty">Aucune destination pour le moment.</p>'),
                  sess, actions_html='<a class="%s" href="/dest/new">Nouvelle destination</a>' % btn_class("primary") if can(sess, "admin") else "")

    # --- création, modification, suppression ---
    def delete_box(self, sess, action, name, label, text):
        return ('<details class="card"><summary class="card-head">%s</summary><form class="stack p-4" method="post" action="%s">%s'
                '<input type="hidden" name="name" value="%s"><p>%s</p><button class="%s">Confirmer la suppression</button></form></details>'
                % (esc(label), action, self.csrf_field(sess), esc(name), esc(text), btn_class("danger")))

    def copy_box(self, sess, name):
        return ('<details class="card"><summary class="card-head">Dupliquer ce job</summary><form class="stack p-4" method="post" action="/job/copy">%s'
                '<input type="hidden" name="name" value="%s"><p>Mêmes réglages (destinations, mode, planification, exclusions, base de données), '
                'dans un autre dossier. La copie est créée désactivée : vérifie sa source avant de l’activer.</p>%s<button class="%s">Dupliquer</button></form></details>'
                % (self.csrf_field(sess), esc(name), forms.field("Nom du nouveau job", forms.text(
                    "new_name", "", 'required pattern="[A-Za-z0-9_][A-Za-z0-9_-]{0,63}"')), btn_class()))

    def job_copy(self, sess, data):
        name, new = data.get("name", ""), data.get("new_name", "")
        if not NAME_RE.match(name) or not NAME_RE.match(new):
            return self.page("Copie refusée", result_box(False, "Nom invalide : lettres, chiffres, _ et - uniquement."), sess, 400)
        rc, _, err = vs(["job", "copy", name, new], 60)
        if rc != 0:
            return self.page("Copie refusée", result_box(False, messages(err)), sess, 400)
        self.log_message("job %s dupliqué en %s par %r", name, new, sess["user"])
        self.redirect("/job/edit?name=" + new)

    def show_values(self, args):
        rc, out, err = vs(args, timeout=60)
        return dict(l.split("=", 1) for l in out.splitlines() if re.match(r"[a-z_]+=", l)) if rc == 0 else None

    def job_kind_page(self, sess):
        def choice(kind, title, text):
            return ('<a class="card stack p-6 choice" href="/job/new?kind=%s"><strong>%s</strong><span class="sub">%s</span></a>' % (kind, esc(title), esc(text)))
        self.page("Nouvelle sauvegarde", '<div class="choices">%s%s</div>' % (
            choice("files", "Fichiers et dossiers", "Un dossier de ce serveur : site web, documents, configuration…"),
            choice("db", "Bases de données", "MariaDB / MySQL ou PostgreSQL : chaque base choisie est exportée dans son propre fichier, puis envoyée.")), sess)

    def job_edit(self, sess, name, values=None, new=False, error="", kind=None, dbs=None, probe=None):
        dests = self.dests()
        if new and not dests:
            return self.page("Nouvelle sauvegarde", card("", '<div class="stack p-6"><p>Indique d\'abord où envoyer les sauvegardes.</p><p><a class="%s" href="/dest/new">Ajouter une destination</a></p></div>'
                                                         % btn_class("primary")), sess)
        if not new:
            saved = self.show_values(["show", name]) if NAME_RE.match(name) else None
            if saved is None:
                return self.page("Job inconnu", result_box(False, "Ce job n'existe pas."), sess, 404)
            values = dict(saved, **(values or {}))
            kind = kind or ("db" if saved.get("db_type") else "files")
        kind = kind if kind in ("files", "db") else "files"
        own = not new and not saved.get("destinations")
        title = ("Nouvelle sauvegarde de bases de données" if kind == "db" else "Nouvelle sauvegarde de fichiers") if new else "Modifier %s" % name
        self.page(title, (result_box(False, error) if error else "") +
                  forms.job_form(self.csrf_field(sess), name, values, dests, new, own, kind, dbs, probe),
                  sess, 400 if error else 200)

    def db_probe(self, sess, data):
        name, new = data.get("name", ""), data.get("new") == "1"
        own = not new and not (self.show_values(["show", name]) or {}).get("destinations") if NAME_RE.match(name) else False
        values = forms.job_values(dict(data, kind="db"), self.dests(), own)
        params = {k: values.get(k, "") for k in ("db_type", "db_host", "db_port", "db_user", "db_password")}
        if not new and NAME_RE.match(name):
            params["job"] = name
        rc, out, err = vs(["db", "probe"], 60, params)
        if rc != 0:
            return self.job_edit(sess, name, values, new, kind="db", dbs=None, probe=(False, messages(err)))
        dbs = [l.strip() for l in out.splitlines() if l.strip()]
        msg = "Connexion réussie : %d base(s) trouvée(s). Coche celles à sauvegarder." % len(dbs) if dbs else "Connexion réussie, mais aucune base à sauvegarder sur ce serveur."
        self.job_edit(sess, name, values, new, kind="db", dbs=dbs, probe=(True, msg))

    def job_save(self, sess, data):
        name, new = data.get("name", ""), data.get("new") == "1"
        own = not new and not (self.show_values(["show", name]) or {}).get("destinations") if NAME_RE.match(name) else False
        values = forms.job_values(data, self.dests(), own)
        kind = "db" if data.get("kind") == "db" else "files"
        if not NAME_RE.match(name):
            return self.job_edit(sess, name, values, new, "Nom invalide : lettres, chiffres, _ et - uniquement.", kind)
        if kind == "db" and not values.get("db_names"):
            return self.job_edit(sess, name, values, new, "Coche au moins une base (ou « Toutes les bases »).", kind)
        rc, _, err = vs(["job", "put"] + (["--new"] if new else []) + [name], 60, values)
        if rc != 0:
            return self.job_edit(sess, name, values, new, messages(err), kind)
        self.log_message("job %s enregistré par %r", name, sess["user"])
        self.redirect("/job?name=" + name)

    def dest_edit(self, sess, name, values=None, new=False, error="", saved=False):
        extra = ""
        if not new:
            old = self.show_values(["dest", "show", name]) if NAME_RE.match(name) else None
            if old is None:
                return self.page("Destination inconnue", result_box(False, "Cette destination n'existe pas."), sess, 404)
            values = dict(old, **(values or {}))
            if old.get("smb_mount") and not old.get("smb_share"):
                return self.page(name, card("", '<p class="p-4">Partage monté sur le serveur : modifie-le avec <code>vaultsync dest add %s</code>.</p>' % esc(name)), sess)
            if old.get("protocol") in ("ssh", "sftp"):
                rc, key, _ = vs(["dest", "pubkey", name], 30)
                if rc == 0:
                    extra = card("Clé à autoriser sur le serveur de destination", '<div class="stack p-4"><p>Ajoute cette ligne au fichier '
                                 '<code>~/.ssh/authorized_keys</code> du compte <strong>%s</strong> :</p>%s</div>' % (esc(old.get("user", "")), pre(key)))
            extra += self.delete_box(sess, "/dest/delete", name, "Supprimer cette destination", "Son mot de passe enregistré sera effacé. Les sauvegardes déjà envoyées sont conservées.")
        top = result_box(False, error) if error else result_box(True, "Destination enregistrée. Teste maintenant la connexion.") if saved else ""
        self.page("Nouvelle destination" if new else name, top + forms.dest_form(self.csrf_field(sess), name, values, new) + extra,
                  sess, 400 if error else 200, actions_html="" if new else self.dest_button(sess, name))

    def dest_save(self, sess, data):
        name, new = data.get("name", ""), data.get("new") == "1"
        values = forms.dest_values(data)
        shown = {k: v for k, v in values.items() if k not in ("password", "domain")}
        if not NAME_RE.match(name):
            return self.dest_edit(sess, name, shown, new, "Nom invalide : lettres, chiffres, _ et - uniquement.")
        if values["protocol"] in ("ssh", "sftp"):
            old = "" if new else (self.show_values(["dest", "show", name]) or {}).get("host_key", "")
            key = data.get("host_key", "")
            if not HOST_KEY_RE.match(key):
                rc, out, err = vs(["dest", "scan", "--", values["host"], values["port"] or "22"], 60)
                if rc != 0:
                    return self.dest_edit(sess, name, shown, new, messages(err))
                key, _, fp = out.strip().partition("\t")
                if key != old:
                    return self.confirm_key(sess, data, key, fp, bool(old))
            values["host_key"] = key
        rc, _, err = vs(["dest", "put"] + (["--new"] if new else []) + [name], 60, values)
        if rc != 0:
            return self.dest_edit(sess, name, shown, new, messages(err))
        self.log_message("destination %s enregistrée par %r", name, sess["user"])
        self.redirect("/dest/edit?name=%s&saved=1" % name)

    def confirm_key(self, sess, data, key, fp, changed):
        """Une personne compare l'empreinte avant que la clé du serveur soit enregistrée."""
        hidden = "".join('<input type="hidden" name="%s" value="%s">' % (esc(k), esc(v)) for k, v in data.items() if k not in ("password", "domain", "host_key"))
        warn = result_box(False, "La clé de ce serveur a changé depuis son enregistrement : réinstallation du serveur, ou interception.") if changed else ""
        self.page("Vérifier le serveur", warn + card("Empreinte de %s" % data.get("host", ""),
                  '<form class="stack p-6" method="post" action="/dest/save">%s<input type="hidden" name="host_key" value="%s"><p><code>%s</code></p>'
                  '<p>Compare-la avec celle affichée sur le serveur de destination :</p>%s<div class="flex flex-wrap gap-2">'
                  '<button class="%s">C\'est la même, enregistrer</button><a class="%s" href="/dests">Annuler</a></div></form>'
                  % (hidden, esc(key), esc(fp), pre("ssh-keygen -lf /etc/ssh/ssh_host_%s_key.pub" % (
                      "ed25519" if "ed25519" in key else "ecdsa" if key.startswith("ecdsa") else "rsa")), btn_class("primary"), btn_class())), sess)

    def do_delete(self, sess, data, kind):
        name = data.get("name", "")
        if not NAME_RE.match(name):
            return self.page("Action refusée", result_box(False, "Nom invalide."), sess, 400)
        rc, _, err = vs(["-y", kind, "rm", name], 60)
        if rc != 0:
            return self.page("Suppression refusée", result_box(False, messages(err)), sess, 400)
        self.log_message("%s %s supprimé par %r", kind, name, sess["user"])
        self.redirect("/" if kind == "job" else "/dests")

    def settings(self, sess, error="", ok=""):
        v = self.show_values(["global", "show"]) or {}
        num = 'type="number" min="%d" required'
        qh = (v.get("quiet_hours", "").split("-") + ["", ""])[:2] if v.get("quiet_hours") else ["", ""]
        general = (forms.field("Sauvegardes simultanées", forms.text("max_parallel", v.get("max_parallel", "1"), num % 1)) +
                   forms.field("Attente maximale d'une place (s)", forms.text("queue_timeout", v.get("queue_timeout", "7200"), num % 0)) +
                   forms.field("Conserver les logs (jours)", forms.text("log_retention_days", v.get("log_retention_days", "30"), num % 1)) +
                   forms.field("Débit maximal (Ko/s)", forms.text("bwlimit", v.get("bwlimit", "0"), num % 0),
                               "0 : illimité. Ex. 5000 pour environ 5 Mo/s. Sans effet avec un partage SMB non monté") +
                   '<div class="fields">%s%s</div><small class="sub">Aucune sauvegarde automatique ne démarre dans cette plage (ex. 08:00 à 18:00) ; '
                   'vide : aucune. « Lancer maintenant » reste possible.</small>' % (
                       forms.field("Heures calmes : de", forms.text("quiet_from", qh[0], 'type="time"')),
                       forms.field("à", forms.text("quiet_to", qh[1], 'type="time"'))) +
                   forms.check("catchup", "Rattraper au démarrage les sauvegardes manquées (serveur éteint à l'heure prévue)", v.get("catchup", "yes") == "yes") +
                   '<div class="fields">%s%s</div><small class="sub">Chaque semaine, relit des fichiers de chaque sauvegarde et les compare aux originaux ; '
                   'alerte en cas d\'échec. Vide : jamais.</small>' % (
                       forms.field("Test de restauration : le", forms.select("verify_day", (("", "jamais"),) + tuple(list(forms.DAYS.items())[:7]), (v.get("verify", "") + " ").split(" ")[0])),
                       forms.field("à", forms.text("verify_time", (v.get("verify", "") + " ").split(" ")[1], 'type="time"'))))
        alerts = (forms.field("Notification (ntfy ou webhook)", forms.text("notify_url", v.get("notify_url", ""), 'type="url" placeholder="https://ntfy.sh/mon-sujet-secret"'),
                              "Reçoit un message à chaque alerte ; vide : aucune") +
                  forms.field("E-mail", forms.text("notify_email", v.get("notify_email", ""), 'type="email" placeholder="admin@example.com"'),
                              "Envoyé avec sendmail ou mail sur ce serveur ; vide : aucun") +
                  forms.field("Prévenir", forms.select("notify_on", (("failure", "Seulement en cas d'échec"), ("always", "À chaque sauvegarde")), v.get("notify_on", "failure"))) +
                  forms.field("Résumé quotidien à", forms.text("summary_time", v.get("summary_time", ""), 'type="time"'),
                              "État de toutes les sauvegardes, retards compris, chaque jour à cette heure ; vide : aucun"))
        test = ('<form method="post" action="/notify-test" class="px-6 pb-6">%s<button class="%s">Envoyer une notification de test</button></form>'
                '<form method="post" action="/summary-send" class="px-6 pb-6">%s<button class="%s">Envoyer le résumé maintenant</button></form>'
                % (self.csrf_field(sess), btn_class(), self.csrf_field(sess), btn_class())) if v.get("notify_url") or v.get("notify_email") else ""
        pw = 'type="password" required %s'
        password = (forms.field("Mot de passe actuel", forms.text("current", "", pw % 'autocomplete="current-password"')) +
                    forms.field("Nouveau mot de passe", forms.text("password", "", pw % 'minlength="12" autocomplete="new-password"'), "12 caractères minimum") +
                    forms.field("Confirmation", forms.text("again", "", pw % 'minlength="12" autocomplete="new-password"')))
        box = lambda title, action, body, button: card(title, '<form class="stack p-6" method="post" action="%s">%s%s<div><button class="%s">%s</button></div></form>'
                                                       % (action, self.csrf_field(sess), body, btn_class("primary"), button))
        alert_box = box("Alertes", "/alerts", alerts, "Enregistrer")
        alert_box = alert_box[:alert_box.rindex("</div>")] + test + "</div>" if test else alert_box
        pw_box = box("Mot de passe", "/password", password, "Changer le mot de passe")
        conf_box = card("Configuration", '<div class="stack p-6"><p class="sub">Pour remonter ce serveur ou en préparer un autre. Les mots de passe ne sont '
                        'jamais inclus : ils seront à ressaisir.</p><p><a class="%s" href="/config/export">Télécharger la configuration</a></p>'
                        '<form class="stack" method="post" action="/config/import">%s%s<div><button class="%s">Importer</button></div></form></div>'
                        % (btn_class(), self.csrf_field(sess),
                           forms.field("Importer une configuration", '<textarea class="input" name="config" rows="6" required placeholder="Colle ici le contenu d\'un fichier exporté"></textarea>',
                                       "Vérifiée avant d'être appliquée ; l'actuelle est gardée en copie (.bak)."), btn_class("danger")))
        upd_box = card("Mise à jour", '<div class="stack p-6"><p class="sub">Depuis le dépôt git d\'où vaultsync a été installé. La page redémarre ensuite.</p>'
                       '<div class="flex flex-wrap gap-2"><form class="inline" method="post" action="/update">%s<input type="hidden" name="check" value="1"><button class="%s">Vérifier</button></form>'
                       '<form class="inline" method="post" action="/update">%s<button class="%s">Mettre à jour</button></form></div></div>'
                       % (self.csrf_field(sess), btn_class(), self.csrf_field(sess), btn_class("primary")))
        reorg_box = card("Rangement des sauvegardes", '<div class="stack p-6"><p class="sub">Sur chaque destination, les fichiers vont sous '
                         '<code>fichiers/</code> et les bases de données sous <code>bases/</code>. Range ici les sauvegardes faites avant ce rangement : '
                         'elles sont renommées sur la destination, rien n’est recopié.</p>%s</div>' % self.reorg_buttons(sess))
        boxes = alert_box + box("Sauvegardes", "/settings", general, "Enregistrer") + reorg_box + conf_box + upd_box + pw_box if can(sess, "admin") else pw_box
        self.page("Réglages", (result_box(False, error) if error else result_box(True, ok) if ok else "") + '<div class="grid-cards">%s</div>' % boxes,
                  sess, 400 if error else 200)

    def reorg_buttons(self, sess):
        return ('<div class="flex flex-wrap gap-2"><form class="inline" method="post" action="/reorganize">%s<button class="%s">Voir ce qui serait rangé</button></form>'
                '<form class="inline" method="post" action="/reorganize">%s<input type="hidden" name="apply" value="1"><button class="%s">Ranger maintenant</button></form></div>'
                % (self.csrf_field(sess), btn_class(), self.csrf_field(sess), btn_class("primary")))

    def reorganize(self, sess, data):
        apply = data.get("apply") == "1"
        rc, out, err = vs(["reorganize"] + (["--apply"] if apply else []), 900)
        if apply:
            self.log_message("rangement des sauvegardes par %r : code %d", sess["user"], rc)
        text = (out + err).strip() or "Rien à afficher."
        if rc:
            top = result_box(False, "Certaines sauvegardes n'ont pas pu être rangées : voir le détail ci-dessous.")
        elif apply:
            top = result_box(True, "Rangement terminé.")
        else:
            top = result_box(True, "Aperçu : rien n'a été déplacé.") if "à ranger" in out else result_box(True, "Tout est déjà rangé.")
        self.page("Rangement des sauvegardes", top + card("Détail", pre(text)) +
                  ("" if apply or "à ranger" not in out else '<div class="p-4">%s</div>' % self.reorg_buttons(sess)) +
                  "<p>%s</p>" % link("/settings", "← Réglages"), sess, 200)

    def config_import(self, sess, data):
        text = data.get("config", "").replace("\r\n", "\n")
        fd, tmp = tempfile.mkstemp(prefix="import-", suffix=".conf", dir=os.path.dirname(os.path.abspath(__file__)))
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                f.write(text if text.endswith("\n") else text + "\n")
            rc, out, err = vs(["config", "import", tmp], 120)
        finally:
            os.unlink(tmp)
        self.log_message("import de configuration par %r : code %d", sess["user"], rc)
        self.settings(sess, messages(err) if rc else "", "" if rc else out.strip())

    def update(self, sess, data):
        if data.get("check"):
            rc, out, err = vs(["self-update", "--check"], 120)
            return self.settings(sess, messages(err) if rc else "", "" if rc else out.strip())
        self.log_message("mise à jour lancée par %r", sess["user"])
        subprocess.Popen(["/bin/sh", SCRIPT, "-q", "-c", CONFIG, "self-update"], stdin=subprocess.DEVNULL, env=ENV,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        self.page("Mise à jour lancée", result_box(True, "La mise à jour tourne en arrière-plan. La page redémarre : recharge-la dans une minute. "
                                                   "Le résultat est dans le Journal.") + "<p>%s</p>" % link("/settings", "← Réglages"), sess)

    # --- comptes (admin) ---
    def users_page(self, sess, error="", ok=""):
        pw = 'type="password" minlength="12" autocomplete="new-password"'
        rows = ""
        for u, r in accounts():
            me = u == sess["user"]
            rows += ('<li class="row"><div class="min-w-0"><strong>%s</strong>%s</div>'
                     '<form class="inline flex flex-wrap gap-2" method="post" action="/users/save">%s<input type="hidden" name="name" value="%s">%s%s'
                     '<button class="%s">Enregistrer</button></form>%s</li>') % (
                esc(u), ' <span class="sub">(vous)</span>' if me else "", self.csrf_field(sess), esc(u),
                forms.select("role", ROLE_LABELS, r, 'aria-label="Rôle"'),
                forms.text("password", "", pw + ' placeholder="nouveau mot de passe (facultatif)" aria-label="Nouveau mot de passe"'), btn_class(),
                "" if me else '<form class="inline" method="post" action="/users/delete">%s<input type="hidden" name="name" value="%s"><button class="%s">Supprimer</button></form>'
                % (self.csrf_field(sess), esc(u), btn_class("danger")))
        add = ('<form class="stack p-6" method="post" action="/users/save">%s<input type="hidden" name="new" value="1">%s%s%s<div><button class="%s">Créer le compte</button></div></form>'
               % (self.csrf_field(sess),
                  forms.field("Identifiant", forms.text("name", "", 'required pattern="[A-Za-z0-9_][A-Za-z0-9_-]{0,63}" autocomplete="off"'), "Lettres, chiffres, _ et -"),
                  forms.field("Rôle", forms.select("role", ROLE_LABELS, "lecture")),
                  forms.field("Mot de passe", forms.text("password", "", pw + " required"), "12 caractères minimum ; à transmettre à la personne, qui pourra le changer dans Réglages"),
                  btn_class("primary")))
        self.page("Comptes", (result_box(False, error) if error else result_box(True, ok) if ok else "")
                  + card("Comptes", '<ul class="rows">%s</ul>' % rows) + card("Nouveau compte", add), sess, 400 if error else 200)

    def user_save(self, sess, data):
        name, role, pw, new = data.get("name", ""), data.get("role", ""), data.get("password", ""), data.get("new") == "1"
        if not NAME_RE.match(name) or role not in ROLES:
            return self.users_page(sess, "Identifiant ou rôle invalide.")
        exists = role_of(name) is not None
        if new and exists:
            return self.users_page(sess, "Le compte %s existe déjà." % name)
        if not exists and not new:
            return self.users_page(sess, "Compte inconnu.")
        if pw or new:
            if len(pw) < 12:
                return self.users_page(sess, "Le mot de passe doit avoir 12 caractères minimum.")
            rc, _, err = vs_raw(["web", "passwd", name, "--role", role], 60, {"input": "%s\n%s\n" % (pw, pw)})
        else:
            rc, _, err = vs(["web", "role", name, role], 60)
        if rc:
            return self.users_page(sess, messages(err))
        self.log_message("compte %s (%s) enregistré par %r", name, role, sess["user"])
        if name == sess["user"]:
            with lock:  # la session courante reste ouverte
                sess["pw"] = password_stamp(name)
                sessions_save()
            if role != "admin":
                return self.redirect("/")
        self.users_page(sess, "", "Compte %s enregistré." % name)

    def user_delete(self, sess, data):
        name = data.get("name", "")
        if not NAME_RE.match(name) or name == sess["user"]:
            return self.users_page(sess, "Vous ne pouvez pas supprimer votre propre compte.")
        rc, _, err = vs(["-y", "web", "rm", name], 60)
        if rc:
            return self.users_page(sess, messages(err))
        self.log_message("compte %s supprimé par %r", name, sess["user"])
        self.users_page(sess, "", "Compte %s supprimé." % name)

    def alerts_save(self, sess, data):
        rc, _, err = vs(["global", "put"], 60, {k: data.get(k, "").strip() for k in ("notify_url", "notify_email", "notify_on", "summary_time")})
        self.settings(sess, messages(err) if rc else "", "Alertes enregistrées.")

    def summary_send(self, sess, data):
        rc, out, err = vs(["summary", "--send"], 60)
        self.settings(sess, messages(err) if rc else "", "Résumé envoyé : vérifie qu'il est bien arrivé.")

    def notify_test(self, sess, data):
        rc, out, err = vs(["notify-test"], 60)
        self.settings(sess, messages(err) if rc else "", "Notification de test envoyée : vérifie qu'elle est bien arrivée.")

    def settings_save(self, sess, data):
        rc, _, err = vs(["global", "put"], 60, dict({k: data.get(k, "") for k in ("max_parallel", "queue_timeout", "log_retention_days", "bwlimit")}, catchup=forms.yes(data, "catchup"),
                 quiet_hours="%s-%s" % (data["quiet_from"], data["quiet_to"]) if data.get("quiet_from") and data.get("quiet_to") else "",
                 verify="%s %s" % (data["verify_day"], data.get("verify_time") or "05:00") if data.get("verify_day") else ""))
        self.settings(sess, messages(err) if rc else "", "Réglages enregistrés.")

    def password_save(self, sess, data):
        new = data.get("password", "")
        if not check_password(sess["user"], data.get("current", "")):
            time.sleep(1)
            return self.settings(sess, "Mot de passe actuel incorrect.")
        if len(new) < 12 or new != data.get("again"):
            return self.settings(sess, "Le nouveau mot de passe doit avoir 12 caractères minimum et être saisi deux fois à l'identique.")
        rc, _, err = vs_raw(["web", "passwd", sess["user"]], 60, {"input": "%s\n%s\n" % (new, new)})
        if rc == 0:
            with lock:  # les autres sessions de ce compte sont fermées
                for t in [t for t, s in sessions.items() if s["user"] == sess["user"] and s is not sess]:
                    del sessions[t]
                sess["pw"] = password_stamp(sess["user"])
                sessions_save()
        self.settings(sess, messages(err) if rc else "", "Mot de passe changé.")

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

    def history(self, job="", limit=200):
        """Dernières exécutions (history.tsv), la plus récente d'abord."""
        out = []
        try:
            with open(os.path.join(LOG_DIR, "history.tsv"), encoding="utf-8", errors="replace") as f:
                lines = f.readlines()
        except OSError:
            return out
        keys = ("start", "end", "job", "status", "rc", "duration", "trigger", "fails", "recap")
        for l in reversed(lines):
            r = dict(zip(keys, l.rstrip("\n").split("\t")))
            if len(r) < 9 or (job and r["job"] != job) or not NAME_RE.match(r["job"]):
                continue
            r["file"] = os.path.basename(r["recap"])[:-len(".recap.txt")] + ".log"
            out.append(r)
            if len(out) >= limit:
                break
        return out

    def history_rows(self, runs, show_job=True):
        def dur(s):
            s = int(s) if s.isdigit() else 0
            return "%d h %02d min" % (s // 3600, s % 3600 // 60) if s >= 3600 else "%d min %02d s" % (s // 60, s % 60) if s >= 60 else "%d s" % s
        return "".join(
            '<li><a class="row-link" href="/log?job=%s&amp;file=%s">%s%s %s <span class="sub">durée %s, %s%s</span></a></li>' % (
                esc(r["job"]), esc(r["file"]), "<strong>%s</strong> " % esc(r["job"]) if show_job else "", esc(r["start"]),
                badge(r["status"] if r["status"] != "dry-run" else "-", "simulation" if r["status"] == "dry-run" else None),
                esc(dur(r["duration"])), esc(r["trigger"]),
                ", %s fichier(s) non copié(s)" % esc(r["fails"]) if r["fails"] not in ("", "0") else "")
            for r in runs)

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
        recap = ""
        try:
            with open(os.path.join(LOG_DIR, "jobs", name, f[:-4] + ".recap.txt"), encoding="utf-8", errors="replace") as rf:
                recap = card("Récapitulatif", pre(SECRET_RE.sub(r"\1****", rf.read())))
        except OSError:
            pass
        hidden = '<input type="hidden" name="job" value="%s"><input type="hidden" name="file" value="%s">' % (esc(name), esc(f))
        self.page("%s, %s" % (name, log_name(f)), "<p>%s</p>" % link("/job?name=%s" % name, "← retour au job") + recap
                  + card("Journal détaillé", self.filter_form(hidden, q)) + card("", pre(text or "")), sess)

    def global_log(self, sess, q):
        job = q.get("job", "")
        if job and not NAME_RE.match(job):
            job = ""
        text = self.filtered(os.path.join(LOG_DIR, "vaultsync.log"), q, 2000) or ""
        if job:
            text = "".join(l for l in text.splitlines(True) if "[%s]" % job in l)
        hidden = '<input class="%s" name="job" aria-label="Job" value="%s" placeholder="job">' % (self.INPUT, esc(job))
        runs = self.history(job, 100)
        hist = card("Historique des exécutions", '<ul class="rows scroll">%s</ul>' % (self.history_rows(runs) or '<li class="empty">Aucune exécution enregistrée.</li>'))
        self.page("Journal", hist + card("Journal global", self.filter_form(hidden, q)) + card("", pre(text)), sess)

    # --- POST ---
    def do_POST(self):
        path = urllib.parse.urlsplit(self.path).path
        if not self.same_origin():
            return self.send(403, "origine refusée", "text/plain; charset=utf-8")
        data = self.form()
        if data is None:
            return self.send(400, "requête invalide", "text/plain; charset=utf-8")
        if path == "/login":
            return self.do_login(data)
        sess = self.session()
        if not sess:
            return self.redirect("/login")
        if not hmac.compare_digest(data.get("csrf", ""), sess["csrf"]):
            return self.send(403, "jeton CSRF invalide", "text/plain; charset=utf-8")
        if path == "/logout":
            with lock:
                sessions.pop(token_key(sess["token"]), None)
                sessions_save()
            return self.redirect("/login", [("Set-Cookie", "vs_session=; Max-Age=0; Path=/; HttpOnly; SameSite=Strict")])
        need = "lecture" if path == "/password" else "operateur" if path in ("/job/restore", "/job/restore-db") or (
            path == "/action" and data.get("action") in OPERATOR_ACTIONS) else "admin"
        if not can(sess, need):
            return self.forbidden(sess)
        if path == "/users/save":
            return self.user_save(sess, data)
        if path == "/users/delete":
            return self.user_delete(sess, data)
        if path == "/action":
            return self.do_action(sess, data)
        if path == "/dest-test":
            return self.do_dest_test(sess, data)
        if path in ("/job/delete", "/dest/delete"):
            return self.do_delete(sess, data, path.split("/")[1])
        handler = {"/job/save": self.job_save, "/job/copy": self.job_copy, "/job/db-probe": self.db_probe, "/reorganize": self.reorganize, "/dest/save": self.dest_save,
                   "/settings": self.settings_save, "/password": self.password_save,
                   "/alerts": self.alerts_save, "/config/import": self.config_import, "/update": self.update, "/job/restore": self.restore_start, "/job/restore-db": self.restore_db_start, "/notify-test": self.notify_test, "/summary-send": self.summary_send}.get(path)
        if handler:
            return handler(sess, data)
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
            sessions[token_key(token)] = {"user": user, "csrf": secrets.token_urlsafe(32), "created": now, "last": now, "pw": password_stamp(user)}
            sessions_save()
        self.log_message("connexion de %r", user)
        self.redirect("/", [("Set-Cookie", "vs_session=%s; Path=/; HttpOnly; SameSite=Strict%s" % (token, SECURE))])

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
            env = dict(ENV, VAULTSYNC_TRIGGER="page web (%s)" % sess["user"])
            subprocess.Popen(["/bin/sh", SCRIPT, "-q", "-c", CONFIG] + args, stdin=subprocess.DEVNULL, env=env,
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
    tls = None

    def finish_request(self, request, client_address):
        """Dans le fil de la connexion : un client lent ne bloque pas les autres."""
        if not self.tls:
            return super().finish_request(request, client_address)
        request.settimeout(30)
        if request.recv(1, socket.MSG_PEEK) != b"\x16":
            return self.to_https(request)
        with self.tls.wrap_socket(request, server_side=True) as conn:
            super().finish_request(conn, client_address)

    def to_https(self, request):
        """Adresse tapée en http:// : renvoi vers https://"""
        m = re.search(rb"\r\nHost: *([A-Za-z0-9.:\[\]-]+)\r\n", request.recv(4096), re.I)
        if m:
            request.sendall(b"HTTP/1.1 302 Found\r\nLocation: https://%s/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" % m.group(1))

    def handle_error(self, request, client_address):
        print("%s connexion interrompue : %s" % (client_address[0], sys.exc_info()[1]), flush=True)


if __name__ == "__main__":
    sessions_load()
    srv = Server((BIND, PORT), Handler)
    if TLS:
        srv.tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        srv.tls.minimum_version = ssl.TLSVersion.TLSv1_2
        srv.tls.load_cert_chain(TLS)
    print("vaultsync-web listening on %s:%d" % (BIND, PORT), flush=True)
    srv.serve_forever()
