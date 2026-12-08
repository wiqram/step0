# Accessing & recovering the disaster-recovery backups

The operator's runbook for getting at the weekly `private-cloud-*` archives **by hand**: finding
them, opening one, pulling out a single file, or restoring the whole box. The automated
bare-metal path is `restore-scratch.sh` (§6). The design is in `architecture.md` §7.

## 1. Where the backups are

| Copy | Location | Notes |
|---|---|---|
| **Off-site** (survives loss of this box) | **WD Cloud 6TB NAS `192.168.50.169`**, NFS share `private-cloud` (device path `/mnt/HD/HD_a2/private-cloud`), mounted on prod at **`/mnt/wdcloud`** | Archives sit at the share root. |
| Local staging | `/mnt/minikube-backups/` on prod (`sda1`, label `minikube-backups`) | Same files, written first. |

⚠️ **The DR archives are NOT on the 16TB WD My Cloud (`192.168.50.251`).** That NAS takes the
nightly 8TB→16TB file mirror (`~/wd-backup/`, `architecture.md` §7 "Tenant job"), which has
nothing to do with the cluster.

**Names.** From 2026-12-07 the files are `private-cloud-MM-DD-YY.tgz.age` (encrypted). Older files
are `private-cloud-MM-DD-YY.tgz` (plain; they age out under retention). **Retention:** every week of
the current and previous month, plus the last one of each older month.

**What's inside.** The full `/mnt/minikube-mnt` shared volume, which includes:
- every app database dir;
- the logical DB dumps in `yolo-db-snapshots/`;
- Vault data and snapshots;
- Jenkins and Grafana.

Plus nginx (proxy hosts and certificates), STEP0, qcguy, `~/.vault` (the Vault root token and
unseal key, and the SOPS age keys), `~/wd-backup` and the tailscale identity.

Two things are excluded and rebuilt instead: registry blobs and ollama models.

## 2. The decryption key — without it, every `.tgz.age` is unopenable

| | |
|---|---|
| Private key (identity) | **`~/.vault/backup-age.key`** on prod = `/home/cloud/.vault/backup-age.key` (mode 0600, 184 bytes, one `AGE-SECRET-KEY-1…` line) |
| Public key (recipient) | `age19du5gs06jgzv8svwha57zggd7ljugf009x6wm2yldl94jm6jvq9q8mlv4e`, in `STEP0/backup-age-recipients.txt` |
| Offline copies | **Google Drive:** Google Doc titled "Private Cloud" (operator's personal Drive). **OneDrive:** OneNote notebook "Yolo Trading Platform" → section "private cloud" → page "private-cloud DR backup key (backup-age.key)", attached as `backup-age`, next to `cluster-keys` (the Vault root token + unseal key). Both copies were stored on 2026-12-08. |

The copy on prod **does not count as a backup of the key**. It is lost with the box, and the copy
inside each archive is locked inside the encryption it would unlock. Only the offline copies
can open a backup after prod's disk dies. Check them once a quarter with §4 step 2.

To make an offline copy, run `cat ~/.vault/backup-age.key` and paste the line into your password
manager, or copy the file to the cloud drives. Never commit it to a repo, and never put it on the
NAS next to the archives.

## 3. Reaching the share

**From prod**, the share is already mounted (fstab automount):

```bash
ls -lh /mnt/wdcloud/
```

**From any other machine** the mount is refused, because the export only allows `192.168.50.53`
(prod; the router has a DHCP reservation for it). You have three options:

- (a) Give the replacement box the `.53` address (move the DHCP reservation to its MAC).
- (b) Temporarily add its IP in the WD dashboard: `http://192.168.50.169` → Shares → `private-cloud` → NFS → edit the host list. Afterwards, put it back to `192.168.50.53` only.
- (c) Copy the archive off while prod is still alive.

SMB access to this share is deliberately Deny for every user.

```bash
sudo apt install -y nfs-common age
sudo mkdir -p /mnt/wdcloud
sudo mount -t nfs -o hard,timeo=600,retrans=3 192.168.50.169:/nfs/private-cloud /mnt/wdcloud
```

Use `hard`, never `soft`: a soft mount can truncate a 35 GB file.

## 4. Opening an archive by hand

Decryption is streamed, so no decrypted copy of the archive is written to disk.

```bash
A=/mnt/wdcloud/private-cloud-12-07-26.tgz.age     # pick one (ls -lt for newest)
K=/path/to/backup-age.key                         # the offline copy

# 1. is it intact? (reads the whole file; ~5 min for 35 GB)
age -d -i "$K" "$A" | gzip -t && echo OK

# 2. does this key open it? (instant — reads only the header)
age -d -i "$K" "$A" | head -c1 >/dev/null && echo "key OK"

# 3. list contents
age -d -i "$K" "$A" | tar -tzf - | less

# 4. extract ONE file or directory (paths have no leading /)
mkdir -p ~/recovered && age -d -i "$K" "$A" \
  | sudo tar -xzf - --numeric-owner -C ~/recovered home/cloud/.vault/cluster-keys.json

# 5. extract everything (needs ~2.5x the archive size free)
age -d -i "$K" "$A" | sudo tar -xzf - --numeric-owner -C /some/big/dir
```

For a plain `.tgz`, drop the `age -d … |` stage and give `tar -tzf`/`-xzf` the file directly.

**Always use `--numeric-owner`** (keep `sudo`). Without it, datastore directories land on the wrong
UID and postgres or Vault refuse to start (`UBUNTU-UPGRADE.md` §0a #8).

**Databases.** Don't restore a raw MongoDB directory: it was copied live and fails its own checksums.
Use the logical dumps in `minikube-mnt/yolo-db-snapshots/` instead. Scale the workload to 0 first
(`RESTART-RECOVERY.md`).

**On Windows:** use WSL (Ubuntu), then run the same commands.

## 5. Common one-off recoveries

| Need | Path inside the archive |
|---|---|
| Vault root token + unseal key | `home/cloud/.vault/cluster-keys.json` |
| SOPS master age key | `mnt/minikube-mnt/keys-sops-IMPORTANT.txt` |
| Vault raft snapshots | `mnt/minikube-mnt/vault-backups/` |
| Mongo / Postgres logical dumps | `mnt/minikube-mnt/yolo-db-snapshots/` |
| nginx proxy hosts + TLS certs | `home/cloud/Ideaprojects/nginx/` |
| `.env` files (Jenkins cred, ntfy, …) | `home/cloud/Ideaprojects/STEP0/.env` |

Paths can move between versions, so confirm with `tar -tzf … | grep <name>`.

## 6. Full rebuild of prod (bare metal)

```bash
git clone https://github.com/wiqram/step0 ~/Ideaprojects/STEP0
cd ~/Ideaprojects/STEP0
./restore-scratch.sh --age-identity /path/to/backup-age.key
```

The script mounts the share, picks the newest archive, decrypts it in a pipe, places everything,
rebuilds the platform, re-arms cron and the security guards, then runs `verify-recovery.sh`.
`--dry-run` previews; `--from-phase N` resumes. The step-by-step walkthrough is in
`GM9000-MIGRATION.md` §6.

## 7. Health checks

```bash
./verify-recovery.sh   # NAS reachable, export restricted to .53, backup crons present
ls -lt /mnt/wdcloud | head -3   # newest archive should be ≤ 7 days old
```

The weekly result also arrives on ntfy `yolo-private-cloud-backup` every Monday.
