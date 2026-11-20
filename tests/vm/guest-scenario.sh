#!/usr/bin/env bash
# Runs on the server VM. Full backup, then incremental backup, then verify.
set -euo pipefail
fail() { echo "ASSERT FAILED: $*" >&2; exit 1; }
run() { ST_CONFIG_DIR=/etc/st-test.d RUST_LOG=${RUST_LOG:-info} st-zfs-send-recv 2>&1 | tee /tmp/run.log; }
snaps() { zfs list -H -t snapshot -o name -r "$1" | sort; }

echo "### seed: the tool needs a common snapshot (README: manual initialisation), so send tank@s1 once"
n=0
for c in $CLIENTS; do
  n=$((n+1))
  ssh -o BatchMode=yes root@$c 'zfs send -R tank@s1' | zfs recv -F -u backup/client$n
  # received mountpoint=/tank would shadow the client's paths; keep backups under /backup
  zfs set mountpoint=/backup/client$n backup/client$n
  zfs mount -a
  # layout: backup/clientN is tank, backup/clientN/<child> are its children
  for ds in data data/sub other; do
    zfs list -H "backup/client$n/$ds@s1" >/dev/null 2>&1 \
      || { zfs list -r -t all backup >&2; fail "client$n: seed missing backup/client$n/$ds@s1"; }
  done
done

echo "### run 1: nothing new yet, must be a no-op"
before=$(snaps backup)
run
[[ $(snaps backup) == "$before" ]] || fail "snapshot set changed on no-op run"

echo "### mutate clients, take s2"
n=0
for c in $CLIENTS; do
  n=$((n+1))
  ssh -o BatchMode=yes root@$c 'echo "$(hostname) v2" >/tank/data/file; echo new >/tank/other/new; zfs snapshot -r tank@s2'
done

echo "### run 2: incremental backup"
run
n=0
for c in $CLIENTS; do
  n=$((n+1))
  zfs list -H "backup/client$n/data@s2" >/dev/null 2>&1 || fail "client$n: s2 not received"
  [[ $(cat /backup/client$n/data/file) == "client$n v2" ]] || fail "client$n data/file not updated"
  [[ $(cat /backup/client$n/other/new) == new ]] || fail "client$n other/new missing"
done

echo "### run 3: nothing new, must stay a no-op"
before=$(snaps backup)
run
[[ $(snaps backup) == "$before" ]] || fail "snapshot set changed on no-op run"
echo "scenario OK"
