"""Client de test de la page web vaultsync (bibliothèque standard uniquement).
Usage : python3 webclient.py PORT UTILISATEUR MOT_DE_PASSE JOB [JOB_A_DESTINATIONS DESTINATION]
Affiche une ligne par vérification ratée et un total ; code 1 si échec."""
import http.client
import re
import sys
import time
import urllib.parse

PORT, USER, PASSWORD, JOB = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
MULTI, DEST = (sys.argv[5], sys.argv[6]) if len(sys.argv) > 6 else ("", "")
passed, failed = 0, 0


def check(desc, cond, detail=""):
    global passed, failed
    if cond:
        passed += 1
    else:
        failed += 1
        print("ÉCHEC : %s %s" % (desc, detail[:300]))


def req(method, path, body=None, cookie=None, headers=None):
    c = http.client.HTTPConnection("127.0.0.1", PORT, timeout=120)
    h = {"Host": "127.0.0.1:%d" % PORT}
    if cookie:
        h["Cookie"] = cookie
    if body is not None:
        body = urllib.parse.urlencode(body)
        h["Content-Type"] = "application/x-www-form-urlencoded"
    h.update(headers or {})
    c.request(method, path, body=body, headers=h)
    r = c.getresponse()
    data = r.read().decode("utf-8", "replace")
    return r.status, dict((k.lower(), v) for k, v in r.getheaders()), data


def login(password):
    return req("POST", "/login", {"user": USER, "password": password})


st, h, _ = req("GET", "/")
check("non authentifié -> redirection", st == 303 and h.get("location") == "/login", str(st))
st, h, body = req("GET", "/login")
check("page de connexion", st == 200 and "Mot de passe" in body)
check("CSP", "default-src 'none'" in h.get("content-security-policy", ""))
check("X-Frame-Options", h.get("x-frame-options") == "DENY")
check("Cache-Control no-store", h.get("cache-control") == "no-store")
st, h, css = req("GET", "/style.css")
check("style.css servi localement", st == 200 and ".card{" in css and h.get("content-type", "").startswith("text/css"))
check("log protégé", req("GET", "/logs")[0] == 303)

st, _, _ = login("mauvais-mot-de-passe")
check("mauvais mot de passe -> 401", st == 401, str(st))
st, _, _ = req("POST", "/login", {"user": "inconnu", "password": PASSWORD})
check("utilisateur inconnu -> 401", st == 401, str(st))
st, h, _ = login(PASSWORD)
cookie_hdr = h.get("set-cookie", "")
check("connexion -> 303", st == 303, str(st))
check("cookie HttpOnly", "HttpOnly" in cookie_hdr)
check("cookie SameSite=Strict", "SameSite=Strict" in cookie_hdr)
cookie = cookie_hdr.split(";")[0]

st, _, body = req("GET", "/", cookie=cookie)
check("tableau des jobs", st == 200 and ">%s<" % JOB in body, body)
check("aucune ressource externe ni script", "<script" not in body and "https://" not in body and "http://" not in body)
check("compteurs du tableau de bord", "En échec" in body and "Jobs" in body)
st, _, body = req("GET", "/job?name=%s" % JOB, cookie=cookie)
check("page du job", st == 200 and "Paramètres" in body)
check("secret masqué dans les hooks", "token=****" in body and "abc123" not in body)
m = re.search(r'name="csrf" value="([^"]+)"', body)
csrf = m.group(1) if m else ""
check("jeton CSRF présent", bool(csrf))


def action(name, job=JOB, token=None, headers=None):
    return req("POST", "/action", {"csrf": csrf if token is None else token, "job": job, "action": name},
               cookie=cookie, headers=headers)


check("action sans CSRF -> 403", action("dry-run", token="faux")[0] == 403)
check("origine étrangère -> 403", action("dry-run", headers={"Origin": "http://evil.example"})[0] == 403)
check("origine null -> 403", action("dry-run", headers={"Origin": "null"})[0] == 403)
check("origine du navigateur acceptée", action("rm -rf", headers={"Origin": "http://127.0.0.1:%d" % PORT})[0] == 400)
check("origine https (reverse proxy) acceptée", action("rm -rf", headers={"Origin": "https://127.0.0.1:%d" % PORT})[0] == 400)
# avec no-referrer, les navigateurs envoient « Origin: null » et la connexion serait refusée
check("Referrer-Policy same-origin", h.get("referrer-policy") == "same-origin" or req("GET", "/login")[1].get("referrer-policy") == "same-origin")
check("action inconnue -> 400", action("rm -rf")[0] == 400)
check("job invalide -> 400", action("dry-run", job="../x")[0] == 400)
check("job inexistant -> 400", action("dry-run", job="nope")[0] == 400)

st, _, body = action("dry-run")
check("dry-run", st == 200 and "Résultat : succès" in body, body)
st, _, body = action("disable")
check("désactivation", st == 200 and "enabled=no" in body, body)
check("bouton Activer", "Activer" in req("GET", "/job?name=%s" % JOB, cookie=cookie)[2])
st, _, body = action("enable")
check("activation", "enabled=yes" in body, body)
st, _, body = action("test-success")
check("test du hook on_success", st == 200 and "exécuté avec succès" in body, body)
st, _, body = action("test-failure")
check("test du hook en échec signalé", st == 200 and "en échec" in body and "abc123" not in body, body)

st, _, body = action("install-preview")
check("aperçu install : ligne cron", "ajoute" in body and "vaultsync:job=%s" % JOB in body, body)
check("aperçu install : confirmation demandée", "Confirmer" in body)
st, _, body = action("install")
check("install confirmée", "Résultat : succès" in body and "crontab mis à jour" in body, body)
check("cron affiché actif", "Retirer la tâche cron" in req("GET", "/job?name=%s" % JOB, cookie=cookie)[2])
st, _, body = action("uninstall-preview")
check("aperçu uninstall", "retire" in body and "Confirmer" in body, body)
st, _, body = action("uninstall")
check("uninstall confirmé", "crontab mis à jour" in body, body)

st, _, body = action("run")
check("run en arrière-plan", st == 200 and "lancé" in body, body)
logs = []
for _ in range(30):
    time.sleep(1)
    page = req("GET", "/job?name=%s" % JOB, cookie=cookie)[2]
    logs = re.findall(r'file=([0-9]{8}-[0-9]{6}-[0-9]+\.log)"', page)
    if logs:
        break
check("log du run listé", bool(logs))
if logs:
    st, _, body = req("GET", "/log?job=%s&file=%s" % (JOB, logs[0]), cookie=cookie)
    check("lecture du log", st == 200 and "début" in body, body)
    st, _, body = req("GET", "/log?job=%s&file=%s&level=ERROR" % (JOB, logs[0]), cookie=cookie)
    check("filtre de niveau", st == 200 and "début :" not in body)
check("traversée refusée (fichier)", req("GET", "/log?job=%s&file=../../vaultsync.conf" % JOB, cookie=cookie)[0] == 404)
check("traversée refusée (job)", req("GET", "/log?job=..&file=x.log", cookie=cookie)[0] == 404)
st, _, body = req("GET", "/logs?q=action", cookie=cookie)
check("log global filtré", st == 200 and "action" in body)

# --- destinations (job MULTI qui envoie vers DEST) ---
if MULTI:
    st, _, body = req("GET", "/job?name=%s" % MULTI, cookie=cookie)
    check("job à destinations : tableau", st == 200 and ">Destinations</h2>" in body, body[:300])
    check("job à destinations : dernier résultat", 'href="/dests#%s"' % DEST in body and ">réussi</span>" in body, body)
    check("job classique : pas de tableau", ">Destinations</h2>" not in req("GET", "/job?name=%s" % JOB, cookie=cookie)[2])
    st, _, body = req("GET", "/dests", cookie=cookie)
    check("page destinations", st == 200 and 'id="%s"' % DEST in body and "SHA256:" in body, body[:300])
    check("destinations : job lié", 'href="/job?name=%s"' % MULTI in body)
    st, _, body = req("POST", "/dest-test", {"csrf": csrf, "dest": DEST}, cookie=cookie)
    check("test de connexion", st == 200 and "Résultat : succès" in body and "connexion réussie" in body, body)
    check("test : destination inconnue -> 400", req("POST", "/dest-test", {"csrf": csrf, "dest": "nope"}, cookie=cookie)[0] == 400)
    check("test : nom invalide -> 400", req("POST", "/dest-test", {"csrf": csrf, "dest": "../x"}, cookie=cookie)[0] == 400)
    check("test : sans CSRF -> 403", req("POST", "/dest-test", {"csrf": "faux", "dest": DEST}, cookie=cookie)[0] == 403)

st, _, _ = req("POST", "/logout", {"csrf": csrf}, cookie=cookie)
check("déconnexion", st == 303)
check("session invalidée", req("GET", "/", cookie=cookie)[0] == 303)

for _ in range(5):
    login("faux")
st, _, body = login(PASSWORD)
check("verrouillage après 5 échecs -> 429", st == 429, str(st))

print("web (http) : %d réussi(s), %d échec(s)" % (passed, failed))
sys.exit(1 if failed else 0)
