#!/bin/bash
# tests/test-tenant-isolation.sh — tenant-isolation.sh with a FAKE kubectl, plus static checks that
# the policy manifest keeps its invariants (the CEL itself is compiled by `kubectl apply
# --dry-run=server`; enforcement is proven by verify-recovery.sh against the live API).
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; REPO="$(cd "$HERE/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT; fail=0
eq() { if [ "$1" = "$2" ]; then echo "ok: $3"; else echo "FAIL: $3 — got [$1] want [$2]"; fail=1; fi; }
cat > "$T/kubectl" <<'FAKE'
#!/bin/bash
echo "$*" >> "$LOG"
case "$1" in
  get) case "$2" in ns) [ "$3" = yolo-gone ] && exit 1; [ "${4:-}" = -o ] && { echo -n "${LABELV:-}"; exit 0; }; exit 0 ;; *) exit "${VAPRC:-0}" ;; esac ;;
esac
exit 0
FAKE
chmod +x "$T/kubectl"; export LOG="$T/log"
S="$REPO/tenant-isolation.sh"
out="$(KUBECTL="$T/kubectl" TI_NAMESPACES="yolo qcx yolo-gone" "$S" --dry-run)"
echo "$out" | grep -q "label --overwrite ns qcx .*enforce=baseline" && echo "ok: apps get enforce=baseline" || { echo "FAIL: qcx enforce"; fail=1; }
echo "$out" | grep -q "ns yolo .*warn=baseline" && ! echo "$out" | grep -q "ns yolo .*enforce" && echo "ok: yolo is warn/audit only (never enforce)" || { echo "FAIL: yolo labels"; fail=1; }
echo "$out" | grep -q "skip yolo-gone" && echo "ok: missing namespace skipped" || { echo "FAIL: skip"; fail=1; }
eq "$(grep -c 'label' "$T/log" 2>/dev/null)" 0 "dry-run mutated nothing"
KUBECTL="$T/kubectl" TI_NAMESPACES="qcx" VAPRC=1 "$S" --status >/dev/null; eq $? 1 "status: missing VAP -> exit 1"
# static invariants
M="$REPO/k8s/tenant-hardening/tenant-pod-hardening.yaml"
grep -q "yolo-mesh-mint" <(grep -A3 'values:' "$M") && { echo "FAIL: mesh-mint must not be bound"; fail=1; } || echo "ok: yolo-mesh-mint not bound"
eq "$(grep -c 'validationActions: \["Deny"' "$M")" 2 "both bindings Deny"
grep -q "system:serviceaccount:yolo:opsrunner" "$M" && echo "ok: opsrunner policy present" || { echo "FAIL: opsrunner"; fail=1; }
grep -q "'jobs', 'cronjobs'\|\"jobs\", \"cronjobs\"" "$M" && echo "ok: opsrunner policy matches Jobs/CronJobs" || { echo "FAIL: jobs match"; fail=1; }
grep -q "startsWith('mongo-restore-verify-')" "$M" && grep -q "vm.readOnly" "$M" && ! grep -q "yolo-db-snapshots/\*" "$M" && echo "ok: restore test is named, read-only, no wildcard" || { echo "FAIL: restore-test exemption"; fail=1; }
[ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
