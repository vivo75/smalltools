# VM-based end-to-end tests

Boots a backup **server** and two **client** VMs, runs the real
`st-zfs-send-recv` binary on the server against real ZFS pools, and checks
what arrives.

## Topology

| VM      | LAN IP     | host ssh port | role                                   |
|---------|------------|---------------|----------------------------------------|
| server  | 10.99.0.10 | 22310         | runs the tool, pool `backup` (zfs recv) |
| client1 | 10.99.0.11 | 22311         | pool `tank` (zfs send)                  |
| client2 | 10.99.0.12 | 22312         | pool `tank` (zfs send)                  |

Each VM has two NICs: a user-mode NIC (internet + the host ssh forward on
127.0.0.1) and a NIC on a shared L2 segment (QEMU socket multicast) carrying
server-to-client traffic. Everything runs unprivileged on the host.

Guests are Ubuntu 24.04 cloud images (the kernel ships `zfs.ko`). A base
image with `zfsutils-linux` is built once; each VM is a qcow2 overlay on it.
Pools are file-backed vdevs created inside the guests.

## Requirements (host)

`qemu-system-x86_64`, `qemu-img`, `xorriso`, `ssh`, `curl`, `cargo`,
`objdump`, and read/write access to `/dev/kvm`. Internet is needed on the
first run only (image download and `apt install`).

## Usage

```text
tests/vm/run.sh          # image + up + test + down (default)
tests/vm/run.sh image    # build the cached base image only
tests/vm/run.sh up       # start VMs (leave them running)
tests/vm/run.sh test     # build binary, re-provision pools, run scenario
tests/vm/run.sh ssh server [cmd]
tests/vm/run.sh down     # stop VMs, delete overlays (base image kept)
```

Environment: `ST_VM_DIR` (cache dir, default `~/.cache/st-vm-tests`),
`ST_VM_MEM` (MB per VM, default 1536), `ST_VM_IMG_URL`, `ST_VM_BIN`
(test a prebuilt binary instead of `cargo build`).

The guests have glibc 2.39; `run.sh` refuses a binary that needs newer
symbols. Build against an older libc or musl and pass it via `ST_VM_BIN`.

VM console logs are in `$ST_VM_DIR/<vm>.console`.

## Files

- `run.sh` - orchestration (images, VMs, ssh, provisioning)
- `guest-client-setup.sh` - on clients: pool `tank` with datasets, snapshot `@s1`
- `guest-server-setup.sh` - on server: pool `backup`, one `.pool` config per client
- `guest-scenario.sh` - the test itself, with assertions

## Scenario

1. Seed `tank@s1` to `backup/clientN` by hand (the tool needs a common
   snapshot; see the main README).
2. Run the tool: must be a no-op.
3. Modify data and create `tank@s2` (recursive) on the clients.
4. Run the tool: `@s2` and the new contents must appear on the server.
5. Run again: must be a no-op.

## Known status

The scenario currently **fails** at step 4: the tool reports "no common
snapshot found" with doubled names such as `tank/tank/data` (see
`backup_pool` in `src/backup.rs`) and still exits 0. This is a product bug
the harness is exposing, not a harness fault.

## Adding scenarios

Scripts are copied to the guests and run there (not piped through
`ssh bash -s`, because inner `ssh` calls would consume the script from
stdin). Use `ssh -n` for any ssh inside them anyway.
