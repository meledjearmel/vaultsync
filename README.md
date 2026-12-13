# vaultsync

Sauvegardes planifiées d'un serveur vers un autre (SSH, SFTP, FTP/FTPS, SMB), écrites en POSIX `sh` : aucun langage à installer, seulement les outils de transfert du protocole choisi.

- Trois modes, combinables selon le jour : **incrémental** (seuls les changements partent), **archive** (`tar.gz`, chiffrement GPG possible) et **copie complète**.
- **Rétention** : les copies trop anciennes sont supprimées, mais la dernière copie complète et la dernière archive sont toujours gardées.
- **Planification par cron**, avec aperçu et confirmation ; le reste du crontab n'est jamais touché.
- **Robuste** : reprises sur coupure réseau, délai maximal par job, un seul passage à la fois par job, limite de jobs simultanés, reprise normale après un redémarrage.
- **Alertes** : une commande de ton choix est lancée en cas de succès ou d'échec.
- **Assistant interactif** pour créer les jobs sans écrire la configuration à la main, avec génération de clé SSH.
- **Page web** (facultative) pour créer, suivre et piloter les sauvegardes.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/accueil-sombre.png">
  <img src="docs/images/accueil-clair.png" alt="Accueil de la page web : état général, puis chaque sauvegarde avec sa planification et son dernier résultat">
</picture>

Sommaire : [Installation](#installation) · [Premier job en 5 minutes](#premier-job-en-5-minutes) · [Usage courant](#usage-courant) · [Plusieurs destinations](#plusieurs-destinations) · [Recettes](#recettes) · [Restaurer](#restaurer-une-sauvegarde) · [Configuration](#référence-de-la-configuration) · [Commandes](#référence-des-commandes) · [Page web](#page-web) · [Dépannage](#dépannage) · [Développement](#développement)

---

## Installation

```sh
git clone https://github.com/meledjearmel/vaultsync.git
cd vaultsync
sudo sh install.sh          # dans /usr/local
# ou, sans droits root :
sh install.sh               # dans ~/.local (vérifie que ~/.local/bin est dans le PATH)
```

Puis vérifie les outils nécessaires :

```sh
vaultsync deps
```

`deps` liste ce qui manque pour **tes** jobs et propose de l'installer, après confirmation, avec le gestionnaire de paquets du système (apt, dnf, yum, zypper, pacman, apk). Sans configuration, il vérifie tous les outils possibles.

| Tu utilises… | Il faut |
|---|---|
| SSH, ou un partage SMB monté | `rsync`, `ssh` |
| SFTP, FTP, FTPS | `lftp` |
| SMB sans montage | `smbclient` |
| le mode archive | `tar`, `gzip`, `sha256sum` (+ `gpg` si chiffrement) |
| la génération de clé | `ssh-keygen`, `ssh-copy-id` |
| la page web | `python3` |

**Mise à jour** :

```sh
cd vaultsync && git pull
sudo sh install.sh                                  # sans sudo si tu l'avais installé sans
sudo vaultsync web stop; sudo vaultsync web start   # seulement si tu utilises la page web
```

Les fichiers sont remplacés d'un coup : un job lancé par cron pendant la mise à jour ne voit jamais un mélange de versions. La configuration, les logs et le crontab ne sont pas touchés.

**Ensuite, sans SSH** : une installation faite depuis un dossier git note son origine. Les mises à jour suivantes se font avec `sudo vaultsync self-update` (`--check` pour seulement voir ce qui a changé), ou depuis la page web, **Réglages → Mise à jour** (admin). vaultsync fait le `git pull` (en tant que propriétaire du dossier), réinstalle au même endroit et relance la page web. S'il y a des modifications locales dans le dossier, rien n'est fait.

**Changer de serveur ou le remonter** : `vaultsync config export sauvegarde.conf` (ou **Réglages → Télécharger la configuration**) donne toute la configuration, jobs, destinations et réglages, **sans aucun mot de passe**. Sur l'autre serveur : `vaultsync config import sauvegarde.conf` (ou coller le fichier dans **Réglages → Importer**). Le fichier est vérifié avant d'être appliqué, l'ancienne configuration est gardée en `.bak-DATE`, et les tâches cron déjà installées sont mises à jour. L'import liste les mots de passe à recréer : ressaisis-les dans la page web (modifier la destination) ou recrée les fichiers `password=...` en mode 600.

**Désinstallation** : `vaultsync uninstall`, `vaultsync web disable` et `echo summary_time= | vaultsync global put` (pour retirer les lignes cron), puis `sh install.sh --uninstall`.

### Qui doit lancer vaultsync ?

| Lancé par | Configuration | Logs et état |
|---|---|---|
| un utilisateur | `~/.config/vaultsync/vaultsync.conf` | `~/.local/state/vaultsync/` |
| root | `/etc/vaultsync/vaultsync.conf` | `/var/log/vaultsync/`, `/var/lib/vaultsync/` |

Le plus sûr est un **utilisateur dédié** (par exemple `vaultsync`), qui a seulement le droit de lire les dossiers à sauvegarder. Utilise root uniquement si les fichiers à sauvegarder l'exigent. Les tâches cron sont installées dans le crontab de l'utilisateur qui lance la commande.

---

## Premier job en 5 minutes

Exemple : sauvegarder `/var/www` chaque nuit vers un serveur `backup.lan` accessible en SSH.

**1. Créer le job avec l'assistant**

```sh
vaultsync setup site-web
```

L'assistant pose les questions une par une ; la valeur entre crochets est celle retenue si tu appuies sur Entrée :

```
Protocole (ssh, sftp, ftp, ftps, smb) [ssh] :
Serveur de destination : backup.lan
Utilisateur distant [vaultsync] : backup
Port (vide = défaut) :
Clé SSH privée (vide = clés par défaut de ssh) :
Source à sauvegarder (chemin absolu) : /var/www
Dossier de destination sur le serveur [backups/site-web] : /srv/backups/site-web
Mode (incremental, full, archive ; combinable : incremental@mon-sat,archive@sun) [incremental] :
Fréquence (hourly, daily, weekly, monthly, cron, aucune) [daily] :
Heure (HH:MM) [02:00] : 02:30
Rétention en jours (0 = aucune suppression) [14] :
…   (exclusions, chiffrement, réessais, alertes : Entrée pour passer)
Enregistrer dans /home/backup/.config/vaultsync/vaultsync.conf ? [O/n] :
Tester la connexion maintenant ? [O/n] :
```

Une réponse invalide est simplement redemandée, avec un exemple. À la fin, l'assistant affiche le job, demande s'il faut l'enregistrer, puis teste la connexion.

Si le serveur refuse la connexion SSH, l'assistant propose de **créer une clé** (`~/.ssh/vaultsync_ed25519`) et de l'installer sur le serveur. Tu tapes une dernière fois le mot de passe du serveur, et les sauvegardes se feront ensuite sans mot de passe.

**2. Simuler**

```sh
vaultsync dry-run site-web
```

Le dry-run se connecte et vérifie tout (source, destination, espace libre), puis affiche ce qui serait copié ou supprimé, sans rien modifier.

**3. Planifier**

```sh
vaultsync install site-web
```

```
== dry-run de site-web ==
…
ajoute   : 30 2 * * * /bin/sh '/usr/local/bin/vaultsync' -q -c '…' run site-web >/dev/null # vaultsync:job=site-web
Modifier le crontab de backup ? [o/N] o
crontab mis à jour
```

**4. Vérifier le lendemain**

```sh
vaultsync status site-web
```

```
job            : site-web
actif          : yes
protocole      : ssh
cible          : backup@backup.lan:/srv/backups/site-web
planification  : daily 02:30 (30 2 * * *)
cron installé  : oui
en cours       : non
last_start     : 2026-12-03T02:30:00+0000
last_status    : success
last_rc        : 0
last_duration  : 41
last_log       : /home/backup/.local/state/vaultsync/jobs/site-web/20261203-023000-1234.log
```

C'est tout. Pour être prévenu en cas d'échec, ajoute une alerte (voir [Recettes](#recettes)).

---

## Usage courant

| Je veux… | Commande |
|---|---|
| voir tous mes jobs et leur dernier résultat | `vaultsync list` |
| le détail d'un job | `vaultsync status site-web` |
| lancer une sauvegarde maintenant | `vaultsync run site-web` |
| tester sans rien modifier | `vaultsync dry-run site-web` |
| voir les paramètres (mots de passe masqués) | `vaultsync show site-web` |
| modifier un job | `vaultsync setup site-web` (chaque réponse vide garde la valeur actuelle) |
| créer un job semblable à un autre | `vaultsync job copy site-web site-web2` (voir ci-dessous) |
| suspendre un job sans le supprimer | `vaultsync disable site-web` (puis `enable`) |
| vérifier la configuration après l'avoir éditée | `vaultsync check` |
| (re)installer toutes les tâches cron | `vaultsync install` |
| retirer la tâche cron d'un job | `vaultsync uninstall site-web` |
| voir les dernières exécutions | `vaultsync history` (ou `vaultsync history site-web`) |
| relire le récapitulatif du dernier passage | `vaultsync recap site-web` |
| tester l'alerte d'échec | `vaultsync test-hook site-web failure` |
| plus de détails pendant l'exécution | `vaultsync -v run site-web` |
| répondre « oui » automatiquement (scripts) | `vaultsync -y install` |
| utiliser une autre configuration | `vaultsync -c /chemin/autre.conf list` |

**Dupliquer un job.** `vaultsync job copy SOURCE NOUVEAU` (ou, sur la page web, « Dupliquer ce job » en bas de la page du job) crée un job avec les mêmes réglages : destinations et modes, planification, exclusions, rétention, réessais, base de données.
- Le dossier sur chaque destination change, pour que les deux jobs n'écrivent jamais au même endroit : `backups/site-web` devient `backups/site-web2`, et un dossier qui ne porte pas le nom du job reçoit un suffixe (`/web` devient `/web-site-web2`).
- Pour un job de bases de données, le dossier des exports change de la même façon, et le mot de passe de la base est recopié dans un fichier de secrets propre au nouveau job.
- La copie est créée **désactivée** et sans tâche cron. Change sa source (`vaultsync setup site-web2` ou « Modifier »), puis `vaultsync enable site-web2` et `vaultsync install site-web2`.

### Trace de chaque exécution

Chaque lancement d'un job (cron, page web, ligne de commande, simulation) laisse trois traces dans le dossier des logs du serveur :

| Fichier | Contenu |
|---|---|
| `jobs/JOB/AAAAMMJJ-HHMMSS-PID.recap.txt` | **récapitulatif** horodaté : qui, quoi, quand, bilan |
| `jobs/JOB/AAAAMMJJ-HHMMSS-PID.log` | journal détaillé (sortie de rsync, lftp, smbclient…) |
| `history.tsv` | une ligne par exécution : début, fin, job, statut, code, durée, déclencheur, fichiers non copiés |

```text
============================================================
VAULTSYNC : RÉCAPITULATIF D'EXÉCUTION
Job          : site-web (sauvegarde)
Poste        : srv1 - compte : root
Déclencheur  : automatique (cron)
Mode(s)      : incremental@mon-sat,archive@sun
Source       : /var/www
Destination  : nas,cloud
Détail       : /var/log/vaultsync/jobs/site-web/20261211-020000-4242.log
============================================================
[11/12/2026 02:00:00] DÉBUT
------------------------------------------------------------
[11/12/2026 02:00:01] [nas] destination 1/2 : ssh nas.lan dossier backups/site-web mode incremental
[11/12/2026 02:00:01] mode incremental : début
[11/12/2026 02:04:12] fichiers transférés : 1240, volume : 350 MB
[11/12/2026 02:04:12] mode incremental : terminé
[11/12/2026 02:04:13] rétention : rien à supprimer (limite 30 jours, avant 20261111-020413 UTC)
[11/12/2026 02:04:13] [nas] OK - durée 4 min 12 s
------------------------------------------------------------
[11/12/2026 02:04:13] [cloud] destination 2/2 : ftps ftp.example.com dossier site-web mode incremental
[11/12/2026 02:04:44] [ERREUR] destination injoignable (ftps://ftp.example.com)
[11/12/2026 02:04:44] [cloud] [ÉCHEC] code 9 - durée 31 s
------------------------------------------------------------
[11/12/2026 02:04:44] BILAN : 1 destination(s) réussie(s), 1 en erreur
[11/12/2026 02:04:44] ATTENTION : 1 fichier(s) non copié(s) :
    - /var/www/upload/facture.pdf : Permission denied (11/12/2026 02:03:10)
[11/12/2026 02:04:45] FIN : ÉCHEC - code 9 - durée totale 4 min 45 s
============================================================
```

- `vaultsync history [job] [-n N]` liste les dernières exécutions, `vaultsync recap JOB [N]` affiche le dernier récapitulatif (ou le N-ième en remontant).
- Sur la page web, l'onglet **Journal** montre l'historique de tous les jobs, la page d'un job ses exécutions récentes, et chaque exécution ouvre son récapitulatif au-dessus du journal détaillé. Un lancement depuis la page web porte le nom de la personne connectée (« page web (admin) »).
- Les erreurs et avertissements apparaissent dans le récapitulatif au moment où ils se produisent. Les fichiers que rsync n'a pas pu lire (droits, erreur d'entrée/sortie du disque, fichier disparu) sont repris dans le bilan, avec la raison.
- **Les journaux suivent la sauvegarde.** À la fin de chaque exécution, le récapitulatif et le journal détaillé sont copiés dans un dossier `journaux/` sur chaque destination traitée, à côté de `incremental/`, `full/` et `archives/` (par exemple `backups/site-web/journaux/20261211-020000-4242.recap.txt`). Si le serveur est perdu, le disque ou le NAS dit encore ce que contient chaque sauvegarde et comment elle s'est passée.
  - Tous les protocoles sont concernés : SSH, partage SMB monté ou non, FTP, FTPS, SFTP.
  - Ces journaux suivent `retention_days`, comme les sauvegardes qu'ils décrivent. Un fichier ajouté à la main dans `journaux/` n'est jamais supprimé.
  - Les simulations (dry-run) ne copient rien. `restore` ignore ce dossier.
  - Si la copie échoue (destination injoignable), le récapitulatif local le signale (« journaux NON copiés sur : … ») sans changer le statut de la sauvegarde.
- Sur le serveur, les récapitulatifs sont supprimés avec les journaux, après `log_retention_days` jours. `history.tsv` garde les 4 000 à 5 000 dernières exécutions.

Le log d'un passage est indiqué par `status` (`last_log`). Le log général est `vaultsync.log` dans le dossier des logs.

---

## Plusieurs destinations

Quand plusieurs jobs envoient vers les mêmes serveurs, ou qu'un job doit envoyer vers plusieurs serveurs, déclare chaque serveur **une seule fois** comme destination, puis associe-le aux jobs avec le dossier voulu.

**1. Déclarer les destinations** (assistant) :

```sh
vaultsync dest add nas        # NAS du bureau, en SFTP
vaultsync dest add offsite    # serveur externe, en SSH
```

L'assistant demande le protocole, le serveur, le compte, puis :
- **SSH et SFTP** : il récupère la clé du serveur et affiche son empreinte. Vérifie-la sur le serveur (`ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`) avant d'accepter. Elle est ensuite exigée à chaque connexion : un serveur qui se fait passer pour le tien est refusé (code 10).
- **FTPS et SMB** : il demande le mot de passe et l'enregistre dans `secrets/<nom>` (dossier `700`, fichier `600`), jamais dans la configuration.
- **FTP en clair** : refusé, sauf accord explicite.
- **Archives chiffrées seulement** (facultatif) : la destination ne reçoit que des archives GPG qu'elle ne peut pas lire. Idéal pour un serveur externe auquel tu fais moins confiance.

À la fin, il teste la connexion et propose de créer une clé SSH si le serveur la refuse.

**2. Associer les destinations aux jobs** (`vaultsync setup <job>` propose la liste, ou dans la configuration) :

```ini
[site-web]
source=/var/www
destinations=nas:/sauvegardes/web, offsite:/web:archive@sun

[base-donnees]
source=/var/backups/mysql
destinations=nas:/sauvegardes/bdd
```

Forme : `destination:dossier[:mode]`, séparées par des virgules.
- Le **dossier** est propre au job : `site-web` et `base-donnees` partagent le même NAS, chacun dans son dossier. Sans dossier, c'est `fichiers/NOM_DU_JOB`, ou `bases/NOM_DU_JOB` pour une sauvegarde de bases de données.
- Le **mode** est facultatif ; sans lui, c'est le `mode` du job. Exemple : `offsite:/web:archive@sun` n'envoie qu'une archive le dimanche. Pour plusieurs parties, sépare-les par `+` : `incremental@mon-sat+archive@sun`.

**Rangement : fichiers/ et bases/.** Sur chaque destination, les sauvegardes de fichiers vont sous `fichiers/` et celles de bases de données sous `bases/` :

```
/sauvegardes/
├── fichiers/
│   ├── site-web/      incremental/  full/  archives/
│   └── documents/
└── bases/
    └── boutique/      incremental/  archives/ …
```

Pour ranger les sauvegardes qui existent déjà (à faire une fois, après la mise à jour) :

```sh
sudo vaultsync reorganize            # montre ce qui serait déplacé, sans rien toucher
sudo vaultsync reorganize --apply    # déplace sur chaque destination et met la configuration à jour
```

- Le déplacement se fait sur la destination elle-même (renommage) : rien n'est recopié, c'est immédiat même pour de gros volumes.
- Règle : `/sauvegardes/web` devient `/sauvegardes/fichiers/web` ; un dossier vide (implicite) devient `fichiers/NOM_DU_JOB`. Un chemin qui contient déjà `fichiers` ou `bases` n'est pas touché.
- Un job en cours n'est pas déplacé : relance la commande après sa fin. Si le nouveau dossier existe déjà sur la destination, rien n'est déplacé et l'ancien chemin reste dans la configuration : range à la main, puis relance.
- Une destination injoignable est sautée ; ses jobs continuent d'écrire à l'ancien endroit jusqu'au prochain `reorganize --apply`.
- Les autres jobs et destinations sont traités quand même ; le code de retour est 9 si l'un d'eux n'a pas pu être rangé.

**3. Utiliser** : rien ne change. `vaultsync run site-web` envoie vers chaque destination l'une après l'autre (modes, réessais, rétention). Si l'une échoue, les autres sont quand même faites ; le job est alors en échec et l'alerte `on_failure` part. `vaultsync status site-web` montre le dernier résultat de chaque destination.

**Protections** :
- `check` refuse deux jobs qui écriraient dans le même dossier d'une destination, ou l'un dans l'autre : la rétention de l'un effacerait les sauvegardes de l'autre.
- Un fichier de secrets lisible par d'autres, ou appartenant à un autre utilisateur, bloque le job (code 8).
- Un job à destinations ne peut pas avoir ses propres `host`, `user`, `protocol`… : la connexion appartient à la destination.

| Commande | Rôle |
|---|---|
| `vaultsync dest list` | destinations et jobs qui les utilisent |
| `vaultsync dest show nas` | paramètres, empreinte du serveur, jobs |
| `vaultsync dest add nas` | crée la destination, ou la modifie (signale un changement de clé du serveur) |
| `vaultsync dest test nas` | teste la connexion |
| `vaultsync dest keygen nas` | crée et installe une clé SSH dédiée |
| `vaultsync dest rm nas` | supprime une destination inutilisée et son fichier de secrets |

Les jobs « classiques », avec `protocol`, `host`, etc. dans leur propre section, continuent de fonctionner sans changement.

---

## Recettes

Toutes ces recettes se font avec `vaultsync setup <job>` ou en éditant le fichier de configuration, puis `vaultsync check`.

### Incrémental la semaine, archive le dimanche

```ini
mode=incremental@mon-sat,archive@sun
schedule=daily 02:30
retention_days=30
```

Chaque nuit, un dossier `incremental/<date>/` reçoit les fichiers nouveaux ou modifiés (voir [Restaurer une sauvegarde](#restaurer-une-sauvegarde)). Le dimanche, une archive `tar.gz` complète est créée.

**Composer ses propres combinaisons.** Chaque partie est `type@jours`, les parties sont séparées par `,` ; les jours sont `mon` à `sun` (ou `1` à `7`, lundi = 1), une plage `mon-fri`, une liste `mon+thu`. Un type sans jours tourne tous les jours. Plusieurs types le même jour sont faits l'un après l'autre.

| Je veux… | `mode=` |
|---|---|
| incrémental tous les jours, et en plus une archive le dimanche | `incremental,archive@sun` |
| incrémental en semaine, copie complète le mercredi, archive le week-end | `incremental@mon-fri,full@wed,archive@sat-sun` |
| copie complète lundi et jeudi seulement | `full@mon+thu` |

Pour une destination, `,` sépare déjà les destinations : on écrit les parties avec `+` (`offsite:/web:full@mon+thu+archive@sun`).

Sur la page web, plus rien à écrire : dans la fiche du job, la grille « Type de sauvegarde selon le jour » a une ligne par type (incrémental, copie complète, archive) et une case par jour. Chaque destination peut avoir sa propre grille (« Type de sauvegarde propre à… »), sinon elle suit celle du job.

### Être prévenu en cas d'échec

Le plus simple : **Réglages → Alertes** dans la page web, ou dans `[global]` :

```ini
[global]
notify_url=https://ntfy.sh/mon-sujet-secret   ; ntfy, ou tout webhook qui accepte un POST de texte
notify_email=admin@example.com                ; envoyé avec sendmail ou mail
notify_on=failure                             ; ou always : aussi en cas de succès
summary_time=08:00                            ; résumé quotidien (vide : aucun)
```

`vaultsync notify-test` envoie un message de test.

**Résumé quotidien** : avec `summary_time`, vaultsync envoie chaque jour l'état de toutes les sauvegardes. Une sauvegarde qui n'a pas tourné depuis trop longtemps y apparaît **en retard**, même sans échec : c'est ce qui révèle un cron arrêté ou une machine restée éteinte. La ligne cron (`# vaultsync:summary`) est ajoutée, déplacée ou retirée toute seule quand le réglage change. `vaultsync summary` affiche le résumé, `vaultsync summary --send` l'envoie tout de suite. Le message est envoyé par vaultsync lui-même, avec curl, wget ou python3 (aucune commande n'est exécutée), pour tous les jobs. Avec ntfy, installe l'application sur ton téléphone et abonne-toi au même sujet, choisi difficile à deviner.

Pour un besoin plus particulier, chaque job peut aussi lancer sa propre commande :

```ini
on_failure=/usr/local/bin/alerte.sh
```

La commande reçoit le nom du job, le code d'erreur, le chemin du log, etc. (voir [Hooks](#hooks)). Exemples :

```ini
; mail (nécessite mailutils ou équivalent)
on_failure=mail -s "sauvegarde $VAULTSYNC_JOB en échec" admin@example.com < "$VAULTSYNC_LOG"
; webhook (Slack, Teams, ntfy…)
on_failure=curl -fsS -d "vaultsync : $VAULTSYNC_JOB en échec (code $VAULTSYNC_EXIT_CODE)" https://ntfy.sh/mon-sujet
```

Teste-la tout de suite plutôt que d'attendre une vraie panne :

```sh
vaultsync test-hook site-web failure
```

### Chiffrer les archives

```ini
mode=archive
gpg=yes
gpg_recipient=backup@example.com
```

La clé **publique** doit être importée chez l'utilisateur qui lance vaultsync (`gpg --import cle.pub`). La clé privée n'a pas besoin d'être sur le serveur sauvegardé. Garde-la ailleurs, sinon tu ne pourras pas restaurer.

### Exclure des fichiers

```ini
exclude=*.tmp,cache/,node_modules/
```

### Vers un NAS en SFTP avec une clé

```ini
[documents]
protocol=sftp
host=nas.lan
user=backup
ssh_key=/home/backup/.ssh/vaultsync_ed25519
source=/srv/documents
destination=backups/documents
schedule=daily 01:15
```

### Vers un partage Windows / Samba

Trois possibilités :

- **Montage automatique** (recommandé, permet l'incrémental, rien à configurer sur le serveur) : vaultsync monte le partage au début de la commande et le démonte à la fin.
  ```ini
  protocol=smb
  host=nas.lan
  user=sauvegarde
  smb_share=backup
  smb_mount=/mnt/vaultsync/nas      ; dossier de base des points de montage
  secrets_file=/etc/vaultsync/secrets/nas   ; password=..., domain=... (facultatif)
  destination=serveur1
  mode=incremental@mon-sat,archive@sun
  ```
  - Il faut tourner en root (cron root, `sudo`) et avoir le paquet `cifs-utils` (`vaultsync deps` le propose).
  - Chaque commande monte le partage dans un point qui lui est propre (`/mnt/vaultsync/nas/PID-…`) : deux jobs en parallèle ne se démontent jamais le partage l'un sous l'autre. Les points laissés par un arrêt brutal sont nettoyés au montage suivant.
  - Le mot de passe passe par un fichier d'identifiants temporaire (mode 600), effacé juste après le montage : il n'apparaît ni dans `ps` ni dans les logs.
  - Options CIFS en plus (par exemple `vers=3.0`) : `mount_options=vers=3.0` dans le fichier de secrets.
  - Dans l'assistant (`setup`, `dest add`) : choix 1. Sur la page web : case « Monter le partage pendant la sauvegarde », cochée par défaut.

- **Partage déjà monté** par l'administrateur (par exemple dans `/etc/fstab`) :
  ```ini
  protocol=smb
  smb_mount=/mnt/nas-backup
  destination=/mnt/nas-backup/serveur1
  ```
  vaultsync vérifie que le partage est bien monté avant d'écrire. Il n'écrit jamais dans le dossier vide d'un montage absent.

- **Sans montage** (smbclient) : modes `archive` et `full` uniquement.
  ```ini
  protocol=smb
  host=nas.lan
  smb_share=backups
  user=backup
  secrets_file=/home/backup/.config/vaultsync/nas.secret
  mode=archive
  ```

### Vers un serveur FTPS

```ini
protocol=ftps
host=ftp.example.com
user=backup
secrets_file=/home/backup/.config/vaultsync/ftp.secret
```

Le fichier de secrets (mode `600`, créé par `setup`) contient :

```
password=…
```

Évite le FTP en clair : le mot de passe et les données circulent sans chiffrement.

### Limiter la durée et la charge

Pour ne pas ralentir le réseau pendant la journée (aussi dans **Réglages** de la page web) :

```ini
[global]
bwlimit=5000            ; environ 5 Mo/s par transfert (rsync et lftp ; smbclient ne sait pas limiter)
quiet_hours=08:00-18:00 ; aucun lancement automatique (cron, rattrapage, réessai) dans cette plage
```

Pendant les heures calmes, un lancement automatique est reporté au prochain horaire, et un réessai qui tomberait dans la plage n'est pas fait. Une sauvegarde déjà en cours continue jusqu'au bout. « Lancer maintenant » et `vaultsync run` ne sont pas concernés. Un job planifié pendant les heures calmes est refusé par `vaultsync check`. Les lignes cron lancent `run --auto` : après une mise à jour, relance `vaultsync install` pour qu'elles en profitent.


```ini
[global]
max_parallel=2          ; au plus 2 jobs en même temps, les autres attendent
queue_timeout=7200      ; abandon après 2 h d'attente

[gros-job]
job_timeout=14400       ; arrêt au bout de 4 h (code 13)
retries=3               ; jusqu'à 3 nouvelles tentatives sur erreur réseau
retry_delay=300
retry_backoff=yes       ; 5 min, puis 10, puis 20
```

### Sauvegarder des bases de données

Un job peut exporter des bases MariaDB/MySQL ou PostgreSQL juste avant chaque sauvegarde. Son `source` est le dossier des exports, créé en mode 700. S'il n'est pas indiqué, vaultsync prend un dossier propre au job : `db-exports/NOM_DU_JOB` dans son dossier d'état.

**Depuis la page web** : **Nouvelle sauvegarde → Bases de données**. Ce formulaire est séparé de celui des fichiers : pas de dossier à choisir, pas d'exclusions.
1. Saisis le type, le serveur (vide : ce serveur), l'utilisateur et le mot de passe.
2. **Tester la connexion et charger les bases** : vaultsync se connecte et affiche les bases du serveur (les bases système sont masquées), ou la cause d'un refus (mot de passe, serveur injoignable).
3. Coche les bases à sauvegarder, ou **Toutes les bases, y compris celles créées plus tard**.

Chaque base cochée est exportée dans son propre fichier et se restaure seule.

En ligne de commande, le même test : `printf 'db_type=mysql
db_user=sauvegarde
db_password=...
' | vaultsync db probe` liste les bases.

```ini
[bases]
destinations=nas:/backup/bases
source=/var/backups/bases     ; les exports sont écrits ici, puis envoyés
schedule=daily 01:30
db_type=mysql                 ; ou postgres
db_names=all                  ; ou : boutique, blog
```

- **Sans `db_user`** (vaultsync lancé en root), la connexion est locale en administrateur : socket de root pour MariaDB, compte `postgres` pour PostgreSQL. Rien à configurer sur Debian.
- **Avec un compte** : `db_user=sauvegarde` et le mot de passe dans un fichier en mode 600 (`db_secrets_file`, ligne `password=...`). Depuis la page web, le mot de passe saisi est rangé là automatiquement. Il ne passe jamais sur la ligne de commande, et ne figure ni dans la configuration ni dans les logs.
- **Fichiers produits** : `NOM.sql.gz` pour MariaDB/MySQL (`mysqldump --single-transaction`, la base est recréée à l'import) et `NOM.dump` pour PostgreSQL (`pg_dump -Fc`), avec `_globals.sql.gz` (rôles) si le compte est superutilisateur.
- **Si une seule base échoue** (connexion, base absente, disque plein), la sauvegarde est annulée et signalée en échec. Les exports précédents et la copie distante restent intacts.
- Une base retirée de la liste voit son export local supprimé. Les copies déjà envoyées suivent la rétention habituelle.

Le reste ne change pas : modes, chiffrement gpg, rétention, plusieurs destinations, alertes.

**Restaurer une base** : sur la page du job, **Restaurer → Restaurer une base de données**. Choisis la sauvegarde, le nom de la base d'origine, et éventuellement le nom de la nouvelle base. En ligne de commande :

```sh
vaultsync restore list bases                                        # sauvegardes disponibles
vaultsync restore-db bases nas incremental/20261209-013000 boutique   # -> boutique_restauree_20261209_1030
vaultsync restore-db bases nas archives/bases-20261208-013000.tar.gz boutique boutique_hier
```

La restauration va **toujours dans une base neuve**, qui ne doit pas exister : la base en service n'est jamais modifiée. Compare, puis bascule toi-même (renommage, ou copie des tables utiles). Si l'import échoue, la base neuve est retirée. Le déroulement est dans le log `*.restore.log` du job.

À la main, sans vaultsync :

```sh
gunzip -c boutique.sql.gz | mysql                 # MariaDB/MySQL : recrée la base « boutique » (écrase !)
createdb app && pg_restore -d app app.dump        # PostgreSQL (sous le compte postgres)
```

---

## Restaurer une sauvegarde

**Le plus simple** : sur la page d'un job, bouton **Restaurer**. Choisis la sauvegarde (dernière copie, copie complète ou archive, sur chaque destination), puis lance. En ligne de commande :

```sh
vaultsync restore list site-web                         # ce qui peut être restauré
vaultsync restore site-web nas archives/site-web-20261129-023000.tar.gz /srv/restauration
vaultsync restore site-web nas incremental/20261202-023000   # dossier choisi automatiquement
```

La restauration va **toujours dans un dossier neuf ou vide** : rien n'est écrasé, ni la source, ni un dossier existant. Sans dossier indiqué, c'est `restore/<job>-<date>` dans le dossier d'état (`/var/lib/vaultsync` pour root). L'archive est vérifiée (sha256), déchiffrée si besoin (la clé privée gpg doit être sur ce serveur), puis extraite. Le déroulement est dans le log `*.restore.log` du job. Compare ensuite, puis recopie toi-même ce dont tu as besoin. Pour un job sans destination nommée, la destination s'écrit `-`.

### Tester automatiquement la restauration

Une sauvegarde n'a de valeur que si elle se relit. Le **test de restauration** le vérifie sans rien toucher : pour chaque job et chaque destination, il prend la sauvegarde la plus récente et :
- pour une **copie** (incrémentale ou complète), télécharge quelques fichiers tirés au hasard parmi ceux qui n'ont pas changé depuis la sauvegarde, et les compare octet par octet à l'original ;
- pour une **archive**, la télécharge, contrôle sa somme sha256, la déchiffre si besoin, l'extrait, puis compare des fichiers de la même façon ;
- pour des **exports de bases**, vérifie aussi que le `.sql.gz` est intact.

Tout se passe dans un dossier temporaire, supprimé à la fin. Pour le lancer chaque semaine (aussi dans **Réglages → Sauvegardes**) :

```ini
[global]
verify=sun 05:00      ; chaque dimanche à 5 h ; alerte (notify_url, notify_email) si un test échoue
```

À la main : `vaultsync verify` (tous les jobs actifs) ou `vaultsync verify site-web`, ou le bouton **Tester maintenant** sur la page du job, qui affiche aussi le dernier résultat. Un job sans sauvegarde réussie, ou une archive chiffrée dont la clé privée gpg n'est pas sur ce serveur, est signalé « non vérifié », pas en échec. Le détail est dans le log `*.verify.log` du job.

Les sauvegardes sont aussi des fichiers ordinaires, lisibles avec les outils standard, même sans vaultsync. Voici l'organisation sur le serveur de destination :

```
destination/
  incremental/20261201-023000/        1re sauvegarde incrémentale : tout
  incremental/20261202-023000/        un dossier par passage (voir ci-dessous)
  full/20261201-023000/               copies complètes (les fichiers identiques sont des liens durs : peu d'espace)
  archives/site-web-20261129-023000.tar.gz[.gpg]
  archives/site-web-20261129-023000.tar.gz[.gpg].sha256
```

Les dates sont en UTC.

**Comment marche l'incrémental.** Chaque passage crée son propre dossier `incremental/<date>/`. La première fois, tout est copié. Ensuite, seuls les fichiers nouveaux ou modifiés sont envoyés :
- **SSH, disque local, SMB monté (rsync)** : chaque dossier du jour est complet. Les fichiers inchangés sont des liens durs vers le dossier précédent et ne prennent pas de place en plus. Un fichier supprimé de la source n'apparaît plus dans les dossiers suivants, mais reste dans les précédents. Chaque dossier se restaure seul.
- **SFTP, FTP, FTPS** : les liens durs n'existent pas. Le dossier du jour ne contient donc que les fichiers nouveaux ou modifiés. Le premier dossier d'une chaîne, la base, contient tout et est marqué par un fichier `<date>.base`. Les fichiers supprimés de la source ce jour-là sont listés dans `<date>.deleted`. Pour restaurer un jour, `vaultsync restore` repart de la base et applique chaque jour jusqu'à la date choisie. Une nouvelle base complète est faite tous les `full_every_days` jours (7 par défaut), pour que la rétention puisse supprimer les anciennes chaînes.

Les anciennes installations avaient un dossier unique `current/` et un `history/` : ils restent lisibles et restaurables. Avec rsync, le premier dossier `incremental/` s'appuie sur `current/` (liens durs). Une fois que la rétention a suffisamment de dossiers `incremental/`, tu peux supprimer `current/` et `history/` à la main.

**Récupérer l'état d'un jour donné** (SSH) :

```sh
rsync -a backup@backup.lan:/srv/backups/site-web/incremental/20261202-023000/ /var/www.restaure/
```

**Récupérer un fichier dans son ancienne version** : prends-le dans le dossier `incremental/<date>/` du jour voulu.

**Depuis une archive** :

```sh
scp backup@backup.lan:/srv/backups/site-web/archives/site-web-20261129-023000.tar.gz* .
sha256sum -c site-web-20261129-023000.tar.gz.sha256          # intégrité
tar -xzf site-web-20261129-023000.tar.gz -C /tmp/restaure
# archive chiffrée :
gpg -d site-web-20261129-023000.tar.gz.gpg | tar -xz -C /tmp/restaure
```

Restaure d'abord dans un dossier à part, puis compare avant d'écraser quoi que ce soit. Fais aussi un essai de restauration de temps en temps : une sauvegarde jamais testée n'en est pas vraiment une.

---

## Référence de la configuration

Format INI : une section `[global]` et une section par job. Le fichier est **lu, jamais exécuté**. Il doit être en `600` (au minimum, non modifiable par le groupe et les autres), sinon vaultsync refuse de le lire, car les hooks qu'il contient sont exécutés. Les commentaires commencent par `#` ou `;` en début de ligne. Exemple complet et commenté : [vaultsync.conf.example](vaultsync.conf.example).

### `[global]`

| Clé | Défaut | Rôle |
|---|---|---|
| `max_parallel` | `1` | nombre de jobs simultanés |
| `queue_timeout` | `7200` | attente maximale d'une place, en secondes (code 7 ensuite) |
| `log_max_kb` | `1024` | taille du log global avant rotation |
| `log_keep` | `5` | nombre d'anciens logs globaux gardés |
| `log_retention_days` | `30` | durée de conservation des logs de job |
| `web_bind` | `127.0.0.1` | adresse d'écoute de la page web |
| `web_port` | `8765` | port de la page web |
| `notify_url` | | adresse qui reçoit un POST à chaque alerte (ntfy, webhook) |
| `notify_email` | | e-mail prévenu à chaque alerte |
| `notify_on` | `failure` | `failure` ou `always` |
| `summary_time` | | heure du résumé quotidien (`HH:MM`) |
| `bwlimit` | `0` | débit maximal de chaque transfert, en Ko/s (0 : illimité ; sans effet avec smbclient) |
| `verify` | | test de restauration hebdomadaire : `JOUR HH:MM` (ex. `sun 05:00`) ; vide : jamais |
| `quiet_hours` | | plage `HH:MM-HH:MM` pendant laquelle aucune sauvegarde automatique ne démarre (ex. `08:00-18:00`, ou `22:00-06:00`) |
| `catchup` | `yes` | au démarrage, lance les sauvegardes manquées pendant que la machine était éteinte |

### Clés d'un job

| Clé | Défaut | Rôle |
|---|---|---|
| `enabled` | `yes` | `no` : le job n'est ni lancé ni installé dans cron |
| `protocol` | — | `ssh`, `sftp`, `ftp`, `ftps`, `smb` |
| `host`, `user`, `port` | — | serveur distant (port par défaut du protocole) |
| `source` | — | dossier ou fichier local, chemin absolu |
| `destination` | — | dossier sur le serveur (ou chemin local pour un SMB monté) |
| `mode` | `incremental` | `incremental`, `archive`, `full`, ou selon le jour : `incremental@mon-sat,archive@sun`, `full@1` |
| `schedule` | aucune | `hourly [MM]`, `daily HH:MM`, `weekly JOUR HH:MM`, `monthly JJ HH:MM` (1 à 28), `cron m h j M js` |
| `retention_days` | `0` | supprime les copies plus anciennes (0 = jamais) |
| `full_every_days` | `7` | SFTP, FTP, FTPS : nouvelle copie de base de l'incrémental tous les N jours (0 = jamais) ; sans effet avec rsync |
| `delete` | `no` | ancienne organisation seulement ; l'incrémental n'en a plus besoin : un fichier supprimé de la source n'est plus dans le dossier du jour suivant |
| `exclude` | — | motifs séparés par des virgules |
| `gpg`, `gpg_recipient` | `no` | chiffrement des archives |
| `ssh_key` | — | clé privée SSH à utiliser |
| `secrets_file` | — | fichier `600` : `password=…` (et `domain=…` pour SMB) |
| `on_success`, `on_failure` | — | commande lancée après le job |
| `retries` | `3` | nouvelles tentatives sur erreur transitoire (réseau, délai dépassé) |
| `retry_delay` | `300` | attente entre deux tentatives (s) |
| `retry_backoff` | `no` | `yes` : le délai double à chaque tentative |
| `job_timeout` | `0` | durée maximale en secondes (0 = illimitée) |
| `min_free_mb` | `100` | espace libre exigé sur la destination (0 = pas de contrôle) |
| `smb_share` | — | nom du partage (SMB sans montage) |
| `smb_mount` | — | point de montage CIFS. Seul : partage déjà monté. Avec `host` et `smb_share` : montage automatique par vaultsync |
| `tls_verify` | `yes` | FTPS : `no` seulement pour un certificat auto-signé de confiance |
| `destinations` | — | `nom:dossier[:mode], …` : envoi vers des destinations nommées (remplace `protocol`, `host`, `user`, `port`, `destination`, `ssh_key`, `secrets_file`, `smb_*`) |
| `db_type` | — | `mysql` (MariaDB aussi) ou `postgres` : exporte des bases dans `source` avant chaque sauvegarde |
| `db_names` | `all` | bases à exporter, séparées par des virgules |
| `db_host`, `db_port` | local | serveur de bases (vide : socket local) |
| `db_user` | — | compte de connexion (vide : administrateur local, vaultsync lancé en root) |
| `db_secrets_file` | — | fichier en mode 600 contenant `password=...` (exige `db_user`) |

### `[dest:NOM]` : destinations nommées

| Clé | Défaut | Rôle |
|---|---|---|
| `protocol`, `host`, `user`, `port` | — | comme pour un job |
| `ssh_key` | — | clé privée SSH |
| `secrets_file` | `secrets/NOM` | fichier de mots de passe (`600`, dans un dossier `700`) |
| `smb_share`, `smb_mount`, `tls_verify` | — | comme pour un job |
| `host_key` | — | SSH/SFTP : clé du serveur, **obligatoire**, enregistrée par `dest add` |
| `allow_insecure` | `no` | FTP en clair : `yes` pour l'autoriser |
| `encrypt` | `no` | `gpg` : uniquement des archives chiffrées sur cette destination |
| `gpg_recipient` | — | destinataire GPG si `encrypt=gpg` |

Les mots de passe ne vont **jamais** dans la configuration : seulement dans `secrets_file`. Ils n'apparaissent ni dans la ligne cron, ni dans les logs, ni dans `ps`.

### Protocoles et modes possibles

| Protocole | Outil | incrémental | archive | full |
|---|---|---|---|---|
| `ssh` | rsync | oui | oui | oui |
| `sftp`, `ftp`, `ftps` | lftp | oui | oui | oui |
| `smb` + `smb_mount` (déjà monté ou montage automatique) | rsync (local) | oui | oui | oui |
| `smb` sans montage | smbclient | non | oui | oui |

---

## Référence des commandes

```
vaultsync [options] <commande> [arguments]
```

| Commande | Rôle |
|---|---|
| `setup [job]` | assistant de création ou de modification d'un job |
| `keygen <job>` | crée une clé SSH, l'installe sur le serveur et l'enregistre dans le job |
| `dest list\|show\|add\|test\|keygen\|rm [nom]` | destinations nommées (voir [Plusieurs destinations](#plusieurs-destinations)) |
| `install [-f] [job]` | dry-run, puis ajout de la tâche cron du job (ou de tous les jobs actifs) ; `-f` installe même si le dry-run échoue |
| `uninstall [job]` | retire les tâches cron de vaultsync |
| `run <job>` | exécute le job (c'est ce que lance cron) |
| `dry-run <job>` | simulation complète, sans rien modifier |
| `list [--porcelain]` | tous les jobs ; `--porcelain` : format stable pour les scripts (champs séparés par des tabulations) |
| `status [job]` | état général, ou détail d'un job |
| `show <job>` | paramètres du job, secrets masqués |
| `enable` / `disable <job>` | active ou suspend un job |
| `reorganize [--apply] [job]` | range les sauvegardes des destinations sous `fichiers/` et `bases/` (sans `--apply` : aperçu) |
| `job copy <job> <nouveau>` | duplique un job : mêmes réglages, autre dossier sur les destinations, créé désactivé |
| `check` | valide la configuration |
| `restore list <job>` | points de restauration de chaque destination |
| `restore <job> <dest> <point> [dossier]` | restaure dans un dossier neuf (rien n'est écrasé) |
| `restore-db <job> <dest\|-> <point> <base> [nouvelle]` | importe une base sauvegardée dans une base neuve (jamais par-dessus la base en service) |
| `config export [fichier]` | configuration complète sans mot de passe (sortie standard par défaut) |
| `config import <fichier>` | remplace la configuration après vérification (ancienne gardée en `.bak-DATE`) et liste les mots de passe à recréer |
| `self-update [--check]` | met à jour depuis le dépôt git d'installation, puis relance la page web |
| `verify [--send] [job]` | test de restauration : relit des fichiers de la dernière sauvegarde et les compare aux originaux (code 9 si une sauvegarde est illisible ; `--send` : alerte en cas d'échec) |
| `usage [--porcelain] [job]` | espace occupé par chaque sauvegarde sur chaque destination, place libre, évolution sur 7 jours |
| `catchup` | lance une fois chaque job installé dont l'horaire prévu est passé sans exécution |
| `summary [--send]` | résumé de toutes les sauvegardes ; `--send` l'envoie par les notifications |
| `notify-test` | envoie une notification de test (`notify_url`, `notify_email`) |
| `test-hook <job> [success\|failure]` | lance l'alerte du job avec des valeurs de test |
| `deps [--check]` | vérifie les outils ; propose de les installer (`--check` : vérification seule) |
| `web start\|stop\|status` | page web |
| `web bind <adresse>` | ouvre la page au réseau local, en HTTPS (`127.0.0.1` : cette machine seulement) |
| `job put\|rm <job>`, `dest put <nom>`, `global show\|put` | création et modification sans question, lignes `cle=valeur` sur l'entrée standard (utilisées par la page web) |
| `web enable\|disable` | relance automatique de la page web au démarrage |
| `web passwd [user] [--role R]` | crée un compte de la page web ou change son mot de passe ; rôle `lecture`, `operateur` ou `admin` |
| `web users` | liste les comptes et leur rôle |
| `web role <user> <rôle>` | change le rôle d'un compte (le dernier admin reste admin) |
| `web rm <user>` | supprime un compte et ferme ses sessions |
| `web static` | génère la page HTML statique (sans python3) |

| Option | Rôle |
|---|---|
| `-c FICHIER` | autre fichier de configuration |
| `-v` | plus de détails |
| `-q` | n'affiche que les erreurs |
| `-y` | répond oui aux confirmations (indispensable sans terminal) |
| `-h`, `-V` | aide, version |

### Codes de retour

Utiles dans un script ou dans un hook :

| Code | Sens | Code | Sens |
|---|---|---|---|
| 0 | succès | 8 | pré-contrôle en échec (source absente, partage non monté…) |
| 1 | erreur générique | 9 | transfert en échec |
| 2 | mauvaise utilisation | 10 | authentification refusée |
| 3 | configuration invalide | 11 | espace disque insuffisant |
| 4 | job inconnu | 12 | outil manquant |
| 5 | job désactivé | 13 | `job_timeout` dépassé |
| 6 | job déjà en cours | 20 | fonction non disponible |
| 7 | attente d'une place trop longue | | |

### Hooks

`on_success` et `on_failure` sont lancés après le job (une fois les verrous libérés), avec ces variables :

| Variable | Contenu |
|---|---|
| `VAULTSYNC_JOB` | nom du job |
| `VAULTSYNC_STATUS` | `success` ou `failure` |
| `VAULTSYNC_EXIT_CODE` | code de retour (voir le tableau ci-dessus) |
| `VAULTSYNC_LOG` | chemin du log du passage |
| `VAULTSYNC_DURATION` | durée en secondes |
| `VAULTSYNC_ATTEMPTS` | nombre de tentatives |
| `VAULTSYNC_TEST` | `1` quand c'est un `test-hook` |

Un hook en échec est noté dans le log, mais ne change pas le résultat du job.

### Cron

Chaque ligne installée se termine par `# vaultsync:job=NOM` (et `# vaultsync:web` pour la page web). vaultsync ne modifie que ces lignes. Avant chaque écriture, l'ancien crontab est copié dans `crontab-backups/` (dossier d'état). Un job sans `schedule` ou désactivé n'est pas installé.

Après un redémarrage du serveur, il n'y a rien à faire : cron relance les jobs aux heures prévues, et les verrous laissés par un arrêt brutal sont repris automatiquement. Les passages manqués pendant que la machine était éteinte sont **rattrapés** 2 minutes après le démarrage (`catchup=yes`, par défaut ; ligne `@reboot … catchup # vaultsync:catchup`, ajoutée par `install`). Chaque job n'est relancé qu'une fois, même s'il a manqué plusieurs passages. Les planifications `cron …` (expression libre) ne sont pas rattrapées. Pour désactiver : décoche la case dans **Réglages**, ou `echo catchup=no | vaultsync global put`.

---

## Page web

```sh
vaultsync web passwd admin    # crée le compte (12 caractères minimum)
vaultsync web start           # → http://127.0.0.1:8765/
vaultsync web enable          # la relancer à chaque démarrage du serveur
```

Elle permet de :
- créer, modifier et supprimer une sauvegarde ou une destination (SSH, SMB, SFTP, FTPS), même sans configuration au départ ;
- restaurer une sauvegarde dans un dossier neuf, et tester qu'elle se relit (test de restauration) ;
- voir l'espace occupé par chaque sauvegarde, la place libre et l'évolution sur 7 jours ;
- régler les alertes (ntfy, webhook, e-mail) et les tester, changer les réglages généraux et ton mot de passe ;
- voir les jobs, leur dernier résultat, leurs paramètres et leurs logs (filtres par niveau et par texte) ;
- pour un job à plusieurs destinations, le dernier résultat de chacune ; la page « Destinations » liste les serveurs, leur empreinte, les jobs qui les utilisent, et permet de tester la connexion ;
- lancer un job ou un dry-run, tester une alerte ;
- activer ou suspendre un job, installer ou retirer sa tâche cron (avec aperçu de la ligne, puis confirmation).

Pour commencer : **Destinations → Nouvelle destination**, puis **Jobs → Nouvelle sauvegarde**, et enfin installe la tâche cron depuis la page du job.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/nouvelle-sombre.png">
  <img src="docs/images/nouvelle-clair.png" alt="Formulaire de création d'une sauvegarde : dossier, destinations, mode, planification">
</picture>

La page d'un job, avec le résultat de chaque destination :

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/job-sombre.png">
  <img src="docs/images/job-clair.png" alt="Page d'un job : destinations, exécutions récentes, paramètres et gestion">
</picture>

Les serveurs de destination :

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/destinations-sombre.png">
  <img src="docs/images/destinations-clair.png" alt="Page Destinations : serveur, jobs liés, chiffrement et empreinte de chaque destination">
</picture>

**Plusieurs comptes** : un admin crée les comptes dans **Comptes** (menu de gauche), avec un rôle :

| Rôle | Peut |
|---|---|
| `lecture` | consulter les jobs, destinations, logs et l'espace ; changer son propre mot de passe |
| `operateur` | en plus : lancer, simuler, restaurer, activer ou suspendre un job |
| `admin` | tout : créer, modifier et supprimer jobs et destinations, réglages, alertes, cron, comptes |

Chaque permission est vérifiée par le serveur, pas seulement masquée dans la page. Il reste toujours au moins un admin. Changer le rôle ou le mot de passe d'un compte, ou le supprimer, ferme ses sessions ouvertes. En ligne de commande :

```sh
vaultsync web passwd lea --role operateur   # crée le compte (ou change son mot de passe)
vaultsync web users                         # liste : compte rôle
vaultsync web role lea lecture              # change le rôle
vaultsync web rm lea                        # supprime le compte
```

Les comptes créés avant cette version restent admin.

**Accès depuis un autre poste** : par défaut, la page n'écoute que sur la machine elle-même. Deux solutions :
- **tunnel SSH** (recommandé, rien à ouvrir) : `ssh -L 8765:127.0.0.1:8765 serveur`, puis ouvre `http://127.0.0.1:8765/` sur ton poste ;
- **réseau local** : `vaultsync web bind 192.168.1.10` (l'adresse IP de la machine ; `0.0.0.0` est refusé), puis ouvre `https://192.168.1.10:8765/`. La page passe en HTTPS avec un certificat créé sur place (`openssl` requis) : le navigateur affiche donc un avertissement la première fois. Si un pare-feu est actif, ouvre le port 8765 pour ton réseau seulement.

**Démarrage automatique** : `web enable` ajoute une ligne `@reboot` au crontab, après confirmation. Si l'adresse réseau n'est pas encore prête au démarrage, vaultsync réessaie toutes les 10 s pendant 3 minutes (`VAULTSYNC_BOOT_WAIT`). `web disable` retire cette ligne.

**Sécurité** : mots de passe hachés (PBKDF2-SHA256), session de 30 min d'inactivité (12 h au maximum), conservée quand la page redémarre (`web/sessions.json` en 600, avec seulement l'empreinte des jetons) et fermée si le mot de passe du compte change, adresse bloquée 15 min après 5 échecs de connexion, protection CSRF et contrôle de l'origine, aucun JavaScript. Un mot de passe de destination saisi dans la page est enregistré dans un fichier en 600 et n'est jamais réaffiché ; il est redemandé si le serveur change. L'empreinte d'un serveur SSH est à confirmer avant l'enregistrement. Les alertes (des commandes), les chemins de clés et les montages ne se modifient que sur le serveur.

**Sans python3** : `web start` génère une page HTML statique en lecture seule (`web/index.html` dans le dossier d'état), mise à jour après chaque job. Elle n'est pas servie sur le réseau ; ouvre-la localement.

---

## Dépannage

| Symptôme | Piste |
|---|---|
| `code 3` : configuration invalide | `vaultsync check` indique la ligne et la clé en cause |
| « modifiable par le groupe ou les autres » | `chmod 600 ~/.config/vaultsync/vaultsync.conf` |
| `code 10` : authentification refusée | `vaultsync keygen <job>` (ou `dest keygen <nom>`), ou vérifie `ssh_key` / `secrets_file` ; « Host key verification failed » : la clé du serveur a changé, vérifie puis `vaultsync dest add <nom>` |
| `code 12` : outil manquant | `vaultsync deps` |
| `code 8` : pré-contrôle | source absente, partage SMB non monté, destination inaccessible : voir le log |
| `code 6` : déjà en cours | le passage précédent n'est pas fini (`vaultsync status <job>`) |
| `code 11` : espace disque | libère de la place, ou réduis `retention_days`, ou ajuste `min_free_mb` |
| la tâche cron ne se lance pas | `crontab -l` doit montrer la ligne ; regarde le log global et le journal de cron (`/var/log/syslog` ou `journalctl -u cron`) |
| « confirmation impossible sans terminal » | ajoute `-y` |
| « modules introuvables » | réinstalle avec `sh install.sh`, ou indique le dossier avec `VAULTSYNC_LIBDIR` |
| comprendre ce qui se passe | `vaultsync -v dry-run <job>`, puis le log indiqué par `status` |

---

## Développement

### Organisation du code

```
bin/vaultsync               point d'entrée : options, choix de la sous-commande
lib/vaultsync/
  core.sh                   codes de retour, utilitaires, chemins, logs
  config.sh                 lecture, validation et écriture de la configuration
  schedule.sh               jours, modes par jour, conversion en cron
  lock.sh                   verrous par job et places globales
  cron.sh                   install / uninstall
  run.sh                    exécution d'un job : reprises, délai maximal, hooks, statut
  archive.sh                archives tar.gz (+ gpg, sha256)
  retention.sh              suppression des copies anciennes
  engines/common.sh         choix du moteur, classement des erreurs
  engines/rsync.sh          ssh et SMB monté
  engines/lftp.sh           sftp, ftp, ftps
  engines/smbclient.sh      SMB sans montage
  commands.sh               list, status, show, enable, check
  deps.sh                   détection et installation des outils
  setup.sh                  assistant, clé SSH
  dest.sh                   destinations nommées, clé d'hôte épinglée, chevauchements
  usage.sh                  espace occupé sur les destinations (mesure, historique)
  verify.sh                 test de restauration (relecture et comparaison)
  maint.sh                  export/import de la configuration, mise à jour depuis git
  catchup.sh                rattrapage au démarrage, lignes cron annexes
  db.sh                     export des bases MariaDB/MySQL et PostgreSQL avant la sauvegarde
  summary.sh                résumé quotidien et sa ligne cron
  recap.sh                  récapitulatif horodaté de chaque exécution, history, recap
  restore.sh                restauration (liste des points, téléchargement, extraction)
  edit.sh                   création et modification sans question (page web)
  web.sh                    page web : démarrage, comptes, page statique, boot
share/vaultsync/web/
  server.py                 serveur web (bibliothèque standard Python uniquement)
  forms.py, ui.py           formulaires, composants HTML
  style.css                 design clair et sombre (servi localement :
                            aucun CDN, aucun JavaScript, CSP style-src 'self')
install.sh                  installation / désinstallation
tests/                      suites de tests
```

`bin/vaultsync` trouve ses modules à côté de lui (`../lib/vaultsync`), y compris à travers un lien symbolique. On peut donc le lancer directement depuis le dépôt, sans l'installer. `VAULTSYNC_LIBDIR` et `VAULTSYNC_SHAREDIR` forcent d'autres emplacements.

Règles du code : POSIX `sh` strict (ni `local` ni tableaux ; les variables internes des fonctions commencent par `_`), `set -u`, `umask 077`. La configuration est lue avec awk et n'est jamais « sourcée ».

### Tests

Les tests tournent dans un conteneur Debian, qui démarre de vrais serveurs SFTP, FTP/FTPS (vsftpd) et SMB (samba). Chaque suite passe sous `dash` et sous `bash`.

```sh
sh tests/docker-test.sh                  # toutes les suites (Docker requis)
sh tests/docker-test.sh web-tests        # une seule suite
sh tests/lint.sh                         # shellcheck
```

| Suite | Couvre |
|---|---|
| `run-tests` | configuration, sous-commandes, logs, verrous, codes de retour, `install.sh` |
| `transfer-tests` | rsync, modes, rétention, dry-run, GPG |
| `cron-tests` | installation et retrait cron, confirmation |
| `retry-tests` | reprises, délai maximal, hooks, pré-contrôles |
| `protocol-tests` | SFTP, FTP, FTPS, SMB, restauration, dépendances |
| `setup-tests` | assistant, clé SSH |
| `web-tests` | comptes et rôles (droits vérifiés côté serveur), serveur, scénario HTTP complet, création et modification en HTTPS, démarrage au boot, page statique |
| `dest-tests` | destinations : validation, plusieurs destinations, secrets, clé d'hôte (vrai sshd), assistant |
| `maint-tests` | export/import de la configuration (sans mot de passe, refus d'un fichier invalide, cron), mise à jour depuis un vrai dépôt git |
| `verify-tests` | test de restauration : copie, archive, SMB réel, altérations détectées, alerte, ligne cron |
| `db-tests` | bases : exports MariaDB et PostgreSQL réels, échecs (mot de passe, base absente), restauration, édition |

Non couvert automatiquement : rsync sur SSH contre un vrai `sshd` (un faux `ssh` simule les réponses ; SFTP et la clé d'hôte épinglée, eux, sont testés contre un vrai `sshd`), un vrai montage CIFS, la saisie masquée sur un vrai terminal, `ssh-copy-id` réel et l'installation réelle de paquets.

### Limites connues

- La page web ne modifie ni les alertes, ni la connexion d'un job sans destination nommée : utilise `vaultsync setup <job>`.
- smbclient ne permet pas l'incrémental : utilise le montage automatique (`smb_mount` avec `host` et `smb_share`) pour en profiter.
- Les planifications `cron …` (expression libre) ne sont pas rattrapées après un arrêt de la machine.

Le cahier des charges complet est dans [SPEC.md](SPEC.md).

## Licence

[MIT](LICENSE)
