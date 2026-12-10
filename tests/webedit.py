"""Création, modification et suppression depuis la page web (serveurs SMB et SSH réels).
Usage : python3 webedit.py URL UTILISATEUR MOT_DE_PASSE FICHIER_CONFIG DOSSIER_SOURCE"""
import http.cookiejar
import re
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

URL, USER, PASSWORD, CONF, SRC = sys.argv[1:6]
ctx = ssl._create_unverified_context()
jar = http.cookiejar.CookieJar()
opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar), urllib.request.HTTPSHandler(context=ctx))
passed, failed, csrf = 0, 0, ""


def check(desc, cond, detail=""):
    global passed, failed
    if cond:
        passed += 1
    else:
        failed += 1
        print("ÉCHEC : %s %s" % (desc, re.sub(r"<[^>]+>", " ", detail)[:900]))


def req(path, data=None):
    body = None
    if data is not None:
        body = urllib.parse.urlencode(dict(data, csrf=csrf)).encode()
    try:
        r = opener.open(URL + path, body, timeout=120)
    except urllib.error.HTTPError as e:
        r = e
    return r.status if hasattr(r, "status") else r.code, r.read().decode()


def conf():
    with open(CONF, encoding="utf-8") as f:
        return f.read()


req("/login", {"user": USER, "password": PASSWORD})
_, body = req("/")
csrf = re.search(r'name="csrf" value="([^"]+)"', body).group(1)
check("cookie Secure en HTTPS", all(c.secure for c in jar) == URL.startswith("https"))
check("bouton de création", 'href="/job/new"' in body)

# --- destination SMB ---
smb = {"new": "1", "name": "partage", "protocol": "smb", "host": "127.0.0.1", "user": "tester", "smb_share": "backup", "password": "testpass"}
st, body = req("/dest/save", dict(smb, password=""))
check("smb sans mot de passe refusé", st == 400 and "mot de passe manquant" in body, body)
st, body = req("/dest/save", dict(smb, smb_share="//nas/x"))
check("partage invalide expliqué", st == 400 and "nom du partage seul" in body and "testpass" not in body, body)
st, body = req("/dest/save", smb)
check("destination smb créée", st == 200 and "[dest:partage]" in conf(), body)
check("mot de passe hors de la configuration", "testpass" not in conf())
check("doublon refusé", req("/dest/save", smb)[0] == 400)
st, body = req("/dest-test", {"dest": "partage"})
check("connexion smb réussie", "connexion réussie" in body, body)
edit = {k: v for k, v in smb.items() if k not in ("new", "password")}
st, body = req("/dest/save", dict(smb, name="monte", smb_automount="yes"))
check("smb monté automatiquement : point fixe", st == 200 and "smb_mount=/mnt/vaultsync/monte" in conf(), body)
check("smb : modification garde le montage", req("/dest/save", {"name": "monte", "protocol": "smb", "host": "127.0.0.1", "user": "tester", "smb_share": "backup", "smb_automount": "yes"})[0] == 200 and "smb_mount=/mnt/vaultsync/monte" in conf())
check("smb : montage décoché", req("/dest/save", {"name": "monte", "protocol": "smb", "host": "127.0.0.1", "user": "tester", "smb_share": "backup"})[0] == 200 and "smb_mount=/mnt/vaultsync/monte" not in conf())
check("modification sans mot de passe", req("/dest/save", edit)[0] == 200)
st, body = req("/dest/save", dict(edit, host="10.9.9.9"))
check("autre serveur : mot de passe redemandé", st == 400 and "saisissez à nouveau" in body and "10.9.9.9" not in conf(), body)

# --- destination SSH : empreinte confirmée par une personne ---
ssh = {"new": "1", "name": "coffre", "protocol": "ssh", "host": "127.0.0.1", "user": "tester"}
st, body = req("/dest/save", ssh)
check("empreinte affichée avant enregistrement", st == 200 and "SHA256:" in body and "[dest:coffre]" not in conf(), body)
key = re.search(r'name="host_key" value="([^"]+)"', body)
st, body = req("/dest/save", dict(ssh, host_key=key.group(1) if key else ""))
check("destination ssh créée", "[dest:coffre]" in conf() and "authorized_keys" in body and "ssh-ed25519" in body, body)
st, body = req("/dest/save", dict(ssh, name="x", host="-oProxyCommand=x"))
check("option ssh refusée comme serveur", st == 400 and "[dest:x]" not in conf(), body)

# --- job ---
job = {"new": "1", "name": "docs", "source": SRC, "d_partage": "yes", "p_partage": "/docs", "mode": "archive", "freq": "weekly",
       "weekday": "mon", "hour": "04:30", "retention_days": "15", "retries": "0", "retry_delay": "1", "job_timeout": "0", "min_free_mb": "0"}
st, body = req("/job/save", dict(job, mode="incremental"))
check("mode impossible en smb expliqué", st == 400 and "incremental impossible" in body and 'value="%s"' % SRC in body, body)
st, body = req("/job/save", {k: v for k, v in job.items() if k != "d_partage"})
check("sans destination refusé", st == 400 and "au moins une destination" in body, body)
st, body = req("/job/save", dict(job, exclude="a\non_failure=touch /tmp/pirate"))
check("injection de commande refusée", st == 400 and "pirate" not in conf(), body)
st, body = req("/job/save", dict(job, on_failure="touch /tmp/pirate"))
check("job créé, hook ignoré", st == 200 and "[docs]" in conf() and "schedule=weekly mon 04:30" in conf() and "pirate" not in conf(), body)
check("doublon de job refusé", req("/job/save", job)[0] == 400)
check("page de modification", 'value="04:30"' in req("/job/edit?name=docs")[1])
req("/action", {"job": "docs", "action": "install"})
mod = {k: v for k, v in job.items() if k != "new"}
st, body = req("/job/save", dict(mod, freq="daily", hour="05:00"))
check("job modifié", st == 200 and "schedule=daily 05:00" in conf(), body)
check("tâche cron à jour", "déjà à jour" in req("/action", {"job": "docs", "action": "install-preview"})[1])
st, body = req("/job/save", {k: v for k, v in mod.items() if k != "d_partage"})
check("retrait de toutes les destinations refusé", st == 400 and "au moins une destination" in body, body)
req("/action", {"job": "docs", "action": "run"})
for _ in range(20):
    time.sleep(1)
    body = req("/job?name=docs")[1]
    if ">réussi</span>" in body:
        break
check("job créé depuis la page : sauvegarde réussie", ">réussi</span>" in body, body)
check("espace utilisé sur la page du job", "Espace utilisé" in body and "libre :" in body, body)
body = req("/dests")[1]
check("espace utilisé sur la page Destinations", "<dt>Espace utilisé</dt><dd>" in body and "pas encore mesuré" in body and "Ko, libre" in body, body)
st, body = req("/job/restore?name=docs")
pt = re.search(r'name="point" value="([^"]+)"', body)
check("page de restauration : archive proposée", st == 200 and pt and "partage|archives/docs-" in pt.group(1), body)
st, body = req("/job/restore", {"name": "docs", "point": "partage|../../etc", "dir": ""})
check("point invalide refusé", st == 400, body)
st, body = req("/job/restore", {"name": "docs", "point": pt.group(1) if pt else "", "dir": "relatif"})
check("dossier relatif refusé", st == 400, body)
import os
target = "/tmp/vs-restaure-web-%d" % os.getpid()
st, body = req("/job/restore", {"name": "docs", "point": pt.group(1) if pt else "", "dir": target})
check("restauration lancée", st == 200 and "arrière-plan" in body, body)
inner = os.path.join(target, os.path.basename(SRC.rstrip("/")))
for _ in range(30):
    time.sleep(1)
    if os.path.isdir(inner) and sorted(os.listdir(inner)) == sorted(os.listdir(SRC)):
        break
check("fichiers restaurés depuis la page", os.path.isdir(inner) and sorted(os.listdir(inner)) == sorted(os.listdir(SRC)))
check("restauration visible dans les exécutions", "(restore)" in req("/job?name=docs")[1])
grid = {k: v for k, v in job.items() if k not in ("mode", "new")}
grid.update({"md_form": "1", "md_full_mon": "yes", "md_full_tue": "yes", "md_full_wed": "yes",
             "md_archive_thu": "yes", "md_full_fri": "yes", "md_archive_sun": "yes", "md_archive_wed": "yes"})
st, body = req("/job/save", grid)
check("combinaison de modes libre", st == 200 and "mode=full@mon-wed+fri,archive@wed-thu+sun" in conf(), body)
st, body = req("/job/edit?name=docs")
check("grille des modes relue", 'name="md_archive_sun" value="yes" checked' in body and 'name="md_full_thu" value="yes" checked' not in body, body[:300])
check("lancement relié à la grille", "Heure de lancement" in body and "Une fois, les jours cochés" in body and "Chaque semaine" not in body)
check("aucun type coché refusé", req("/job/save", {k: v for k, v in grid.items() if not k.startswith("md_") or k == "md_form"})[0] == 400)
# --- deux formulaires : fichiers et bases de données ---
st, body = req("/job/new")
check("choix fichiers ou bases", 'href="/job/new?kind=files"' in body and 'href="/job/new?kind=db"' in body, body[:300])
st, body = req("/job/new?kind=files")
check("formulaire fichiers sans champ de base", 'name="source"' in body and 'name="db_type"' not in body)
st, body = req("/job/new?kind=db")
check("formulaire bases sans dossier ni exclusions", 'name="db_type"' in body and 'name="source"' not in body and 'name="exclude"' not in body
      and "Tester la connexion" in body)
dbjob = {"new": "1", "kind": "db", "name": "bases", "d_partage": "yes", "p_partage": "/bases", "md_form": "1", "md_archive_sun": "yes",
         "freq": "daily", "hour": "03:00", "retention_days": "7", "retries": "0", "retry_delay": "1", "job_timeout": "0", "min_free_mb": "0",
         "db_type": "mysql", "db_user": "tester", "db_password": "faux"}
st, body = req("/job/db-probe", dbjob)
check("test de connexion : refus expliqué", st == 200 and "mot de passe incorrect" in body, body[-600:])
st, body = req("/job/db-probe", dict(dbjob, db_password="testpass"))
check("test de connexion : bases chargées", "Connexion réussie" in body and 'name="dbn_shop"' in body and 'name="dbn_blog"' in body, body[-600:])
check("mot de passe gardé après le test", 'name="db_password" value="testpass"' in body)
check("bases système masquées", 'name="dbn_mysql"' not in body and 'name="dbn_information_schema"' not in body)
listed = re.search(r'name="db_listed" value="([^"]*)"', body).group(1)
st, body = req("/job/save", dict(dbjob, db_password="testpass", db_listed=listed))
check("aucune base cochée refusé", st == 400 and "au moins une base" in body)
st, body = req("/job/save", dict(dbjob, db_password="testpass", db_listed=listed, dbn_shop="yes", dbn_blog="yes"))
m = re.search(r"\[bases\]\n(.*?)(?:\n\[|\Z)", conf(), re.S)
sec = m.group(1) if m else ""
check("job de bases créé avec les bases cochées", st == 200 and re.search(r"^db_names=(shop,blog|blog,shop)$", sec, re.M) and "db-exports/bases" in sec, sec)
check("mot de passe de la base hors configuration", "testpass" not in sec)
st, body = req("/job/edit?name=bases")
check("modification : formulaire bases", 'name="dbn_shop" value="yes" checked' in body and 'name="source"' not in body)
st, body = req("/job/save", {k: v for k, v in dict(dbjob, db_password="", db_listed="shop,blog", db_all="yes").items() if k != "new"})
check("toutes les bases", st == 200 and "db_names=all" in conf().split("[bases]")[1], body[-400:])
req("/job/delete", {"name": "bases"})
st, body = req("/reorganize", {})
check("rangement : aperçu depuis la page", st == 200 and ("Aperçu" in body or "déjà rangé" in body), body[-500:])
check("bouton dupliquer", "Dupliquer ce job" in req("/job?name=docs")[1])
st, body = req("/job/copy", {"name": "docs", "new_name": "docs2"})
check("job dupliqué depuis la page", st == 200 and "[docs2]" in conf() and "enabled=no" in conf().split("[docs2]")[1], body)
check("doublon de copie refusé", req("/job/copy", {"name": "docs", "new_name": "docs2"})[0] == 400)
check("nom de copie invalide refusé", req("/job/copy", {"name": "docs", "new_name": "../x"})[0] == 400)
req("/job/delete", {"name": "docs2"})
st, body = req("/dest/delete", {"name": "partage"})
check("destination utilisée conservée", st == 400 and "[dest:partage]" in conf(), body)
st, body = req("/job/delete", {"name": "docs"})
check("job supprimé", st == 200 and "[docs]" not in conf(), body)
req("/dest/delete", {"name": "partage"})
check("destination supprimée", "[dest:partage]" not in conf())
good, csrf = csrf, "faux"
check("création sans CSRF refusée", req("/job/save", job)[0] == 403 and "[docs]" not in conf())
csrf = good

# --- réglages et mot de passe ---
st, body = req("/settings", {"max_parallel": "2", "queue_timeout": "60", "log_retention_days": "10", "bwlimit": "0"})
check("réglages enregistrés", st == 200 and "max_parallel=2" in conf() and "web_port=" in conf(), body)
check("case décochée : rattrapage désactivé", "catchup=no" in conf())
st, body = req("/settings", {"max_parallel": "2", "queue_timeout": "60", "log_retention_days": "10", "bwlimit": "0", "catchup": "yes"})
check("case cochée : rattrapage activé", st == 200 and "catchup=yes" in conf() and 'name="catchup" value="yes" checked' in body, body)
st, body = req("/settings", {"max_parallel": "1", "queue_timeout": "60", "log_retention_days": "10", "bwlimit": "5000",
                              "quiet_from": "08:00", "quiet_to": "18:00", "catchup": "yes"})
check("débit et heures calmes enregistrés", st == 200 and "bwlimit=5000" in conf() and "quiet_hours=08:00-18:00" in conf()
      and 'name="quiet_to" value="18:00"' in body, body)
st, body = req("/settings", {"max_parallel": "1", "queue_timeout": "60", "log_retention_days": "10", "bwlimit": "0", "catchup": "yes"})
check("heures calmes retirées", st == 200 and "quiet_hours=\n" in conf() + "\n" or "quiet_hours=08" not in conf(), body)
check("réglage invalide refusé", req("/settings", {"max_parallel": "x", "queue_timeout": "60", "log_retention_days": "10", "bwlimit": "0"})[0] == 400)
st, body = req("/alerts", {"notify_url": "https://ntfy.sh/a;touch /tmp/pirate", "notify_email": "", "notify_on": "failure"})
check("alerte avec commande refusée", st == 400 and "pirate" not in conf(), body)
st, body = req("/alerts", {"notify_url": "https://ntfy.sh/mon-sujet", "notify_email": "admin@example.com", "notify_on": "always"})
check("alertes enregistrées", st == 200 and "notify_url=https://ntfy.sh/mon-sujet" in conf() and "notify_on=always" in conf(), body)
check("bouton de test affiché", 'action="/notify-test"' in body and 'action="/summary-send"' in body)
st, body = req("/alerts", {"notify_url": "https://ntfy.sh/mon-sujet", "notify_email": "", "notify_on": "failure", "summary_time": "08:30"})
check("heure du résumé enregistrée", st == 200 and "summary_time=08:30" in conf() and 'value="08:30"' in body, body)
new = "nouveau-mot-de-passe"
check("mot de passe actuel exigé", req("/password", {"current": "faux", "password": new, "again": new})[0] == 400)
st, body = req("/password", {"current": PASSWORD, "password": new, "again": new})
check("mot de passe changé", st == 200 and "Mot de passe changé" in body, body)
check("ancien mot de passe refusé", req("/login", {"user": USER, "password": PASSWORD})[0] == 401)
check("nouveau mot de passe accepté", req("/login", {"user": USER, "password": new})[0] == 200)

# --- comptes et rôles ---
def session_of(user, pw):
    """Connexion séparée : renvoie une fonction req pour ce compte."""
    j = http.cookiejar.CookieJar()
    o = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(j), urllib.request.HTTPSHandler(context=ctx))
    tok = [""]

    def r(path, data=None):
        body = urllib.parse.urlencode(dict(data, csrf=tok[0])).encode() if data is not None else None
        try:
            x = o.open(URL + path, body, timeout=120)
        except urllib.error.HTTPError as e:
            x = e
        return x.status if hasattr(x, "status") else x.code, x.read().decode()
    r("/login", {"user": user, "password": pw})
    m = re.search(r'name="csrf" value="([^"]+)"', r("/")[1])
    tok[0] = m.group(1) if m else ""
    return r


csrf = re.search(r'name="csrf" value="([^"]+)"', req("/")[1]).group(1)  # nouvelle session
req("/dest/save", smb)
check("job recréé pour les rôles", req("/job/save", job)[0] == 200 and "[docs]" in conf())
st, body = req("/settings", {"max_parallel": "1", "queue_timeout": "60", "log_retention_days": "10", "bwlimit": "0", "catchup": "yes",
                              "verify_day": "sun", "verify_time": "05:30"})
check("test de restauration planifié", st == 200 and "verify=sun 05:30" in conf() and '<option value="sun" selected>' in body, body)
st, body = req("/job?name=docs")
check("carte test de restauration", "Test de restauration" in body and "Jamais testée" in body and 'value="verify"' in body, body)
st, body = req("/settings")
check("boîtes configuration et mise à jour", 'href="/config/export"' in body and 'action="/update"' in body, body)
st, body = req("/config/export")
exported = body
check("export de la configuration", st == 200 and "[docs]" in body and "testpass" not in body and "Aucun mot de passe" in body, body)
before = conf()
st, body = req("/config/import", {"config": "[global]\nmax_parallel=zero\n"})
check("import invalide refusé", st == 400 and conf() == before, body)
st, body = req("/config/import", {"config": exported.replace("\n", "\r\n")})
check("import de l'export", st == 200 and "configuration importée" in body and "[docs]" in conf(), body)
st, body = req("/update", {"check": "1"})
check("vérification de mise à jour expliquée", st in (200, 400) and ("origine inconnue" in body or "jour" in body), body)
st, body = req("/users")
check("page des comptes (admin)", st == 200 and "%s (admin)" % USER in body and 'href="/users"' in body, body)
check("compte trop court refusé", req("/users/save", {"new": "1", "name": "lea", "role": "lecture", "password": "court"})[0] == 400)
st, body = req("/users/save", {"new": "1", "name": "lea", "role": "lecture", "password": "lecture-seule-12"})
check("compte lecture créé", st == 200 and "Compte lea enregistré" in body, body)
st, body = req("/users/save", {"new": "1", "name": "omar", "role": "operateur", "password": "operateur-1234"})
check("compte opérateur créé", st == 200, body)
check("doublon de compte refusé", req("/users/save", {"new": "1", "name": "lea", "role": "admin", "password": "lecture-seule-12"})[0] == 400)

lea = session_of("lea", "lecture-seule-12")
st, body = lea("/")
check("lecture : tableau visible", st == 200 and "lea (lecture)" in body, body)
check("lecture : pas de bouton Lancer ni Nouvelle sauvegarde", 'value="run"' not in body and 'href="/job/new"' not in body and 'href="/users"' not in body, body)
check("lecture : édition refusée", lea("/job/edit?name=docs")[0] == 403)
check("lecture : comptes refusés", lea("/users")[0] == 403)
check("lecture : export refusé", lea("/config/export")[0] == 403)
check("lecture : mise à jour refusée", lea("/update", {"check": "1"})[0] == 403)
check("lecture : restauration refusée", lea("/job/restore?name=docs")[0] == 403)
check("lecture : lancement refusé", lea("/action", {"job": "docs", "action": "run"})[0] == 403)
before = conf()
check("lecture : réglages refusés", lea("/settings", {"max_parallel": "3", "queue_timeout": "60", "log_retention_days": "10", "bwlimit": "0"})[0] == 403 and conf() == before)
check("lecture : création de compte refusée", lea("/users/save", {"new": "1", "name": "pirate", "role": "admin", "password": "pirate-pirate-1"})[0] == 403)
st, body = lea("/settings")
check("lecture : réglages réduits au mot de passe", st == 200 and 'action="/password"' in body and 'action="/alerts"' not in body, body)

omar = session_of("omar", "operateur-1234")
st, body = omar("/job?name=docs")
check("opérateur : boutons Lancer et Restaurer", 'value="run"' in body and "/job/restore?name=docs" in body and "/job/edit?name=docs" not in body, body)
check("opérateur : simulation autorisée", omar("/action", {"job": "docs", "action": "dry-run"})[0] == 200)
check("opérateur : test de restauration autorisé", omar("/action", {"job": "docs", "action": "verify"})[0] == 200)
check("opérateur : désinstallation cron refusée", omar("/action", {"job": "docs", "action": "uninstall"})[0] == 403)
check("opérateur : rangement refusé", omar("/reorganize", {"apply": "1"})[0] == 403)
check("opérateur : duplication refusée", omar("/job/copy", {"name": "docs", "new_name": "docs3"})[0] == 403 and "[docs3]" not in conf())
check("opérateur : modification refusée", omar("/job/save", {"name": "docs", "source": "/etc"})[0] == 403)

st, body = req("/users/save", {"name": "lea", "role": "operateur", "password": ""})
check("rôle changé", st == 200 and "lea:" in open(CONF.rsplit("/", 1)[0] + "/web.passwd").read(), body)
check("rôle changé : sessions de lea fermées", lea("/")[0] in (200, 303) and "lea (" not in lea("/")[1])
st, body = req("/users/save", {"name": USER, "role": "lecture", "password": ""})
check("dernier admin non rétrogradable", st == 400 and "seul admin" in body, body)
st, body = req("/users/delete", {"name": USER})
check("pas de suppression de soi-même", st == 400, body)
st, body = req("/users/delete", {"name": "omar"})
check("compte supprimé", st == 200 and "omar" not in [l.split(":")[0] for l in open(CONF.rsplit("/", 1)[0] + "/web.passwd")], body)
check("compte supprimé : session fermée", "omar (" not in omar("/")[1])

print("web (édition) : %d réussi(s), %d échec(s)" % (passed, failed))
sys.exit(1 if failed else 0)
