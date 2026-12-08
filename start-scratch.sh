#!/bin/bash

set -e
# Absolute path to this script, captured BEFORE any cd below (lines ~68/77 cd
# into kube-prometheus/ then vault/). Later steps grep this file for the inline
# Jenkins credential; a relative $0 would no longer resolve after those cds.
SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"

##############################################
# Push notifications -> ntfy `yolo-private-cloud-start-scratch`.
#
# A cold bring-up is the single most consequential thing that happens on this host: it
# rebuilds the cluster, and it is sometimes started by someone (or something) other
# than the person watching. So the channel answers "did start-scratch run, and how did
# it end" without anyone tailing a terminal for the ~30 minutes it takes.
#
# `set -e` is on, so ANY failing command aborts mid-bootstrap and would otherwise be
# silent. The ERR trap records where, and the EXIT trap turns that into the failure
# push — one notification per run either way. `set -E` (errtrace) is added so the ERR
# trap is still inherited inside the functions/subshells this script uses; it changes
# nothing about which commands abort the run.
##############################################
set -E
# shellcheck source=/dev/null
if [ -r "$(dirname "$SCRIPT_PATH")/ntfy-lib.sh" ]; then source "$(dirname "$SCRIPT_PATH")/ntfy-lib.sh"; else
  echo "WARN: ntfy-lib.sh not found — this bring-up will send no notification." >&2
  ntfy_push() { :; }; NTFY_TOPIC_START_SCRATCH=""
fi
SS_START=$(date +%s)
SS_ERR_LINE=""; SS_ERR_CMD=""
# Resolved once so both the start and the end message agree about what this run did.
if [ -n "${SKIP_APP_BUILDS:-}" ]; then
  SS_APPS_PLAN="will be SKIPPED (SKIP_APP_BUILDS set)"
  SS_APPS_DONE="SKIPPED - run ./trigger-app-builds.sh once DNS is confirmed"
else
  SS_APPS_PLAN="will be deployed via Jenkins at the end"
  SS_APPS_DONE="Jenkins build triggers fired"
fi
trap 'SS_ERR_LINE=$LINENO; SS_ERR_CMD=$BASH_COMMAND' ERR
ss_finish() {
  local rc=$? elapsed=$(( $(date +%s) - SS_START ))
  local mins=$(( elapsed / 60 )) secs=$(( elapsed % 60 ))
  if [ "$rc" -eq 0 ]; then
    ntfy_push "$NTFY_TOPIC_START_SCRATCH" "start-scratch COMPLETED (${mins}m ${secs}s)" \
"Cold bring-up finished on $(hostname -s).
apps: $SS_APPS_DONE
Check: minikube status / kubectl get po -A / ./verify-recovery.sh" \
      "default" "rocket,cloud"
  else
    ntfy_push "$NTFY_TOPIC_START_SCRATCH" "start-scratch FAILED (rc=$rc) after ${mins}m ${secs}s" \
"Aborted on $(hostname -s) at line ${SS_ERR_LINE:-?} of start-scratch.sh:
  ${SS_ERR_CMD:-unknown command}

set -e means the cluster is HALF-BUILT - it is not safe to assume anything past that
line ran. Re-run after fixing; see docs/RESTART-RECOVERY.md before reaching for a delete." \
      "urgent" "rotating_light,cloud"
  fi
}
trap ss_finish EXIT
ntfy_push "$NTFY_TOPIC_START_SCRATCH" "start-scratch STARTED" \
"Cold bring-up beginning on $(hostname -s) as $(whoami).
apps: $SS_APPS_PLAN
Expect a COMPLETED or FAILED note on this channel when it ends." \
  "default" "hourglass_flowing_sand,cloud"
#echo "in UP.sh >>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>"-e url=https://www.qcguy.com
#./build.sh
#setup the 5million external network on docker
if docker network inspect 5million; then
  echo "5million docker network present"
  #    minikube delete
else
  echo "Command failed"
  docker network create \
    --driver=bridge \
    --subnet=172.16.0.0/16 \
    --ip-range=172.16.240.0/24 \
    --gateway=172.16.238.1 \
    5million
fi
#################ntfy (self-hosted push notifications)###########################
# The platform's own ntfy server (2026-11-13; see ntfy-server.sh / ntfy/server.yml for why:
# ntfy.sh's 250 msgs/day per-IP quota dropped every alert on 2026-11-13). Brought up HERE,
# before the cluster, on purpose: it is a HOST container that must outlive the cluster, and
# everything below that can fail wants a working alert path. Covers DR too — restore-scratch
# calls this script. Vault/k8s parts of --ensure are best-effort here and redone below.
"$(dirname "$SCRIPT_PATH")/ntfy-server.sh" --ensure \
  || echo "WARN: ntfy-server --ensure failed — alerts fall back to ntfy.sh (./ntfy-server.sh --status)"
#check if minikube is installed, if not install it with appropriate memory and cpus
if kubectl version; then
  echo "Minikube running"
  #    minikube delete
else
  echo "Minikube NOT running - Creating one now"
  # R8 (docs/plan.md): establish the sdb2 registry-blob bind BEFORE the node is created, so the docker
  # rbind captures it at container-creation time (durable registry store; see k8s/registry/README.md).
  "$(dirname "$SCRIPT_PATH")/k8s/registry/ensure-registry-store.sh"
  #minikube start --cpus 4 --memory 16384 --nodes 2 #--driver=none--driver=docker --alsologtostderr -v=4
  #---------------------------------------------------------------------------------------------------------
  # Resource-efficient start (see docs/plan.md "Cluster resource efficiency" section). Key changes vs the old line:
  #   --cpus 16            : CPU is compressible (throttles, never OOM-kills) so we give burst headroom while
  #                          still leaving ~8 threads for the host (IntelliJ + Chrome). Mem is the hard limit, not CPU.
  #   --memory 65536       : 64G envelope on the 96G DDR5 host (2x32G + 2x16G; was 32768/32G on the old 48G host).
  #                          Reserves ~32G for OS/Docker/nginx-proxy-manager/IntelliJ/Chrome + Jenkins build
  #                          spikes. NOTE: ollama runs as a pod INSIDE this cgroup, so the 32b model's CPU offload
  #                          (~8-10G) is charged against this 64G, not the host reserve. 64G still leaves ample room.
  #   kubelet system-reserved=31Gi : the docker driver reports the FULL host (24CPU/96G) as node capacity (kubelet
  #                          reads the host /proc/meminfo, NOT the cgroup) while Docker hard-caps the container at
  #                          16CPU/64G via cgroups. The reservation must therefore bridge the ENTIRE host->cgroup gap:
  #                          94Gi capacity - 31Gi system-reserved - 2Gi kube-reserved - 1Gi eviction => ~60Gi
  #                          Allocatable, i.e. ~4Gi UNDER the 64G cgroup so the scheduler can't place pods the cgroup
  #                          won't grant. (Was memory=2Gi, which left Allocatable ~89Gi -> 25Gi of silent over-commit;
  #                          only the eviction-hard backstop saved it, and only by thrashing at the very edge.)
  #                          CPU stays over-advertised (24 cap vs 16 cgroup) on purpose: CPU is compressible (throttles,
  #                          never OOM-kills), so the burst headroom is free. zram swap stays on as a cheap net (docs/plan.md).
  # ---- Host-adaptive sizing (2026-08-07) --------------------------------------------------
  # --memory and system-reserved USED TO BE hardcoded for the 96G host (65536 / 31Gi). That
  # is fatal on a box with less RAM: `minikube start --memory 65536` on a 32G host refuses to
  # start, and a hardcoded system-reserved silently mis-sizes Allocatable either way. This
  # box is running on reduced RAM after the 2026-08-06 memory-corruption crash, so the two
  # numbers are DERIVED. Reference case (HOST_RESERVE_GI=16 since 2026-11-13; was 30): a 96G
  # host (MemTotal reads 94Gi) now computes --memory 78Gi and system-reserved 17Gi, i.e. the
  # cluster gets 14Gi MORE than the hand-tuned 65536 / 31Gi once the RAM goes back in.
  #
  # The invariant is the one reasoned out above, unchanged:
  #   Allocatable = HOST_GI - SYS_RES - KUBE_RES(2Gi) - EVICT(1Gi)  ==  MK_GI - 4
  #   => SYS_RES  = HOST_GI - MK_GI + 1
  # Check against the hand-tuned values it replaced (30Gi reserve): 94 - 64 + 1 = 31Gi. Exact.
  #
  # Override either with MINIKUBE_MEM_GI / MINIKUBE_CPUS in the environment.
  HOST_GI=$(( $(awk '/^MemTotal:/{print $2}' /proc/meminfo) / 1024 / 1024 ))
  # Leave the host its share: 16Gi on a big box (OS + docker + nginx-proxy-manager +
  # IntelliJ + Chrome + Jenkins build spikes; lowered from 30Gi on 2026-11-13), otherwise a
  # third, never less than 8Gi. Below 80Gi (this box at 64G RAM) the 16 is not used at all.
  if [ "$HOST_GI" -ge 80 ]; then
    HOST_RESERVE_GI=16
  else
    HOST_RESERVE_GI=$(( HOST_GI / 3 ))
    if [ "$HOST_RESERVE_GI" -lt 8 ]; then HOST_RESERVE_GI=8; fi
  fi
  MK_GI="${MINIKUBE_MEM_GI:-$(( HOST_GI - HOST_RESERVE_GI ))}"
  if [ "$MK_GI" -lt 4 ]; then
    echo "FATAL: only ${HOST_GI}Gi RAM detected — too little to start this cluster."
    echo "       Seat the missing DIMMs, or override deliberately: MINIKUBE_MEM_GI=<n> $0"
    exit 1
  fi
  SYS_RES_GI=$(( HOST_GI - MK_GI + 1 ))
  if [ "$SYS_RES_GI" -lt 1 ]; then SYS_RES_GI=1; fi
  # CPU is compressible (throttles, never OOM-kills) so we over-advertise on purpose, while
  # still leaving ~8 threads for the host.
  MK_CPUS="${MINIKUBE_CPUS:-$(( $(nproc) - 8 ))}"
  if [ "$MK_CPUS" -gt 16 ]; then MK_CPUS=16; fi
  if [ "$MK_CPUS" -lt 4 ];  then MK_CPUS=4;  fi
  echo "minikube sizing: host=${HOST_GI}Gi -> --cpus ${MK_CPUS} --memory $(( MK_GI * 1024 ))MB, kubelet system-reserved=${SYS_RES_GI}Gi"
  if [ "$HOST_GI" -lt 80 ]; then
    echo "NOTE: this host is well under the 96G design point — the full app set (Jenkins +"
    echo "      kube-prometheus + Vault + ollama + splunk + apps) will be tight at ${MK_GI}Gi."
  fi
  # --extra-config=kubelet.container-log-max-size=200Mi (2026-09-14): kubelet's default 10Mi is BELOW
  #   the 100m json-file max-size minikube writes into the node's daemon.json, so kubelet "rotated"
  #   every big container log by renaming its /var/log/pods symlink, cri-dockerd re-created it onto
  #   the SAME json.log, and promtail re-read whole files -> every yolo log line stored 2-3x in Loki.
  #   The rule is kubelet limit > docker max-size, so docker is the only rotator. The flag covers a
  #   cluster CREATED by this line; tune-kubelet-log-rotation.sh (below) covers an existing one.
  # --kubernetes-version is PINNED (2026-11-13). Until then this line passed none, so the
  #   cluster got whatever the installed minikube defaults to — and minikube 1.39 defaults to
  #   v1.37.0, which kube-prometheus 0.18 (our customised monitoring + alerting stack) does NOT
  #   support (its compatibility matrix stops at 1.36; 1.37 needs kube-prometheus 0.19).
  #   Upgrading minikube must never silently move the cluster past what the alerting stack
  #   supports. UPDATE 2026-11-13: kube-prometheus is now 0.19 (matrix 1.35-1.37), and the
  #   cluster moved to v1.37.0 the same evening. Bump this together with restore-scratch.sh's
  #   K8S_APT_MINOR (kubectl skew is +/-1 minor).
  # ⚠️ NEVER upgrade Kubernetes in place with `minikube start --kubernetes-version=<newer>` on
  #   the existing cluster. On 2026-11-13 (minikube 1.39, docker 29.7) that printed "Unable to
  #   restart control-plane node(s), will reset cluster" and ran kubeadm reset: etcd WIPED, every
  #   namespace gone (hostPath data under /mnt/minikube-mnt survived). Treat a version change as
  #   a planned cold rebuild: fresh logical dumps, then this script on an empty cluster.
  K8S_VERSION="${K8S_VERSION:-v1.37.0}"
  # --container-runtime=docker is PINNED too (2026-11-13): minikube 1.39 changed its default
  #   runtime to containerd (kubernetes/minikube#23562). This cluster is built on docker +
  #   cri-dockerd — `--gpus all` refuses anything else ("MK_USAGE: The gpus flag can only be used
  #   with the docker driver and docker container-runtime"), and the registry/pull path, the
  #   node daemon.json log rotation and tune-kubelet-log-rotation.sh all assume dockerd. Found
  #   when the first fresh bring-up on 1.39 exited 14 before creating anything.
  minikube start --container-runtime=docker --kubernetes-version="$K8S_VERSION" --cpus "$MK_CPUS" --memory "$(( MK_GI * 1024 ))" --disk-size 40g --driver=docker --network 5million --gpus all --mount-string="/mnt/minikube-mnt/:/mnt" --mount --insecure-registry="172.16.238.2:5000" --extra-config=kubelet.system-reserved=cpu=1,memory=${SYS_RES_GI}Gi --extra-config=kubelet.kube-reserved=cpu=1,memory=2Gi --extra-config=kubelet.eviction-hard="memory.available<1Gi,nodefs.available<10%" --extra-config=kubelet.housekeeping-interval=10s --extra-config=kubelet.authentication-token-webhook=true --extra-config=kubelet.authorization-mode=Webhook --extra-config=kubelet.container-log-max-size=200Mi --extra-config=scheduler.bind-address=0.0.0.0 --extra-config=controller-manager.bind-address=0.0.0.0
  # Pre-2026-08-07 line (hardcoded for the 96G host), kept for reference:
  #minikube start --cpus 16 --memory 65536 --disk-size 40g --driver=docker --network 5million --gpus all --mount-string="/mnt/minikube-mnt/:/mnt" --mount --insecure-registry="172.16.238.2:5000" --extra-config=kubelet.system-reserved=cpu=1,memory=31Gi --extra-config=kubelet.kube-reserved=cpu=1,memory=2Gi --extra-config=kubelet.eviction-hard="memory.available<1Gi,nodefs.available<10%" --extra-config=kubelet.housekeeping-interval=10s --extra-config=kubelet.authentication-token-webhook=true --extra-config=kubelet.authorization-mode=Webhook --extra-config=scheduler.bind-address=0.0.0.0 --extra-config=controller-manager.bind-address=0.0.0.0
  # Previous line (kept for reference): no kubelet reservations/eviction -> scheduler over-commits the 32G cgroup cap.
  #minikube start --cpus 12 --memory 32768 --disk-size 40g --driver=docker --network 5million --gpus all --mount-string="/mnt/minikube-mnt/:/mnt" --mount --insecure-registry="172.16.238.2:5000" --extra-config=kubelet.housekeeping-interval=10s --extra-config=kubelet.authentication-token-webhook=true --extra-config=kubelet.authorization-mode=Webhook --extra-config=scheduler.bind-address=0.0.0.0 --extra-config=controller-manager.bind-address=0.0.0.0
  #minikube start --cpus 12 --memory 32768 --disk-size 40g --driver=docker --network 5million --mount-string="/home/cloud/Ideaprojects/minikube-mnt/:/mnt" --mount --insecure-registry="172.16.238.2:5000" --extra-config=kubelet.housekeeping-interval=10s --extra-config=kubelet.authentication-token-webhook=true --extra-config=kubelet.authorization-mode=Webhook --extra-config=scheduler.bind-address=0.0.0.0 --extra-config=controller-manager.bind-address=0.0.0.0
  #minikube start --cpus 6 --memory 16384 --disk-size 50g --driver=kvm2 --kvm-gpu --network="5million" --mount-string="/home/cloud/Ideaprojects/minikube-mnt/:/mnt" --mount --insecure-registry="172.16.238.2:5000" --extra-config=kubelet.housekeeping-interval=10s --extra-config=kubelet.authentication-token-webhook=true --extra-config=kubelet.authorization-mode=Webhook --extra-config=scheduler.bind-address=0.0.0.0 --extra-config=controller-manager.bind-address=0.0.0.0
  #minikube start
  #set strictARP to true to allow for MetalLB loadbalancer
  #kubectl get configmap kube-proxy -n kube-system -o yaml | sed -e "s/strictARP: false/strictARP: false/" | kubectl apply -f - -n kube-system
  #To install MetalLB, apply the manifest
  #kubectl apply -f https://raw.githubusercontent.com/metallb/metallb/v0.11.0/manifests/namespace.yaml
  #kubectl apply -f metallb.yaml
  #This will deploy MetalLB to your cluster, under the metallb-system namespace
  #now install metallb config
  #kubectl apply -f metallb-config.yaml
  #sleep to allow for nginx to be updted with latest minikube kvm ip
  #echo "now sleeping for 3 minutes to allow for nginx to be updted with latest minikube kvm ip"
  #sleep 3m
fi
#################cri-dockerd deadline#############################
# MUST run after `minikube start` (a fresh node has no drop-in) and BEFORE anything
# starts creating containers. /var/lib/docker sits on the ageing sda SATA SSD, so under
# build+rollout load a single CreateContainer can outrun cri-dockerd's default 2m
# deadline — which then orphans a container and wedges the pod in a
# "container name already in use" retry loop. See the script header for the full trace.
# Best-effort: a tuning miss must not abort the bootstrap.
"$(dirname "$SCRIPT_PATH")/tune-cri-dockerd-timeout.sh" \
  || echo "WARN: cri-dockerd timeout tuning failed; container creates may time out under IO load."
#################kubelet container-log rotation#################
# Keep kubelet's containerLogMaxSize ABOVE docker's json-file max-size (100m), so docker is the only
# rotator. Below it, kubelet renames the /var/log/pods symlink every few minutes and promtail
# re-ships whole log files (every yolo line stored 2-3x in Loki, 2026-09-14). The start line's
# --extra-config already sets 200Mi on a NEW cluster; this is the idempotent no-op that proves it
# (and repairs a cluster that predates the flag). Restarts ONLY kubelet, and only on a mismatch.
# Best-effort: a tuning miss must not abort the bootstrap.
"$(dirname "$SCRIPT_PATH")/tune-kubelet-log-rotation.sh" \
  || echo "WARN: kubelet log-rotation tuning failed; Loki may store duplicate log lines. Check: $(dirname "$SCRIPT_PATH")/tune-kubelet-log-rotation.sh --status"
#################tenant isolation (SEC-ISO)#################
# Keep pods off the home LAN (rules live in the node's netns, so they must be re-applied after every
# `minikube start`) and install the admission policies that stop app namespaces running host-level
# workloads. Both are idempotent and best-effort: a miss must not abort the bootstrap, and
# verify-recovery.sh FAILs loudly if either is absent.
"$(dirname "$SCRIPT_PATH")/pod-egress-guard.sh" --ensure \
  || echo "WARN: pod-egress-guard failed — pods can reach the home LAN. Check: $(dirname "$SCRIPT_PATH")/pod-egress-guard.sh --status"
"$(dirname "$SCRIPT_PATH")/tenant-isolation.sh" --ensure \
  || echo "WARN: tenant-isolation failed — app namespaces lack host-workload admission policies. Check: $(dirname "$SCRIPT_PATH")/tenant-isolation.sh --status"
#to install docker container registry — R8: self-managed + durable on sdb2 (NOT the ephemeral addon).
# The addon stored blobs on the pod's ephemeral /var/lib/registry, so every cluster stop wiped all
# images (cluster-wide ImagePullBackOff — the 2026-06-16 outage). We disable it and run our own
# Deployment+proxy backed by a hostPath PVC on sdb2. See k8s/registry/README.md.
minikube addons disable registry
kubectl apply -f "$(dirname "$SCRIPT_PATH")/k8s/registry/"
# Old ephemeral path (kept for reference): minikube addons enable registry
# Resource metrics for `kubectl top` / HPAs. We DO need this: prometheus-adapter
# can't serve pod metrics on this node (kubelet cAdvisor series lack pod/namespace/
# container labels), so top pod returns nothing. metrics-server reads the kubelet
# Summary API instead and owns v1beta1.metrics.k8s.io. The kube-prometheus
# adapter-apiservice manifest (which would re-claim that API on `apply -f manifests/`)
# has been removed from that repo, so there's no conflict on rebuild.
minikube addons enable metrics-server
#minikube addons enable ingress
#minikube addons enable dashboard
minikube addons enable nvidia-gpu-device-plugin
#minikube addons enable nvidia-driver-installer
# SEC-KSDEFAULT: minikube binds cluster-admin to kube-system:default on cluster init, and the
# registry/registry-proxy/nvidia-device-plugin pods run as that SA. Strip the binding + token
# automount AFTER the addon enables above. Best-effort; verify-recovery.sh FAILs if not enforced.
"$(dirname "$SCRIPT_PATH")/kube-system-sa-guard.sh" --ensure \
  || echo "WARN: kube-system-sa-guard failed — kube-system:default may still be cluster-admin. Check: $(dirname "$SCRIPT_PATH")/kube-system-sa-guard.sh --status"
#MINIKUBEIP=$(minikube ip)
#allow minikube to connect to local docker images
#eval $(minikube -p minikube docker-env)
# Re-arm dev-box → prod minikube API access over 10GbE. DOCKER-USER rules AND Docker's
# raw/PREROUTING direct-routing drops are rebuilt on every docker start, so a cluster rebuild must
# re-apply ours. Best-effort (needs root); the installed devbox-kube-access.service re-applies on
# boot and, since it is PartOf=docker.service, on a docker restart too.
sudo -n "$HOME/Ideaprojects/STEP0/enable-devbox-kube-access.sh" || echo "devbox-kube-access: skipped (run 'sudo ./enable-devbox-kube-access.sh --install' once)"
# Keep prod's emitted kubeconfig matching the cluster that is actually running, so it is always
# ready to copy to the dev box. Note a cold rebuild does NOT normally change the CA — it lives in
# ~/.minikube/ca.crt, outside the cluster, and minikube reuses it (verified 2026-08-07: fingerprint
# unchanged across a full run, dev box never lost access). It DOES change when ~/.minikube is
# recreated — a fresh OS install, or minikube-delete-and-upgrade.sh, which rm -r's it. Re-emitting
# unconditionally is idempotent and costs nothing, and covers that case without needing to guess.
# No root needed; only writes a file in $HOME. The dev box still pulls/merges it — docs/architecture.md §3.
"$HOME/Ideaprojects/STEP0/enable-devbox-kube-access.sh" --emit-kubeconfig \
  || echo "devbox-kube-access: kubeconfig re-emit skipped (re-run --emit-kubeconfig by hand)"
# Re-assert the tailscale prefs that carry off-LAN access to the admin vhosts. --ensure, NOT
# --install: on this path the box is already prepped, so installing a package mid-bootstrap
# would be a surprise; DR does the installing (restore-scratch.sh phase 8). What this catches
# is pref drift — above all a hand-typed `tailscale up` that dropped --accept-dns=false, which
# hands this host's DNS to the tailnet and risks every pod in ImagePullBackOff via the
# container-registry hairpin. Best-effort and non-fatal: nothing on the platform depends on
# tailscale, so it must never be able to abort a bootstrap (set -e is on).
sudo -n "$HOME/Ideaprojects/STEP0/tailscale-access.sh" --ensure \
  || echo "tailscale-access: skipped (not installed, or no passwordless sudo — './tailscale-access.sh --status' to check)"
# host-tmp-guard (2026-11-16): keep agent scratch and /tmp off RAM. --install-settings is
# user-level and idempotent (CLAUDE_CODE_TMPDIR in ~/.claude/settings.json), so it is safe on
# a prepped box. The disk-backed /tmp itself is an fstab change that needs root + a reboot, so
# on THIS path it is only reported, never applied (restore-scratch.sh phase 8 installs it).
# Best-effort: a slow desktop must never abort a bootstrap (set -e is on).
"$HOME/Ideaprojects/STEP0/host-tmp-guard.sh" --install-settings \
  || echo "host-tmp-guard: --install-settings skipped (jq missing?)"
if [ "$(findmnt -n -o FSTYPE /tmp 2>/dev/null)" = tmpfs ] && ! grep -qE '^[^#]*[[:space:]]/tmp[[:space:]]' /etc/fstab \
   && [ ! -f /etc/systemd/system/tmp.mount.d/50-size-cap.conf ]; then
  echo "WARN host-tmp-guard: /tmp is an UNCAPPED RAM tmpfs — run: sudo $HOME/Ideaprojects/STEP0/host-tmp-guard.sh --install-disk-tmp  (then reboot)"
fi
###########x`######grafana-prometheus###########################
# Grafana's /var/lib/grafana is a DURABLE hostPath PV (kube-prometheus
# manifests/grafana-dataVolume.yaml -> node /mnt/grafana-data == host
# /mnt/minikube-mnt/grafana-data). Pre-create it with the right owner
# BEFORE applying the manifests:
#   - the PV uses type: DirectoryOrCreate, and a kubelet-created dir lands root:root 0755;
#   - Grafana runs as uid/gid 65534 with readOnlyRootFilesystem, so it could not write and
#     would crash-loop on "failed to open sqlite database" — a failure that reads like a
#     Grafana bug rather than a permissions one.
# It is re-asserted on EVERY bootstrap on purpose: restore-scratch.sh phase 3 runs a
# recursive `chown -R cloud:cloud /mnt/minikube-backups`, which would otherwise leave this
# directory owned by uid 1000 after a resumed restore.
# Done THROUGH THE NODE, not with host sudo: the node's /mnt is the same host directory
# (--mount-string above), the node shell is already root, and this box has no passwordless
# sudo — so a `sudo mkdir` here would silently fail inside an unattended bootstrap.
docker exec minikube sh -c 'mkdir -p /mnt/grafana-data && chown -R 65534:65534 /mnt/grafana-data' \
  || echo "WARN: could not prepare /mnt/grafana-data; Grafana may fail to write its SQLite DB."
# Same for Prometheus' durable TSDB (kube-prometheus manifests/prometheus-dataVolume.yaml ->
# node /mnt/prometheus-data == host /mnt/minikube-mnt/prometheus-data; until 2026-11-13 it
# was an emptyDir and every pod re-creation restarted metric history from zero).
# Prometheus runs as uid 1000 / fsGroup 2000, and fsGroup is NOT applied to a hostPath, so
# a root-owned dir means "permission denied" opening the TSDB lock and a crash-loop. Same
# re-assert-every-bootstrap reasoning as above: restore-scratch's chown -R cloud:cloud
# would leave it 1000:1000 — right uid by coincidence, wrong group.
docker exec minikube sh -c 'mkdir -p /mnt/prometheus-data && chown -R 1000:2000 /mnt/prometheus-data && chmod 2775 /mnt/prometheus-data' \
  || echo "WARN: could not prepare /mnt/prometheus-data; Prometheus may crash-loop on its TSDB lock."
echo "deploying grafana prometheus"
cd $HOME/Ideaprojects/kube-prometheus/
kubectl apply --server-side -f manifests/setup
kubectl wait \
	--for condition=Established \
	--all CustomResourceDefinition \
	--namespace=monitoring
# Alertmanager authenticates to the self-hosted ntfy with a token read from a mounted Secret
# (credentials_file — the token is never in the committed alertmanager-secret.yaml). The
# Alertmanager CR lists that Secret under `secrets:`, so it MUST exist before manifests/ is
# applied: without it alertmanager-main-0 sits in ContainerCreating on every cold boot.
# manifests/setup (above) created the monitoring namespace this needs.
"$(dirname "$SCRIPT_PATH")/ntfy-server.sh" --k8s-secret \
  || echo "WARN: alertmanager-ntfy-token Secret not created — Alertmanager may not start (./ntfy-server.sh --k8s-secret)"
kubectl apply -f manifests/
#################vault###########################
echo "deploying vault"
# Durable Vault storage + daily snapshot (see k8s/vault-backup/). MUST apply
# BEFORE start-vault.sh: the pre-created data-vault-0 PVC (pinned to the Retain
# PV on the shared mount) has to exist so the helm StatefulSet ADOPTS it instead
# of dynamic-provisioning an ephemeral /tmp hostPath — the 2026-07-14 failure
# mode that destroyed all runtime-written Vault data on a minikube rebuild.
kubectl create namespace vault --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f "$(dirname "$SCRIPT_PATH")/k8s/vault-backup/"
cd $HOME/Ideaprojects/vault/
bash start-vault.sh
#################grafana admin login###############
# Pin Grafana's admin login from Vault (kv/grafana/admin -> monitoring/grafana-admin
# Secret). MUST run after start-vault.sh (needs Vault unsealed) and after the
# kube-prometheus apply above (needs the monitoring namespace). Grafana's
# /var/lib/grafana is an emptyDir, so without this the admin password reverts to the
# built-in admin/admin on every single pod restart. Best-effort: a monitoring login is
# not worth aborting a bootstrap that still has apps to deploy.
"$(dirname "$SCRIPT_PATH")/sync-grafana-admin.sh" \
  || echo "WARN: grafana admin sync failed; Grafana may be on its default admin/admin."
# Re-run now that Vault is unsealed: writes the yolo publisher token to kv/ntfy/yolo
# (the earlier call could not reach Vault yet). Idempotent; best-effort.
"$(dirname "$SCRIPT_PATH")/ntfy-server.sh" --ensure \
  || echo "WARN: ntfy-server --ensure (Vault sync) failed — re-run ./ntfy-server.sh --ensure"
#################jenkins###########################
#create a customer jenkins/inbound-agent with k8s and curl and wget pre-installed and pushed to private repo
#if [[ "$(docker image inspect 172.16.238.2:5000/jenkins-inbound-agent-vik:cloud 2> /dev/null)" == "" ]]; then
# Always build so the image reflects the Dockerfile (the source of truth) after a
# refresh — e.g. the vault/sops/age/jq tooling the vault-secrets-sync pipeline
# needs. Docker layer caching makes an unchanged rebuild near-instant. Non-fatal:
# on a build/push failure fall back to whatever image is already present.
echo "building custom jenkins/inbound-agent image (cached layers make unchanged rebuilds fast)"
docker build -t container-registry.traderyolo.com/jenkins-inbound-agent-vik:cloud $HOME/Ideaprojects/jenkins/inbound-agent/. \
  || echo "WARN: inbound-agent image build failed; using the existing image"
docker push container-registry.traderyolo.com/jenkins-inbound-agent-vik:cloud \
  || echo "WARN: inbound-agent image push failed; using the image already in the registry"
#docker push $MINIKUBEIP:5000/jenkins-inbound-agent-vik:cloud
#create k8s components for jenkins
kubectl apply -f $HOME/Ideaprojects/jenkins/compiled.yaml

#################vault Jenkins credentials#####################################
# Mirror the per-app AppRole role_id/secret_id (that start-vault.sh just
# regenerated into ~/.vault/jenkins-approle/) + sops-age-key into Jenkins
# credentials. Each app's deploy job binds these and refreshes its own kv/<app>/*
# at deploy via the vaultSync() shared library — there is no central sync job.
# MUST run after Jenkins is up. On a fresh Vault the secret_ids change, so this
# keeps the credentials valid. Best-effort: never abort the bootstrap.
echo "configuring vault Jenkins credentials"
# Prefer the Jenkins credential from the gitignored .env (JENKINS_CRED) — same source
# trigger-app-builds.sh uses — so this no longer depends on an inline token in this file.
# Fall back to the legacy self-grep for backward-compat if .env is absent.
JENKINS_AUTH="$(grep -E '^JENKINS_CRED=' "$(dirname "$SCRIPT_PATH")/.env" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"'"'"'' )"
[ -n "$JENKINS_AUTH" ] || JENKINS_AUTH=$(grep -oE 'private-cloud:[0-9a-f]+@jenkins' "$SCRIPT_PATH" | head -1 | sed 's/@jenkins//')
JENKINS_NODEPORT="http://$(minikube ip 2>/dev/null || echo 172.16.238.2):30380"
for i in $(seq 1 60); do
  curl -sf -u "$JENKINS_AUTH" "$JENKINS_NODEPORT/api/json?tree=mode" >/dev/null 2>&1 && { echo "jenkins API ready"; break; }
  echo "waiting for jenkins API... ($i)"; sleep 5
done
JENKINS_URL="$JENKINS_NODEPORT" JENKINS_USER="${JENKINS_AUTH%%:*}" JENKINS_TOKEN="${JENKINS_AUTH#*:}" \
  bash "$HOME/Ideaprojects/vault/scripts/setup-jenkins-credentials.sh" \
  || echo "WARN: vault Jenkins credential setup failed; re-run vault/scripts/setup-jenkins-credentials.sh manually."

#################container-registry#############################
#create k8s components for private container registry - NOT USED BCOZ USING MINIKUBE REGISTRY
#kubectl apply -f $HOME/Ideaprojects/container-registry/private-registry.yaml

#################app deploys (Jenkins)#############################
# The actual per-app deploys are Jenkins job triggers, extracted to
# trigger-app-builds.sh. restore-scratch.sh sets SKIP_APP_BUILDS=1 to bring up the
# platform first and fire these only AFTER DNS points at the host.
if [ -z "${SKIP_APP_BUILDS:-}" ]; then
  "$(dirname "$SCRIPT_PATH")/trigger-app-builds.sh"
else
  echo "SKIP_APP_BUILDS set — skipping Jenkins app-build triggers. Run ./trigger-app-builds.sh after DNS is confirmed."
fi
#curl -X POST https://private-cloud:REVOKED-2026-06-30@jenkins.traderyolo.com/job/delete_mem_leak_java/build?token=delete_mem_leak_java
##################### ONLY FOR HSBC splunk-for-hsbc-demo - the lines with only one # can be dehashed to deploy splunk#############################
echo "End - NOT deploying splunk"
#cd $HOME/IdeaProjects/splunk-hsbc-demo/
#kubectl apply -f splunk-namespace.yaml
#kubectl apply -f compiled.yaml
#echo "splunk deployment done. now sleeping for 2 min before setting up splunk infra."
#sleep 3m
#cd $HOME/IdeaProjects/splunk-hsbc-demo/Automation/splunk-monitor/
##the below command can only run in bash
##export MONITORING_MACHINE='splunk.splunk.svc.cluster.local' && export HEC_TOKEN='25577715-5282-4f8b-ab9c-c8aa95a75bea' && export HEC_PORT='8088' && export GLOBAL_HEC_INSECURE_SSL='true' && export OBJECTS_INSECURE_SSL='true' && export METRICS_INSECURE_SSL='true' && export JOURNALD_PATH='/run/log/journal' && export KUBELET_PROTOCOL='http' && export METRICS_INDEX='em_metrics' && export LOG_INDEX='main' && export META_INDEX='em_meta' && export CLUSTER_NAME='minikube' && export SCK_DOWNLOAD_ONLY='false' && export HELM_RELEASE_NAME='helm' && export KUBERNETES_NAMESPACE='splunk-connect' && export CORE_OBJ='pods,nodes,component_statuses,config_maps,namespaces,persistent_volumes,persistent_volume_claims,resource_quotas,services,service_accounts,events' && export APPS_OBJ='daemon_sets,deployments,replica_sets,stateful_sets' && files=("kubernetes_connect_template.yaml" "deploy_sck_k8s.sh") && for each in "${files[@]}"; do wget -O- --no-check-certificate https://splunk.traderyolo.com:/en-US/static/app/splunk_app_infrastructure/kubernetes_connect/"$each" >$each; done && wget https://github.com/splunk/splunk-connect-for-kubernetes/releases/download/1.3.0/splunk-connect-for-kubernetes-1.3.0.tgz -O splunk-connect-for-kubernetes.tgz && bash deploy_sck_k8s.sh
##the below command can run in sh and bash.
#export MONITORING_MACHINE='splunk.splunk.svc.cluster.local' && export HEC_TOKEN='25577715-5282-4f8b-ab9c-c8aa95a75bea' && export HEC_PORT='8088' && export GLOBAL_HEC_INSECURE_SSL='true' && export OBJECTS_INSECURE_SSL='true' && export METRICS_INSECURE_SSL='true' && export JOURNALD_PATH='/run/log/journal' && export KUBELET_PROTOCOL='http' && export METRICS_INDEX='em_metrics' && export LOG_INDEX='main' && export META_INDEX='em_meta' && export CLUSTER_NAME='minikube' && export SCK_DOWNLOAD_ONLY='false' && export HELM_RELEASE_NAME='helm' && export KUBERNETES_NAMESPACE='splunk-connect' && export CORE_OBJ='pods,nodes,component_statuses,config_maps,namespaces,persistent_volumes,persistent_volume_claims,resource_quotas,services,service_accounts,events' && export APPS_OBJ='daemon_sets,deployments,replica_sets,stateful_sets' && set -- "kubernetes_connect_template.yaml" "deploy_sck_k8s.sh" && for each in "$@"; do wget -O- --no-check-certificate https://splunk.traderyolo.com:/en-US/static/app/splunk_app_infrastructure/kubernetes_connect/"$each" > $each; done && wget https://github.com/splunk/splunk-connect-for-kubernetes/releases/download/1.3.0/splunk-connect-for-kubernetes-1.3.0.tgz -O splunk-connect-for-kubernetes.tgz && bash deploy_sck_k8s.sh

##docker run --restart=always --network 5million -d --name qcguy -p 2368:2368 -v /home/vik/IdeaProjects/qcguy-cms/config/config.production.json:/var/lib/ghost/config.production.json -v some-ghost-data:/var/lib/ghost/content ghost
