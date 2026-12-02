#!/bin/bash
# tenant-isolation.sh — keep app namespaces from running host-level workloads (SEC-ISO-01).
#
# TWO LAYERS, because a from-scratch bootstrap creates app namespaces LATE (their Jenkins jobs make
# them, after start-scratch.sh):
#   1. PRIMARY  — k8s/tenant-hardening/tenant-pod-hardening.yaml: ValidatingAdmissionPolicies bound
#      by namespace NAME, so they need no label and no existing namespace. Applied by --ensure.
#   2. SECONDARY — Pod Security Admission labels, applied to whichever app namespaces exist NOW:
#        enforce=baseline, warn+audit=restricted           (all apps except yolo)
#        warn=baseline,   audit=restricted, NO enforce     (yolo: promtail + db-snapshot jobs use
#                                                           hostPath, which baseline forbids; the
#                                                           VAP exempts exactly those, by path+name)
#      Re-run after the app builds (trigger-app-builds.sh) and by the autostart watchdog so a
#      namespace created later still gets labelled. yolo-mesh-mint is NOT touched: it owns its own
#      labels and VAPs and its mint job runs as root.
# `kubectl apply` of an app's namespace.yaml does not strip labels it never declared, so labels
# set here survive redeploys.
#
# USAGE: ./tenant-isolation.sh [--ensure] | --status | --dry-run
#   --status exit: 0 all enforced, 1 something missing (read-only).
set -u
SELFDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MANIFEST="$SELFDIR/k8s/tenant-hardening/tenant-pod-hardening.yaml"
NAMESPACES="${TI_NAMESPACES:-yolo predictonomy dyingpaleblue qcguy qcx aisucks bestrentaladmin ollama}"
KUBECTL="${KUBECTL:-kubectl}"
PSA=pod-security.kubernetes.io

# labels_for <ns> -> space-separated key=value list
labels_for() {
  if [ "$1" = yolo ]; then echo "$PSA/warn=baseline $PSA/audit=restricted"
  else echo "$PSA/enforce=baseline $PSA/warn=restricted $PSA/audit=restricted"; fi
}

ns_exists() { $KUBECTL get ns "$1" >/dev/null 2>&1; }

status() {
  local bad=0 ns kv k v cur
  for p in tenant-pod-hardening opsrunner-restricted; do
    if $KUBECTL get validatingadmissionpolicy "$p" >/dev/null 2>&1; then echo "vap:   $p present"
    else echo "vap:   $p MISSING"; bad=1; fi
  done
  for b in tenant-pod-hardening-apps opsrunner-restricted-yolo; do
    $KUBECTL get validatingadmissionpolicybinding "$b" >/dev/null 2>&1 && echo "bind:  $b present" || { echo "bind:  $b MISSING"; bad=1; }
  done
  for ns in $NAMESPACES; do
    ns_exists "$ns" || { echo "psa:   $ns (namespace not created yet — VAP covers it by name)"; continue; }
    for kv in $(labels_for "$ns"); do
      k="${kv%%=*}"; v="${kv#*=}"
      cur="$($KUBECTL get ns "$ns" -o "jsonpath={.metadata.labels.$(echo "$k" | sed 's/\./\\./g')}" 2>/dev/null)"
      [ "$cur" = "$v" ] || { echo "psa:   $ns $k is [$cur], want [$v]"; bad=1; }
    done
  done
  [ "$bad" = 0 ] && echo "tenant isolation: OK"
  return $bad
}

ensure() {
  local dry="${1:-0}" ns
  if [ "$dry" = 1 ]; then
    echo "DRYRUN> $KUBECTL apply -f $MANIFEST"
  else
    $KUBECTL apply -f "$MANIFEST" || return 1
  fi
  for ns in $NAMESPACES; do
    if ! ns_exists "$ns"; then echo "skip $ns (not created yet)"; continue; fi
    if [ "$dry" = 1 ]; then echo "DRYRUN> $KUBECTL label --overwrite ns $ns $(labels_for "$ns")"
    else $KUBECTL label --overwrite ns "$ns" $(labels_for "$ns") >/dev/null || return 1; echo "labelled $ns"; fi
  done
}

[ "${TI_LIB_ONLY:-}" = 1 ] && return 0 2>/dev/null
case "${1:-}" in
  ""|--ensure) ensure 0 ;;
  --dry-run)   ensure 1 ;;
  --status)    status ;;
  *) echo "usage: $0 [--ensure|--status|--dry-run]" >&2; exit 1 ;;
esac
