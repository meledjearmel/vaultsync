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
CSS = """body{font-family:system-ui,sans-serif;margin:0;color:#222;background:#fafafa}
header{background:#234;color:#fff;padding:.6em 1.5em;display:flex;justify-content:space-between;align-items:center}
header a{color:#fff;margin-right:1em}main{padding:1em 1.5em}table{border-collapse:collapse;background:#fff}
td,th{border:1px solid #ddd;padding:4px 8px;text-align:left}.failure{color:#b00;font-weight:bold}
.success{color:#070}pre{background:#fff;border:1px solid #ddd;padding:8px;overflow:auto;max-height:40em}
form.inline{display:inline}button{margin:2px}.err{color:#b00}.box{background:#fff;border:1px solid #ddd;padding:1em;max-width:22em}"""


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

    def page(self, title, body, sess=None, code=200):
        nav = ""
        if sess:
            nav = ('<nav><a href="/">Jobs</a><a href="/dests">Destinations</a><a href="/logs">Log global</a></nav>'
                   '<form class="inline" method="post" action="/logout">%s<button>Déconnexion (%s)</button></form>'
                   % (self.csrf_field(sess), esc(sess["user"])))
        self.send(code, '<!DOCTYPE html><html lang="fr"><head><meta charset="utf-8"><title>vaultsync : %s</title>'
                        '<link rel="stylesheet" href="/style.css"></head><body><header><strong>vaultsync</strong>%s</header>'
                        '<main><h1>%s</h1>%s</main></body></html>' % (esc(title), nav, esc(title), body))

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
        self.page("Connexion", '%s<form class="box" method="post" action="/login">'
                  '<p><label>Identifiant<br><input name="user" autocomplete="username" required></label></p>'
                  '<p><label>Mot de passe<br><input name="password" type="password" autocomplete="current-password" required></label></p>'
                  '<button>Se connecter</button></form>' % ('<p class="err">%s</p>' % esc(msg) if msg else ""), code=code)

    def dashboard(self, sess):
        rows = "".join(
            '<tr><td><a href="/job?name={n}">{n}</a></td><td>{en}</td><td>{p}</td><td>{sc}</td><td>{le}</td>'
            '<td class="{st}">{st}</td><td>{rc}</td><td>{cr}</td><td>{ru}</td></tr>'.format(
                n=esc(j["name"]), en=esc(j["enabled"]), p=esc(j["protocol"]), sc=esc(j["schedule"]),
                le=esc(j["last_end"]), st=esc(j["last_status"]), rc=esc(j["last_rc"]), cr=esc(j["cron"]), ru=esc(j["running"]))
            for j in jobs())
        self.page("Jobs", '<table><tr><th>Job</th><th>Actif</th><th>Protocole</th><th>Planification</th>'
                  '<th>Dernière exécution</th><th>Résultat</th><th>Code</th><th>Cron</th><th>En cours</th></tr>%s</table>'
                  % (rows or '<tr><td colspan="9">Aucun job</td></tr>'), sess)

    def find_job(self, name):
        if not NAME_RE.match(name or ""):
            return None
        return next((j for j in jobs() if j["name"] == name), None)

    def action_button(self, sess, job, action, label):
        return ('<form class="inline" method="post" action="/action">%s<input type="hidden" name="job" value="%s">'
                '<input type="hidden" name="action" value="%s"><button>%s</button></form>'
                % (self.csrf_field(sess), esc(job), esc(action), esc(label)))

    def job_page(self, sess, name):
        j = self.find_job(name)
        if not j:
            return self.page("Job inconnu", "<p>Ce job n'existe pas.</p>", sess, 404)
        _, conf, err = vs(["show", name], timeout=30)
        conf = SECRET_RE.sub(r"\1****", conf)
        buttons = [("dry-run", "Dry-run"), ("run", "Lancer maintenant"), ("test-success", "Tester on_success"),
                   ("test-failure", "Tester on_failure"),
                   ("disable", "Désactiver") if j["enabled"] == "oui" else ("enable", "Activer"),
                   ("uninstall-preview", "Retirer la tâche cron") if j["cron"] == "oui" else ("install-preview", "Installer la tâche cron")]
        logs = self.job_logs(name)[:50]
        loglist = "".join('<li><a href="/log?job=%s&amp;file=%s">%s</a></li>' % (esc(name), esc(f), esc(f)) for f in logs)
        self.page("Job %s" % name,
                  '<p>%s</p>%s<h2>Paramètres</h2><pre>%s</pre><h2>Exécutions récentes</h2><ul>%s</ul>'
                  % (" ".join(self.action_button(sess, name, a, l) for a, l in buttons), self.targets_table(j),
                     esc(conf or err), loglist or "<li>aucune</li>"), sess)

    def targets_table(self, j):
        """Détail par destination d'un job à destinations multiples (vide sinon)."""
        if j["protocol"] != "multi":
            return ""
        rc, out, _ = vs(["status", j["name"], "--porcelain"], timeout=60)
        keys = ("dest", "path", "mode", "protocol", "server", "status", "rc", "end")
        rows = [dict(zip(keys, l.split("\t"))) for l in out.splitlines() if l.count("\t") >= 7] if rc == 0 else []
        body = "".join(
            '<tr><td><a href="/dests#{d}">{d}</a></td><td>{p}</td><td>{m}</td><td>{pr}</td><td>{sv}</td>'
            '<td class="{st}">{st}</td><td>{rc}</td><td>{e}</td></tr>'.format(
                d=esc(r["dest"]), p=esc(r["path"]), m=esc(r["mode"]), pr=esc(r["protocol"]), sv=esc(r["server"]),
                st=esc(r["status"]), rc=esc(r["rc"]), e=esc(r["end"]))
            for r in rows)
        return ('<h2>Destinations</h2><table><tr><th>Destination</th><th>Dossier</th><th>Mode</th><th>Protocole</th>'
                '<th>Serveur</th><th>Dernier résultat</th><th>Code</th><th>Fin</th></tr>%s</table>'
                % (body or '<tr><td colspan="8">Aucune destination lisible</td></tr>'))

    def dests(self):
        rc, out, _ = vs(["dest", "list", "--porcelain"], timeout=60)
        keys = ("name", "protocol", "server", "jobs", "encrypt", "fingerprint")
        return [dict(zip(keys, l.split("\t"))) for l in out.splitlines() if l.count("\t") >= 5] if rc == 0 else []

    def dests_page(self, sess):
        rows = []
        for d in self.dests():
            jl = ", ".join('<a href="/job?name=%s">%s</a>' % (esc(n), esc(n)) for n in d["jobs"].split(",") if NAME_RE.match(n))
            rows.append(
                '<tr id="{n}"><td>{n}</td><td>{p}</td><td>{s}</td><td>{j}</td><td>{e}</td><td><code>{f}</code></td><td>{b}</td></tr>'.format(
                    n=esc(d["name"]), p=esc(d["protocol"]), s=esc(d["server"]), j=jl or "-",
                    e="archives chiffrées" if d["encrypt"] == "gpg" else "non", f=esc(d["fingerprint"]),
                    b=self.dest_button(sess, d["name"])))
        self.page("Destinations",
                  '<table><tr><th>Destination</th><th>Protocole</th><th>Serveur</th><th>Jobs</th><th>Chiffrement</th>'
                  '<th>Empreinte du serveur</th><th></th></tr>%s</table>'
                  '<p>Création et modification : <code>vaultsync dest add &lt;nom&gt;</code> sur le serveur '
                  '(la clé du serveur doit être vérifiée par une personne).</p>'
                  % ("".join(rows) or '<tr><td colspan="7">Aucune destination</td></tr>'), sess)

    def dest_button(self, sess, name):
        return ('<form class="inline" method="post" action="/dest-test">%s<input type="hidden" name="dest" value="%s">'
                '<button>Tester la connexion</button></form>' % (self.csrf_field(sess), esc(name)))

    def do_dest_test(self, sess, data):
        name = data.get("dest", "")
        if not NAME_RE.match(name) or not any(d["name"] == name for d in self.dests()):
            return self.page("Action refusée", "<p>Destination inconnue.</p>", sess, 400)
        self.log_message("test de la destination %s par %r", name, sess["user"])
        rc, out, err = vs(["dest", "test", name], timeout=120)
        text = SECRET_RE.sub(r"\1****", out + err)
        status = "succès" if rc == 0 else "échec (code %d)" % rc
        self.page("Test de connexion : %s" % name, '<p>Résultat : %s</p><pre>%s</pre><p><a href="/dests">retour aux destinations</a></p>'
                  % (esc(status), esc(text)), sess)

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

    def filter_form(self, hidden, q):
        opts = "".join('<option value="%s"%s>%s</option>' % (l, " selected" if q.get("level") == l else "", l or "tous niveaux") for l in LEVELS)
        return ('<form method="get">%s<select name="level">%s</select> <input name="q" value="%s" placeholder="texte">'
                ' <button>Filtrer</button></form>' % (hidden, opts, esc(q.get("q", ""))))

    def log_page(self, sess, q):
        name, f = q.get("job", ""), q.get("file", "")
        if not NAME_RE.match(name) or not LOGFILE_RE.match(f) or f not in self.job_logs(name):
            return self.page("Log introuvable", "<p>Log introuvable.</p>", sess, 404)
        text = self.filtered(os.path.join(LOG_DIR, "jobs", name, f), q, 5000)
        hidden = '<input type="hidden" name="job" value="%s"><input type="hidden" name="file" value="%s">' % (esc(name), esc(f))
        self.page("Log %s" % f, '<p><a href="/job?name=%s">retour au job</a></p>%s<pre>%s</pre>'
                  % (esc(name), self.filter_form(hidden, q), esc(text or "")), sess)

    def global_log(self, sess, q):
        job = q.get("job", "")
        if job and not NAME_RE.match(job):
            job = ""
        text = self.filtered(os.path.join(LOG_DIR, "vaultsync.log"), q, 2000) or ""
        if job:
            text = "".join(l for l in text.splitlines(True) if "[%s]" % job in l)
        hidden = '<input name="job" value="%s" placeholder="job">' % esc(job)
        self.page("Log global", "%s<pre>%s</pre>" % (self.filter_form(hidden, q), esc(text)), sess)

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
            return self.page("Action refusée", "<p>Job ou action inconnu.</p>", sess, 400)
        argv, label, sync = ACTIONS[action]
        if action in ("enable", "disable"):
            args = ["enable" if action == "enable" else "disable", name]
        elif argv[0] == "test-hook":
            args = ["test-hook", name, argv[2]]
        else:
            args = argv + [name]
        self.log_message("action %s sur %s par %r", action, name, sess["user"])
        back = '<p><a href="/job?name=%s">retour au job</a></p>' % esc(name)
        if not sync:
            subprocess.Popen(["/bin/sh", SCRIPT, "-q", "-c", CONFIG] + args, stdin=subprocess.DEVNULL, env=ENV,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
            return self.page("%s lancée" % label.capitalize(), "<p>Le job %s a été lancé en arrière-plan.</p>%s" % (esc(name), back), sess)
        rc, out, err = vs(args)
        confirm = ""
        if action in ("install-preview", "uninstall-preview"):
            real = action.replace("-preview", "")
            changes = [l for l in out.splitlines() if l.startswith(("ajoute", "remplace", "retire"))]
            if changes:
                confirm = "<p>Confirmer la modification du crontab ?</p>" + self.action_button(sess, name, real, "Confirmer")
            elif "déjà à jour" in out:
                confirm = "<p>La tâche cron est déjà à jour.</p>"
            else:
                confirm = '<p class="err">Rien à confirmer (voir la sortie ci-dessus).</p>'
        text = SECRET_RE.sub(r"\1****", out + err)
        status = "succès" if rc == 0 or action.endswith("-preview") else "échec (code %d)" % rc
        self.page("%s : %s" % (label.capitalize(), name), "<p>Résultat : %s</p><pre>%s</pre>%s%s"
                  % (esc(status), esc(text), confirm, back), sess)


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True


if __name__ == "__main__":
    srv = Server((BIND, PORT), Handler)
    print("vaultsync-web listening on %s:%d" % (BIND, PORT), flush=True)
    srv.serve_forever()
