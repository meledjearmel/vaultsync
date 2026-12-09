# Environnement de test Linux : dash, bash, rsync, gpg, cron, et des serveurs
# SFTP (sshd), FTP/FTPS (vsftpd) et SMB (samba) joignables en local.
FROM debian:stable-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends dash bash rsync gnupg openssh-client cron procps \
    lftp smbclient openssh-server vsftpd samba openssl ca-certificates python3 \
    mariadb-server mariadb-client postgresql postgresql-client git \
 && rm -rf /var/lib/apt/lists/*
RUN useradd -m -s /bin/sh tester
COPY services.sh /usr/local/sbin/services.sh
WORKDIR /src
ENTRYPOINT ["/bin/sh", "/usr/local/sbin/services.sh"]
