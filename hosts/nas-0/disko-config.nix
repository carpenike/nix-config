# hosts/nas-0/disko-config.nix
#
# Disko configuration for nas-0 boot disk ONLY
#
# IMPORTANT: This only configures the boot SSD (rpool).
# The tank pool (14 mirror vdevs, 117TB) is IMPORTED separately via
# boot.zfs.extraPools - it is NOT managed by disko.
#
# =============================================================================
# DISK INVENTORY (for disaster recovery reference)
# =============================================================================
#
# Boot SSD:
#   ada0: TS64GMTS600 (64GB) - Serial: G016180039
#         NixOS: /dev/disk/by-id/ata-TS64GMTS600_G016180039
#
# Tank Pool (14 mirror vdevs - DO NOT INCLUDE IN DISKO):
#   These are managed by ZFS and imported via boot.zfs.extraPools
#
#   Read from TrueNAS CORE on 2026-12-07 (zpool status + glabel + geom).
#   "daN" is the FreeBSD device name; the serial is what Linux shows in
#   /dev/disk/by-id. Each vdev member is partition 2 (p1 was TrueNAS swap).
#
#   vdev       gptid      FreeBSD  model             serial
#   mirror-0   d05ff7c8   da10     WDC WD80EMAZ      JEJEUL8M        (8TB)
#              d4d07898   da11     WDC WD80EMAZ      JEJEE0GM
#   mirror-1   d17f3cc1   da17     WDC WD40EFRX      WD-WCC7K2RDJ44X (4TB)
#              d5c72410   da14     WDC WD40EFRX      WD-WCC4E0NLZNJ3
#   mirror-2   d2f247f8   da19     WDC WD40EFRX      WD-WCC4E1NL2RX2 (4TB)
#              db3179c8   da8      WDC WD40EFRX      WD-WCC4E5KTHS3V
#   mirror-3   d1c19323   da9      WDC WD40EFRX      WD-WCC4E5KTHD6C (4TB)
#              d65cb473   da16     WDC WD40EFRX      WD-WCC4E2LHAU2A
#   mirror-4   d1f6206d   da15     WDC WD40EFRX      WD-WCC7K6ZL9AJ1 (4TB)
#              db245521   da18     HITACHI HUS72404  PBGUS28S
#   mirror-5   d77ab97c   da12     WDC WD100EMAZ     JEKD8XEZ        (10TB)
#              dd677c62   da13     WDC WD100EMAZ     JEKDGA6Z
#   mirror-6   3aa0d558   da25     ST20000NM007D     ZVT7CC0V        (20TB)
#              10235f40   da28     ST20000NM007D     ZVT6YPCL
#   mirror-7   67dc2f51   da26     ST20000NM007D     ZVT6DYEV        (20TB)
#              2293fa43   da29     ST20000NM007D     ZVT170KL
#   mirror-8   052d0208   da30     Hitachi HUS72403  P8H2U3VP        (3TB)
#              110f89ce   da27     Hitachi HUS72403  P8GN569X
#   mirror-9   99ce38a8   da6      ST18000NM000J     ZR56S2GH        (18TB)
#              36d291fd   da7      ST18000NM000J     ZR506RGB
#   mirror-10  f77abf15   da23     HGST HUS724030AL  PN2A38P4HHV8MC  (3TB)
#              14fb290e   da21     HGST HUS724030AL  PN2234P9JRYY9Y
#   mirror-11  f7398e70   da22     Hitachi HDS5C303  MJ1311YNG4DVHA  (3TB)
#              119ebbed   da31     Hitachi HDS5C303  MJ1311YNG43M1A
#   mirror-12  742e576c   da1      WDC WD120EMAZ     5PH8MTZD        (12TB)
#              743ee603   da2      WDC WD120EMFZ     X1G6370L
#   mirror-13  78258314   da4      ST16000NM001G     ZL26XJH5        (16TB)
#              7884842f   da5      ST16000NM001G     ZL26XJEH
#
#   Attached but NOT in any pool (spares / candidates to pull):
#              -          da0      Hitachi HUS72403  P8GNG2BR        (3TB)
#              -          da3      Hitachi HDS5C302  ML0220F30B7GPD  (2TB)
#              -          da20     Hitachi HUS72403  P8G1T0VP        (3TB)
#              -          da24     Hitachi HUS72403  P8HM6R5P        (3TB)
#
# =============================================================================

{ disks ? [ "/dev/disk/by-id/ata-TS64GMTS600_G016180039" ], ... }:

{
  disko.devices = {
    disk = {
      main = {
        type = "disk";
        device = builtins.elemAt disks 0;
        content = {
          type = "gpt";
          partitions = {
            # EFI System Partition
            ESP = {
              size = "512M";
              type = "EF00";
              content = {
                type = "filesystem";
                format = "vfat";
                mountpoint = "/boot";
                mountOptions = [ "umask=0077" ];
              };
            };

            # ZFS partition for rpool (boot pool)
            zfs = {
              size = "100%";
              content = {
                type = "zfs";
                pool = "rpool";
              };
            };
          };
        };
      };
    };

    # ZFS pool configuration (boot pool only)
    zpool = {
      rpool = {
        type = "zpool";
        # Single disk, no redundancy (boot data only)
        # Critical data is on tank pool with mirrors

        rootFsOptions = {
          compression = "zstd";
          acltype = "posixacl";
          xattr = "sa";
          atime = "off";
          mountpoint = "none";
          canmount = "off";
          "com.sun:auto-snapshot" = "false";
        };

        options = {
          ashift = "12";
          autotrim = "on";
        };

        datasets = {
          # Local datasets (wiped on reboot)
          "local" = {
            type = "zfs_fs";
            options = {
              mountpoint = "none";
              canmount = "off";
            };
          };

          "local/root" = {
            type = "zfs_fs";
            mountpoint = "/";
            options = {
              mountpoint = "legacy";
            };
            postCreateHook = ''
              zfs snapshot rpool/local/root@blank
            '';
          };

          "local/nix" = {
            type = "zfs_fs";
            mountpoint = "/nix";
            options = {
              mountpoint = "legacy";
              atime = "off";
            };
          };

          # Safe datasets (persist across reboots)
          "safe" = {
            type = "zfs_fs";
            options = {
              mountpoint = "none";
              canmount = "off";
            };
          };

          "safe/persist" = {
            type = "zfs_fs";
            mountpoint = "/persist";
            options = {
              mountpoint = "legacy";
            };
          };

          "safe/home" = {
            type = "zfs_fs";
            mountpoint = "/home";
            options = {
              mountpoint = "legacy";
            };
          };
        };
      };
    };
  };

  # Ensure /persist and /home are available early for impermanence
  fileSystems."/persist".neededForBoot = true;
  fileSystems."/home".neededForBoot = true;
}
