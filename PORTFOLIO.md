# PORTFOLIO — VaultSync

Fiche de mise en portfolio du projet. Tenue à jour pendant le développement ; un champ inconnu reste vide, rien n'est inventé.
Dernière mise à jour : 2026-12-13.

## Identité
- Nom : VaultSync
- Slug : vaultsync
- Dépôt GitHub : meledjearmel/vaultsync (public, licence MIT)
- Étude de cas sur le portfolio : projet n°30, publié (https://armeldev.xyz/fr/projects/vaultsync) ; mise à jour du 2026-12-13 (trace de chaque exécution) proposée en révision n°118, à appliquer par Armel dans l'administration
- Projet lié : wd (autre outil en Bash)

## Cadre
- Période : début 2026-12 (cahier des charges validé le 2026-12-02), en cours
- Rôle : Conception et développement
- Client ou contexte : Projet personnel
- Plateforme : CLI et interface web · Linux
- Taille d'équipe : 1
- Open source : oui

## Contexte et besoin
Outil de sauvegarde planifiée pour serveurs Linux, installé sur le serveur source. Il crée et gère les tâches cron qui copient fichiers, dossiers et exports de bases de données vers un autre serveur, en SSH, SFTP, FTP, FTPS ou SMB, et se pilote aussi depuis une page web à plusieurs comptes. Écrit en shell POSIX : aucun langage à installer, seulement les outils de transfert du protocole choisi.

## Défis
- Sauvegardes qui partent à l'heure, se terminent et se restaurent : coupures réseau, jobs qui se chevauchent, serveur éteint à l'heure prévue.
- Ne jamais toucher au reste du crontab, ne jamais laisser de mot de passe dans une configuration ou un log.
- Savoir après coup ce qui s'est passé à chaque exécution, même si le serveur source est perdu.
- Prouver qu'une sauvegarde se restaure, et restaurer une base sans jamais écraser la base en service.
- Rester portable : dash comme bash, plusieurs distributions, installation des dépendances manquantes.

## Réalisation
Cahier des charges validé avant le code (SPEC.md), puis modules shell : configuration, planification, verrous, cron, moteurs de transfert (rsync, lftp, smbclient), archives, rétention, restauration, export de bases MariaDB/MySQL/PostgreSQL, alertes, résumé quotidien. Interface web en bibliothèque standard Python, sans JavaScript.

Ajouts depuis la première version :
- Bases de données : test de connexion et choix des bases à cocher depuis la page web, un fichier d'export par base, restauration en un clic dans une base neuve.
- Test de restauration automatique : chaque semaine, relecture d'échantillons de la dernière sauvegarde, comparés aux originaux, avec alerte en cas d'écart.
- Page web à plusieurs comptes avec rôles (lecture, opérateur, admin) ; formulaires séparés pour les fichiers et les bases ; grille « type de sauvegarde × jour » pour composer librement incrémental, copie complète et archive.
- Partage SMB monté automatiquement le temps de la sauvegarde, pour l'incrémental sans fstab.
- Duplication d'un job, export/import de la configuration sans mot de passe, mise à jour depuis la page web (git).
- Rangement des destinations en fichiers/ et bases/, avec déplacement des sauvegardes existantes par renommage sur le serveur distant.
- Trace de chaque exécution : un récapitulatif horodaté (déclencheur, étapes, erreurs, fichiers non copiés avec la raison, bilan, durée), un historique consultable (commandes history et recap, onglet Journal de la page web), et une copie des journaux dans journaux/ sur chaque destination, supprimée avec les sauvegardes qu'elle décrit.

## Résultat
- 12 suites de tests sous dash et bash (plus de 1 100 vérifications par shell), dans un conteneur Debian avec de vrais serveurs SFTP, FTP/FTPS, SMB, MariaDB et PostgreSQL.
- Publié en open source (MIT). Sauvegardes lisibles sans VaultSync, restauration toujours dans un dossier neuf avec vérification sha256.

## Choix techniques (6 au plus)
1. Lignes cron balisées, jamais le crontab entier : installation et retrait sans toucher au reste, après aperçu et confirmation.
2. Shell POSIX plutôt qu'un langage à installer : serveurs sans dépendances lourdes, testé sous dash et bash.
3. Réessayer seulement les échecs transitoires : réseau, délai, connexion refusée ; alerte après le dernier échec.
4. Page web en bibliothèque standard Python, sans JavaScript : aucune dépendance ni CDN ; repli sur une page HTML statique sans python3.
5. Secrets en fichiers 600 et clé d'hôte SSH épinglée : aucun mot de passe dans la configuration, la ligne cron ou les logs.
6. Restaurer toujours à côté, jamais par-dessus : dossier neuf (sha256 et GPG vérifiés) ou base neuve, la base en service n'est jamais modifiée.

## Chiffres clés (4 au plus, avec source)
- 12 suites de tests, sous dash et bash (README, tests/docker-test.sh)
- 5 protocoles : SSH, SFTP, FTP, FTPS, SMB (README)
- 3 modes combinables jour par jour : incrémental, archive, complet (README)
- 3 rôles sur la page web : lecture, opérateur, admin (README)

## Technologies
POSIX Shell, Bash, Python, Linux, Debian, Docker, Git, GitHub, MariaDB, PostgreSQL

## Domaines et profils visés
- Domaines : Infra & IT, Sécurité
- Profils : Ingénieur de conception (Génie logiciel), Chargé IT

## Visuels
- Couverture : meledjearmel/portfolio-assets, covers/vaultsync.webp
- Galerie : meledjearmel/portfolio-assets, gallery/vaultsync/ (accueil-sombre, job-clair, destinations-clair, nouvelle-sauvegarde-clair)
- Sources des captures : docs/images/ de ce dépôt
- Attention : les captures montrent des données de démonstration (jobs documents, site-web, base-donnees, photos) ; vérifier qu'aucune info réelle n'y apparaît.

## Confidentiel
(rien de signalé)

## Limites et parties inachevées
- La page web ne modifie ni les alertes, ni la connexion d'un job sans destination nommée.
- smbclient sans montage ne permet pas l'incrémental (le montage automatique le permet, en root).
- Les planifications cron libres ne sont pas rattrapées après un arrêt.
- Mode pull absent (hors v1).
- Non couvert par les tests automatiques : rsync sur un vrai sshd, montage CIFS réel (simulé), saisie masquée sur un terminal réel, ssh-copy-id réel, installation réelle de paquets, connexion aux bases en root par socket local, formulaire web de restauration de base.
- La liste des fichiers non copiés n'est fournie que par rsync (SSH, SMB monté) ; avec FTP, FTPS et smbclient, seules les erreurs apparaissent.
- Aucun usage en production prouvé à ce jour.
