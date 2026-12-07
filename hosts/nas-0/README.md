# NAS-0 Host Configuration

Primary bulk storage NAS for the homelab.

## Hardware

| Component | Specification |
|-----------|--------------|
| CPU | Intel i3-7100 (2C/4T @ 3.9GHz) |
| RAM | 64GB DDR4 |
| Boot | 64GB Transcend MTS600 SSD |
| Storage | 117TB across 14 mirror vdevs (28 drives) |
| Network | Intel 10GbE |

## Architecture

```text
nas-0/
├── core/                    # OS-level concerns
│   ├── boot.nix            # Boot configuration
│   ├── hardware.nix        # Hardware-specific settings
│   ├── monitoring.nix      # Node exporter for Prometheus
│   ├── networking.nix      # Network configuration (10.20.0.10)
│   ├── packages.nix        # System packages
│   └── users.nix           # User accounts
├── infrastructure/          # Cross-cutting concerns
│   ├── nfs.nix             # NFS server exports
│   ├── smb.nix             # SMB shares
│   └── storage.nix         # ZFS/Sanoid/Syncoid configuration
├── lib/
│   └── defaults.nix        # Host-specific defaults wrapper
├── default.nix             # Main configuration entry point
├── disko-config.nix        # Disk partitioning (boot disk only)
└── secrets.nix             # SOPS secrets
```

## Role

### Primary Storage Server

- **Media storage**: 86.6TB in `tank/share` for Plex, Sonarr, Radarr, etc.
- **Home directories**: User homes in `tank/home`
- **Old object storage**: `tank/minio` holds data from the retired MinIO service (not migrated)

### NFS Exports

| Export | Purpose | Clients |
|--------|---------|---------|
| `/mnt/tank/share` | Media files | forge (10.20.0.0/16) |
| `/mnt/tank/home` | User homes | 10.20.0.0/16 |
| `/mnt/tank/share/pictures` | Photo storage | 10.20.0.0/16 |

### SMB Shares

- Windows/macOS access to media and home directories

## ZFS Configuration

### Pools

| Pool | Purpose | Configuration |
|------|---------|---------------|
| `rpool` | Boot/OS | Single SSD (disko managed) |
| `tank` | Data | 14 mirror vdevs (imported via `boot.zfs.extraPools`) |

### Replication

| Source | Destination | Interval |
|--------|-------------|----------|
| `tank/home` | `nas-1:backup/nas-0/zfs-recv/home` | Daily |

**Note**: `tank/share` (86TB) is optionally replicated - uncomment in storage.nix if bandwidth allows.

### Snapshots (Sanoid)

| Dataset | Template | Retention |
|---------|----------|-----------|
| `rpool/safe/persist` | local | 24h/7d/4w/3m |
| `rpool/safe/home` | local | 24h/7d/4w/3m |
| `tank/share` | media | 7d/4w/3m (no hourly - too large) |
| `tank/home` | production | 24h/30d/8w/12m/1y |

## Monitoring

### Metrics Exposed

- **Port 9100**: node_exporter (scraped by Prometheus on forge)
- **ZFS metrics**: Pool health, capacity via textfile collector

### Alerts (defined on forge)

- Disk space critical (<10%)
- ZFS pool degraded
- Node exporter down
- NFS service down

## Network

| Interface | IP | Purpose |
|-----------|------|---------|
| Primary (MAC: ac:1f:6b:1a:8e:40) | 10.20.0.10/16 | Main network |
| tailscale0 | Dynamic | Remote access |

**DNS**: `nas-0.holthome.net`, `nas.holthome.net` (alias)

## Migration from TrueNAS CORE

nas-0 currently runs TrueNAS CORE 13.0-U4 (FreeBSD 13.1, OpenZFS 2.1.9). The
`tank` pool is kept and imported; only the boot SSD is reinstalled with NixOS.
Snapshot of the old host taken 2026-12-07.

### Before cutover

1. **Pool health.** tank was DEGRADED (5 permanent data errors; checksum
   errors on both disks of mirror-5 and mirror-7) and uncorrectable ECC errors were
   reported on DIMMB2. Replace the DIMM, `zpool clear tank`,
   scrub, and get a clean `zpool status -v tank` before moving the pool.
2. **hostid.** As root on TrueNAS: `zdb -C tank | grep hostid` should print
   24777027 (= `017a1a83`, set in `default.nix`).
3. **Record what TrueNAS still does** (web UI or `midclt` as root): the three
   nightly Cloud Sync tasks (ids 1-3), snapshot task retention, SMB share ACLs.
   Cloud Sync has no NixOS equivalent here yet.
4. Save the TrueNAS config backup (System > General > Save Config).

### Not carried over

| TrueNAS item | Decision |
|--------------|----------|
| bhyve VM `fh` (Peplink FusionHub, zvols `tank/vm/fh-*`) | Retired, no longer used |
| MinIO (`tank/minio`, rc.conf) | Already stopped; not migrated |
| iocage jail `nas-0` (only ran netdata) | Replaced by node_exporter |
| ctld / iSCSI, `tank/k8s` (democratic-csi leftovers) | Retired |
| collectd / telegraf / netdata | Replaced by node_exporter |

### Cutover

1. Scale down cluster-0 consumers of `nas.holthome.net:/mnt/tank/share`
   (media, Frigate, Scrypted, Paperless) and unmount on forge and rydock.
2. On TrueNAS: `zpool export tank`.
3. Install NixOS on the TS64 SSD (disko boot disk only).
4. First boot imports tank via `boot.zfs.extraPools`. Check `zpool status`,
   `exportfs -v`, `smbpasswd -a ryan`, `smbpasswd -a stefanie`.
5. Bring the consumers back and test a write from a pod.

### After cutover

- Old TrueNAS `auto-*` snapshots are not pruned by sanoid (different naming):
  `tank/home/NAS-0` and `tank/home/NAS-0/ryan` have about 2090 each,
  `tank/minio` about 346. Delete them by hand once you are happy.
- Datasets still have `acltype=nfsv4` from FreeBSD. Linux ignores the NFSv4
  ACLs and uses mode bits (share is `ryan:wheel 775`); consider
  `zfs set acltype=posix` on the data datasets.
- Clean up `tank/.system`, `tank/iocage`, `tank/vm`, `tank/k8s` when no
  longer needed.
- Four attached disks are not in any pool (da0, da3, da20, da24 - see
  `disko-config.nix`): use as spares or pull them.

## Maintenance

### Check Pool Status

```bash
zpool status tank
zpool status rpool
```

### View Snapshots

```bash
zfs list -t snapshot | head -20
```

### SMART Status (28 drives!)

```bash
smartctl -a /dev/sdX  # Per drive
# Or use smartd logs
journalctl -u smartd
```
