#!/usr/bin/env bash
# cluster-autostart.sh — bring the minikube cluster back to HEALTH after a host reboot,
# but ONLY when it was meant to be running. Run by cron (@reboot + */10 watchdog).
#
# WHY: minikube's container ships with restart policy `no`, so a host reboot leaves prod down
# until someone runs `minikube start` (N-0006 #3). Docker IS enabled at boot, so the real fix is
# the container restart policy — this script also enforces it and reconciles k8s health.
#
# DECISION TREE (matches the two operator scenarios):
#   * container RUNNING + k8s healthy        -> nothing to do.
#   * container RUNNING + k8s unhealthy      -> `minikube start` to reconcile (fixes kubeconfig/IP
#                                               drift + unhealthy control plane after an unclean crash).
#   * container EXITED (after a grace window) -> operator ran `minikube stop` => RESPECT it, do nothing.
#   * container ABSENT                        -> a from-scratch rebuild is a HUMAN decision (it implies
#                                               a re-deploy) => ALERT via ntfy, do NOT auto-create.
#   * `minikube start` fails                  -> ALERT via ntfy; NEVER `minikube delete` (destructive).
#
# The intent oracle is Docker's `unless-stopped` policy (enforced below): Docker auto-restarts a
# cluster that was running, and leaves an explicitly-stopped one down — so the container's post-boot
# state already reflects intent. Vault is re-unsealed separately by vault-auto-unseal.sh.
set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:$PATH"

SELFDIR="$(cd "$(dirname "$0")" && pwd)"   # STEP0 repo root
CONTAINER="minikube"
LOGDIR="$SELFDIR/logs"; mkdir -p "$LOGDIR"
LOG="$LOGDIR/cluster-autostart.log"
LOCK="$LOGDIR/.cluster-autostart.lock"
# ntfy alert topic from STEP0/.env (gitignored); env override wins.
NTFY_URL="${NTFY_URL:-$(grep -E '^NTFY_URL=' "$SELFDIR/.env" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"'"'"'' )}"

log(){ echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*" >>"$LOG"; }
ntfy(){ [ -n "${NTFY_URL:-}" ] || return 0; curl -fsS -m 15 -H "Title: $1" -H "Priority: ${3:-high}" -H "Tags: ${4:-rotating_light,cloud}" -d "$2" "$NTFY_URL" >/dev/null 2>&1 || log "WARN: ntfy push failed"; }

# Self-heal Vault secret injection (called once the cluster is confirmed healthy).
# WHY: the Vault agent-injector webhook is failurePolicy=Ignore (fail-open). After a
# reboot every pod restarts roughly together; any Vault-injected workload that comes up
# as a BRAND-NEW pod (e.g. Recreate-strategy Deployments like ollama, or a controller
# that replaces a dead pod) while the injector isn't ready yet is admitted WITHOUT its
# vault-agent-init container, so it crashloops on a missing /vault/secrets/* forever
# (observed: ollama, 2026-06-30). Pods restarted IN PLACE (most Deployments/StatefulSets)
# keep their already-injected spec and are unaffected. Fix: once the injector AND an
# unsealed Vault are ready, find injected workloads whose pod lacks vault-agent-init and
# rollout-restart ONLY those. kubectl via `minikube kubectl --` so it matches the cluster
# version and reuses minikube's kubeconfig (same access model as the minikube calls above).
self_heal_vault_injection() {
  local kc="minikube kubectl --" ready="" i ns pod inject inits okind oname key healed="" pods
  # Need the injector Available AND Vault unsealed (vault-0 readiness reflects unseal),
  # else a restart just yields another un-injected / secret-less pod. Wait up to ~90s;
  # vault-auto-unseal.sh unseals separately and may still be running right after boot.
  for i in $(seq 1 30); do
    if $kc -n vault get deploy vault-agent-injector -o jsonpath='{.status.availableReplicas}' 2>/dev/null | grep -qE '^[1-9]' \
       && [ "$($kc -n vault get pod vault-0 -o jsonpath='{.status.containerStatuses[0].ready}' 2>/dev/null)" = "true" ]; then
      ready=1; break
    fi
    sleep 3
  done
  if [ -z "$ready" ]; then
    log "self-heal: vault-agent-injector or vault-0 not ready after 90s — skipping injection reconcile (vault-auto-unseal.sh may still be unsealing)"
    return 0
  fi
  # One cluster-wide read: per pod -> "ns|name|<agent-inject annotation>|initc1,initc2,".
  # A pod with agent-inject=true but no 'vault-agent-init' init container missed injection.
  pods=$($kc get pods -A -o jsonpath='{range .items[*]}{.metadata.namespace}{"|"}{.metadata.name}{"|"}{.metadata.annotations.vault\.hashicorp\.com/agent-inject}{"|"}{range .spec.initContainers[*]}{.name}{","}{end}{"\n"}{end}' 2>/dev/null)
  while IFS='|' read -r ns pod inject inits; do
    [ "$inject" = "true" ] || continue
    case ",$inits" in *,vault-agent-init,*) continue ;; esac    # already injected -> fine
    okind=$($kc -n "$ns" get pod "$pod" -o jsonpath='{.metadata.ownerReferences[0].kind}' 2>/dev/null)
    oname=$($kc -n "$ns" get pod "$pod" -o jsonpath='{.metadata.ownerReferences[0].name}' 2>/dev/null)
    if [ "$okind" = "ReplicaSet" ]; then   # Deployment pod -> walk RS up to the Deployment
      oname=$($kc -n "$ns" get rs "$oname" -o jsonpath='{.metadata.ownerReferences[0].name}' 2>/dev/null)
      okind=Deployment
    fi
    case "$okind" in Deployment|StatefulSet) ;; *) continue ;; esac   # skip Jobs/bare pods
    [ -n "$oname" ] || continue
    key="$ns/$okind/$oname"
    case " $healed " in *" $key "*) continue ;; esac          # dedupe (multi-replica)
    log "self-heal: $ns/$pod has agent-inject=true but no vault-agent-init -> rollout restart $okind/$oname"
    $kc -n "$ns" rollout restart "$okind/$oname" >>"$LOG" 2>&1 && healed="$healed $key"
  done <<< "$pods"
  if [ -n "$healed" ]; then
    log "self-heal: re-injected ->$healed"
    ntfy "vault-injection self-heal" "Post-reboot: rollout-restarted to restore Vault secret injection for:$healed" default "syringe,cloud"
  else
    log "self-heal: no vault-injection gaps — all injected workloads have vault-agent-init"
  fi
}

# Delete dead Deployment pods (called once the cluster is healthy). Added 2026-11-13.
# WHY: every unclean boot strands pods the ReplicaSet has ALREADY replaced, and nothing ever
# removes them — the kube-controller-manager's terminated-pod GC only starts at 12,500. The
# recurring case: ollama admitted before nvidia-device-plugin re-registers the GPU ->
# `UnexpectedAdmissionError` ("no healthy devices"); the RS spins a replacement that gets the GPU,
# and the rejected pod sits there for good (three of them, 6-27 days old, on 2026-11-13). They
# also keep `KubeContainerWaiting`-style alerts firing on objects that will never run again.
# SCOPE, deliberately narrow: phase=Failed AND owned by a ReplicaSet. Such a pod is never
# restarted (restartPolicy Always only reaches Failed via eviction / admission rejection / node
# loss) and its replacement already exists, so deleting it changes nothing about what runs.
# Job pods are NOT touched: CronJob history limits already bound them, and they are the evidence
# behind every KubeJobFailed alert. The reason is logged before each delete, so the evidence
# outlives the pod. Best-effort: never changes this script's exit code.
self_heal_dead_rs_pods() {
  local kc="minikube kubectl --" rows ns pod owner reason n=0
  rows=$($kc get pods -A --field-selector=status.phase=Failed -o jsonpath='{range .items[*]}{.metadata.namespace}{"|"}{.metadata.name}{"|"}{.metadata.ownerReferences[0].kind}{"|"}{.status.reason}{"\n"}{end}' 2>/dev/null) || return 0
  while IFS='|' read -r ns pod owner reason; do
    [ "$owner" = "ReplicaSet" ] || continue
    log "self-heal: deleting dead pod $ns/$pod (phase=Failed, reason=${reason:-none}; its ReplicaSet already replaced it)"
    $kc -n "$ns" delete pod "$pod" --wait=false >>"$LOG" 2>&1 && n=$((n+1))
  done <<< "$rows"
  [ "$n" -gt 0 ] && log "self-heal: removed $n dead ReplicaSet pod(s)"
  return 0
}

# Keep kubelet's container-log rotation limit above docker's (called once the cluster is healthy).
# WHY: with kubelet on its 10Mi default under docker's 100m json-file max-size, kubelet renames
# every big pod's /var/log/pods symlink every few minutes and promtail re-ships whole files — every
# yolo log line stored 2-3x in Loki (2026-09-14). A warm/bare `minikube start` (step 6) can never add
# the start-line flag to a profile that predates it, and a kubeadm drift reconfigure regenerates
# kubelet's config.yaml, so the */10 watchdog is what makes a regression self-repairing. The script
# is a cheap no-op when the effective value is already right, restarts ONLY kubelet (containers keep
# running) on a mismatch, and fails closed (changes nothing) when it cannot read the value.
# Best-effort: never changes this script's exit code.
self_heal_kubelet_log_rotation() {
  local out rc
  out="$("$SELFDIR/tune-kubelet-log-rotation.sh" 2>&1)"; rc=$?
  case "$out" in
    *"nothing to do"*) return 0 ;;   # the normal */10 case — keep the log quiet
  esac
  printf '%s\n' "$out" | while IFS= read -r l; do log "kubelet-log-rotation: $l"; done
  if [ "$rc" -eq 0 ]; then
    ntfy "kubelet log rotation re-applied" "kubelet containerLogMaxSize was not above docker's max-size; tune-kubelet-log-rotation.sh set it and restarted kubelet (containers kept running). See cluster-autostart.log." default "wrench,cloud"
  elif [ "$rc" -ne 2 ]; then
    # rc 2 = could not read the value (API proxy not ready yet) — transient, retried in 10 min, no page.
    # Anything else is a real refusal/failure that repeats every tick, so page at most once a day.
    local stamp="$LOGDIR/.kubelet-log-rotation-alerted"
    if [ -z "$(find "$stamp" -mmin -1440 2>/dev/null)" ]; then
      touch "$stamp"
      ntfy "kubelet log rotation tune FAILED" "tune-kubelet-log-rotation.sh exited $rc — Loki may be storing duplicate lines. Run ./tune-kubelet-log-rotation.sh --status. See cluster-autostart.log. (Paged at most once a day.)"
    fi
  fi
  return 0
}

# Re-assert the pod->LAN egress block (SEC-ISO). It lives in the node's network namespace, so every
# node restart drops it; this */10 watchdog is what makes that self-repairing. Cheap no-op when
# present. Best-effort: never changes this script's exit code.
self_heal_pod_egress() {
  local out rc
  out="$("$SELFDIR/pod-egress-guard.sh" --ensure 2>&1)"; rc=$?
  case "$out" in *"already enforced"*) return 0 ;; esac
  printf '%s\n' "$out" | while IFS= read -r l; do log "pod-egress: $l"; done
  [ "$rc" -eq 0 ] && ntfy "pod egress block re-applied" "The pod->LAN egress block was missing (node restarted?) and pod-egress-guard.sh re-applied it. See cluster-autostart.log." default "wrench,cloud"
  return 0
}

# Keep kube-system:default powerless (SEC-KSDEFAULT): minikube re-creates the cluster-admin binding
# `minikube-rbac` on cluster init. Quiet no-op when enforced; pages when it had to re-apply, and a
# refusal/failure at most once a day (rc 2 = API not readable yet — transient, no page).
# Best-effort: never changes this script's exit code.
self_heal_kube_system_sa() {
  local out rc
  out="$("$SELFDIR/kube-system-sa-guard.sh" --ensure 2>&1)"; rc=$?
  case "$out" in *"already enforced"*) return 0 ;; esac
  printf '%s\n' "$out" | while IFS= read -r l; do log "kube-system-sa: $l"; done
  if [ "$rc" -eq 0 ]; then
    ntfy "kube-system:default de-privileged again" "Something re-bound kube-system:default (minikube re-creates minikube-rbac on cluster init); kube-system-sa-guard.sh removed it. See cluster-autostart.log." default "wrench,cloud"
  elif [ "$rc" -ne 2 ]; then
    local stamp="$LOGDIR/.kube-system-sa-alerted"
    if [ -z "$(find "$stamp" -mmin -1440 2>/dev/null)" ]; then
      touch "$stamp"
      ntfy "kube-system-sa-guard FAILED" "kube-system-sa-guard.sh exited $rc — kube-system:default may still hold RBAC. Run ./kube-system-sa-guard.sh --status. (Paged at most once a day.)"
    fi
  fi
  return 0
}

# Single instance (the */10 watchdog no-ops while a run is in flight).
exec 9>"$LOCK"; flock -n 9 || exit 0

# 1. Wait for the Docker daemon (boot ordering — @reboot may fire before docker is ready).
for _ in $(seq 1 60); do docker info >/dev/null 2>&1 && break; sleep 2; done
if ! docker info >/dev/null 2>&1; then log "docker daemon not up after 120s — aborting"; ntfy "minikube autostart: docker daemon DOWN" "host up but docker not running after 120s"; exit 1; fi

state="$(docker inspect "$CONTAINER" --format '{{.State.Status}}' 2>/dev/null || echo absent)"

# 2. ABSENT -> from-scratch is a human call (implies re-deploy). Alert, do not auto-create.
if [ "$state" = absent ]; then
  log "minikube container ABSENT — NOT auto-creating (from-scratch rebuild is a human decision; implies redeploy)"
  ntfy "minikube cluster ABSENT after boot" "The minikube container is gone. A from-scratch 'minikube start' (+ redeploy) is needed — left for the operator, not auto-run."
  exit 2
fi

# 3. Enforce the restart policy (minikube resets it to 'no' whenever it recreates the container).
pol="$(docker inspect "$CONTAINER" --format '{{.HostConfig.RestartPolicy.Name}}' 2>/dev/null)"
if [ "$pol" != "unless-stopped" ]; then docker update --restart=unless-stopped "$CONTAINER" >/dev/null 2>&1 && log "re-applied restart=unless-stopped (was '$pol')"; fi

# 4. Grace window: Docker auto-restarts an `unless-stopped` container at daemon start. If it is still
#    not running after the grace, it was explicitly stopped -> respect intent, do nothing.
for _ in $(seq 1 10); do
  state="$(docker inspect "$CONTAINER" --format '{{.State.Status}}' 2>/dev/null)"
  [ "$state" = "running" ] && break
  sleep 3
done
if [ "$state" != "running" ]; then
  log "container is '$state' after grace — intentional stop (or operator maintenance); RESPECTING, not starting"
  exit 0
fi

# 5. Container is running — let k8s self-heal first; only reconcile if it stays unhealthy.
k8s_ok(){ minikube status -o json 2>/dev/null | grep -q '"APIServer":"Running"' && minikube status -o json 2>/dev/null | grep -q '"Kubelet":"Running"'; }
for _ in $(seq 1 40); do k8s_ok && { log "cluster healthy (container up, APIServer+Kubelet Running)"; self_heal_vault_injection; self_heal_kubelet_log_rotation; self_heal_pod_egress; self_heal_kube_system_sa; self_heal_dead_rs_pods; exit 0; }; sleep 3; done

# 6. Up but unhealthy after ~2min -> reconcile with `minikube start` (fixes kubeconfig/IP + control plane).
log "container running but k8s unhealthy after 120s — reconciling with 'minikube start --driver=docker'"
if timeout 360 minikube start --driver=docker >>"$LOG" 2>&1; then
  if k8s_ok; then log "reconcile OK — cluster healthy"; self_heal_vault_injection; self_heal_kubelet_log_rotation; self_heal_pod_egress; self_heal_kube_system_sa; self_heal_dead_rs_pods; ntfy "minikube cluster auto-recovered" "Host rebooted; cluster reconciled to healthy via minikube start." default "white_check_mark,cloud"; exit 0
  else log "minikube start returned but k8s still unhealthy"; ntfy "minikube auto-recover INCOMPLETE" "minikube start ran but APIServer/Kubelet not Running — manual check needed."; exit 1; fi
else
  log "minikube start FAILED — manual recovery needed (possibly from-scratch). NOT auto-deleting."
  ntfy "minikube auto-recover FAILED" "minikube start failed after reboot. Manual recovery needed — see ops/agent/logs/cluster-autostart.log. NOT auto-deleting (data-safe)."
  exit 1
fi
