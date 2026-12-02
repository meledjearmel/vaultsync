# Environnement de test Linux : dash, bash, rsync, gpg, cron
FROM debian:stable-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends dash bash rsync gnupg openssh-client cron procps \
 && rm -rf /var/lib/apt/lists/*
RUN useradd -m tester
USER tester
WORKDIR /src
