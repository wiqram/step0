# CLAUDE.md — STEP0 (Private-Cloud Bootstrap)

Guidance for Claude Code when working in this repository. See `README.md` for the
human-facing front door, `docs/architecture.md` for the full system design (incl. **§10 "deploy
a new app" scaffolding**), and `docs/plan.md` for the improvement backlog.

> **Where the documentation lives (moved 2026-08-08).** Every long-form document is in
> **`docs/`** — `architecture.md`, `plan.md`, `RESTART-RECOVERY.md`, `GM9000-MIGRATION.md`,
> `DEVBOX-9100PRO-MIGRATION.md`, `UBUNTU-UPGRADE.md`, `base-architecture-scaffold.md`,
> `VAULT-SECRETS.md`, the two `HANDOFF-2026-06-16-*.md`, plus the `docs/superpowers/`
> plans+specs. `docs/README.md` indexes them.
> Only **`CLAUDE.md`** and **`README.md`** stay at the repo root, and they must: Claude Code
> loads project instructions from the root `CLAUDE.md`, and GitHub renders the root `README`
> as the landing page. Don't "tidy" either into `docs/` — it silently breaks both.
> If you are following an older note, a commit message or a memory that says
> `STEP0/architecture.md` or `STEP0/plan.md`, the file is not missing — it is under `docs/`.

> **Creating a NEW website/app to deploy here? → read [`docs/base-architecture-scaffold.md`](./docs/base-architecture-scaffold.md) FIRST.**
> It's the copy-paste contract for what files a new project needs (Dockerfile/.production,
> docker-compose dev+prod, Jenkinsfile, namespace.yaml, deployment.yaml with Vault injector
> annotations, `vault/` SOPS secrets) and the exact platform touch-points to register (Vault
> policy/role, Jenkins job + build token, a free NodePort, the NPM proxy host, the cold-boot
> trigger line). Don't re-discover the pattern — start there.

## What this repo is

> **Cluster unhealthy after a reboot/crash? → read [`docs/RESTART-RECOVERY.md`](./docs/RESTART-RECOVERY.md) FIRST**
> (warm-vs-cold decision, what auto-recovers — auto-start + Vault auto-unseal — and a symptom→fix triage).

> **Swapping the boot disk / fresh OS install? → [`docs/GM9000-MIGRATION.md`](./docs/GM9000-MIGRATION.md)**
> (the 2026-08 OS-disk → 4TB NVMe migration runbook: what's actually in the box, partition
> plan, the pre-shutdown quiesced backup, and a phase-by-phase `restore-scratch.sh` walkthrough).
> The **dev box's** equivalent (Samsung 9100 PRO, dual-boot Windows/Ubuntu, ollama + 10GbE
> rewiring) is [`docs/DEVBOX-9100PRO-MIGRATION.md`](./docs/DEVBOX-9100PRO-MIGRATION.md).

STEP0 is the **bootstrap layer** for a single-node, GPU-accelerated private cloud
running on one Ubuntu workstation (`private-cloud`: i9-12900K / 96 GB / RTX 3080 Ti /
ASUS ProArt Z690). It is a collection of bash scripts — **not** an application
codebase. The flagship file is `start-scratch.sh`, which brings the entire stack up
from a clean machine.

The stack: Docker → single-node **Minikube** (driver=docker, GPU passthrough) →
Kubernetes platform (Vault, Jenkins, kube-prometheus, registry) → apps (qcguy/Ghost,
yolo/trading-microservices, predictonomy, helpmepdf, ollama, splunk). Public traffic
enters through **nginx-proxy-manager**, which TLS-terminates and forwards each domain
to a Kubernetes NodePort on `172.16.238.2`.

## Key files

| File | Role |
|------|------|
| `start-scratch.sh` | **Master cold-bootstrap.** Order matters: network → minikube → addons → monitoring → vault → jenkins → qcguy → app builds → splunk. Pushes STARTED / COMPLETED / FAILED to ntfy `yolo-private-cloud-start-scratch`; because `set -e` is on, an ERR trap names the aborting line and the EXIT trap guarantees exactly one closing message. |
| `restart-minikube.sh` | Warm restart; reuses cluster, idempotent vault, most apps commented out. |
| `tune-kubelet-log-rotation.sh` | **Keeps kubelet's container-log rotation limit ABOVE docker's** (added 2026-09-14). Docker (via cri-dockerd) rotates each container's json.log at the `100m` minikube writes into the node's `daemon.json`; kubelet's `containerLogMaxSize` defaulted to `10Mi`. Two rotators, and the wrong one fired first: kubelet "rotated" every big pod log by renaming its `/var/log/pods/.../0.log` **symlink**, cri-dockerd re-created it onto the SAME large json.log, and promtail (correctly) re-read the whole file from offset 0 — every yolo log line stored 2-3x in Loki, older lines 400'd "entry too far behind". Fix = kubelet `200Mi` (> docker 100m, so docker is the only rotator). Two layers, on purpose: the `--extra-config=kubelet.container-log-max-size=200Mi` flag on the `start-scratch.sh`/`restart-minikube.sh` start lines covers a cluster CREATED from them; this script covers the running one, because a bare/warm `minikube start` (cluster-autostart) reuses the profile's stored ExtraOptions and can never add the flag. ⚠️ **Never `minikube start --extra-config=<just this one>` on the existing cluster** — it REPLACES the whole stored set (system-reserved, eviction-hard, webhook auth all silently dropped) and restarts dockerd (every pod). The script reads the value kubelet RUNS with (`/configz`), edits `/var/lib/kubelet/config.yaml` and restarts **only kubelet** (containers keep running) and only on a mismatch; refuses when a kubelet flag would override the file or the wanted value is not above the live daemon.json max-size; fails closed (changes nothing) when it cannot read. Called after `minikube start` by both start scripts and on both healthy exits of `cluster-autostart.sh` (so a regression self-repairs, paging on `NTFY_URL` when it re-applies; failures paged at most once a day — which also means **pulling a change to this script into the prod clone applies it within ten minutes**). `--status` (read-only, used by `verify-recovery.sh`: 0 PASS / 1 FAIL thrash / 2 unreadable / 3 safe-but-different) · `--dry-run`. Rollback copy `config.yaml.pre-log-rotation` in the node. Tests: `tests/test-tune-kubelet-log-rotation.sh`. |
| `minikube-delete-and-upgrade.sh` | Nuke + reinstall latest Minikube. |
| `backup-minikube-mnt.sh` | **Weekly disaster-recovery backup** (run by a `root` cron, Mondays ~05:00). Compresses the `minikube-mnt` shared volume — per-app secrets (qcguy, vault/SOPS keys, ollama, predictonomy, yolo, helpmepdf) and DB snapshots; registry blobs + ollama models are **excluded** (Jenkins / `ollama pull` rebuild them; a `registry-catalog.txt` snapshot records repos+tags instead — see §7) — plus nginx + STEP0 + qcguy + the `~/wd-backup` toolkit (script, config **and** its non-git SMB creds, so a restore can re-arm the nightly WD My Cloud job without the dev box; `logs/` excluded) + **Tailscale's `/var/lib/tailscale/tailscaled.state`** (the node identity — restoring it is what lets a rebuilt box rejoin the tailnet as the *same* machine with no browser login; logs/derpmap cache excluded, and the whole path is skipped without error if tailscale isn't installed) into a dated `private-cloud-<date>.tgz` (**`.tgz.age`, age-encrypted to the public keys in `backup-age-recipients.txt`, since 2026-12-02** — private identity held offline; `restore-scratch.sh --age-identity PATH`; fails closed if `age` is missing; see `docs/architecture.md` §7) in `/mnt/minikube-backups`, then prunes for space (keeps weekly backups for the current + previous month; for older months keeps only the latest backup of each). Finally copies the archive **off-site to the WD Cloud 6TB NAS on the LAN** (`192.168.50.169:/nfs/private-cloud`, mounted `/mnt/wdcloud` over NFS — a **`hard`** mount, not `soft`, so a slow fsync can't EIO/truncate the backup; `nofail`+automount keep boot safe) and prunes that share the same way (no age floor — our own disk, deletes are free). Archives land at the share root. No credentials: NFS on the trusted LAN needs none. Pushes a weekly note to ntfy `yolo-private-cloud-backup` (status + tar rc, this archive's size, local and off-site backup counts/totals/free space, and any warning — see `docs/architecture.md` §7a). **One-time manual setup** (WD is an appliance): format the 6TB volume + create the `private-cloud` NFS share in the WD dashboard — its OS3 share-management API resists scripting (rotating tokens; account locks after 5 bad logins). GCS Coldline path retained **commented-out** as a fallback. See `docs/architecture.md` §7 "Off-site copy". |
| `restore-scratch.sh` | **Cold disaster recovery from a bare Ubuntu box** (inverse of `backup-minikube-mnt.sh`). Installs host tooling (incl. `nfs-common`), mounts the WD Cloud NFS share and copies the latest backup from it, restores Vault keys/data + nginx proxy-hosts/certs + secrets + the `~/wd-backup` toolkit, mounts the dedicated backup disk (labels `minikube-backups`/`Kachra`; **non-destructive** — warns with format steps if absent), clones every `wiqram/*` repo, reproduces host config the archive can't carry (`/etc/docker/daemon.json`, the 10GbE `/30` NM profile, the `10gbe-link-watchdog`/`devbox-kube-access` systemd units, the WD Cloud NFS fstab automount, hostname), re-arms **Tailscale** off-LAN access (phase 4h stages the archived node identity, phase 8 runs `tailscale-access.sh --install` — non-interactive when that identity is present), runs `SKIP_APP_BUILDS=1 start-scratch.sh`, re-arms cron (the weekly DR backup, the canonical cloud crontab **and** the nightly WD My Cloud job via `install-on-prod.sh`), runs `verify-recovery.sh`, then **pauses before app deploys** (manual steps remain: GitHub/`gh` auth before clone, `docker login`, per-box `/etc/hosts`, and wiring any app not in the auto-deploy path — see the handoff) (repoint DNS, then run `trigger-app-builds.sh`). Resumable (`--from-phase N`), inspectable (`--dry-run`). Pushes STARTED / COMPLETE / FAILED (with the `--from-phase` resume hint) to ntfy `yolo-private-cloud-restore-scratch`, plus an EXIT-trap note if a run dies without either — **`--dry-run` sends nothing**. Single-disk restore: registry blobs are rebuilt via Jenkins. See `docs/superpowers/specs/2026-06-30-restore-scratch-design.md`. |
| `trigger-app-builds.sh` | The per-app Jenkins build triggers (qcguy, predictonomy, bestrentaladmin, dyingpaleblue, ollama, trading-microservices), extracted from `start-scratch.sh`. Reads the Jenkins credential from gitignored `.env` (`JENKINS_CRED`). Run after a restore once DNS points at the host; or set `SKIP_APP_BUILDS=1` to make `start-scratch.sh` skip it. ⚠️ **Follow-on jobs (`FOLLOW_ONS`, default `robinstocks:yolo`) are deployed AFTER the loop, not in it** — `robin_stocks` is fired by Jenkins itself only after a *SUCCESSFUL* `trading-microservices` build (ReverseBuildTrigger in the job config, threshold SUCCESS), and the 2026-10-16 cold-boot yolo build came back UNSTABLE (Loki not yet up), so robinstocks stayed **absent for 28 days**. The script now waits for the upstream, gives Jenkins `FOLLOWON_GRACE` to fire it, fires it itself only if Jenkins didn't, and never stacks it on a FAILED upstream. Tests: `tests/test-trigger-app-builds.sh`. Deploys can also be fired from the **dev box** (seeded `~/.jenkins-deploy-urls.env` on `vik@10.10.10.2`) — see `docs/architecture.md` §3 "Triggering Jenkins deploys from the dev box". |
| `install-cron.sh` + `cron/cloud-crontab` + `cron/root-crontab` | **The single source of truth for BOTH host crontabs.** `cron/cloud-crontab` = STEP0 automation (vault-auto-unseal, cluster-autostart, reduce-node-docker-cache, alerting-pipeline-watch, yolo-uptime-probe, prune-registry) + the per-project autonomous agents. `cron/root-crontab` = the weekly DR backup ONLY — root because `backup-minikube-mnt.sh` must read 0700 per-container datastore dirs and 0600 SMB creds, and because `tar` only records true numeric owners when it runs as root (which is what makes the archive a valid restore source at all). Edit the committed file and run `./install-cron.sh`; never `crontab -e` / `sudo crontab -e`. ⚠️ **Root's line was brought under version control on 2026-08-08** — before that it existed only in the live crontab and as a duplicated string literal inside `restore-scratch.sh` phase 8, so there was nothing to diff the live schedule against and the two copies could drift silently. That is a bad line to reproduce from memory: it schedules the platform's **only off-disk** insurance (the nightly DB snapshots sit on `/mnt/minikube-mnt`, the *same* nvme partition as the live stores, so one disk failure takes both). `--status` diffs both live crontabs against both canonical files; `verify-recovery.sh` FAILs when the root backup job is absent and WARNs on drift. Installing REPLACES the target crontab wholesale — a hand-added line never written back here is destroyed on the next install or DR restore. |
| `loki-nodeport-guard.sh` | **Keeps Loki's NodePort 30310 host-only (SEC-LOKI-NODEPORT).** Loki holds 30 days of the signal→trade pipeline's logs, incl. follower emails, and answers LogQL with **no credential in any configuration** (`auth_enabled` is its multi-tenancy switch, not an auth control). The port can't just be deleted: the host-side agent loop runs *outside* the cluster and pushes OTLP to it, which a ClusterIP can't serve — so reachability is narrowed instead. Two design points that look like style and are not: (1) the rule goes in **`DOCKER-USER`, never `INPUT`** — nothing listens on 30310 on the host (it's on the minikube container at `172.16.238.2`), so that traffic is *forwarded*; an `INPUT` rule matches nothing and looks like protection while providing none. The same asymmetry is what keeps the agent working: host-originated traffic takes `OUTPUT` and never enters `FORWARD`. (As with `enable-devbox-kube-access.sh`, a `curl` from prod proves nothing either way.) (2) a **systemd unit with `PartOf=docker.service`, never `iptables-persistent`** — the latter snapshots Docker's dynamic chains and fights the daemon, and since Docker rebuilds its chains on every daemon restart, a boot-only unit leaves the port open from that restart until the next reboot with nothing to say so. `--install` (called by `restore-scratch.sh` phase 8) / `--remove` / `--status`. Rationale + verification table: `docs/security/network-hardening.md` §3a in the IG-Trading-Microservices repo. |
| `tailscale-access.sh` | **Off-LAN access to the administrative vhosts (SEC-EDGE-ALLOWLIST).** nginx restricts jenkins/grafana/vault/registry/prometheus/NPM-admin to an allowlisted *source* set (nginx repo `data/nginx/custom/http_top.conf`), so a phone on cellular gets **403**. That range can't be allowlisted — carriers use CGNAT, so it's shared by thousands of strangers and rotates. Instead `tailscaled` advertises **this host's own public IP as a `/32` subnet route**: an enrolled device keeps resolving the vhosts to the public IP exactly as before but routes *that one address* over the tailnet. URLs unchanged, no new inbound port, and access becomes revocable per device. ⚠️ **Three things that look like style and are not.** (1) **`--accept-dns=false`, asserted on every run** — every image pull targets `container-registry.traderyolo.com`, which resolves to the public IP and hairpins back through the router; letting Tailscale own this host's DNS risks **cluster-wide `ImagePullBackOff`** traced to a VPN client. (2) **Advertising a route is not approving it** — until it's ticked in the console (or auto-approved by ACL) `PrimaryRoutes` is `null` and enrolled devices silently don't use it, with no error at either end. (3) **`tailscaled.state` IS the machine's identity** — `backup-minikube-mnt.sh` captures it and `restore-scratch.sh` phase 4h stages it to `/mnt/minikube-backups/tailscale-state-restore/`, so a rebuilt box rejoins as the **same** machine (same `100.x`, same already-approved route) with **no browser login**. Without it DR needs `TAILSCALE_AUTHKEY` in `.env` (keys expire, ≤90d) and then a human. ⚠️ **SNAT makes the per-device `/32`s in the nginx geo block inert** — subnet-route traffic is rewritten to this host's address and hairpins, so nginx logs a phone as `213.48.246.115`; a new tailnet device needs **no** nginx change, and **revocation is in the Tailscale console, not that file**. Called by `restore-scratch.sh` phase 8 (`--install`) and `start-scratch.sh` (`--ensure`, drift-check only). Never load-bearing: every caller ignores a non-zero exit. `--install` / `--ensure` / `--status` / `--uninstall` / `--dry-run`. See nginx repo `docs/edge-exposure.md` §4. |
| `enable-devbox-kube-access.sh` | **Prod-host side** of dev-box → prod-cluster access over 10GbE. Inserts `DOCKER-USER` allow rules **plus a `raw`/PREROUTING ACCEPT** so the dev box (`10.10.10.2`) can reach the kube API `172.16.238.2:8443`. ⚠️ **The raw rule is not optional on Docker ≥28** (here 29.7.2): Docker's "direct routing" protection drops off-host traffic to container IPs in `raw`/PREROUTING at priority −300, *before* `FORWARD`, so `DOCKER-USER` alone is silently bypassed — SYNs show in `tcpdump`, `DOCKER-USER` counters stay 0, `kubectl` just times out. Diagnose with `iptables -t raw -L PREROUTING -n -v`, not by re-checking the route/link. A `curl` from prod proves nothing (local traffic skips the forward path). `--install` adds the `devbox-kube-access.service` systemd unit (re-applies on boot); `--emit-kubeconfig` writes a `prod-minikube` kubeconfig for the dev box. Called best-effort by `start-scratch.sh`/`restart-minikube.sh`. ⚠️ **`--emit-kubeconfig` must be re-run whenever `~/.minikube` is recreated** (fresh OS install, `minikube delete --purge`, wiping the dir — *not* a plain `minikube delete`/cold rebuild, which reuses `~/.minikube/ca.crt`; verified 2026-08-07): the certs are embedded, so a CA change silently invalidates the dev box's copy — it fails as `x509: certificate signed by unknown authority` / `Unauthorized`, which looks like a firewall or link fault and wastes an hour there. Compare CA fingerprints before touching the network. See `docs/architecture.md` §3 "Dev box ↔ prod cluster over 10GbE". |
| `devbox-connect-prod.sh` | **Dev-box side** counterpart (run on `vik@10.10.10.2`): adds the persistent NetworkManager route to the API over 10GbE and merges the emitted kubeconfig as the `prod-minikube` context. `route` / `kubeconfig <file>` / `all <file>` / `test`. `install-unit` installs **`devbox-connect-prod.service`** — a boot-time oneshot running `boot-check` that self-heals the route, verifies the dev **ollama** endpoint (`10.10.10.2:11434`, consumed by prod **yolo**) is serving, and logs a `kubectl get ns` health check to the journal (advisory — never fails the boot). See `docs/architecture.md` §3. |
| `10gbe-link-watchdog.sh` | **Keeps the dev↔prod 10GbE link alive.** Both NICs are `atlantic` (Aquantia/Marvell) 10GBASE-T and the point-to-point link intermittently *wedges* (carrier up, 0 frames, ARP fails both ways) — a link/PHY fault, **not** a kube-access config fault (route/firewall/kubeconfig all survive reboots and work whenever the link is up). Runs as a `systemd` service on **both** ends: pings the peer across the /30 and bounces the local NIC to re-train after a few failed probes. Auto-detects the local 10GbE iface + NM connection, so the same script installs on prod (`enp5s0` — was `enp4s0` until the 2026-08-07 GM9000 NVMe install renumbered PCI; LAN likewise `enp6s0`→`enp7s0`) and dev (`eno1`): `sudo ./10gbe-link-watchdog.sh --install`. See `docs/architecture.md` §3 "Link stability". OOB to dev box while 10GbE is dark: `ssh vik@192.168.50.161`. |
| `devbox-metrics.sh` | **Dev-box side: exposes the dev box's metrics so prod Prometheus can scrape it over 10GbE** (run on `vik@10.10.10.2`; `--install` / `--status` / `--uninstall`). Feeds the `Dev box — overview` Grafana dashboard (CPU, memory, disk, network, CPU/NVMe temps, GPU). ⚠️ **Every design choice here follows from "`vik` has sudo but NOT passwordless sudo"**: node-exporter runs as a **container** (`vik` is in the `docker` group) rather than the apt package + systemd unit, with `--restart unless-stopped` for boot persistence; GPU metrics come from an **`nvidia-smi` textfile collector** on a **user** crontab, because a DCGM/GPU exporter container needs `nvidia-container-toolkit`, which is **not installed** here (`docker info` lists only `runc`, so `docker run --gpus all` fails) and installing it needs root. Binds to **`10.10.10.2:9100`, not `0.0.0.0`** — node-exporter has no auth and the box is also on the house LAN (`192.168.50.161`); same narrow-the-reachability reasoning as SEC-LOKI-NODEPORT. ⚠️ **Nothing on the platform may depend on this box** — it dual-boots Windows and is legitimately off much of the time. Prod side is `kube-prometheus manifests/devbox-scrapeConfig.yaml` (a static `ScrapeConfig`; an unreachable static target is not a config error, so Prometheus starts and reloads fine with the box absent) plus a `TargetDown{job="devbox"}` → `null` Alertmanager route so it never pages. Verified by stopping the exporter: `up` → 0, the dashboard's Online/**OFFLINE** panel flips, prod scraping/Grafana/Prometheus all unaffected, and it recovers by itself. |
| `devbox-jenkins-deploy.sh` | **Dev-box helper** (installed as `~/bin/jenkins-deploy` on `vik@10.10.10.2`): `jenkins-deploy <app>` fires that app's Jenkins deploy via `jenkins.traderyolo.com` using the seeded `~/.jenkins-deploy-urls.env` credential. App mapping mirrors `jenkins-jobs.manifest` — keep in sync. See `docs/architecture.md` §3. |
| `sync-grafana-admin.sh` | **Pins Grafana's admin login, with Vault as the source of truth.** Grafana's `/var/lib/grafana` **was** an emptyDir, so its SQLite user DB — and the admin password with it — was destroyed on every pod restart and the login reverted to the built-in `admin`/`admin`. That volume is now a durable PV (kube-prometheus `manifests/grafana-dataVolume.yaml`), so the DB persists — but this script is still the source of truth and still worth having: Vault, not a SQLite file on a hostPath, is where the credential belongs. The chain is `Vault kv/grafana/admin` → this script → `monitoring/grafana-admin` Secret → `GF_SECURITY_ADMIN_USER`/`GF_SECURITY_ADMIN_PASSWORD` (`secretKeyRef`, `optional: true` in kube-prometheus's `grafana-deployment.yaml`). ⚠️ **Those env vars are NOT enough, and this doc claimed otherwise until 2026-08-09.** Grafana honours them only when it **creates** the admin user — i.e. against an empty user DB. On every later start it finds user id 1 already present and ignores them completely, so on any cluster that has booted once, changing Vault + the Secret + restarting the pod pins *nothing*: Vault, the Secret and the pod env all read the new password while the **old** one still logs in, with no error anywhere. It only ever appeared to work because the emptyDir destroyed the DB on each restart — making the volume durable fixed the data loss and silently made the env-var mechanism inert. The script therefore **probes a real login and, on mismatch, resets the password directly with `grafana cli admin reset-admin-password`** (needs no existing credential, so it also recovers a Grafana nobody can log into). The password is in **no git repo**: seeded once from `GRAFANA_ADMIN_PASSWORD` in the gitignored `.env` (or randomly generated), after which Vault wins and a stale `.env` never reverts a rotation (`--reseed` forces it). Run by `start-scratch.sh` (after `start-vault.sh`) and `restart-minikube.sh`; idempotent, restarts Grafana only when the Secret actually changed and reruns the reset only when the live login is actually wrong. `--status` reports the whole chain read-only. Grafana deliberately does **not** use the Vault agent injector — that would make the observability stack unable to boot whenever Vault is sealed. See `docs/architecture.md` §5 "Grafana admin login". |
| `restore-lib.sh` | Shared helpers for the DR path, incl. **`restore_repo_manifest`** — the `<dir> <url> <branch>` list `restore-scratch.sh` clones. ⚠️ **A stale branch here is the quietest failure in the whole restore**: the clone succeeds, the app builds and deploys, and it is simply missing whatever prod actually runs — no error at any point. `ollama` was pinned to `main` while prod had been deploying `Claude-agent-update` (found 2026-08-04); a bare-metal restore would have come back with no ollama metrics shim, no router metrics and no ServiceMonitors. `verify-recovery.sh` now diffs this manifest against every cloned repo's actual branch. |
| `verify-recovery.sh` | **Read-only post-restore survey** (mutates nothing, with ONE documented exception: the Vault ACL sweep mints a 90s throwaway token per policy and revokes it, because `vault token capabilities` needs a token — no secret is read or written and no real path is test-written; `SKIP_VAULT_ACL=1` opts out). Confirms the facts a fresh box can silently get wrong: fixed cluster IPs (minikube node `172.16.238.2`, NPM `.10`, 5million subnet `172.16.0.0/16`), backup-NAS reachability + exports (WD Cloud DR `.169` NFS, WD My Cloud `.68`/`.251` SMB), the dev↔prod 10GbE `/30` link + watchdog, and host/DNS/service/cron state (hostname, public IP vs `jenkins.traderyolo.com` A-record, Vault unsealed, both backup crons + cloud crontab). Also guards **SEC-EDGE-ALLOWLIST**: FAILs if the nginx `custom/` files are missing or lost the public-IP trust entry, and — the check that actually matters, since NPM regenerates its confs from its DB — probes the **live deny branch from a container on the docker bridge** (a deliberately untrusted vantage; a `curl` from this host proves nothing) and FAILs on anything but 403. Tailscale is WARN-only except `accept-dns` enabled, which is a **FAIL** because it can take the whole cluster down via the registry hairpin. Also guards **BUG-VAULT-PLATFORM-KEY-403** (§ Vault ACL): mints a throwaway 90s token per policy and asserts every path an app WRITES at runtime is actually writable — read-granted-write-denied has NO symptom (app up, reads fine, health checks green, while an admin key upload 403s into a store that stays empty), so neither "Vault is unsealed" nor "all pods Running" can see it. Plus the inverse half: app runtimes stay read-only, each Jenkins AppRole can sync its own tenant and no other, and no app token can reach its own SOPS age key. `VR_YOLO_POLICY` exists ONLY so the write-path branch can be proven to still FAIL. Also guards the **Vault injection fail-closed guard** (2026-11-14): the injector webhook is `failurePolicy=Ignore`, so after the 2026-11-14 hard crash six yolo CronJob catch-up pods were admitted with `agent-inject=true` but NO injection and ran without secrets (they happened to fail loudly). The vault repo's `k8s/injection-required-policy.yaml` — a `ValidatingAdmissionPolicy` (CEL, applied by `start-vault.sh`; deliberately NOT a second webhook entry, whose caBundle the injector rewrites and which a `helm upgrade` would drop) — denies a yolo pod that wants injection but lacks `agent-inject-status=injected`, so its controller retries until the injector is up. The check proves the policy+binding exist (Deny) and that a server-side dry-run of a bare pod is actually REFUSED (FAIL if admitted), and FAILs on any live pod that wants injection without having it. To cover another namespace, add it to the binding's `values` list. Prints PASS/WARN/FAIL + a "detected values" digest of the env-specific facts; exit 1 on any FAIL. Expected values are env-overridable constants at the top. Called best-effort by `restore-scratch.sh` phase 9; run by hand anytime after a reboot/crash. |
| `ntfy-lib.sh` | **The push-notification registry + publisher.** Sourced (never executed) by every job that alerts. Owns the eight channels — `yolo-private-cloud-backup`, `yolo-wd-cloud-backup`, `yolo-private-cloud-start-scratch`, `yolo-private-cloud-restore-scratch`, `yolo-private-cloud-resource-crunch`, `yolo-public-uptime` (the host-side yolo serving probe, `yolo-uptime-probe.sh`), plus two published by things that are **not bash** and so never call `ntfy_push`: `yolo-private-cloud-platform` (Alertmanager's webhook, kube-prometheus `manifests/alertmanager-secret.yaml`) and `yolo-grafana` (Grafana's contact point, the yolo repo's `grafana-alerting-yolo` ConfigMap) — plus `ntfy_topic_valid` (rejects unregistered topics), `ntfy_header_safe` (HTTP headers are latin1: an em dash in a Title fails *before* the request is sent) and `ntfy_push` (**always returns 0**, never writes stdout — a notification must never abort a backup or a DR run; since 2026-11-13 it publishes to the **self-hosted** ntfy at `172.16.238.12` with the step0 token from `.env`, read at send time, and falls back to ntfy.sh on any failure — keep the phone's ntfy.sh subscriptions as that fallback channel). `NTFY_DRY_RUN=1` prints instead of sending. Topics are **not secrets** (the self-hosted server is auth-only, but the ntfy.sh *fallback* topics are world-readable/writable and any message may take that path) — so no message body may carry a secret or PII. The private `NTFY_URL` in `.env` is a *separate*, pre-registry topic used by `cluster-autostart.sh`/`vault-auto-unseal.sh`; leave it alone. See `docs/architecture.md` §7a. |
| `ntfy-server.sh` + `ntfy/` | **The platform's SELF-HOSTED ntfy server (2026-11-13) — every alert goes here.** ntfy.sh's anonymous tier allows **250 messages/day per source IP**, shared by every publisher on the box; on 2026-11-13 Alertmanager alone tried 529/24h, the quota was gone by 09:34Z and every alert after it was **dropped** (HTTP 429, code 42908). Now: `binwiederhier/ntfy` as a **host container** (`ntfy/docker-compose.yml`, fixed IP `172.16.238.12` on `5million`) — deliberately NOT in the cluster, it must outlive what it reports on — data in `/mnt/minikube-mnt/ntfy` (DR-swept; `cache-duration 72h` bounds it), public at `https://ntfy.traderyolo.com` via an NPM proxy host (websockets on, public access list — the phone needs it over cellular). `ntfy/server.yml`: **auth deny-all**, signup off, `visitor-request-limit-exempt-hosts` for the hairpin IP + `5million` (in-cluster publishers all arrive as ONE visitor), `upstream-base-url https://ntfy.sh` because the operator's phone is an **iPhone** — each message sends a content-free poll request to ntfy.sh from this IP, which still counts against that 250/day, but a 429 there now only DELAYS delivery (the message is stored here), it no longer loses it. Users: the operator's reader (`NTFY_PHONE_USER`, currently `private-cloud`, read-only `yolo-*`), `step0` (rw), `alertmanager` (write-only to `yolo-private-cloud-platform`), `yolo` (write-only `yolo-*`). **All credentials live only in the gitignored `.env`** (`NTFY_*`; a password with `$`/`!` must be single-quoted) — the script never prints them; the yolo token is mirrored to Vault **`kv/ntfy/yolo`** `{url, internal_url, token}` (STEP0-owned, not `kv/yolo/*`; `yolo-policy` may read it), to **`~/.ntfy/yolo.env`** (mode 600, outside git — for yolo's host scripts; rewritten every `--ensure`), and to the Secret `monitoring/grafana-ntfy-yolo-token` (Grafana env `NTFY_YOLO_TOKEN`, optional, used by yolo's contact point as `$__env{NTFY_YOLO_TOKEN}`); Alertmanager's goes to the Secret `monitoring/alertmanager-ntfy-token` (mounted, `credentials_file`). `--install`/`--ensure` (idempotent; start-scratch runs it before the cluster and again after Vault) · `--k8s-secret` (start-scratch runs it between kube-prometheus `manifests/setup` and `manifests/` — the Alertmanager CR mounts that Secret, so missing = Alertmanager stuck) · `--status`. Publishers use the **fixed IP**, not the public name, so delivery never depends on NPM/DNS. Watched by `alerting-pipeline-watch.sh` (`ntfy-down`) and `verify-recovery.sh` (up, public, deny-all from the bridge). The private `NTFY_URL` topic (cluster-autostart, vault-auto-unseal) stays on ntfy.sh **on purpose** — an independent path for when this server is what broke. |
| `ntfy-topic-check.sh` | **Gate for the above** — fails on an unregistered/typo'd topic, a publisher that stopped sourcing the lib, a hardcoded `https://ntfy.sh/...`, or a `ntfy_push` called with a string literal instead of `$NTFY_TOPIC_*`. Run it after touching any notification code. |
| `alerting-pipeline-watch.sh` | **`*/5` cloud cron** → `yolo-private-cloud-resource-crunch`. **Was `resource-crunch-watch.sh` until 2026-08-04**; all the resource thresholds it used to own (node CPU/mem, GPU, temps, disk, kubelet pressure, unschedulable pods) moved into **Alertmanager**, which now notifies ntfy directly — keeping both would mean two notifications per condition. What it watches now is the **alerting pipeline itself**: Prometheus reachable, Alertmanager reachable, the always-firing `Watchdog` alert actually present (proves rule *evaluation* is live, not merely that the process answers), and `alertmanager_notifications_failed_total` not climbing (proves the ntfy webhook works). **This is the only alerting on the box that runs OUTSIDE the cluster** — the hole Alertmanager structurally cannot close, because it cannot page you about being down. If Prometheus is unreachable the two Prometheus-derived probes are **skipped**, not reported: three alerts for one outage is noise. Debounce/cooldown/recovery state machine unchanged (3 consecutive samples = 15 min, then hourly at most, plus one "cleared" note); knobs renamed `RC_*` → `AP_*`; state in `logs/.alerting-pipeline-state` (delete to re-arm). `--status` prints every probe without sending. |
| `yolo-uptime-probe.sh` | **`*/5` cloud cron** → `yolo-public-uptime`, plus a **Sunday 06:07 `--selftest`** line. Probes YOLO's follower-facing serving path from the host: the public UI answers 2xx, and `/v1/market/session?exchange=XNYS` answers 2xx **with `"state"` in the body** — one request that exercises NPM → NodePort → api-gateway → robinstocks → quant-mongo, so a live proxy fronting a dead backend still reads DOWN. ⚠️ It also requires the body **not** to contain `"lookup_failed"` (`UP_API_MUST_NOT_CONTAIN`): the gateway degrades a missing robinstocks to a **200** `{"state":"unknown","reason":"lookup_failed"}`, which carries `"state"` — the positive check alone reported that UP for the whole 2026-10-16→11-13 robinstocks outage. Exists because of the yolo **2026-08-03→08-07 post-mortem**: yolo's app alerting (promtail→Loki→Grafana rules) died WITH the cluster and paged nobody for four days; `alerting-pipeline-watch.sh` couldn't see it either (it watches kube-prometheus, not yolo's separate Loki stack or the serving path). **Reuses** the watch script's tested sustained/cooldown/recovery machine (sourced via its `AP_LIB_ONLY` seam — one state machine, one place for its bugs) and `ntfy-lib.sh`. The weekly `--selftest` proves the gate can still FAIL (missing path reads down, real API reads up, wrong body reads down, machine transitions) and pushes **only when the selftest itself fails**. Vantage, honestly: host-side covers cluster/NPM death, not the box dying — the same script installs unchanged on the dev box for that, and a hosted uptime service is the fully-external layer if ever wanted. State in `logs/.yolo-uptime-state`; `--status` / `--dry-run` as usual. Tests: `tests/test-yolo-uptime-probe.sh`. |
| `reduce-node-docker-cache.sh` | **Daily 04:30 cloud cron — the script that keeps `/var` from filling.** Caps the buildkit cache on the **node** (`--reserved-space 3GB`) *and*, since 2026-08-04, on the **host** (2GB), plus removes **orphaned named build-cache volumes**. That last part closed a real gap: it had been running daily throughout while `/var` hit 90% and the kubelet declared `DiskPressure=True` — tainting the node so Prometheus itself sat `Pending` — because everything it pruned was on the *node* and the 11 GB was on the *host*, in Jenkins build-cache volumes (`yolo-gomod`, `yolo-pipcache`, …) that nothing ever reclaimed. ⚠️ **The volume removal is an ALLOWLIST (`VOL_ALLOW`/`VOL_DENY`), never `docker volume prune` — do not "simplify" it.** On this box the *unused* volume list also contains `nginx_npm_data` (proxy-host + TLS config for every public domain), `letsencrypt` and `radcliffe_radcliffe-db-data`; a blanket prune destroys the public site config and a database. A volume is removed only if docker reports it dangling **and** the name matches a build-tool cache **and** it does not match the deny-list. `--dry-run` prints without removing. |
| `edge-hardening.sh` + `edge-hardening/` | **Edge hardening (2026-11-18) — the host/NPM-side fixes from the predictonomy/master-prod security investigation; full table + traps in `docs/architecture.md` §3 "Edge hardening".** Found by audit and **confirmed by test**: NPM trusted `X-Real-IP` from any *private* peer, and `geo $yolo_src_trusted` keyed on the rewritten address, so a container sending `X-Real-IP: 213.48.246.115` got **HTTP 200 from Vault** (now 403) — fixed by keying the trust on `$realip_remote_addr` and replacing the real-IP source at *server* level (only Cloudflare peers may supply `CF-Connecting-IP`); `X-Forwarded-For` cleared so apps see one entry (the real client); **Cloudflare origin lock** on the six CF-fronted vhosts (403 unless the peer is Cloudflare / trusted / ACME); NPM admin `:81` → `127.0.0.1`; default site → 444; `rpcbind :111` **firewalled, NOT disabled** (the `/mnt/wdcloud` DR NAS mount is **NFSv3** and needs it; a `rpcbind.socket` bind restriction does not work, rpcbind opens its own wildcard sockets); fail2ban `npm-scanner` jail at **`DOCKER-USER`**. ⚠️ **The nginx confs live in the nginx repo and are root-owned: write through `docker exec nginx-proxy-manager`, `nginx -t` before reload, revert on failure.** ⚠️ **Cloudflare ranges are GENERATED** (`--refresh-cf`, weekly cron, fail-safe, ntfy on failure/staleness>45d) — a stale list can 403 real visitors; **`$yolo_cf_vhost` is explicit** (add a new CF-fronted site, remove one that leaves CF; `--status` FAILs on a locked name that no longer resolves to Cloudflare). ⚠️ **fail2ban must never ban Cloudflare** (122 of 234 would-be bans in the pre-fix logs were CF edges): `yolo-f2b-ignore` exempts CF/ours/LAN/docker/tailnet and fails safe. `--install` (root; host layers + nginx-side ensures; `restore-scratch.sh` phase 8 runs `--install-rpcbind`/`--install-fail2ban`) · `--status` (PASS/WARN/FAIL; section of `verify-recovery.sh`; includes a live forge probe from the minikube node) · `--refresh-cf [--notify]` · `--ensure-default-444` · `--dry-run`. Tests: `tests/test-edge-hardening.sh`. |
| `agent-memory-guard.sh` + `agent-guard/docker-shim` | **Keeps runaway Claude agents from freezing the host (2026-11-18).** 18:03 that day a review subagent ran a mutation test (`MAX_LEGS = 10**9`) in an **unlimited `docker run`**; one python reached ~46 GiB (24 resident + 22 swapped), swap hit 0 free, the kernel OOM killer shot the **k8s pods** (kubelet `oom_score_adj` ~1000: mongod ×4, java) while the offender (adj 0) lived, systemd-oomd killed IntelliJ, and the box froze 12 min until a hard reset. Not hardware (no BERT/MCE). ⚠️ **`docker run` containers live in `system.slice`, OUTSIDE IntelliJ's scope, so a scope cap alone would not have stopped it** — two layers, mirroring the dev box's same-day fix: (1) user drop-ins `MemoryMax=20G`/`MemorySwapMax=4G` + `ManagedOOMPreference=avoid` on `snap.intellij-idea.intellij-idea-*.scope` (and `avoid` on gnome-shell) — no `MemoryHigh` on purpose (throttling = sustained pressure = oomd kills the whole IDE); prod's 20G is below dev's 36G because the cluster holds ~25-30G of the 61G; (2) `~/.local/bin/docker` shim (first on agents' PATH) adds `--memory=8g --memory-swap=8g` to any `docker run|create` lacking `--memory`, so a runaway dies alone (exit 137). Fail-open; exempts minikube/`--privileged`/GPU containers (capping those would cap the cluster); `AGENT_DOCKER_MEM` overrides, `AGENT_DOCKER_NO_LIMIT=1` bypasses. (3) optional root layer `sudo ./agent-memory-guard.sh --install-slice` → `/etc/systemd/system/agent-docker.slice` (`MemoryMax=12G`, no swap): the shim adds `--cgroup-parent=agent-docker.slice` when that unit file exists, so N agent containers share ONE 12G budget instead of N×8g (proven 2026-11-18: two 250M containers in a 400M slice → one OOM-killed, the other and the host unaffected). **Not covered: `docker compose` (set `mem_limit`), `docker build`, scope cap for cron-launched agents (the shim does cover their `docker run`).** Live scopes keep old limits until `--install --live` or an IDE restart. No root. `--install [--live]` (called by `restore-scratch.sh` phase 8) · `--status` (used by `verify-recovery.sh`, WARN-only) · `--uninstall` · `--dry-run`. Tests: `tests/test-agent-memory-guard.sh`. |
| `pod-egress-guard.sh` | **Keeps pods off the home LAN (tenant isolation).** An in-node `STEP0-POD-EGRESS` iptables chain, jumped from FORWARD position 1, drops NEW connections from the pod CIDR to `192.168.50.0/24`. ⚠️ In the **node**, not the host: by the host's DOCKER-USER the traffic is already masqueraded to the node IP (`172.16.238.2`), indistinguishable from the node's own; and position 1 because CNI-FORWARD accepts per-pod sources before DOCKER-USER. The rules live in the node's netns and die with the node container, so every path calls the same idempotent `--ensure`: start-scratch, restart-minikube, the `cluster-autostart.sh` self-heal, and (`sudo --install`) a boot unit. Exception for a legitimate LAN consumer (e.g. the yolo datalake's operator-mounted NAS): `LAN_ALLOW="ip[:port]"` in `.env`, then `--ensure`. `--status` (0/1/2) · `--dry-run` · `--remove-rules`. Tests: `tests/test-pod-egress-guard.sh`. |
| `tenant-isolation.sh` + `k8s/tenant-hardening/` | **Stops app namespaces running host-level workloads (privileged, hostPID/IPC/network, extra caps, hostPath).** Primary layer: ValidatingAdmissionPolicies bound by namespace **name** (no label or existing namespace needed — app namespaces are created late by Jenkins); a second policy checks Jobs/CronJobs created by the yolo `opsrunner` SA at the Job object, since the pod is created by the job-controller. Secondary: Pod Security labels (`enforce=baseline`, warn/audit `restricted`); **yolo has no enforce label** because promtail and the db-snapshot/pg-restore-verify jobs use hostPath — the VAP exempts exactly those by path + pod-name prefix. `yolo-mesh-mint` is deliberately untouched (own labels + VAPs). `--ensure`/`--status`/`--dry-run`; re-run by `trigger-app-builds.sh` after the namespaces exist. `verify-recovery.sh` proves refusal per attribute and a positive control. Tests: `tests/test-tenant-isolation.sh`. |
| `kube-system-sa-guard.sh` | **Keeps kube-system's `default` ServiceAccount powerless (SEC-KSDEFAULT, 2026-12-08).** minikube's `elevateKubeSystemPrivileges` creates ClusterRoleBinding `minikube-rbac` = **cluster-admin → kube-system:default** on cluster init, and the registry, registry-proxy and nvidia-device-plugin pods run as that SA with the token auto-mounted — none of them uses the API. `--ensure` deletes any binding whose **sole** subject is kube-system:default (a shared binding is REFUSED, exit 1, never deleted) and sets `automountServiceAccountToken=false` on the SA; fails closed (exit 2, no change) if the API is unreadable. Re-run by start-scratch/restart-minikube **after the addon enables** and by both healthy exits of `cluster-autostart.sh` (pages when it had to re-apply); `verify-recovery.sh` FAILs if not enforced. If an addon ever needs API access, give it its **own** SA + least-privilege Role — never re-bind kube-system:default. Rollback: `kubectl create clusterrolebinding minikube-rbac --clusterrole=cluster-admin --serviceaccount=kube-system:default` (and stop the guard). `--status` (0/1/2) · `--dry-run`. Tests: `tests/test-kube-system-sa-guard.sh`. |
| `host-tmp-guard.sh` | **Keeps `/tmp` from eating the host's RAM (2026-11-16).** Stock Ubuntu `/tmp` is a **tmpfs sized at 50% of RAM** — ~30Gi here, on top of the 41Gi minikube cgroup on a 61Gi box — and tmpfs pages can only be swapped, never dropped. On 2026-11-16 the desktop crawled at 27/29Gi swap: `/tmp` held 24Gi, ~21Gi of it Claude Code session scratch (`/tmp/claude-1000/<project>/<session>/scratchpad` — yolo agents' Go caches, worktrees, tarballs) plus leaked puppeteer profiles. systemd-tmpfiles' 10-day rule never fired (a Go cache's atime never ages). Three layers: (1) `--install-settings` puts `CLAUDE_CODE_TMPDIR=~/.cache/claude-tmp` in `~/.claude/settings.json` (verified: new sessions' scratch moves there; running ones keep `/tmp`); (2) the **hourly cloud-cron reaper** — ALLOWLIST only: idle build-cache dirs in any scratch root, idle `puppeteer_dev_chrome_profile-*`/`tmp.*`/… litter, and whole Claude session dirs only when the session is not live (`~/.claude/sessions/<pid>.json`), idle 2d (/tmp) or 14d (disk), held by no process, and with **no dirty git worktree** (reported, never deleted); "idle" = newest file in the tree, never the dir's own mtime; ntfys `yolo-private-cloud-resource-crunch` if `/tmp` stays >70%; (3) `sudo --install-disk-tmp` (recommended): fstab bind of `/home/host-tmp` (NVMe) onto `/tmp` — small files still sit in page cache, which is reclaimable. **Needs a reboot**, never swapped live (desktop sockets live in `/tmp`). `--install-cap` (tmpfs size cap) is the alternative; the two are mutually exclusive. Swap/stall paging is Alertmanager's (`HostSwapAlmostFull`/`HostMemoryStalling` in kube-prometheus `platform-hardware-prometheusRule.yaml`). `--status` · `--dry-run`. Tests: `tests/test-host-tmp-guard.sh`. |
| other `reduce-*.sh`, `prune-registry.sh`, `remove-old-snaps.sh` | Disk/space maintenance. `reduce-docker-minikube-space.sh` is the **emergency hammer** (`docker system prune -a`, host + node) — never schedule it; it forces a re-pull/rebuild of everything. `prune-registry.sh` prunes old yolo `bNNNN` tags from the in-cluster registry and GCs the blob store — **dry-run by default**, deletes by digest keep-set so a `latest` sharing a digest with an old build tag is never lost; run with Jenkins idle. `delete-docker-reg-images.sh` is a Registry-**v1** relic (walks `ancestry` files) — it does NOT work on the registry:3 store; don't reach for it. |
| `logrotate/npm-host-logs.conf` | **Rotates nginx-proxy-manager's per-host logs that NPM's own rule misses** (daily cloud cron, as `cloud`, no root). NPM's in-container logrotate only matches `*_access.log`/`*_error.log`, but every host conf on this box predates that naming and writes `proxy_host-<id>.log` / `redirection_host-<id>.log` — NPM renames only when a host is re-saved — so all 40 grew unrotated to **9.1 GB** (oldest line 2021-11-03; found 2026-11-13) and rode along in every weekly DR archive. Same policy NPM uses (weekly, keep 4, gzip); postrotate `docker exec nginx-proxy-manager nginx -s reopen`. `su cloud cloud` is required because `/data/logs` is 0777. A fresh state file rotates nothing on its first run — force once with `-f` (see the conf header). |
| `desktop-settings.sh` | **The declarative record of this box's GNOME desktop preferences** — the one piece of state nothing else rebuilds. Per-user dconf (`~/.config/dconf/user`) is a binary blob in no git repo and, unlike everything in `/mnt`, is **not** swept by the weekly DR archive, so a boot-disk swap returns a working cluster and a desktop that has forgotten every setting. Currently: Super+E → Files, Super+R → terminal (Ctrl+Alt+T kept alongside), Super+Shift+S → area screenshot (Print kept); night light 20:00–06:00 @ 2700K; Ubuntu Dock auto-hide. Two traps are documented inline because both present as "the setting is on and nothing happens": night light's schedule is pinned **manual** (the stock `schedule-automatic` needs a geoclue fix, and location services are off here — `night-light-last-coordinates` is still the out-of-range sentinel `(91.0, 181.0)`, so automatic would never fire); and dock auto-hide needs **two** keys, neither named what you'd guess — `dock-fixed=false` (it reads backwards: `true` = pinned open, and while it is `true` the `autohide`/`intellihide` keys are inert, which is the usual wasted hour) **plus** `intellihide=false`, because `intellihide=true` means "hide only when a window would overlap", leaving the dock permanently visible on an empty desktop. Values are declared in full (not deltas) so `--status` can report drift; `--dry-run` prints the `gsettings` calls. Deliberately **not** called by `restore-scratch.sh`: dconf writes need a live D-Bus session bus, which a headless/over-SSH restore does not have — the script refuses in that case rather than silently no-op. It is a post-install manual step, and both migration runbooks say so (GM9000 §7 sign-off, DEVBOX §6.5). Per-user only — no sudo, no `/etc`. |
| `Modelfile` | Ollama model def (`deepseek-r1:14b`, equities-research prompt). |
| `5million.xml`, `default.xml` | Legacy libvirt/KVM network defs (kvm2 era). |

## Conventions & facts to respect

- **Host storage layout (as-built 2026-08-07).** Everything I/O-heavy is on the 4TB
  GM9000 NVMe; the 1TB WD10EZEX (`sda`) is backup staging only.

  | Mount | Device | Label | Holds |
  |---|---|---|---|
  | `/` · `/var` · `/home` · `/var/lib/docker` | nvme p2/p3/p4/p5 | — · `ubuntu-var` · `ubuntu-home` · `docker-data` | OS, logs, home, docker graph |
  | `/mnt/minikube-mnt` | nvme **p6** | `minikube-data` | the shared cluster volume — every app DB, Jenkins, Vault, Grafana |
  | `/mnt/kachra` | nvme **p7** | `Kachra` | registry blobs (bind-mounted into `minikube-mnt/container-registry-images`) |
  | `/mnt/minikube-backups` | **sda1** | `minikube-backups` | weekly `private-cloud-*.tgz` staging + salvage dirs |
  | `/mnt/wdcloud` | NFS 192.168.50.169 | — | off-site archive mirror |

  Two things that bite if forgotten: the shared volume is **`/mnt/minikube-mnt`**, no
  longer nested under `/mnt/minikube-backups/` (the in-node path is still `/mnt`, so no
  manifest changed); and `sda1` is a *staging tier*, needing ~2× the largest archive free
  (~85 G) because `backup-minikube-mnt.sh` writes there before copying to the NAS.
  Details and the 31× fsync measurement: `docs/GM9000-MIGRATION.md` §1.2/§8.

- **Every PVC that holds data MUST declare `storageClassName: manual` and bind an explicit
  hostPath PV.** Omitting it falls through to minikube's default `standard` class, a dynamic
  provisioner writing to `/tmp/hostpath-provisioner` INSIDE the minikube container — a path
  that is **not** under `/mnt/minikube-mnt`, so `minikube delete` destroys it and the weekly
  DR archive never contained it. This is silent: the app redeploys, migrations recreate the
  schema, everything looks healthy, and you find out only when you try to restore. Found
  2026-08-07 on bestrentaladmin's postgres (the only DB on the box with no backup, while all
  four siblings were durable) and open-webui's 890 MB of chat history. Copy the pattern from
  `dyingpaleblue-postgres-pv`: `storageClassName: manual`, `persistentVolumeReclaimPolicy:
  Retain`, `hostPath: /mnt/<name>` (in-node `/mnt` = host `/mnt/minikube-mnt`), and pin the
  PVC with `volumeName`. `verify-recovery.sh` FAILs on any new offender; genuinely
  disposable config volumes go in its `PVC_EPHEMERAL_OK` list.

- **Prometheus' TSDB is durable too (2026-11-13)** — kube-prometheus `manifests/prometheus-dataVolume.yaml`
  (PV `/mnt/prometheus-data`, retention `30d` **or** `20GB`). That file also creates the
  **`manual` StorageClass object**, which did not exist before: plain PVC binding never
  needed it, but prometheus-operator validates the class and refuses to reconcile without
  it. It is no-provisioner / non-default / Immediate, so it is inert for every other claim
  — don't delete it as "unused". `start-scratch.sh` chowns `/mnt/prometheus-data` to
  `1000:2000` through the node on every bootstrap (fsGroup does not apply to hostPath).

- **Never copy a running database.** Every restore/migration must scale the workload to 0
  first. MongoDB is the unforgiving case — WiredTiger writes are not atomic across files, so
  a live copy restores faithfully and then fails its own checksums
  (`WiredTiger.wt: potential hardware corruption`); Postgres and MySQL survive only because
  they replay a WAL/binlog. This is why `backup-minikube-mnt.sh`'s raw datastore dirs are
  **not** a valid Mongo restore source and the `db-snapshot` CronJob's logical dumps in
  `minikube-mnt/yolo-db-snapshots/` are. Recovery procedure: `docs/RESTART-RECOVERY.md`.

- **The DB snapshot tree lives INSIDE the mount a restore overwrites — and on the SAME disk as
  the live stores.** `minikube-mnt/yolo-db-snapshots/` (the `db-snapshot` CronJob's logical
  dumps — the only valid Mongo restore source) is on `/mnt/minikube-mnt` = `nvme0n1p6`, the
  same partition as every live datastore, so a disk failure takes the data and its snapshots
  together. The weekly `private-cloud-*.tgz` on the WD NAS is the only copy that survives that,
  which is why the root cron scheduling it is not an ordinary line. The snapshot tree is also
  *in* that archive, so a restore replays it as of backup day: on 2026-08-07 the
  rebuild-and-restore left all five stores at their 08-03 state with the 08-04/05/06 dumps
  gone. `restore-scratch.sh` phase 4 now **side-copies any existing snapshot tree** to
  `/mnt/minikube-backups/pre-restore-db-snapshots-<stamp>` (the other disk) before merging the
  archive over the mount, and never auto-deletes it. Don't rely on `cp -a` merging: it happens
  to preserve newer differently-named dumps today, but it doesn't stop a same-named overwrite
  and it doesn't survive an operator who clears the mount first.

- **Datastore directories are owned by their container's UID, not by `cloud`** —
  vault `100`, loki `10001`, postgres `70`/`999`, mysql/mongo `999`. They cannot be
  normalised to one owner: PostgreSQL refuses to start unless pgdata is `0700`/`0750`,
  which grants access to the owner alone. Restores MUST use `tar --numeric-owner`, or the
  user *names* get resolved against the new box's `/etc/passwd` and the data lands on the
  wrong UID (see `docs/UBUNTU-UPGRADE.md` §0a #8). `verify-recovery.sh` §5 guards both.

- **Vault storage is a pre-created durable PV — never let it go dynamic again.**
  `k8s/vault-backup/vault-data-pv.yaml` (Retain, hostPath `/mnt/vault-data` =
  host `/mnt/minikube-mnt/vault-data`) MUST be applied before
  `start-vault.sh` (start-scratch does this) so the `data-vault-0` PVC binds it.
  The pre-2026-07-20 dynamic `/tmp` PV silently destroyed all runtime-written KV
  (follower broker secrets, admin platform keys) on a minikube rebuild. Daily
  snapshot CronJob `vault/vault-data-backup` → `minikube-mnt/vault-backups/`
  (swept by the weekly DR tar + WD off-site).
  **Proven under the real failure condition (verified 2026-08-04):** the minikube
  container was rebuilt on 2026-07-29 — exactly what wiped Vault on 07-14 — and the
  KV survived intact. Snapshots run unbroken Jul 22 → Aug 4 with no size dip across
  the rebuild (21.4 → 23.2 → 25.3 MB), 14 kept, prune working, and `kv/` still holds
  every app path including the runtime-written `age-keys/`. The rollback PV
  `pvc-cca2a54b-…` is **gone** — it lived in the VM's `/tmp` and went with the old
  cluster's etcd on that rebuild. Nothing left to clean up; don't go looking for it.
- **The admin vhosts are locked to a source allowlist, and you widen it by joining the
  tailnet — never by adding an IP.** `nginx/data/nginx/custom/http_top.conf` (SEC-EDGE-ALLOWLIST,
  2026-08-15) restricts jenkins/grafana/vault/registry/prometheus/ai/kube-api/NPM-admin to a
  trusted source set, because nginx routes on the **Host header, not DNS** — a vhost absent
  from public DNS is still reachable by anyone who sends its name, and the audit that
  prompted this found Vault disclosing its unsealed state and `/v2/_catalog` listing every
  tenant's images to the internet. To reach these from elsewhere, enrol the device in the
  tailnet (`tailscale-access.sh`); do **not** add its address. Three traps:
  (0) since 2026-11-18 the geo keys on **`$realip_remote_addr` (the TCP peer), never a header** — it used to key on the `X-Real-IP`-rewritable `$remote_addr`, so any private peer (e.g. a container) could forge a trusted source; see `edge-hardening.sh`; (a) `213.48.246.115/32` in that geo block is **not** just "our public IP for convenience" —
  every in-cluster image pull hairpins in as that address, so deleting it is a cluster-wide
  `ImagePullBackOff`; (b) because subnet-route traffic is **SNATed**, a tailnet device also
  arrives as that address, so the per-device `100.x/32` entries grant nothing — **revoke in
  the Tailscale console, not by editing that file**; (c) test the deny branch only from a
  genuinely untrusted vantage (`docker run --network bridge …`), since loopback and the LAN
  are trusted and a `curl` from this host proves nothing. Full detail + the rejected
  alternatives (Cloudflare Access, split DNS, `tailscale serve`, exit node):
  nginx repo `docs/edge-exposure.md`.
- **`start-scratch.sh` pins the Kubernetes version AND the container runtime — keep both
  (2026-11-13).** Upgrading minikube must never silently move the cluster: minikube 1.39
  changed its default Kubernetes (to v1.37.0) and its runtime (to **containerd**,
  minikube#23562 — `--gpus all` then exits 14 before creating anything, and everything here
  assumes dockerd/cri-dockerd, hence `--container-runtime=docker`). The cluster runs
  **v1.37.0** since 2026-11-13 (kube-prometheus 0.19 supports 1.35–1.37). `K8S_VERSION` and
  `restore-scratch.sh`'s `K8S_APT_MINOR` (host kubectl, ±1 minor skew) move together.
  ⚠️ **A Kubernetes version change is a COLD REBUILD, never an in-place `minikube start
  --kubernetes-version=<newer>`.** The 2026-11-13 1.36.4→1.37.0 attempt printed "Unable to
  restart control-plane node(s), will reset cluster" and ran kubeadm reset: etcd wiped, every
  namespace gone (hostPath data survived; start-scratch rebuilt it in ~35 min). Plan it as
  one: fresh logical dumps, pause the cloud cron, then `start-scratch.sh`. (The `inspect
  gateway ... no entry for key "Gateway"` error minikube prints alongside is harmless — a
  plain warm start logs it too and completes without a reset.)
- **Single host, single node.** No multi-node K8s. "private cloud" = Docker + one
  Minikube + Nginx, all co-located on `172.16.238.x`.
- **Fixed IPs:** Minikube node `172.16.238.2` (API/NodePorts/registry:5000),
  nginx-proxy-manager `172.16.238.10`, gateway `172.16.238.1`, network `5million`.
- **⚠️ Apps reference the registry by its PUBLIC name, and that is deliberate — do not
  "optimise" it to `172.16.238.2:5000`.** Both addresses reach the same blob store, and the
  internal one is **60x faster** (measured 2026-08-18: ~900 MB/s vs ~15 MB/s on the same
  layer, because the public name resolves to this host's public IP and hairpins out through
  the 1GbE NIC to the router and back). It is still the wrong default, for two reasons.
  (a) **`172.16.238.2` only works while Jenkins, the registry and every workload that pulls
  share this ONE minikube cluster on this ONE host.** The instant Jenkins or the registry
  moves to a different cluster, that address means nothing from the other side and every
  internal-IP shortcut breaks — the fallback is `container-registry.traderyolo.com`
  everywhere, which is the only address that survives the split. (b) the hairpin is
  **load-bearing**: pulls arrive at nginx as `213.48.246.115`, which is what passes
  SEC-EDGE-ALLOWLIST — nginx answers **403** to a docker-bridge source, and the allowlist
  must not be widened to `172.16.0.0/16` to work around it. Also note the kubelet pulls via
  **cri-dockerd → dockerd, not containerd**, so a containerd `certs.d` mirror does nothing
  for pod pulls no matter how well it benchmarks with `ctr` (tried and reverted 2026-08-18).
  And measure first: on a redeploy the layers are already cached, so the pull is **150 ms**
  of a ~25s rollout — the 60x only bites on a cold store (fresh bootstrap / DR restore).
  Full detail, numbers and the rejected alternatives: `docs/architecture.md` §"Image
  Registry" → "The internal address is a SINGLE-CLUSTER optimisation".
- **Two `Ideaprojects` dirs differing only by case** —
  `/home/cloud/Ideaprojects` (lowercase, most things) and
  `/home/cloud/IdeaProjects` (capital P, the populated `splunk-hsbc-demo`).
  `start-scratch.sh` depends on both. **Always preserve the exact casing** already in
  the script; do not "normalize" a path without confirming which directory it resolves to.
- **NodePort ↔ domain mapping** is owned by Nginx Proxy Manager (`~/Ideaprojects/nginx`),
  not by this repo. If you change a service's NodePort, the NPM proxy host must change too.
- **Resource metrics (`kubectl top` / HPAs) come from the `metrics-server` addon**, NOT
  prometheus-adapter. The adapter can't serve pod metrics on this node — the kubelet's
  cAdvisor series lack `pod`/`namespace`/`container` labels, so `top pod` returns empty.
  `start-scratch.sh` and `restart-minikube.sh` both `minikube addons enable metrics-server`,
  and it owns `v1beta1.metrics.k8s.io`. Do **not** re-add kube-prometheus's
  `manifests/prometheusAdapter-apiService.yaml` (removed there) — applying it re-claims that
  API for the adapter and silently re-breaks `top`. Full rationale: `docs/architecture.md` →
  "Resource metrics — metrics-server". Verify with `kubectl get apiservice v1beta1.metrics.k8s.io`
  (owner should be `kube-system/metrics-server`).
- **`custom.metrics.k8s.io` is a DIFFERENT APIService and IS served by prometheus-adapter.**
  Registered by kube-prometheus's `manifests/prometheusAdapter-apiServiceCustomMetrics.yaml`
  (added 2026-08-04) and fed by the `rules:` block in `manifests/prometheusAdapter-configMap.yaml`.
  Adding it does **not** re-open the June `kubectl top` regression — that was
  `metrics.k8s.io`; these are separate singleton objects and both are expected to exist.
  Scope is an explicit prefix allowlist (`^(yolo)_`), not the upstream catch-all, so the
  adapter isn't re-planning every series once a minute on a box that also runs the apps;
  onboarding an app means extending that group in all three `seriesQuery` regexes. The
  built-in `system:controller:horizontal-pod-autoscaler` ClusterRole already grants the HPA
  controller access — do not add a redundant binding (`kubectl auth can-i` misleadingly says
  "no" because it can't resolve these subresources in discovery; a `SubjectAccessReview`
  says `allowed: true`). Full reference: kube-prometheus `manifests/CUSTOM-METRICS.md`.
- **An app namespace must ship its own `prometheus-k8s` Role + RoleBinding, and it MUST grant
  `discovery.k8s.io/endpointslices`.** The Prometheus CR selects ServiceMonitors across all
  namespaces, but kube-prometheus grants that Role only in `default`, `kube-system` and
  `monitoring`. Without it the ServiceMonitor is accepted, shows up in the operator's config,
  and **never produces a target — with no error anywhere**.
  ⚠️ **Since the 2026-08-04 upgrade to kube-prometheus 0.18 / prometheus-operator 0.92 (now 0.19 / 0.94 since 2026-11-13, unchanged in this respect),
  service discovery uses `EndpointSlice`, not the deprecated core `Endpoints`.** A Role that
  still lists only `services/endpoints/pods` silently yields ZERO targets — this is exactly
  what happened to `yolo` during the upgrade. The only evidence is in the `prometheus-k8s`
  pod's own log (`failed to list *v1.EndpointSlice: ... forbidden`), not the operator's.
  Verify per namespace with:
  `kubectl auth can-i list endpointslices.discovery.k8s.io --as=system:serviceaccount:monitoring:prometheus-k8s -n <ns>`
  ServiceMonitors, dashboards, alert rules and HPAs belong to the app repos; the adapter,
  APIServices, datasources and Grafana mounts belong to kube-prometheus (see that repo's
  `manifests/YOLO-OWNERSHIP.md`). Never ship a competing copy from an app repo.
- **Secrets are owned by the vault repo, not STEP0.** STEP0 just calls `start-vault.sh`
  in the right order. Apps authenticate to Vault via Kubernetes ServiceAccount auth.
  Seeding is mid-transition: legacy `*-env-variables.sh` on `/mnt` → declarative
  `apps/<app>/*.env` + SOPS-encrypted secrets reconciled by `vault-sync.sh`. `start-vault.sh`
  also provisions per-app Jenkins AppRoles (`jenkins-<app>`) for the sync pipeline. The
  Vault root token + unseal key now live at `~/.vault/cluster-keys.json` (outside any repo).
  See the vault repo's `docs/architecture.md` / `docs/plan.md` for detail.
- `set -e` is on in the main scripts — a single failing command aborts the whole run.
  Be deliberate about ordering and idempotency when editing.
- **A change only survives a rebuild if it is on one of three paths.** Both bootstrap
  scenarios reduce to the same question — *is this file reachable?* — and the answer is one
  of: (a) it lives in `kube-prometheus/manifests/`, which `start-scratch.sh` applies
  wholesale; (b) a STEP0 script that `start-scratch.sh` invokes creates it; or (c) it is in
  an app repo **and that repo's Jenkinsfile explicitly applies it**, on the branch
  `restore-lib.sh` clones. `restore-scratch.sh` calls `start-scratch.sh`, so (a) and (b)
  are inherited by the bare-metal path for free — (c) is the one that silently fails.
  Committing a manifest to an app repo does **not** deploy it: the ollama Jenkinsfile
  applies an explicit file list, so three files added on 2026-08-04 were live on the
  cluster but would have vanished on the next rebuild. When adding a manifest to an app
  repo, add it to that repo's Jenkinsfile **in every deploy branch** (ollama has two: one
  for namespace-exists, one for namespace-absent — the latter is the one a from-scratch
  bootstrap takes).
- **Infrastructure alerting is ALERTMANAGER's job, not Grafana's, and not a bash script's.**
  kube-prometheus ships ~138 alerting rules as `PrometheusRule` CRs. Until 2026-08-04 they
  all fired into a void: Alertmanager's `Default`/`Watchdog`/`Critical`/`null` receivers were
  bare names with no configuration, so six live alerts (two `critical`) had never reached
  anyone. `manifests/alertmanager-secret.yaml` now wires `Default` and `Critical` to ntfy
  (`yolo-private-cloud-platform`). Adding a platform alert = adding a rule to a
  `PrometheusRule` in `manifests/`, **not** a new cron script and **not** a Grafana alert.
  - `manifests/platform-hardware-prometheusRule.yaml` holds the only rules upstream cannot
    provide — CPU package temp, GPU temp/memory. Everything else (node CPU/mem/disk, PVs,
    crashloops, `TargetDown`) is already upstream; a duplicate means two pages per event.
  - **CPU package temp is `node_thermal_zone_temp{type="x86_pkg_temp"}`.** ⚠️ **Changed
    2026-08-09: `node_hwmon_temp_celsius` now DOES exist.** Until then node-exporter ran
    with upstream's `--no-collector.hwmon` and this file warned that any rule using hwmon
    would never fire. The collector is now deliberately enabled in
    kube-prometheus `manifests/nodeExporter-daemonset.yaml`, because hwmon is the **only**
    source of NVMe drive temperature — and the 4TB GM9000 in slot M.2_1 holds every app
    database, Jenkins, Vault and Grafana. It also adds per-core `coretemp`. The drive
    figure is `node_hwmon_temp_celsius{chip="nvme_nvme0"}` selected to the `Composite`
    sensor via `node_hwmon_sensor_label` (`Sensor 1` is the controller, ~9 °C hotter).
    Costs ~26 series on this box — it is scoped by the hardware present, not by workload,
    so it is nothing like the per-mountpoint filesystem explosion below.
  - **`KubeSchedulerDown` / `KubeControllerManagerDown` are routed to `null` on purpose.**
    Both components are healthy; minikube binds them to `127.0.0.1` so they have no Service,
    and the rules are `absent(up{...})`, which therefore fires forever. Deleting the
    ServiceMonitors makes it *worse*. Undo that route only if you make them scrapable.
  - Grafana's own alerting is a **separate, independent** system owned by the yolo app repo
    (`grafana-alerting-yolo` ConfigMap → topic `yolo-grafana`). Do not merge the two; the
    `handleGrafanaManagedAlerts: false` flag on the Alertmanager datasource is what keeps
    them apart.
  - **node-exporter's `--collector.filesystem.mount-points-exclude` is tuned — don't revert
    it to upstream.** Alert rules fire per *series*, and node-exporter emits one per
    *mountpoint*, so a single full disk pages once per bind-mount of it. Untuned, this box
    reported **52 filesystem series for 4 real disks** (`/dev/sda5` alone had 35 — every
    NVIDIA driver file bind-mounted by the container runtime), and one real `/var` alert
    arrived 7 times. Now 52 → 7, one per device. Note `/dev/sda5` is represented by
    `/usr/lib/modules`, so **an alert naming `/usr/lib/modules` means the HOST ROOT is
    filling**; that mount was chosen because it is the only sda5 path with no driver
    version in its name (the `libnvidia-*.so` paths embed `580.173.02` and would stop
    matching on the next driver upgrade, silently resurrecting the duplicates).
- **Every unattended job pushes to ntfy through `ntfy-lib.sh` — never a hand-rolled `curl`.**
  A dead alert channel is indistinguishable from a healthy system, so the registry + gate
  exist to make a half-wired channel a build failure instead of a surprise. Adding an alert?
  Add the topic to `NTFY_TOPICS` in `ntfy-lib.sh`, source the lib in the publisher, add the
  publisher to `PUBLISHERS` in `ntfy-topic-check.sh`, and run that gate. Bodies carry no
  secrets (public topics). `docs/architecture.md` §7a is the source of truth.
- **Backup retention is a standard convention.** *Every* backup cron job must follow the
  same rule: keep all backups for the current + previous month, and for any older month
  keep only that month's most recent backup (delete the rest). Name archives
  `<name>-MM-DD-YY.<ext>` and prune at the end of the run. `backup-minikube-mnt.sh` is the
  canonical implementation; see `docs/architecture.md` §7 ("Backup retention convention") for
  the reusable snippet to copy into any new backup script.
  - **Off-site mirror (WD Cloud, NFS):** `backup-minikube-mnt.sh` also copies each archive to
    the WD Cloud NAS (`192.168.50.169`, mounted `/mnt/wdcloud`) and applies the **same** month
    rule to that share — with **no age floor** (our own disk, so deletes are free). The 90-day
    floor only ever mattered for GCS Coldline's minimum-storage duration and is gone; if a
    future off-site target is cloud storage with the same constraint, restore that floor.
    Details: `docs/architecture.md` §7 ("Off-site copy — WD Cloud").
  - **Separate nightly WD NAS job (not cluster-related):** this host also runs the
    8TB→16TB WD My Cloud rsync backup nightly at 02:00 via `/etc/cron.d/wd-backup`
    (script + README in `/home/cloud/wd-backup/`; moved from the dev box 2026-07-12
    because prod is always on). It is an **additive mirror** — no dated archives — so
    the retention convention above does not apply. Its two NAS (`.68` → `.251`) are
    **not** the DR NAS (`.169`). Its toolkit — including the non-git `.smb-cred-*`
    files — is now captured in the weekly DR archive and re-armed on a bare-metal
    rebuild by `restore-scratch.sh` phase 8 (`install-on-prod.sh`, with a direct
    `install-cron` fallback if the NAS is momentarily dark). See `docs/architecture.md`
    §7 ("Tenant job — WD My Cloud"). It pushes nightly to ntfy `yolo-wd-cloud-backup`
    (bytes copied this run, used/free on the 16TB) via STEP0's `ntfy-lib.sh`, sourced
    defensively — a box without STEP0 cloned still backs up, just silently.

## Working norms

- **Confirm before running anything that mutates the live cluster** (`minikube`,
  `kubectl apply`, `docker push`, Jenkins build triggers, `vault operator`). These
  scripts act on real running infrastructure and public websites.
- These scripts are **not idempotent end-to-end.** `vault operator init`, `minikube
  start`, and the fixed `sleep` waits will behave differently on a warm vs cold
  machine. Prefer `restart-minikube.sh` for an already-running host.
- Prefer **`kubectl wait` / `kubectl rollout status`** over fixed `sleep` when adding
  new steps.
- **Never commit secrets.** This repo still contains live tokens/passwords inline
  (Jenkins API token, Vault userpass password, Splunk HEC token) — see `docs/plan.md` P0 #1 to
  move + rotate them. (The vault repo already relocated `cluster-keys.json` to
  `~/.vault/`, outside any repo.) Do not add more; move such lines to env/Vault.
- This is a personal/home setup with no CI on the repo itself. Keep changes small,
  readable, and match the existing bash style (heavy inline `#` comments, alternative
  commands left commented for reference).

## Quick orientation commands

```bash
minikube status                 # is the cluster up?
kubectl get ns                  # monitoring, vault, jenkins, qcguy, yolo, ...
kubectl get po -A               # all workloads
kubectl top po -A               # resource usage (served by metrics-server addon)
docker ps                       # nginx-proxy-manager + minikube container
docker network inspect 5million # fixed-IP layout
```
