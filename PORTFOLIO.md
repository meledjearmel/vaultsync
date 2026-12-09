# PORTFOLIO — VaultSync

Fiche de mise en portfolio du projet. Tenue à jour pendant le développement ; un champ inconnu reste vide, rien n'est inventé.
Dernière mise à jour : 2026-12-09.

## Identité
- Nom : VaultSync
- Slug : vaultsync
- Dépôt GitHub : meledjearmel/vaultsync (public, licence MIT)
- Étude de cas sur le portfolio : brouillon n°30 (https://armeldev.xyz/console/projects/30/edit), à relire et publier par Armel
- Projet lié : wd (autre outil en Bash)

## Cadre
- Période : début 2026-12 (cahier des charges validé le 2026-12-02), en cours
- Rôle : Conception et développement
- Client ou contexte : Projet personnel
- Plateforme : CLI et interface web · Linux
- Taille d'équipe : 1
- Open source : oui

## Contexte et besoin
Outil de sauvegarde planifiée pour serveurs Linux, installé sur le serveur source. Il crée et gère les tâches cron qui copient fichiers, dossiers et exports de bases de données vers un autre serveur, en SSH, SFTP, FTP, FTPS ou SMB. Écrit en shell POSIX : aucun langage à installer, seulement les outils de transfert du protocole choisi.

## Défis
- Sauvegardes qui partent à l'heure, se terminent et se restaurent : coupures réseau, jobs qui se chevauchent, serveur éteint à l'heure prévue.
- Ne jamais toucher au reste du crontab, ne jamais laisser de mot de passe dans une configuration ou un log.
- Rester portable : dash comme bash, plusieurs distributions, installation des dépendances manquantes.

## Réalisation
Cahier des charges validé avant le code (SPEC.md), puis modules shell : configuration, planification, verrous, cron, moteurs de transfert (rsync, lftp, smbclient), archives, rétention, restauration, export de bases MariaDB/MySQL/PostgreSQL, alertes, résumé quotidien. Interface web en bibliothèque standard Python, sans JavaScript.

## Résultat
- 9 suites de tests sous dash et bash, dans un conteneur Debian avec de vrais serveurs SFTP, FTP/FTPS et SMB.
- Publié en open source (MIT). Sauvegardes lisibles sans VaultSync, restauration toujours dans un dossier neuf avec vérification sha256.

## Choix techniques (6 au plus)
1. Lignes cron balisées, jamais le crontab entier : installation et retrait sans toucher au reste, après aperçu et confirmation.
2. Shell POSIX plutôt qu'un langage à installer : serveurs sans dépendances lourdes, testé sous dash et bash.
3. Réessayer seulement les échecs transitoires : réseau, délai, connexion refusée ; alerte après le dernier échec.
4. Page web en bibliothèque standard Python, sans JavaScript : aucune dépendance ni CDN ; repli sur une page HTML statique sans python3.
5. Secrets en fichiers 600 et clé d'hôte SSH épinglée : aucun mot de passe dans la configuration, la ligne cron ou les logs.
6. Restaurer toujours dans un dossier neuf : pas d'écrasement, sha256 et GPG vérifiés au passage.

## Chiffres clés (4 au plus, avec source)
- 9 suites de tests, sous dash et bash (README)
- 5 protocoles : SSH, SFTP, FTP, FTPS, SMB (README)
- 3 modes : incrémental, archive, complet (README)

## Technologies
POSIX Shell, Bash, Python, Linux, Debian, Docker, Git, GitHub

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
- smbclient seul ne permet pas l'incrémental.
- Les planifications cron libres ne sont pas rattrapées après un arrêt.
- Mode pull absent (hors v1).
- Non couvert par les tests automatiques : rsync sur un vrai sshd, montage CIFS réel, saisie masquée sur un terminal réel, ssh-copy-id réel, installation réelle de paquets.
- Aucun usage en production prouvé à ce jour.
