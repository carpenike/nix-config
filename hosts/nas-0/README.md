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
- **Object storage**: MinIO data in `tank/minio`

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

Note: `tank/share/pictures` sits inside `share` and is not replicated yet.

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
| `tank/minio` | production | 24h/30d/8w/12m/1y |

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

## Migration Status

**Not deployed yet.** As of 2026-12-07 nas-0 still runs TrueNAS CORE 13.0-U4
(FreeBSD, OpenZFS 2.1.9). This directory is the target config.

### Facts from the TrueNAS inventory (2026-12-07)

- Board: Supermicro X11SSH-CTF, 4x 16GB DDR4 ECC UDIMM. DIMMB2 throws
  uncorrectable ECC errors; replace it before anything else.
- `tank` was DEGRADED: 5 permanent errors, checksum errors on both disks of
  mirror-5 and mirror-7 (likely the bad DIMM). After the RAM swap:
  `zpool clear tank`, full scrub, then `zpool status -v tank`.
- No encrypted datasets. Share datasets are `acltype=nfsv4`; Linux honors
  only the mode bits (775, owner ryan 1000, group 0).
- NFS clients: forge (10.20.0.30), cluster nodes (10.20.10.x), rydock.

### Retire, do not migrate

- bhyve VM `1_fh` (Peplink FusionHub, `tank/vm`): no longer used.
- iocage jail `nas-0` (netdata only; node_exporter replaces it).
- MinIO (`tank/minio`): not running, buckets last written 2021–22.
- ctld iSCSI and `tank/k8s` (democratic-csi leftovers).
- TrueNAS `auto-*` snapshots (sanoid won't prune them; one manual cleanup).
- `tank/.system`.

### Still unknown (needs root on TrueNAS)

- Targets of cloud sync tasks 1–3 (nightly 00:00). Record them and decide
  on a restic/rclone replacement before cutover.
- SMB share ACLs/users beyond ryan and stefanie.

### Cutover

1. Replace DIMMB2; clean scrub.
2. Save the TrueNAS config from the web UI; record cloud sync tasks.
3. Stop NFS clients: forge `/mnt/data` users, cluster PVs (HA media,
   Scrypted NVR, Paperless), rydock.
4. `zpool export tank` on TrueNAS.
5. Install NixOS. Prefer a new boot SSD so rollback is a boot-order change;
   if reusing the TS64 SSD, rollback means reinstalling CORE and
   importing the saved config.
6. Import tank, verify `cat /proc/fs/nfsd/versions` shows +4.2, mount v4.2
   from forge and one cluster node, restart clients.
7. Re-enable the nas-0 alerts in `hosts/forge/infrastructure/nas-monitoring.nix`.
8. Do not `zpool upgrade` for a few weeks.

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
