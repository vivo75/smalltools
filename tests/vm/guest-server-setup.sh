#!/usr/bin/env bash
# Runs on the server VM: backup pool + one .pool config per client.
set -euo pipefail
zpool destroy -f backup 2>/dev/null || true
truncate -s 1G /var/backup.img
zpool create -f -m /backup backup /var/backup.img
zfs create backup/client1
zfs create backup/client2
chmod 700 /root/.ssh; chmod 600 /root/.ssh/id_ed25519
rm -rf /etc/st-test.d; mkdir /etc/st-test.d
for n in 1 2; do
  cat >/etc/st-test.d/client$n.pool <<CFG
remote_host: root@10.99.0.1$n
remote_pool: tank
local_pool: backup/client$n
CFG
done
# ssh from the server must work non-interactively
for n in 1 2; do ssh -o StrictHostKeyChecking=no -o BatchMode=yes root@10.99.0.1$n true; done
