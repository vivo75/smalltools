#!/usr/bin/env bash
# Runs on each client VM: create pool "tank" with a few datasets + snapshots.
set -euo pipefail
host=$(hostname)
zpool destroy -f tank 2>/dev/null || true
truncate -s 512M /var/tank.img
zpool create -f -m /tank tank /var/tank.img
zfs create tank/data
zfs create tank/data/sub
zfs create tank/other
echo "$host v1" >/tank/data/file
echo "$host sub v1" >/tank/data/sub/file
echo "$host other v1" >/tank/other/file
head -c 2M /dev/urandom >/tank/data/blob
for fs in tank tank/data tank/data/sub tank/other; do zfs snapshot "$fs@s1"; done
zfs list -r -t all tank
