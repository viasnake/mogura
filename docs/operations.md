# Running Mogura

## Supported layouts

Run both components on x86_64 or aarch64 Linux with 64-bit Perl 5.26 or later. Prefer a Perl build maintained by your distribution or upstream. The server needs no block devices.

| Scanner target | Requirements and scope |
| --- | --- |
| Running host | Reads the mounted `/` even when it uses LVM, Btrfs or an overlay. Includes local /usr and /var mounts on supported filesystems. Other mounts are excluded. A stale inventory or pending mount cleanup blocks all jobs. |
| Directory | Reads a named directory configured on the scanner, including its contents and nested mounts. Mogura leaves the mounts in place. |
| Attached disk | Use an independent copy. Select one root on a whole disk or a GPT or DOS/MBR partition. The kernel must expose `diskseq` and `BLKGETDISKSEQ` (Linux 5.15 or a distribution backport). The disk needs a serial or WWN. |
| ext2, ext3, ext4 | Uses the ext4 driver with journal replay disabled. |
| XFS | Suppresses log recovery and allows duplicate filesystem UUIDs. |
| SquashFS, EROFS | Requires the corresponding read-only filesystem driver. |
| Btrfs | Requires btrfs-progs and kernel support. One device, with one OS root containing an etc directory at the top level or in a direct child subvolume such as root or @. Log replay is disabled. |
| LVM2 | Requires lvm2 with pvs --devices, blkid and /dev/loop-control. One inactive PV per VG, with one contiguous linear segment per LV. Supports the filesystems above except Btrfs inside an LV. |

Each scanner reports available features in the inventory. Restart it after adding optional tools. Disable LVM autoactivation for attached copies. Mogura reads PV metadata without activating the VG and uses read-only, auto-clearing loop devices for the selected ranges. Duplicate PV or Btrfs identifiers block scanning. Thin, striped, snapshot and multi-PV layouts are unsupported.

For attached disks, Mogura can include separate `/usr` and `/var` volumes. It matches those two entries in the guest's `/etc/fstab` against verified targets on the **same disk** by UUID, PARTUUID or LVM path (`/dev/VG/LV` or `/dev/mapper/…`). A Btrfs root may reference a sibling by UUID and `subvol=name`. Only simple top-level subvolume names are supported. The scanner chooses the driver and mount flags itself. It skips unresolved entries with a scope warning and rejects ambiguous matches or unsafe mountpoints. Check the warnings for missing package databases. Unmount children before the root during manual recovery.

Each mount requires `ro,nodev,nosuid,noexec` and read-only block devices. A disk may also contain an EFI system partition, a GPT BIOS boot partition or inactive swap. Unknown layouts or unresolved scanner storage prevent attached-disk scans. Mogura does not assemble RAID, unlock LUKS or mount attached ZFS or NTFS volumes. Only attach trusted disk copies. The scanner uses the local kernel's filesystem drivers.

For a live scan, select the system volume explicitly when disk discovery fails. For an attached disk, inspect the scanner's inventory first. Check the serial, filesystem, active holders and mounts. The OS inside a disk copy needs no Perl installation. Package detection depends on the files visible to Syft. Vulnerability coverage depends on the distribution and version supported by Grype.

## Server

Run `mogura server` as the account that owns the results. It creates its SQLite database under `$XDG_STATE_HOME/mogura` (default `~/.local/state/mogura`). Use the same `--state DIR` on the server and its token administration commands when choosing another location. Back up this directory with the server stopped. Raw artifacts are immutable. Search indexes can be rebuilt from the scan page.

The default listener is `http://127.0.0.1:8080`. For remote browser access, forward that port over SSH.

```sh
ssh -N -L 8080:127.0.0.1:8080 user@server-host
```

For remote scanners, terminate HTTPS at a reverse proxy on the server host and proxy `/api/` to loopback. Preserve Authorization, Content-Length and X-Content-SHA256, disable request buffering for uploads, and allow PUT bodies up to 4 GiB. Configure proxy timeouts to allow an entire upload at the slowest expected transfer rate. Keep the UI on loopback or require user authentication at the proxy on **every** other path, including downloads and static files. Use a certificate trusted by the scanner host. For colocated processes, use `--server http://127.0.0.1:8080`.

## Register a scanner

As the server owner, choose a stable, unique name and write its credential to a new file.

```sh
mogura register lab-a --token-file ./lab-a.token
```

Transfer the file privately to the scanner host. Install it there as root with mode 0600 at `/etc/mogura/scanner-token`. To rotate a credential for the same scanner ID, run `mogura issue lab-a --token-file ./lab-a-new.token` and install the replacement. To disable a credential, run `mogura revoke lab-a`. Revocation also prevents new job submissions for that scanner.

## Install and start the scanner

Use a dedicated Linux VM with automount disabled. Attach only independent copies. Keep production volumes off the scanner. The scanner uses procfs, sysfs, util-linux, GNU coreutils, Syft and Grype. Ensure that the operating system reports filesystem types and serial numbers in `lsblk`.

On Debian or Ubuntu, install the build tools and system utilities with APT.

```sh
sudo apt install perl cpanminus build-essential libssl-dev zlib1g-dev curl ca-certificates util-linux mount coreutils
```

On Fedora, use DNF.

```sh
sudo dnf install perl-core perl-App-cpanminus gcc make openssl-devel zlib-devel curl ca-certificates util-linux util-linux-core coreutils
```

Install the scanner and token.

```sh
sudo install -d -m 0755 -o root -g root /opt/mogura-perl /etc/mogura
sudo install -m 0600 -o root -g root ./lab-a.token /etc/mogura/scanner-token
sudo /usr/bin/cpanm --mirror https://cpan.metacpan.org --mirror-only --local-lib-contained /opt/mogura-perl --exclude-vendor ./Mogura-0.03.tar.gz
```

Install from a trusted archive. Use the system Perl and a dedicated root-owned prefix whose ancestors, modules, native libraries and executables deny group and other writes. Keep the prefix free of symlinks. Install the tools below, then copy and edit the bundled example. With this prefix, it is installed alongside the scanner modules.

```sh
sudo install -o root -g root -m 0644 /opt/mogura-perl/lib/perl5/Mogura/Scanner/scanner.example.yaml /etc/mogura/scanner.yaml
sudoedit /etc/mogura/scanner.yaml
sudo /opt/mogura-perl/bin/mogura scanner --config /etc/mogura/scanner.yaml
```

Set the server URL and review or remove the two example exclusions before starting. The scanner reads the named YAML file once at startup. Use an absolute path without symlinks in a root-owned directory. The file accepts one YAML mapping of up to 64 KiB. The file and its parent directories must deny group and other writes. Keep the token in its own root-owned file with mode 0600.

CLI options override YAML, which overrides the defaults. You can also start the scanner with only `--server URL --token-file FILE`. Repeated `--exclude-path PATH` options replace the entire YAML list.

| Setting | Default | Meaning |
| --- | --- | --- |
| `server` | Required | HTTPS origin, or HTTP on numeric loopback |
| `token_file` | Required | Absolute path to the scanner token |
| `state` | `/var/lib/mogura-scanner` | Private spool, locks and Grype data |
| `runtime` | `/run/mogura-scanner` | Private runtime directory containing the mountpoints |
| `syft`, `grype` | `/usr/local/bin/syft`, `/usr/local/bin/grype` | Trusted executable paths |
| `jobs` | 2 | Concurrent scans, from 1 to 64 |
| `spool_limit` | 8589934592 | Spool budget in bytes, from 1048576 to 9999999999999 |
| `command_timeout` | 3600 | Seconds per command, including separate Grype database update and matching commands |
| `upload_timeout` | 300 | Seconds for the whole HTTP request for one file |
| `sources` | `[]` | Named directories allowed for scanning |
| `exclude_paths` | `[]` | Additional literal paths relative to the scanned root |

Keep state and runtime private and root-owned. Preserve the state directory, scanner identity and server address across restarts. Uploads also have a 10-second connect timeout and a 30-second inactivity timeout. Control requests have a 15-second total timeout.

### Directory sources

Add entries to the scanner YAML and restart the scanner.

```yaml
sources:
  - type: directory
    name: backup-server01
    path: /mnt/backup/server01
```

Use a unique name and an absolute path without symlinks, dot components or a trailing slash. Root must own the directory and its ancestors and deny group and other writes. Keep scanner state, runtime files and credentials outside the tree. Use a stable, read-only snapshot for consistent results. Check that any expected external mounts are present before submitting a scan. The scanner checks the directory identity before and after cataloging. The web interface can select configured sources but cannot supply a path.

The server accepts up to 2 MiB of JSON per authenticated inventory. Upgrade the server first if an inventory exceeds the previous 256 KiB request limit. If a snapshot exceeds 2 MiB, the scanner reports the error, withdraws its targets and continues to receive cancellations. Reduce the number of directory sources or attached disks to resume queued scans.

## Syft and Grype

Install the build for the scanner's CPU architecture. The same binaries inspect guest files for other architectures.

```sh
(
  set -eu
  case "$(uname -m)" in
    x86_64) arch=amd64 ;;
    aarch64) arch=arm64 ;;
    *) exit 1 ;;
  esac
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  cd "$work"
  for release in syft:1.58.0 grype:0.124.0; do
    tool=${release%:*}
    version=${release#*:}
    base="https://github.com/anchore/$tool/releases/download/v$version"
    archive="${tool}_${version}_linux_${arch}.tar.gz"
    checksums="${tool}_${version}_checksums.txt"
    curl -fsSLO "$base/$archive"
    curl -fsSLO "$base/$checksums"
    sha256sum --check --ignore-missing "$checksums"
    tar -xzf "$archive" "$tool"
    sudo install -o root -g root -m 0755 "$tool" "/usr/local/bin/$tool"
  done
)
```

## Capacity and recovery

The scanner divides spool space between output files and scan slots. It starts fewer scans when space is tight. Each slot reserves space for five files, with a minimum of 64 KiB per file. A tool that reaches its per-file limit fails that step. Provision the server separately for retained artifacts, incoming uploads and search indexes.

Output already written counts toward its reservation. Undelivered files continue to use spool space after the scan ends. If the log fills, check the scan record for the failed phase and cause. The scanner replaces NUL bytes with `?` in uploaded logs and records a warning when this happens.

Allow additional space for each slot's Grype database and temporary update files. After releasing the disk, the scanner runs `grype db update` outside the spool file limit. If an update fails, the scan records a warning and attempts matching with the cached database. Grype must still validate its age and hash. Without a valid database the scan retains the SBOM and reports a partial result.

Select **Cancel scan** on the scan page to remove a queued job or stop a running scan. An offline scanner receives the request when it reconnects. Reload the page after the scan finishes. For an unmounted disk the page rechecks removal every five seconds while visible. A positive indication requires JavaScript and a current scanner inventory. Keep the disk connected if the check fails.

Stop either process with SIGTERM or Ctrl-C. Keep the scanner spool during an outage. A restart reconciles started jobs against local locks and mountinfo. Unconfirmed deliveries retry after reconnection. If a scan is interrupted, inspect its status before submitting another job.

When the UI reports cleanup is required, inspect the scanner's mount namespace with `findmnt` and check for surviving scanner processes. Verify the disk and the mount source before performing a normal unmount of a confirmed residual mount. Keep the disk attached while its state is unknown. An offline scanner's last reported mount state is historical.

## Scan coverage

Mogura inspects the selected root filesystem. Standard exclusions are `/var/log`, `/var/crash` and `/var/lib/systemd/coredump`. A path such as `/srv/backups` excludes that directory and its contents on each host or attached root. Use literal absolute paths within the target. Software in an excluded directory will be missing from both the SBOM and vulnerability results. If the path or an ancestor is a symlink, the scanner skips the exclusion and records a warning. The scan metadata lists the patterns passed to Syft. Live scans also exclude mounts other than local /usr and /var on supported filesystems, virtual filesystems and the scanner's state and runtime directories. Read warnings about uninspected paths even when a scan completes. Reading the live host does not create a point-in-time snapshot.
