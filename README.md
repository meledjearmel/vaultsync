# vaultsync

Sauvegardes planifiées vers un serveur distant (SSH, SFTP, FTP/FTPS, SMB), en un seul script POSIX `sh`, sans dépendance obligatoire autre que les outils de transfert du protocole choisi.

- Modes incrémental, archive (`tar.gz`, chiffrement GPG optionnel) et copie complète, combinables selon le jour.
- Rétention par ancienneté, en gardant toujours la dernière copie complète et la dernière archive.
- Planification par cron : lignes marquées, sauvegarde du crontab avant chaque écriture.
- Reprises sur erreur transitoire, délai maximal par job, hooks `on_success` / `on_failure`.
- Verrous par job et limite globale de jobs simultanés.
- Assistant interactif, génération et déploiement de clé SSH.
- Page web optionnelle (python3) pour consulter et piloter les jobs.

Le cahier des charges complet est dans [SPEC.md](SPEC.md).

## Installation

```sh
sudo install -m 755 vaultsync.sh /usr/local/bin/vaultsync
vaultsync deps          # vérifie les outils et propose de les installer
vaultsync setup         # crée le premier job
```

Dépendances selon l'usage :

| Usage | Outils |
|---|---|
| `ssh`, SMB monté | `rsync`, `ssh` |
| `sftp`, `ftp`, `ftps` | `lftp` |
| `smb` sans montage | `smbclient` |
| archives | `tar`, `gzip`, `sha256sum` ; `gpg` si `gpg=yes` |
| clé SSH | `ssh-keygen`, `ssh-copy-id` |
| page web | `python3` (sinon page HTML statique) |

`vaultsync deps` détecte le gestionnaire de paquets (apt, dnf, yum, zypper, pacman, apk) et demande confirmation avant d'installer quoi que ce soit.

## Emplacements

| | Utilisateur | root |
|---|---|---|
| Configuration | `~/.config/vaultsync/vaultsync.conf` | `/etc/vaultsync/vaultsync.conf` |
| Logs | `~/.local/state/vaultsync/` | `/var/log/vaultsync/` |
| État, verrous | `~/.local/state/vaultsync/` | `/var/lib/vaultsync/` |

Variables pour les changer : `VAULTSYNC_CONFIG`, `VAULTSYNC_LOG_DIR`, `VAULTSYNC_STATE_DIR` (ou l'option `-c FICHIER`).

## Démarrage rapide

```sh
vaultsync setup site-web      # questions : protocole, hôte, source, mode, planification…
vaultsync dry-run site-web    # simulation : rien n'est copié ni supprimé
vaultsync install site-web    # dry-run puis ajout de la ligne cron (confirmation demandée)
vaultsync status site-web     # dernière exécution, résultat, log
```

Si le serveur refuse l'authentification SSH, `setup` propose de générer une clé `~/.ssh/vaultsync_ed25519` et de la déployer. `vaultsync keygen <job>` fait la même chose pour un job existant.

## Configuration

Format INI : une section `[global]` et une section par job. Le fichier est lu, jamais exécuté. Il doit être en `600` (ou au moins non modifiable par le groupe et les autres), sinon le script refuse de le lire. Exemple complet : [vaultsync.conf.example](vaultsync.conf.example).

```ini
[global]
max_parallel=1          ; jobs simultanés
queue_timeout=7200      ; attente maximale d'une place (s)
log_max_kb=1024         ; rotation du log global
log_keep=5
log_retention_days=30   ; logs de job
web_bind=127.0.0.1
web_port=8765

[site-web]
protocol=ssh
host=backup.example.lan
user=backup-sync
source=/var/www
destination=/srv/backups/site-web
mode=incremental@mon-sat,archive@sun
schedule=daily 02:30
retention_days=14
on_failure=/usr/local/bin/alerte.sh
```

### Clés d'un job

| Clé | Défaut | Rôle |
|---|---|---|
| `enabled` | `yes` | `no` : le job n'est ni lancé ni installé |
| `protocol` | — | `ssh`, `sftp`, `ftp`, `ftps`, `smb` |
| `host`, `user`, `port` | — | serveur distant |
| `source` | — | dossier local, chemin absolu |
| `destination` | — | dossier distant (ou local pour un SMB monté) |
| `mode` | `incremental` | `incremental`, `archive`, `full`, ou par jour : `incremental@mon-sat,archive@sun`, `full@1` (1er du mois) |
| `schedule` | aucune | `hourly [MM]`, `daily HH:MM`, `weekly JOUR HH:MM`, `monthly JJ HH:MM`, `cron <5 champs>` |
| `retention_days` | `0` | suppression des copies plus anciennes (0 = jamais) |
| `delete` | `no` | incrémental : propager les suppressions de la source |
| `exclude` | — | motifs séparés par des virgules |
| `gpg`, `gpg_recipient` | `no` | chiffrement des archives |
| `ssh_key` | — | clé privée SSH |
| `secrets_file` | — | fichier `600` contenant `password=…` (et `domain=…` pour SMB) |
| `on_success`, `on_failure` | — | commande lancée après le job |
| `retries`, `retry_delay`, `retry_backoff` | `3`, `300`, `no` | reprises sur erreur transitoire (réseau, délai) ; `backoff` double le délai |
| `job_timeout` | `0` | durée maximale en secondes (0 = illimitée) |
| `min_free_mb` | `100` | espace libre exigé sur la destination |
| `smb_share` | — | partage, pour `protocol=smb` via smbclient |
| `smb_mount` | — | point de montage CIFS : rsync local, incrémental possible |
| `tls_verify` | `yes` | FTPS : `no` seulement pour un certificat auto-signé de confiance |

Les mots de passe ne vont jamais dans la configuration, la ligne cron ni les logs : uniquement dans `secrets_file`.

### Protocoles et modes

| Protocole | Moteur | incrémental | archive | full |
|---|---|---|---|---|
| `ssh` | rsync | oui | oui | oui |
| `sftp`, `ftp`, `ftps` | lftp | oui (mirror) | oui | oui |
| `smb` + `smb_mount` | rsync local | oui | oui | oui |
| `smb` sans montage | smbclient | non | oui | oui |

FTP en clair transmet le mot de passe sans chiffrement : préférez FTPS ou SFTP.

### Organisation sur la destination

```
destination/
  current/                         copie incrémentale à jour
  history/20261202T023000Z/        fichiers remplacés ou supprimés lors de ce passage
  full/20261201T023000Z/           copies complètes (écrites en .partial puis renommées)
  archives/site-web-20261129T023000Z.tar.gz[.gpg]
  archives/site-web-20261129T023000Z.tar.gz[.gpg].sha256
```

Les horodatages sont en UTC. La rétention s'appuie sur ces noms, pas sur les dates des fichiers.

## Commandes

```
vaultsync [options] <commande> [arguments]

setup [job]               assistant (création ou modification)
keygen <job>              clé SSH : génération, déploiement, enregistrement
install [-f] [job]        dry-run puis installation cron ; -f malgré un dry-run en échec
uninstall [job]           retire les lignes cron marquées
run <job>                 exécute un job (appelé par cron)
dry-run <job>             simulation
list [--porcelain]        liste des jobs
status [job]              état général ou détail d'un job
check                     valide la configuration
test-hook <job> [success|failure]
deps [--check]            dépendances
web start|stop|status|enable|disable|static
web passwd [user]
enable|disable <job>
show <job>                paramètres, secrets masqués

Options : -c FICHIER, -v (verbeux), -q (silencieux), -y (oui aux confirmations), -h, -V
```

### Codes de retour

| Code | Sens | Code | Sens |
|---|---|---|---|
| 0 | succès | 8 | pré-contrôle en échec (source, montage…) |
| 1 | erreur générique | 9 | transfert en échec |
| 2 | usage | 10 | authentification |
| 3 | configuration invalide | 11 | espace disque insuffisant |
| 4 | job inconnu | 12 | dépendance manquante |
| 5 | job désactivé | 13 | `job_timeout` dépassé |
| 6 | job déjà en cours | 20 | fonction non disponible |
| 7 | attente d'une place dépassée | | |

## Cron

`vaultsync install` lance d'abord un dry-run, montre la ligne et demande confirmation. Chaque ligne se termine par `# vaultsync:job=NOM`. Seules ces lignes sont modifiées par `install` et `uninstall` ; le reste du crontab est conservé, et une copie est enregistrée dans le dossier d'état avant chaque écriture. Un job sans `schedule` n'est pas installé.

## Hooks

`on_success` et `on_failure` sont lancés une fois les verrous libérés, avec :

| Variable | Contenu |
|---|---|
| `VAULTSYNC_JOB` | nom du job |
| `VAULTSYNC_STATUS` | `success` ou `failure` |
| `VAULTSYNC_EXIT_CODE` | code de retour du job |
| `VAULTSYNC_LOG` | log du passage |
| `VAULTSYNC_DURATION` | durée en secondes |
| `VAULTSYNC_ATTEMPTS` | nombre de tentatives |
| `VAULTSYNC_TEST` | `1` lors d'un `test-hook` |

L'échec d'un hook est journalisé mais ne change pas le code de retour du job. `vaultsync test-hook site-web failure` permet de vérifier une alerte sans attendre une vraie panne.

## Page web

```sh
vaultsync web passwd admin    # 12 caractères minimum, haché en PBKDF2-SHA256
vaultsync web start           # http://127.0.0.1:8765/
vaultsync web stop
vaultsync web enable          # relance la page à chaque démarrage du serveur
vaultsync web disable
```

`web enable` ajoute une ligne `@reboot … # vaultsync:web` au crontab, après confirmation. Au démarrage, la page est relancée ; si l'adresse `web_bind` n'est pas encore disponible, le script réessaie toutes les 10 s pendant 180 s (`VAULTSYNC_BOOT_WAIT`). `uninstall` ne touche pas à cette ligne. Les sauvegardes elles-mêmes reprennent sans action après un redémarrage, puisque cron les relance ; les verrous laissés par un arrêt brutal sont repris automatiquement.

Elle affiche les jobs, leurs paramètres et leurs logs (filtres par niveau et texte), et permet de lancer un job, un dry-run, un test de hook, d'activer ou désactiver un job, d'installer ou retirer sa tâche cron (avec aperçu puis confirmation).

- Écoute par défaut sur `127.0.0.1`. Pour le réseau local, mettez l'adresse de la machine dans `web_bind` ; `0.0.0.0` est refusé.
- Il n'y a pas de HTTPS : sur un réseau qui n'est pas de confiance, placez la page derrière un reverse proxy TLS ou utilisez un tunnel SSH (`ssh -L 8765:127.0.0.1:8765 serveur`).
- Sessions de 30 min d'inactivité (12 h maximum), verrouillage de l'adresse après 5 échecs de connexion, jeton CSRF, contrôle d'`Origin`, CSP stricte, aucun JavaScript.
- Sans python3, `web start` génère une page statique (`index.html` dans le dossier d'état, mode `600`), régénérée après chaque job, à ouvrir localement.

## Logs

- Log global `vaultsync.log`, avec rotation selon `log_max_kb` et `log_keep`.
- Un log par passage dans `jobs/<job>/`, supprimé après `log_retention_days`.
- `-v` affiche le détail ; `-q` n'affiche que les erreurs.

## Tests

Les tests tournent dans un conteneur Debian qui démarre de vrais serveurs SFTP, FTP/FTPS (vsftpd) et SMB (samba). Chaque suite passe sous `dash` et sous `bash`.

```sh
sh tests/docker-test.sh                  # toutes les suites
sh tests/docker-test.sh web-tests        # une seule suite
sh tests/lint.sh                         # shellcheck sur le script et les tests
```

| Suite | Couvre |
|---|---|
| `run-tests` | configuration, sous-commandes, logs, verrous, codes de retour |
| `transfer-tests` | rsync, modes, rétention, dry-run, GPG |
| `cron-tests` | installation et retrait cron, confirmation |
| `retry-tests` | reprises, délai maximal, hooks, pré-contrôles |
| `protocol-tests` | SFTP, FTP, FTPS, SMB, dépendances |
| `setup-tests` | assistant, clé SSH |
| `web-tests` | comptes, serveur, scénario HTTP, page statique |

Non couvert par les tests automatiques : SSH contre un vrai `sshd` (un faux `ssh` simule les réponses), un vrai montage CIFS, la saisie masquée sur un vrai terminal, `ssh-copy-id` réel et l'installation réelle de paquets.

## Limites connues

- La page web ne modifie pas les paramètres des jobs : utilisez `vaultsync setup <job>`.
- Les sessions web et les compteurs d'échecs sont perdus au redémarrage du serveur web.
- smbclient ne permet pas l'incrémental : montez le partage (`smb_mount`) pour en bénéficier.
