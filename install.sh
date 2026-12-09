#!/bin/sh
# Installe ou désinstalle vaultsync.
#
#   sh install.sh                    installe (root : /usr/local, sinon ~/.local)
#   sh install.sh --prefix /opt/vs   installe dans un autre préfixe
#   sh install.sh --uninstall        retire les fichiers installés
#
# Ne touche ni à la configuration, ni aux logs, ni au crontab.
set -eu

SRC=$(cd "$(dirname "$0")" && pwd)
if [ "$(id -u)" -eq 0 ]; then PREFIX=/usr/local; else PREFIX=${HOME:?HOME non défini}/.local; fi
ACTION=install

while [ $# -gt 0 ]; do
	case $1 in
	--prefix)
		[ $# -ge 2 ] || { echo "install.sh : --prefix exige un dossier" >&2; exit 2; }
		PREFIX=$2; shift 2 ;;
	--uninstall) ACTION=uninstall; shift ;;
	-h | --help) sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
	*) echo "install.sh : option inconnue : $1" >&2; exit 2 ;;
	esac
done
case $PREFIX in /*) ;; *) echo "install.sh : --prefix doit être un chemin absolu" >&2; exit 2 ;; esac

BIN=$PREFIX/bin/vaultsync
LIB=$PREFIX/lib/vaultsync
SHARE=$PREFIX/share/vaultsync

if [ "$ACTION" = uninstall ]; then
	rm -f "$BIN"
	rm -rf "$LIB" "$SHARE"
	echo "vaultsync retiré de $PREFIX"
	echo "conservés : configuration, logs, état, lignes cron (vaultsync uninstall et web disable avant, si besoin)"
	exit 0
fi

# Copie dans un dossier temporaire puis remplacement : un job lancé par cron
# pendant la mise à jour ne voit jamais un mélange d'ancienne et nouvelle version.
umask 022
mkdir -p "$PREFIX/bin" "$PREFIX/lib" "$PREFIX/share"
for _d in "$LIB" "$SHARE"; do rm -rf "$_d.new"; done
mkdir -p "$LIB.new/engines" "$SHARE.new/web"
cp "$SRC"/lib/vaultsync/*.sh "$LIB.new/"
cp "$SRC"/lib/vaultsync/engines/*.sh "$LIB.new/engines/"
cp "$SRC"/share/vaultsync/web/*.py "$SRC/share/vaultsync/web/style.css" "$SHARE.new/web/"
cp "$SRC/vaultsync.conf.example" "$SHARE.new/"
# origine git (pour « vaultsync self-update ») : dossier<TAB>commit installé
if [ -d "$SRC/.git" ] && command -v git >/dev/null 2>&1; then
	_rev=$(git -c safe.directory="$SRC" -C "$SRC" rev-parse --short HEAD 2>/dev/null) || _rev=''
	printf '%s\t%s\n' "$SRC" "$_rev" >"$SHARE.new/source"
fi
chmod -R u=rwX,go=rX "$LIB.new" "$SHARE.new"
cp "$SRC/bin/vaultsync" "$BIN.new"
chmod 755 "$BIN.new"
for _d in "$LIB" "$SHARE"; do
	rm -rf "$_d.old"
	[ -d "$_d" ] && mv "$_d" "$_d.old"
	mv "$_d.new" "$_d"
	rm -rf "$_d.old"
done
mv -f "$BIN.new" "$BIN"

echo "vaultsync $("$BIN" -V | cut -d' ' -f2) installé dans $PREFIX"
case :${PATH:-}: in
*:"$PREFIX/bin":*) ;;
*) echo "attention : $PREFIX/bin n'est pas dans le PATH" ;;
esac
echo "exemple de configuration : $SHARE/vaultsync.conf.example"
echo "étape suivante : vaultsync deps, puis vaultsync setup"
