# backup-sync.sh : cahier des charges (v1)

Statut : VALIDÉ le 2026-12-02. Référence pour le développement avec Claude Code.

## 1. Objectif
Script POSIX `sh` (compatible bash, zsh, dash) installé sur le **serveur source** (mode push).
Il crée et gère des tâches cron qui copient périodiquement des données vers un serveur de destination.
Nom : `vaultsync` (point d'entrée `bin/vaultsync`, modules dans `lib/vaultsync/` ; anciennement `vaultsync.sh`, puis `backup-sync.sh`, renommé le 2026-12-02 ; chemins `/etc/vaultsync/`, utilisateur `vaultsync`, etc.), dossier : `shell-backup-file`.

## 2. Périmètre v1
- Données : fichiers et dossiers uniquement (dumps de base de données : v2).
- Plusieurs jobs dans un fichier de configuration.
- Tout est configurable par job : protocole, mode, fréquence, rétention, hooks.

## 3. Sous-commandes
| Commande | Rôle |
|---|---|
| `setup` | Assistant interactif : crée ou modifie un job dans la config |
| `install [job]` | Installe la tâche cron du job (affiche la ligne, demande confirmation) |
| `uninstall [job]` | Retire uniquement les lignes cron marquées par le script |
| `run <job>` | Exécute un job (appelé par cron) |
| `dry-run <job>` | Simule sans rien copier ni supprimer |
| `list` / `status` | Liste les jobs, dernière exécution, résultat, cron actif ou non |
| `deps` | Vérifie et installe les dépendances manquantes (après confirmation) |
| `web start\|stop\|status` | Gère la page web de consultation et de pilotage |

## 4. Protocoles (un par job)
- **SSH/rsync** : protocole principal.
- **SFTP** : via `sftp` ou `rclone`.
- **SMB** : via `smbclient` ou montage CIFS.
- **FTP/FTPS** : via `lftp`.
- `deps` détecte le gestionnaire de paquets (apt, dnf, yum, apk, pacman, zypper) et installe ce qui manque.
- Génération et déploiement de clé SSH sur demande (`ssh-keygen`, `ssh-copy-id`).

## 5. Modes de copie (au choix par job, combinables)
- `incremental` : seuls les fichiers nouveaux ou modifiés.
- `archive` : archive `.tar.gz` datée à chaque exécution.
- `full` : copie complète.
- Combinaison possible (ex. incrémental quotidien + archive complète le dimanche).
- `--delete` (miroir) désactivé par défaut, activable explicitement.
- Chiffrement `gpg` optionnel par job.

## 6. Rétention
Nombre de jours par job. Nettoyage en fin de job, uniquement dans le périmètre géré par le script.

## 7. Fréquence
Par job : préréglage (horaire, quotidien, hebdo, mensuel + heure) ou expression cron libre.

## 8. Cron
- Lignes marquées par un identifiant (commentaire) pour retrait sans toucher au reste du crontab.
- Affichage de la ligne et confirmation avant toute modification.

## 9. Utilisateur et chemins
Utilisateur dédié recommandé : `backup-sync` (sans root). Root seulement ponctuellement pour `deps` (sudo).
Accès en lecture aux sources via groupe ou ACL si besoin.

| | Root | Utilisateur dédié |
|---|---|---|
| Config | `/etc/backup-sync/` | `~/.config/backup-sync/` |
| Logs | `/var/log/backup-sync/` | `~/.local/state/backup-sync/` |

## 10. Logs
- Un log détaillé par exécution : date, job, protocole, fichiers transférés, volume, durée, code de retour, erreurs.
- Log global avec rotation.
- Aucun mot de passe dans les logs ni dans la ligne cron.

## 11. Hooks
- `on_success` et `on_failure` par job : commande personnalisée appelée en fin de job.
- Variables d'environnement fournies : nom du job, statut, code de retour, chemin du log, durée.
- Bouton « tester le hook » depuis la page web.

## 12. Page web (réseau local)
- Serveur léger `python3` (`http.server`), repli sur une page HTML statique générée après chaque job si `python3` est absent.
- IP/réseau local et port configurables (écoute limitée au réseau local, jamais 0.0.0.0 par défaut).
- Consultation : statut des jobs, dernière exécution, logs filtrables.
- **Pilotage de l'outil** depuis la page : lancer un job, lancer un dry-run, tester un hook, activer/désactiver un job, installer/désinstaller sa tâche cron, voir la config (secrets masqués).
- Les actions passent uniquement par des sous-commandes prédéfinies du script, sur des jobs existants. Aucune commande libre.
- Édition des paramètres d'un job depuis la page : optionnelle, avec validation stricte (à traiter après le reste si complexe).
- **Authentification obligatoire par identifiant + mot de passe** (mot de passe haché dans un fichier `chmod 600`). La lecture seule sans authentification n'est pas retenue : tout est protégé.
- Protection contre le CSRF et limitation des tentatives de connexion.

## 13. Robustesse et sécurité
- Verrou anti-chevauchement par job.
- Fichier de secrets (mots de passe SMB/FTP) en `chmod 600`.
- `dry-run` avant installation et confirmation avant toute modification du crontab.
- Codes de retour clairs.
- Aucune suppression hors du périmètre du job.
- Scripts compatibles `sh` strict : pas de bashismes, vérifiés avec `shellcheck` et testés sous dash et bash.

## 14. Configuration
Fichier unique, un bloc par job (format simple type INI ou `key=value`, lisible en `sh`).
Champs prévus : nom, protocole, hôte, utilisateur, port, source, destination, mode, planification,
rétention, options (delete, gpg), hooks, secrets (référence vers fichier protégé).

## 15. Hors périmètre v1
Dumps de bases de données (MySQL, PostgreSQL), mode pull, multi-utilisateurs sur la page web.

## 16. Workflow d'utilisation (installation à la première sauvegarde)
1. `deps` : vérifie et installe les dépendances manquantes (rsync, lftp, smbclient, python3...).
2. `setup` : crée un job de façon interactive (source, protocole, destination, mode, fréquence, rétention, retries, hooks).
3. Test de connexion. Si SSH sans clé : proposition de générer et déployer la clé.
4. `dry-run` : simulation, affiche ce qui serait copié ou supprimé.
5. `run` : premier transfert réel contrôlé.
6. `install` : affiche la ligne cron, confirmation, ajout au crontab.
7. `web start` : suivi et pilotage depuis le navigateur.

## 17. Workflow d'exécution d'un job (`run`, lancé par cron)
1. **Démarrage** : lecture de la config, vérification que le job est activé, prise du verrou du job et du verrou global (voir 18). Si le job est déjà en cours : arrêt avec un code dédié, journalisé.
2. **Pré-contrôles** : dépendances présentes, source lisible, destination joignable, espace disque suffisant. Échec : `on_failure`, rien n'est copié.
3. **Choix du mode du jour** : ex. incrémental en semaine, archive complète le dimanche.
4. **Transfert** selon le protocole :
   - incrémental : synchronisation vers la destination ;
   - archive : création du `.tar.gz` daté (chiffré `gpg` si activé), puis envoi.
5. **Réessai** (voir 19) en cas d'échec transitoire.
6. **Vérification** : code de retour, contrôle d'intégrité (taille ou checksum) quand c'est possible.
7. **Rétention** : exécutée uniquement si le transfert a réussi, limitée au périmètre du job.
8. **Clôture** : résumé dans le log, mise à jour du statut, libération des verrous.
9. **Hook** : `on_success` ou `on_failure` avec les variables (job, statut, code, durée, chemin du log).

## 18. Concurrence entre jobs
- Par défaut : **exécution séquentielle**. Un verrou global fait attendre les jobs lancés à la même heure, qui passent l'un après l'autre.
- Paramètres globaux : `max_parallel` (défaut 1) et `queue_timeout` (durée maximale d'attente d'un job avant abandon et `on_failure`, défaut 2 h).
- Verrou par job conservé en plus pour empêcher un chevauchement du même job.
- `max_parallel` > 1 est possible pour des jobs sur des serveurs différents (v1 : à valider si complexe).

## 19. Réessais (configurables par job)
- `retries` (défaut 3) et `retry_delay` (défaut 300 s), éventuellement `retry_backoff` (délai croissant).
- Seuls les échecs transitoires déclenchent un réessai (réseau, timeout, connexion refusée). Les erreurs de configuration, d'authentification ou d'espace disque échouent immédiatement.
- Chaque tentative est journalisée. `on_failure` n'est appelé qu'après le dernier échec.
- Les verrous restent tenus pendant les réessais. Le temps total est borné par `job_timeout` (configurable).
- Champs de config ajoutés : retries, retry_delay, retry_backoff, job_timeout, max_parallel, queue_timeout.
