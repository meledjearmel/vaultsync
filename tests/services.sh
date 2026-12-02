#!/bin/sh
# Démarre les serveurs de test (en root) puis exécute la commande en tant que
# « tester ». Mots de passe de test uniquement, conteneur jetable.
set -eu

echo 'tester:testpass' | chpasswd

# sshd (SFTP) avec clé pour tester
mkdir -p /run/sshd
ssh-keygen -A >/dev/null
/usr/sbin/sshd
su tester -c 'mkdir -p ~/.ssh && chmod 700 ~/.ssh &&
	ssh-keygen -q -t ed25519 -N "" -f ~/.ssh/id_ed25519 &&
	cp ~/.ssh/id_ed25519.pub ~/.ssh/authorized_keys &&
	ssh-keyscan -H 127.0.0.1 >~/.ssh/known_hosts 2>/dev/null'

# vsftpd : FTP en clair et FTPS explicite (certificat auto-signé)
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj '/CN=127.0.0.1' \
	-keyout /etc/ssl/private/vsftpd.key -out /etc/ssl/certs/vsftpd.pem 2>/dev/null
cat >/etc/vsftpd.conf <<'EOF'
listen=YES
anonymous_enable=NO
local_enable=YES
write_enable=YES
local_umask=022
pasv_enable=YES
pasv_min_port=30000
pasv_max_port=30100
secure_chroot_dir=/var/run/vsftpd/empty
pam_service_name=vsftpd
ssl_enable=YES
allow_anon_ssl=NO
force_local_logins_ssl=NO
force_local_data_ssl=NO
require_ssl_reuse=NO
rsa_cert_file=/etc/ssl/certs/vsftpd.pem
rsa_private_key_file=/etc/ssl/private/vsftpd.key
EOF
mkdir -p /var/run/vsftpd/empty
/usr/sbin/vsftpd /etc/vsftpd.conf &

# samba : partage [backup] dans le home de tester
su tester -c 'mkdir -p ~/smbshare'
cat >/etc/samba/smb.conf <<'EOF'
[global]
server role = standalone server
map to guest = never
smb ports = 445
[backup]
path = /home/tester/smbshare
writable = yes
valid users = tester
EOF
(echo testpass; echo testpass) | smbpasswd -a -s tester >/dev/null
smbd -D

sleep 1
exec su tester -s /bin/sh -c "$*"
