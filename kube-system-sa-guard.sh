#!/bin/bash
# kube-system-sa-guard.sh — keep kube-system's `default` ServiceAccount powerless (SEC-KSDEFAULT, 2026-12-08).
#
# WHY: on cluster init minikube runs `elevateKubeSystemPrivileges`, which creates the ClusterRoleBinding
# `minikube-rbac` = cluster-admin -> ServiceAccount kube-system/default. Every pod in kube-system that
# does not name its own SA runs as `default` — here the registry, registry-proxy and the
# nvidia-device-plugin DaemonSet — and gets that token auto-mounted. None of the three talks to the
# Kubernetes API at all (registry serves blobs, registry-proxy forwards a port, the device plugin
# speaks to the kubelet over a unix socket), so the binding gave a full cluster-admin credential to
# pods that need none, the registry among them. Found from the yolo mesh-mint RBAC verify
# (master-prod, 2026-12-08): kube-system:default could create pods in any namespace.
#
# WHAT --ensure DOES (idempotent, cheap no-op when already enforced):
#   1. deletes every ClusterRoleBinding/RoleBinding whose ONLY subject is kube-system:default.
#      A binding that ALSO names someone else is NOT touched (deleting it would strip them too) —
#      it is reported and the run exits 1, so a human looks.
#   2. sets automountServiceAccountToken=false on kube-system/default, so new pods running as it carry
#      no token at all (running pods keep theirs until restarted — harmless once (1) is done).
# Fails CLOSED: if the API cannot be read, it changes nothing and exits 2.
#
# WHY A GUARD AND NOT A ONE-OFF DELETE: minikube re-creates the binding on cluster init (every cold
# rebuild / DR restore), so it is re-asserted by start-scratch.sh + restart-minikube.sh after the addon
# enables, and by the */10 cluster-autostart.sh watchdog (pages when it actually had to re-apply).
# If a future addon genuinely needs API access, give it its OWN ServiceAccount + least-privilege Role;
# do not re-bind kube-system:default.
#
# USAGE: ./kube-system-sa-guard.sh [--ensure] | --status | --dry-run
#   --status exit: 0 enforced · 1 NOT enforced · 2 cannot read the API (read-only)
#   --ensure exit: 0 enforced (prints "already enforced" when nothing changed) · 1 refused/failed · 2 unreadable
set -u
KUBECTL="${KUBECTL:-kubectl}"
NS=kube-system
SA=default
SUBJ="ServiceAccount:$NS/$SA"

# Rows "<kind>|<ns>|<name>|<roleRef.kind>/<roleRef.name>|<subjects comma list>" for every binding that names
# kube-system:default. Exit 2 if the API cannot be listed.
offending_bindings() {
  local crb rb
  crb="$($KUBECTL get clusterrolebindings -o jsonpath='{range .items[*]}ClusterRoleBinding|-|{.metadata.name}|{.roleRef.kind}/{.roleRef.name}|{range .subjects[*]}{.kind}:{.namespace}/{.name},{end}{"\n"}{end}' 2>/dev/null)" || return 2
  rb="$($KUBECTL get rolebindings -A -o jsonpath='{range .items[*]}RoleBinding|{.metadata.namespace}|{.metadata.name}|{.roleRef.kind}/{.roleRef.name}|{range .subjects[*]}{.kind}:{.namespace}/{.name},{end}{"\n"}{end}' 2>/dev/null)" || return 2
  # A RoleBinding subject may omit namespace for a SA in the binding's own namespace — normalise.
  printf '%s\n%s\n' "$crb" "$rb" | awk -F'|' -v s="$SUBJ" -v ns="$NS" -v sa="$SA" '
    NF>=5 { n=split($5, a, ","); hit=0
      for (i=1;i<=n;i++) { if (a[i]==s || ($1=="RoleBinding" && $2==ns && a[i]=="ServiceAccount:/" sa)) hit=1 }
      if (hit) print }'
}

# 0 = only subject is kube-system:default; 1 = shared with others
sole_subject() {
  local subs="${1%,}" s n=0
  IFS=',' read -ra _arr <<<"$subs"
  for s in "${_arr[@]}"; do [ -n "$s" ] && n=$((n+1)); done
  [ "$n" -eq 1 ]
}

automount() { $KUBECTL -n "$NS" get sa "$SA" -o jsonpath='{.automountServiceAccountToken}' 2>/dev/null; }

api_ok() { $KUBECTL -n "$NS" get sa "$SA" >/dev/null 2>&1; }

status() {
  local rows rc bad=0 am kind bns name role subs
  api_ok || { echo "kube-system-sa-guard: cannot read the API — not verified"; return 2; }
  rows="$(offending_bindings)"; rc=$?
  [ "$rc" -eq 2 ] && { echo "kube-system-sa-guard: cannot list bindings — not verified"; return 2; }
  while IFS='|' read -r kind bns name role subs; do
    [ -n "$kind" ] || continue
    local disp="$name"; [ "$kind" = RoleBinding ] && disp="$bns/$name"
    echo "binding: $kind $disp -> $role grants $SUBJ (subjects: ${subs%,})"; bad=1
  done <<<"$rows"
  am="$(automount)"
  if [ "$am" = false ]; then echo "sa:      $NS/$SA automountServiceAccountToken=false"
  else echo "sa:      $NS/$SA automountServiceAccountToken=[${am:-unset}] (want false)"; bad=1; fi
  # Informational: pods still holding a token from before the fix (harmless once no binding exists).
  local stale
  stale="$($KUBECTL -n "$NS" get pods -o jsonpath='{range .items[*]}{.spec.serviceAccountName}{"|"}{.metadata.name}{"|"}{.spec.volumes[*].name}{"\n"}{end}' 2>/dev/null \
           | awk -F'|' -v sa="$SA" '$1==sa && $3 ~ /kube-api-access/ {print $2}' | tr '\n' ' ')"
  [ -n "$stale" ] && echo "info:    pods still mounting a $SA token (restart to drop it): $stale"
  if [ "$bad" = 0 ]; then echo "kube-system-sa-guard: OK — $SUBJ holds no RBAC binding and mounts no token"
  else echo "kube-system-sa-guard: NOT enforced — run ./kube-system-sa-guard.sh --ensure"; fi
  return $bad
}

ensure() {
  local dry="${1:-0}" rows rc changed=0 refused=0 kind bns name role subs
  api_ok || { echo "kube-system-sa-guard: cannot read the API — changing nothing"; return 2; }
  rows="$(offending_bindings)"; rc=$?
  [ "$rc" -eq 2 ] && { echo "kube-system-sa-guard: cannot list bindings — changing nothing"; return 2; }
  while IFS='|' read -r kind bns name role subs; do
    [ -n "$kind" ] || continue
    if ! sole_subject "$subs"; then
      echo "REFUSED: $kind $name -> $role also names other subjects (${subs%,}); not deleting it. Remove $SUBJ from it by hand."
      refused=1; continue
    fi
    local nsarg=(); [ "$kind" = RoleBinding ] && nsarg=(-n "$bns")
    if [ "$dry" = 1 ]; then echo "DRYRUN> $KUBECTL delete ${kind,,} ${nsarg[*]} $name   # $role -> $SUBJ"
    else
      $KUBECTL delete "${kind,,}" "${nsarg[@]}" "$name" >/dev/null || { echo "FAILED: delete $kind $name"; refused=1; continue; }
      echo "re-applied: deleted $kind $name ($role -> $SUBJ)"
    fi
    changed=1
  done <<<"$rows"
  if [ "$(automount)" != false ]; then
    if [ "$dry" = 1 ]; then echo "DRYRUN> $KUBECTL -n $NS patch sa $SA -p '{\"automountServiceAccountToken\":false}'"
    else
      $KUBECTL -n "$NS" patch sa "$SA" -p '{"automountServiceAccountToken":false}' >/dev/null || { echo "FAILED: patch sa $NS/$SA"; return 1; }
      echo "re-applied: $NS/$SA automountServiceAccountToken=false"
    fi
    changed=1
  fi
  [ "$changed" = 0 ] && [ "$refused" = 0 ] && echo "kube-system-sa-guard: already enforced"
  return $refused
}

[ "${KSG_LIB_ONLY:-}" = 1 ] && return 0 2>/dev/null
case "${1:-}" in
  ""|--ensure) ensure 0 ;;
  --dry-run)   ensure 1 ;;
  --status)    status ;;
  *) echo "usage: $0 [--ensure|--status|--dry-run]" >&2; exit 1 ;;
esac
