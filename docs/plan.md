# plan.md — Improvements for `start-scratch.sh` & the Private-Cloud Bootstrap

Concrete, prioritized improvements found while documenting the stack
(see `architecture.md`). Grouped by severity. Each item notes **why** it matters and
**what** to change.

> ⚠️ **OPEN (2026-06-16): minikube is Stopped — platform down.** Restart it here, then
> re-push the registry, then finish the yolo reconcile Vault-durability task. Full pickup
> steps: [`HANDOFF-2026-06-16-cluster-down.md`](HANDOFF-2026-06-16-cluster-down.md).
> Permanent registry fix that prevents the recurring wipe = **R8** below.

---

## P0 — Security (do these first)

### 1. Live secrets are hard-coded in the script and committed to git
`start-scratch.sh` / `restart-minikube.sh` contain in cleartext:
- Jenkins basic-auth + API token: `private-cloud:REVOKED-2026-06-30@jenkins.traderyolo.com`
- Splunk HEC token: `25577715-5282-4f8b-ab9c-c8aa95a75bea`
- Vault userpass password `r00tT0k£n` (in `vault/start-vault.sh`)

Re **`cluster-keys.json`:** the vault repo's Phase 1 (2026-06) already moved it OUT of the
repo to **`~/.vault/cluster-keys.json`** (0600); `start-vault.sh` writes there via
`$VAULT_KEYS_FILE`, so it is no longer in any repo dir. The vault repo also tightened
per-app policies to least privilege and provisions scoped Jenkins AppRoles instead of
handing out root — see vault `plan.md`. **Still outstanding here in STEP0:** the Jenkins
basic-auth/API token, the Splunk HEC token, and the Vault userpass password (line 15).

> **Partial progress 2026-06-30 (Jenkins token).** The token was **externalized** out of the
> hot path: `trigger-app-builds.sh` and `start-scratch.sh`'s vault→Jenkins credential sync now
> read it from the gitignored `STEP0/.env` (`JENKINS_CRED`), which `backup-minikube-mnt.sh`
> captures and `restore-scratch.sh` restores. **But the token value is NOT yet rotated**, and it
> still sits in cleartext at: `restart-minikube.sh:123` (a **live, uncommented** warm-restart curl),
> commented examples (`start-scratch.sh:153`, `restart-minikube.sh:124`), the restore plan doc
> (`docs/superpowers/plans/2026-06-30-restore-scratch.md`, 6×, reproduced as before/after reference),
> and **git history**. Externalization alone does not undo any of those — **rotation is the fix.**

**Fix — rotate the Jenkins token. ✅ DONE 2026-06-30.** The old token (user `private-cloud`, name
`build`, uuid `0a2b57cb…`, value `117c6b…`) was **revoked** — it now returns **HTTP 401**. The
replacement (name `step0-rotated-2026-06-30`, uuid `e44eced5…`) lives **only** in the gitignored
`STEP0/.env`. Rotation was done via the Jenkins REST API (generate → verify new → update `.env` →
verify → revoke old → verify old dead). Because the old value no longer authenticates, **every
cleartext copy of it (git history included) is now inert.**
1. ✅ Generated a new API token and revoked `build` (verified: old → 401, new → authenticated).
2. ✅ `STEP0/.env` updated to the new `JENKINS_CRED` (gitignored; both scripts source it; verified
   end-to-end via `whoAmI` through the exact `.env` read path).
3. ✅ Externalized the last live inline use (`restart-minikube.sh:123`, commit 4d05f12).
4. ⏳ *Optional* cosmetic cleanup of the now-INERT cleartext copies (harmless — they can't auth):
   the commented `delete_mem_leak_java` line `start-scratch.sh:153`, the literal tokens in
   `docs/superpowers/plans/2026-06-30-restore-scratch.md` (6×, before/after reference), and `plan.md:18`.
5. ✅ History rewrite **not needed** — a revoked token can't authenticate, so leaving it in history is harmless.

> **Note:** the off-site backup's captured `.env` still holds the old (now-dead) token until the next
> weekly backup runs; a restore from an older archive would need `JENKINS_CRED` re-set to the current
> value. The `?token=<job>` per-job *build-trigger* tokens are unrelated and were not changed.

**Fix — Splunk HEC token + Vault userpass password (same pattern):**
- Move them to the untracked `STEP0/.env` (or a dedicated `secrets.env`) and `source`/grep them in.
- **Rotate both** — consider them compromised.
- Add `.gitignore` rules for `secrets.env` and any `*-env-variables.sh` that land here (`.env` is
  already ignored).
- Going-forward, app secrets flow through the vault repo's declarative manifests +
  `vault-sync.sh` + the `vault-secrets-sync` Jenkins pipeline (AppRole auth), not the
  inline `*-env-variables.sh` seeding.

### 2. Vault uses 1 key share / threshold 1
Single unseal key = single point of compromise and no recovery quorum. For a personal
cloud this is a deliberate tradeoff, but at minimum keep the key offline (see #1). Consider
auto-unseal (transit/cloud KMS) so the key never sits in a file on the host.

### Cross-tenant isolation backlog (2026-12-02) — SEC-ISO-01 … SEC-ISO-09
Nine items (2 critical, 4 high, 3 medium) from an in-cluster isolation audit. **Details are
deliberately NOT in this file** — this repo is public and the write-up maps live attack
paths. They live in the gitignored `docs/private/security-backlog.md` on the prod host.
Move each item's summary here only once it is fixed and deployed.

---

## P1 — Reliability & idempotency

- **Vault storage durability — DONE 2026-07-20:** migrated Vault's file backend
  off the dynamic `/tmp` hostPath (reclaim Delete) onto the pre-created
  `vault-data-pv` (Retain, hostPath `/mnt/vault-data` on the shared mount —
  k8s/vault-backup/vault-data-pv.yaml, applied before start-vault.sh so fresh
  installs bind durably from day one). Live-verified: unseal with existing key,
  app-level KV write/read/clear. Old Retained PV
  `pvc-cca2a54b-59d7-432d-98d4-1833678a5c32` (`/tmp/hostpath-provisioner/vault/
  data-vault-0`) kept as rollback — delete after a week of clean operation.
  The daily `vault-data-backup` CronJob remains the consistent-copy layer.

### 3. Replace fixed `sleep` waits with readiness checks
The script blocks on `sleep 1m` (yolo) and `sleep 3m` (splunk x2) — ~7 minutes of guessing.
If a pod is slow, the next step still fires; if it's fast, time is wasted. With `set -e`,
a not-yet-ready dependency causes a hard abort.

**Fix:** use real gates, e.g.
```bash
kubectl rollout status deploy/vault -n vault --timeout=180s
kubectl wait --for=condition=Ready pod -l app=qcguy -n qcguy --timeout=180s
```
before triggering dependent Jenkins builds / Splunk setup.

### 4. `kubectl version` is the wrong "is the cluster up?" probe
Both scripts gate `minikube start` on `if kubectl version`. `kubectl version` can succeed
against a stale kubeconfig or hang when the API is down. Use the purpose-built probe:
```bash
if minikube status --format '{{.Host}}' | grep -q Running; then ...
```

### 5. `vault operator init` is not re-run safe — ✅ RESOLVED (vault repo, 2026-06)
`vault/start-vault.sh` now guards init/unseal on `vault status` (initialized/sealed) and
the auth/secrets enables on `auth|secrets list`, so it is fully re-run safe. (It was worse
than "errors out": the unconditional `init -format=json > $KEYS_FILE` truncated the keys
file, wiping the root token + unseal key.) Verified end-to-end on a warm cluster: keys
file byte-identical before/after, secrets/policies/roles/AppRoles preserved.
`restart-vault.sh` was also de-drifted to just tear down + delegate to `start-vault.sh`,
so there is now one bootstrap path, not two divergent ones (closes #9's vault portion).

### 6. Network subnet is inconsistent between the two scripts
- `start-scratch.sh`: `--subnet=172.16.0.0/16` ✅ (matches gateway `172.16.238.1`)
- `restart-minikube.sh`: `--subnet=172.16.238.0/16` ❌ (malformed — host bits set on a /16)

If the network ever gets (re)created by `restart-minikube.sh`, addressing may differ from
the fixed `172.16.238.2/.10` the rest of the system assumes. Make both use
`--subnet=172.16.0.0/16`.

### 6a. Adopt `trusted_host_interfaces` on `5million` (retire the manual raw/PREROUTING rule)
Docker ≥28 ("direct routing" protection; this box runs **29.7.2**) installs
`ip daddr <container-ip> iifname != "br-<id>" drop` in **`raw`/PREROUTING** for every container
IP on a user-defined bridge, so container IPs are unreachable from off-host by default. That
chain runs at priority −300 — before conntrack and long before `FORWARD` — so the `DOCKER-USER`
ACCEPTs that dev-box access has always relied on are bypassed entirely. This broke dev→prod
`kubectl`/IntelliJ and was diagnosed 2026-08-07; see `architecture.md` §3 for the full symptom,
which looks nothing like a firewall problem.

Current mitigation: `enable-devbox-kube-access.sh` inserts a matching `raw`/PREROUTING ACCEPT
for the one dev→API flow, re-applied at boot by `devbox-kube-access.service`. That works, but it
fights Docker's own table on every restart.

The supported fix is to create the network with Docker's escape hatch:
```
docker network create ... -o com.docker.network.bridge.trusted_host_interfaces=<10GbE iface>
```
**Cannot be set on a live network** — it needs `5million` recreated, which tears down minikube
and nginx-proxy-manager with it, so this lands on the next cold bootstrap, not as a hot change.
Verify the exact option name/format against the Docker 29 docs before committing it to
`start-scratch.sh` (derive the iface from the route, don't hardcode — see §6b below on names).
Keep the raw rule until this is proven, then drop it from the script.

### 6b. Interface names are not stable identifiers
`enp4s0`→`enp5s0` and `enp6s0`→`enp7s0` on 2026-08-07: installing the GM9000 NVMe pushed every
PCI bus number up by one and the kernel renames interfaces after the bus. Nothing broke, because
no code hardcodes a name — the firewall matches dest IP/port and the watchdog derives the iface
from the `/30`. Preserve that property in anything new; treat `enpXsY` in docs as a label only.

### 7. Path-casing fragility (two `Ideaprojects` directories)
`start-scratch.sh` mixes `$HOME/Ideaprojects/...` (lowercase) and
`$HOME/IdeaProjects/splunk-hsbc-demo/...` (capital P). It only works because **both**
directories exist on the host. This is a latent foot-gun: a single backup/restore or a
new machine will collapse them and silently break Splunk (or worse, deploy stale code).

**Fix:** pick one canonical root, define `PROJECTS="$HOME/Ideaprojects"` once at the top,
use `"$PROJECTS/..."` everywhere, and `mv` / symlink the splunk dir into it.

### 8. No `set -u` / `set -o pipefail`, no error trap
Only `set -e` is on. An unset var (`$HOME` mis-expansion, missing `PROJECTS`) expands to
empty and silently `cd /` or builds wrong paths. Add:
```bash
set -euo pipefail
trap 'echo "FAILED at line $LINENO: $BASH_COMMAND" >&2' ERR
```

### 19. yolo `shadow` "has no backup" — ❌ NOT A REAL ISSUE, ✅ RESOLVED 2026-08-08

**Do not re-open this. `shadow` is healthy, backed up daily, and must NOT be deleted.**
Recorded here only because it was filed as the top item in this file earlier the same day
and someone following that note would go looking for a missing backup that does not exist.

What the FAIL actually was: a bug in `verify-recovery.sh`, twice over.

1. Its dump allowlist was `*.archive.gz|*.dump|*.sql` — no `*.tar.gz`. But **`shadow` is not
   a database at all.** It is the AI-expert decision corpus: a directory of `.json`/`.jsonl`
   files with no mongod in front of it, so a tarball is its correct and only dump format.
   There is no `mongodump` to take. Same class of bug as the postgres one the code comments
   already record — an extension allowlist silently indicts every format not on it.
2. After fixing that it still FAILed, as "an empty dump restores nothing", because the check
   took the newest FILE rather than the newest RUN. `db-snapshot-shadow` writes the 476K
   `shadow-ai.tar.gz` and then, **4 milliseconds later**, a 110-byte `hotpath-shadow.tar.gz`
   (an empty source dir, faithfully archived). Newest-file lands on the empty one. Sorting
   mtime-then-size does not help — the mtimes genuinely differ, so size never breaks the tie.

Evidence `shadow` is live, gathered before anything was touched: `db-snapshot-shadow`
CronJob exists, `suspend=false`, schedule `50 2 * * *`, last ran 2026-08-08T02:50:00Z; the
snapshot holds a valid 7-file archive (`aix2_signals.jsonl` 379 lines, `signals.jsonl` 1316,
`published.jsonl` 178) with a `MANIFEST.txt` documenting its own restore command; and the
source tree `/mnt/minikube-mnt/yolo-shadow-ai` was written that morning at 02:55.

Both bugs are fixed in `verify-recovery.sh` (judge the newest *run*, take its *largest*
artefact). The box now reports **63 PASS / 2 WARN / 0 FAIL** under sudo.

Still genuinely open, and the only backup gap left: the `db-snapshot-audit` WARN —
that CronJob has never run (schedule `20 3 * * *`), so the `audit` database has no logical
backup until it first fires. Expected on a young cluster; re-check after the next run.

### 20. Kubelet renamed every pod log's symlink every few minutes — ✅ FIXED IN REPO 2026-09-14 (live apply pending operator)
**Symptom (yolo):** every yolo app log line stored 2-3x in Loki with identical nanosecond timestamps
(Thu 09-10 20:00-21:00Z: 11 stored `predictonomy calendar:` lines, 4 distinct), and promtail's pushes
400'd "entry too far behind" (211 in 48h). Nothing looked down.

**Root cause (proven on the node):** runtime is docker via cri-dockerd, so
`/var/log/pods/<ns>_<pod>_<uid>/<c>/0.log` is a symlink to `/var/lib/docker/containers/<id>/<id>-json.log`.
Minikube writes json-file `max-size: 100m` into the node's `daemon.json`; kubelet had no
`containerLogMaxSize`, so it used 10Mi. Kubelet's log manager renamed the symlink to `0.log.<ts>`,
cri-dockerd re-created `0.log` onto the SAME large json.log, and ~5-7 min later it happened again, for
every pod over 10Mi, all in the same second. Promtail correctly treated each new symlink as a new
file and re-read it from offset 0: the <1h tail was ingested again, the rest rejected.
Ruled out first (don't re-chase): Loki `shard_streams`, promtail push timeouts, inotify limits.

**Fix:** kubelet `containerLogMaxSize: 200Mi` (> docker's 100m, so docker is the only rotator).
- `start-scratch.sh` / `restart-minikube.sh` start lines: `--extra-config=kubelet.container-log-max-size=200Mi`
  (a cluster CREATED from them).
- `tune-kubelet-log-rotation.sh`: idempotent node tune for the EXISTING cluster. Called after
  `minikube start` in both start scripts and on `cluster-autostart.sh`'s healthy exits.
  `verify-recovery.sh` FAILs on the thrash condition.
- Why both: minikube stores ExtraOptions in the profile and a bare `minikube start` reuses them, so
  autostart can never add the flag to today's cluster. Passing `--extra-config` to an existing cluster
  REPLACES the stored set (`updateExistingConfigFromFlags`: `cc.KubernetesConfig.ExtraOptions =
  getExtraOptions()`), and `minikube start` restarts dockerd (`cruntime` Docker `Enable` ->
  `restartServiceWithExpoRetry("docker")`). So a one-flag `minikube start` would drop system-reserved/
  eviction-hard and bounce every pod. The profile picks the flag up the next time the cluster is
  started from stopped by `restart-minikube.sh` / `start-scratch.sh` (full flag set).

**Live apply (operator-approved step, on the prod host):** ⚠️ **pulling this commit into the prod
clone IS the live apply** — the `*/10` `cluster-autostart.sh` cron calls the tune on its healthy exit,
so kubelet is restarted within ten minutes of the pull. To control the moment: pull, then straight
away `./tune-kubelet-log-rotation.sh --dry-run` and `./tune-kubelet-log-rotation.sh` (restarts only
kubelet; brief node NotReady). Confirm:
`--status` -> OK; in 15 min no new `0.log.<ts>` under `/var/log/pods/yolo_*` for long-running pods,
no "tail channel closed" in promtail's log, zero "entry too far behind"; after an hour Loki stored ==
distinct line counts per container. Rollback: restore `/var/lib/kubelet/config.yaml.pre-log-rotation`
in the node and restart kubelet. Note: duplicates already in Loki age out with its 720h retention.

---

## P2 — Maintainability & operability

### 9. Collapse `start-scratch.sh` and `restart-minikube.sh` into one parameterized script
They are ~80% duplicated and have already drifted (subnet #6, GPU addon enabled in one
but not the other, monitoring/qcguy/splunk commented out in restart). Maintaining two
copies guarantees they keep diverging. Use one script with flags/functions:
```bash
./bootstrap.sh --cold        # full rebuild
./bootstrap.sh --warm        # reuse cluster, idempotent vault, skip app re-apply
./bootstrap.sh --with-splunk # opt-in heavy demo
```
Make each service a function (`setup_network`, `setup_minikube`, `deploy_vault`, ...) so
steps are independently runnable and testable.

### 10. Add a logging + timing wrapper
There's no record of what ran or how long it took. Wrap with `exec > >(tee -a
~/private-cloud-bootstrap.log) 2>&1` and a per-section `echo "=== <step> $(date) ==="`
so failures are diagnosable after the fact.

### 11. End-of-run health verification
The script ends by firing Jenkins builds and exits — it never confirms the cloud is
actually healthy. Add a final summary:
```bash
kubectl get po -A | grep -vE 'Running|Completed' && echo "⚠ unhealthy pods" || echo "✓ all pods healthy"
```
plus a quick `curl -so /dev/null -w '%{http_code}' https://qcguy.com` smoke test per public domain.

### 12. Resource sizing on a 48 GB / 12900K / 3080 Ti host
Minikube takes `--memory 32768` (32 GB) + `--cpus 12`, leaving ~16 GB and 12 threads for
host + Nginx + Docker + Ollama. With GPU LLM inference (`quantos`/qwen2.5:7b — see note) this is tight
under load. Worth either: (a) trimming Minikube to 28 GB and reserving headroom, or
(b) setting K8s resource requests/limits per app so the GPU/RAM-hungry Ollama pod can't
starve qcguy/yolo. Also confirm `--cpus 12` is intentional given 8P+8E cores (P-cores
matter most for latency-sensitive services).

> **Superseded / expanded by the dedicated [Cluster resource efficiency](#cluster-resource-efficiency-detailed-plan)
> section at the end of this file**, which is based on live measurements of the running cluster
> (2026-06-14). The `start-scratch.sh` `minikube start` line has already been patched per that section.

### 13. Two registry mechanisms coexist
The Minikube `registry` addon (`172.16.238.2:5000`) and the NPM-fronted
`container-registry.traderyolo.com` both point at :5000. Document which is canonical for
`docker push`, and drop the unused path to avoid "pushed to the wrong registry" confusion.

### 14. Splunk block is heavy, optional, and HSBC-specific
~6 minutes of sleeps + SCK Helm install for a demo that `restart-minikube.sh` already
disables. Gate it behind `--with-splunk` (see #9) so the default cold boot is faster and
doesn't drag in HSBC-specific config.

### 15. Pin versions for reproducibility
`minikube start` pulls "latest" K8s; `minikube-delete-and-upgrade.sh` curls the latest
Minikube binary. A future upgrade can break the whole cold-boot with no warning. Pin
`--kubernetes-version=vX.Y.Z` and record the tested Minikube/addon versions in `architecture.md`.

### 16. Get the kube-prometheus customizations into *our* git properly (added 2026-08-04)

The monitoring config is nominally in git — `github.com/wiqram/kube-prometheus`, cloned on
a rebuild by `restore-lib.sh`. That is not the problem. The problem is **where** in git,
and **how durably**. Four separate issues, in dependency order:

**a. Our changes are 5 commits inside a 2,803-commit upstream tree.**
Everything this platform actually customizes is invisible to anyone reading STEP0:

| Commit | What it owns |
|---|---|
| `6d1db624` | yolo Loki datasource, YOLO dashboard folder provider, grafana volume mounts |
| `df6a2010` | right-sizing for a single node (replicas, retention, resources) |
| `88c88ce8` | **deletion** of `prometheusAdapter-apiService.yaml` (keeps `kubectl top` working) |
| `442cf30f` | removal of the drifted yolo Grafana ConfigMaps (+ `YOLO-OWNERSHIP.md`) |
| `769278b5` | `custom.metrics.k8s.io` APIService + adapter `rules:` + Grafana admin env |

Two of those are *deletions*, which no overlay mechanism represents naturally and which
are exactly what a careless re-sync silently undoes. Move the whole set into STEP0 as a
kustomize overlay (or `k8s/monitoring/`) over a pinned vendored base, so the platform's
monitoring config is reviewable in one place next to the scripts that apply it.

**b. `manifests/` is GENERATED OUTPUT and we hand-edit it.** ⚠️ *the sharp one*
That directory is built from `jsonnet/` + `example.jsonnet` via `make` — the workflow the
repo's own README documents. Every customization above was made by editing the generated
YAML directly, so **anyone who runs the documented build reverts all five at once**, with
no conflict and no error. Either move the changes into the jsonnet source, or state
loudly in that repo that this fork no longer regenerates and `make` must not be run.
Until one of those happens, the build system is a loaded gun pointed at monitoring.

**c. There is no `upstream` remote.** `git remote -v` lists only `origin` (our fork), so
upstream fixes cannot be pulled at all today. The stack is consequently frozen on
~release-0.12 (early 2023): prometheus 2.41.0, grafana **9.3.2**, prometheus-adapter
0.10.0 — years of unpatched CVEs on a Grafana that NPM publishes to the internet. Add the
remote, then work out the rebase story for (a) *before* attempting a bump.

**d. Only then consider GitOps.** Replacing the `kubectl apply -f manifests/` step with
ArgoCD/Flux reconciling from git would stop drift permanently, but it is strictly harder
than (a)–(c) and pointless while the source of truth is still ambiguous. Sequence it last.

> Do (b) first — it is the only one that can lose work silently, and it is nearly free
> (a README note buys safety immediately). Then (a), then (c), then reassess (d).

### 17. No GPU metrics in Prometheus — ✅ RESOLVED 2026-08-04 (dcgm-exporter)

The box's whole reason for existing is GPU work (ollama, and the quant paths in yolo), and
Prometheus holds **zero** GPU series. `count({__name__=~".*(DCGM|nvidia|gpu|GPU).*"})` returns
nothing. The cluster runs the `nvidia-device-plugin` DaemonSet, but that only *schedules*
GPUs onto pods — it exposes no metrics.

So today GPU utilisation, VRAM and temperature are watched **only** by
`resource-crunch-watch.sh`, which shells out to `nvidia-smi` on the host every 5 minutes and
pushes to ntfy `yolo-private-cloud-resource-crunch`. That is a threshold alarm, not history:

> *(Superseded 2026-08-04 — this paragraph describes the state before this item was done.
> GPU alerting now lives in Alertmanager via `manifests/platform-hardware-prometheusRule.yaml`
> reading DCGM series, and `resource-crunch-watch.sh` was renamed to
> `alerting-pipeline-watch.sh` and no longer watches hardware at all. See architecture.md §7b.)*

there is no way to answer "was the GPU saturated when ollama got slow last Tuesday", and the
`Platform / Ollama` dashboard has to carry a text panel explaining the gap.

**Done:** `dcgm-exporter` DaemonSet + Service + ServiceMonitor in kube-prometheus
`manifests/dcgmExporter.yaml`, and a GPU row on the `Platform / Ollama` dashboard. Live:
utilisation, VRAM used/free, temperature, power, SM/memory clocks, memory-copy utilisation,
encoder/decoder and **XID error counters**.

Two findings worth keeping:
- **It must NOT request `nvidia.com/gpu`.** The node advertises exactly one and ollama holds
  it, so a resource request would leave the DaemonSet permanently Pending or take the GPU from
  ollama. It works because the node's dockerd sets `"default-runtime": "nvidia"`, so
  `NVIDIA_VISIBLE_DEVICES=all` gets the device injected without consuming the allocation.
- DCGM runs fine on this consumer GeForce card, but its *profiling* fields (PCIE throughput,
  DRAM active) are unavailable and it logs a WARN per field at startup. Expected, not a fault.
  The first deploy was also OOMKilled at a 256Mi limit — it embeds the DCGM host engine and
  NVML; 512Mi plus `GOMAXPROCS=2` is the working shape.

### 18. Ollama exposes no application metrics — ✅ RESOLVED 2026-08-04 (router metrics + server shim)

`/metrics` returns **404** on both `ollama:11434` and `ollama-router-stats:8080` (checked
2026-08-04); the router's stats endpoint serves an HTML table, not a Prometheus exposition.
So the `Platform / Ollama` dashboard can only show what the kernel and Kubernetes see —
CPU, memory, throttling, disk, PSI — and nothing about tokens/sec, queue depth, model load
time, or per-model request counts.

**Done (at the proxy):** the ollama repo now exposes two endpoints, both scraped —
- `ollama-router:8405` — **HAProxy's built-in Prometheus exporter** (no sidecar, no image
  build; HAProxy 2.0+ ships it as a service). 127 metrics including request rate, responses by
  code, connect/response time, queue depth and `haproxy_server_status{server="dev"}`. That last
  one finally makes the 10GbE dev-box failover visible — it was previously silent, since
  inference keeps working via the prod backup, just slower.
- `ollama-router-stats:8080/metrics` — `ollama_router_requests_total{box,model}` from the stats
  sidecar, which decodes the model out of the request body (HAProxy cannot: the model is not in
  the URL). Exported alongside `ollama_router_stats_since_timestamp_seconds` so a lost stats PVC
  is distinguishable from a counter reset.

Plus the `prometheus-k8s` Role/RoleBinding in the `ollama` namespace **with
`discovery.k8s.io/endpointslices`**, and labels on both Services — they had none, and a
ServiceMonitor selects on SERVICE labels, so it would have matched nothing and failed silently.

**Done (the server itself):** `ollama-metrics-shim` — a stdlib-only observer in the ollama
repo. `/api/ps` every 15s gives resident models, VRAM, context length and the eviction
countdown; a small synthetic generation every 5 minutes gives `ollama_probe_tokens_per_second`
(generation), `ollama_probe_prompt_tokens_per_second` (prefill) and
`ollama_probe_load_duration_seconds` (model load time). Live on first scrape: 74.8 tok/s
generation, 5586 tok/s prefill, 9.5 GB resident.

Two design points worth preserving:
- **It is an observer, never a proxy.** Ollama reports exact per-request timings in each
  response's final NDJSON chunk, but harvesting them for real traffic means a bespoke proxy
  between every caller and the model server — yolo included. A bug there breaks production
  inference to add a monitoring feature. The probe measures the same quantities safely, at the
  cost of describing a synthetic request; the dashboard says so rather than implying otherwise.
- **It refuses to probe an idle server**, because that would force a ~9.5 GB cold load — the
  monitoring system causing the load it exists to measure.

**Remaining (upstream, not actionable here):** in-server queue depth and per-request timings
for real traffic would need Ollama to expose `/metrics` itself.

---

## Suggested order of execution

1. **P0 #1, #2** — rotate + remove secrets (urgent, independent of everything else).
2. **P1 #6, #7, #8** — quick correctness fixes (subnet, paths, strict mode).
3. **P1 #3, #4, #5** — readiness gates + idempotency (biggest reliability win).
4. **P2 #9** — unify the two scripts (prevents future drift; do after #3–#5 so the
   functions you extract are already correct).
5. **P2 #10–#15** — operability polish.

(#19 was briefly listed first here as a missing-backup emergency. It was a false positive
in `verify-recovery.sh`, not a real gap — see #19, and do not re-file it.)

---

## Cluster resource efficiency (detailed plan)

> Based on live measurements of the running cluster on **2026-06-14**. Goal: every project
> (qcguy ~100 visitors/day, predictonomy ~100/day, bestrentaladmin ~5/day, plus Ollama shared
> by predictonomy + traderyolo) stays responsive **while** IntelliJ + Chrome run on the same host.
> Steady-state load is trivial; this plan targets the **concurrent-spike** case (a Jenkins build +
> Ollama inference + browsing at once), which is the only time the box is felt to struggle.

### Measured baseline (2026-06-14)

| Layer | Configured | Reality on the box |
|-------|-----------|--------------------|
| Host | — | i9-12900K (24 threads), **46 GB RAM, NO swap (0 B)**, RTX 3080 Ti (12 GB VRAM) |
| Disks | — | `/` (sda5) 44 G (27 G free) · `/var` 92 G (67% used, holds minikube/docker) · `/mnt/minikube-backups` 432 G |
| `start-scratch.sh` flags | `--cpus 12 --memory 32768 --disk-size 40g` | — |
| Docker cgroup on `minikube` container | — | hard cap **12 CPU / 32 GB** (MemSwap 64 G but host has no swap → effectively 32 G hard) |
| What kubelet reports to the scheduler | — | **24 CPU / 49 GB / ~92 GB ephemeral** — i.e. the *whole host* |
| Actual cluster usage | — | ~1.6 cores, **11.8 GB** RAM. GPU: sole claimant = Ollama; apps' served model `quantos:latest` (qwen2.5:7b) ≈ 5 GB VRAM. (Standalone `deepseek-r1:32b` Modelfile ≈ 20 GB, not the served model.) |

### The core problem — scheduler over-commit (correctness, not capacity)
With the **docker driver**, the kubelet advertises node capacity = full host (24 CPU / 49 GB),
but Docker enforces a **32 GB cgroup cap the scheduler never sees**. So Kubernetes will happily
admit pods totalling far more than 32 GB. When real usage crosses 32 GB, the **host kernel
OOM-kills inside the cgroup** — and with **no swap cushion** that manifests as abrupt pod (or whole
node) death mid-request. Daily load is tiny so it rarely fires, but it is exactly what bites during
a concurrent spike.

Secondary waste: **Prometheus ×2 + Alertmanager ×3 (HA replicas) on a single node** (~1 GB RAM for
zero availability benefit) and **Jenkins idling at ~1.9 GB** when no build is running.

### Actions (ordered: highest-leverage / lowest-risk first)

**R1. Add swap — biggest safety win, do first.** Zero swap on a memory-tight box means every
pressure event is an instant OOM. Add 16 GB zram (compressed in RAM, uses spare CPU, no disk wear):
```bash
sudo apt install zram-tools
echo -e "ALGO=zstd\nPERCENT=35" | sudo tee /etc/default/zramswap   # ~16G of 46G
sudo systemctl restart zramswap
```

**R2. Make the scheduler honest (already applied to `start-scratch.sh`).** The new `minikube start`
line adds kubelet reservations + eviction so the kubelet caps/evicts *before* the host kills the
cgroup, and raises CPU burst headroom to 16 (CPU is compressible — it throttles, never OOM-kills —
so this is safe while still leaving ~8 threads for IntelliJ/Chrome):
```
--cpus 16 --memory 32768
--extra-config=kubelet.system-reserved=cpu=1,memory=2Gi
--extra-config=kubelet.kube-reserved=cpu=1,memory=2Gi
--extra-config=kubelet.eviction-hard="memory.available<1Gi,nodefs.available<10%"
```
Requires a cluster restart (`restart-minikube.sh` / cold boot) to take effect.

**R3. Cut single-node HA waste (~1 GB, instant) — in the kube-prometheus manifests:**
- `prometheus-prometheus.yaml`: `replicas: 2 → 1`, set `retention: 7d`
- `alertmanager-alertmanager.yaml`: `replicas: 3 → 1`

**R4. Idle-down Jenkins (~1.5 GB when not building).** It's only needed at build time. Either set
JVM `-Xmx1g` + a 1.5 Gi limit, or scale the deployment to 0 between builds and let the build trigger
scale it up.

**R5. Keep the single shared Ollama as the only GPU claimant (already correct — keep it that way).**
One Ollama pod requests `nvidia.com/gpu: 1`; predictonomy + traderyolo consume it via its API, not
the GPU directly. `nvidia.com/gpu` is whole-GPU-only and the 3080 Ti has just 12 GB VRAM
(the served `quantos`/qwen2.5:7b model ≈ 5 GB; the standalone `deepseek-r1:32b` Modelfile ≈ 20 GB
would partial-offload to RAM) — **no other pod may request the GPU** or it will be unschedulable. If a
second GPU workload ever appears, use the device-plugin time-slicing config rather than a second claim.

**R6. Right-size requests/limits** so the scheduler packs by *request* and bursts to *limit*
(target: sum of requests well under 24 GB; limits may over-subscribe to ~30 GB, now safely backed by
R1+R2). Values derived from observed usage:

| Workload | Replicas | Request (mem / cpu) | Limit (mem / cpu) | Observed | Note |
|----------|----------|---------------------|-------------------|----------|------|
| qcguy (Ghost) | 1 | 256Mi / 200m | 1Gi / 2 | 595Mi, 1252m spike | user-facing |
| ollama (GPU) | 1 | 2Gi / 500m + gpu:1 | 6Gi / 4 + gpu:1 | 1786Mi | shared LLM backend |
| ollama UI | 1 | 256Mi / 100m | 1Gi / 1 | 864Mi | check why so high |
| predictonomy-web | **keep 2** | 100m / 512Mi | 750m / 2Gi | 78Mi | already set; 2 replicas deliberate (anti-502 HA) + HPA min2/max4 — do NOT trim |
| predictonomy-postgres | 1 | 100m / 256Mi | 500m / 512Mi | 465Mi | already set |
| yolo services (each) | 1 | 64–128Mi / 50m | 256–512Mi / 1 | <72Mi idle | mongo → 512Mi limit |
| bestrentaladmin | 1 | 64Mi / 50m | 256Mi / 1 | — | ~5 visitors/day |
| prometheus | **2 → 1** | 512Mi / 200m | 1.5Gi / 1 | ~790Mi×2 | + 7d retention |
| jenkins | 1 (or 0 idle) | 512Mi / 200m | 1.5Gi / 2 | 1872Mi | Xmx1g |
| registry | 1 | 256Mi / 100m | 1Gi / 1 | 694Mi | + run blob GC |

**R7. Disk hygiene.** The `minikube` docker volume lives at `/var/lib/docker/volumes/minikube/_data`
on `/var` (sda7); Jenkins builds + registry blobs fill it. Point Jenkins workspaces / backups at the
roomy `/mnt/minikube-backups` (432 G), not `/var`.

> **✅ PARTLY IMPLEMENTED 2026-06-30.** Two of the three legs are now closed:
> - **Registry blobs off `/var`** — done via **R8** (now on sdb2 `/mnt/kachra`, confirmed live). The
>   registry is no longer a `/var` consumer.
> - **Build cache (the real residual grower)** — measured 2026-06-30: 13 G buildkit cache + dangling
>   layers from Jenkins rebuilding every app image in the node's embedded docker. Dangling images free
>   ~0 B (shared layers); the **build cache** is what creeps `/var` up. Now bounded by
>   **`reduce-node-docker-cache.sh`** — a *surgical* daily prune (`docker builder prune --reserved-space 3GB`
>   + dangling `image prune`, NO `-a`), wired into the **`cloud` crontab @ 04:30 local** (minikube is
>   cloud-owned, so it can't be a root cron). This is the "scheduled" leg R7 always called for but that
>   the empty crontab never actually had. Took `/var` 55% → 45% on first run.
> - `reduce-docker-minikube-space.sh` / `reduce-var-space.sh` stay as the **manual emergency hammer
>   only** — they use `docker system prune -a -f`, which deletes app+base images the node would then
>   re-pull/rebuild. Do NOT schedule those.
> - **Base-image audit (2026-06-30).** Checked the "old" cached bases before deleting. Two looked stale
>   but are **live**, so were KEPT: `golang:1.19` (yolo CI build-agent pod — `IG-Trading-Microservices/
>   Jenkinsfile:110 image: golang:1.19`, ephemeral so it never shows in a workload scan) and
>   `grafana/grafana:9.3.2` (running, `kube-prometheus/.../grafana-deployment.yaml`). Only `node:18`
>   (plain) was genuinely dead — its `FROM node:18` hits were all in the `docker-development-youtube-series`
>   tutorial repo / `node_modules`; real web apps use `node:22`/`node:20`/`node:18-slim`. Removed it.
>   **Method to reuse:** an image is "dead" only if absent from BOTH (a) `kubectl get deploy/sts/ds/cronjob/pod
>   -A -o jsonpath` over container images AND (b) every real-app `Dockerfile`/`Jenkinsfile` `FROM`/`image:`
>   (exclude the tutorial repo + `node_modules`). Ephemeral CI agents live in Jenkinsfiles, not workloads.
>
> **Lesson — manual image deletes are low-value here.** node docker images share base layers, so `rmi`/
> `image prune` of a "1 GB" tag frees ~0 real disk (only the unique top layer); `df /var` didn't budge.
> The build CACHE is the only thing that meaningfully grows `/var`, which is why the daily prune (cache cap)
> — not image hunting — is the durable control. Don't bother hand-deleting cached images for space.
>
> *Remaining (optional, backlog):* bake a buildkit `gc`/`reserved-space` policy into the node docker via
> `start-scratch.sh` at cold boot, so the cache self-trims with no cron at all. The daily prune covers
> ~95% of the benefit, so this is a nicety, not a need.

**R8. Persist the registry on `/mnt/kachra`, off `/var`.** TODO (raised 2026-06-16). The
`kube-system/registry` addon currently has **no volume** — image blobs live on the registry pod's
ephemeral fs (`/var/lib/registry`), which sits on minikube's `/var`-backed disk. Two problems in one:
(a) a node/pod restart **wipes every pushed manifest** → cluster-wide `manifest unknown` ImagePullBackOff
*and* Jenkins agent image gone → 0 executors → builds stuck in queue (this exact outage hit 2026-06-16;
recovered by re-pushing the node's cached images); (b) the blobs bloat `/var`. Fix: back the registry
with a PVC (hostPath) at **`/mnt/kachra/container-registry-images`** (sdb2, 206 G, ~195 G free) so it
survives restarts *and* keeps `/var` lean. Caveat: `/mnt/kachra` is a separate HDD (sdb2) from the
minikube disk, so `docker push`/`pull` blob I/O will be slightly slower — acceptable for durability.
Wrinkle: the addon Deployment is `addonmanager.kubernetes.io/mode: Reconcile`, so a `kubectl patch` is
reverted by minikube's addon-manager — bake the volume into the node addon manifest
(`/etc/kubernetes/addons/`) or disable the addon and run a self-managed registry Deployment+PVC
(checked into `k8s/`). Pre-create `/mnt/kachra/container-registry-images` and mount it into minikube.
Supersedes the ephemeral half of R7 for the registry. Cross-ref: IG-Trading-Microservices memory
`registry-ephemeral-wipe.md`.

> **✅ IMPLEMENTED 2026-06-16 (in `k8s/registry/`) — pending cold-boot activation.** Approach chosen:
> **self-managed registry on sdb2**. Two facts found while building it corrected the sketch above:
> - The minikube docker driver binds exactly **one** host dir into the node
>   (`/mnt/minikube-backups/minikube-mnt → /mnt`, sdb1) and the bind is **`rprivate`**; it takes only
>   one `--mount-string`. So sdb2 (`/mnt/kachra`) cannot be added to a *running* node. `ensure-registry-store.sh`
>   instead bind-mounts (via `/etc/fstab`) sdb2's image dir **into** the minikube-mnt tree on the host;
>   docker's recursive (rbind) bind captures it **at container creation**, so it activates on the next
>   **cold boot** (`minikube delete` + `start-scratch.sh`), not on a warm `stop`/`start`.
> - The addon is replaced (not patched): `start-scratch.sh` now runs `minikube addons disable registry`
>   then `kubectl apply -f k8s/registry/` (PV → PVC → Deployment+Service → registry-proxy DaemonSet,
>   hostPort 5000 preserved so `:5000` / `container-registry.traderyolo.com` are unchanged).
>
> **Activation deferred to the next natural cold rebuild** (operator choice — a recreate-now would be
> as disruptive as the outage). Until then the registry still uses the old ephemeral store, so a warm
> stop still needs the manual re-push (RESTART-RECOVERY triage row 3). Acceptance test + rollback in
> `k8s/registry/README.md`.

### Net effect
Same 32 GB envelope, but: scheduler can no longer silently over-commit; OOM pressure is caught by
kubelet eviction and absorbed by zram instead of killing pods mid-request; ~2.5 GB reclaimed from HA
replicas + idle Jenkins; CPU burst headroom raised to 16 while the host keeps ~8 threads for
IntelliJ/Chrome; GPU cleanly dedicated to the one Ollama that serves everything. Real load
(100 + 100 + 5 visitors/day) fits with large margin.

### Apply order
1. **R1** (zram) — host change, no cluster restart, do anytime.
2. **R2** — already in `start-scratch.sh`; takes effect on next `restart-minikube.sh` / cold boot.
   Mirror the same flags into `restart-minikube.sh`.
3. **R3, R6** — manifest edits, roll out per namespace.
4. **R4, R7, R8** — operability follow-ups (R8 needs a minikube restart to mount `/mnt/kachra`).
