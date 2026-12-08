#!/bin/bash
# tests/test-kube-system-sa-guard.sh — kube-system-sa-guard.sh against a FAKE kubectl.
# Proves: deletes a binding whose sole subject is kube-system:default; REFUSES a shared one; patches the
# SA; is a quiet no-op when enforced; fails closed (exit 2, no mutation) when the API is unreadable;
# --dry-run and --status mutate nothing.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; REPO="$(cd "$HERE/.." && pwd)"
S="$REPO/kube-system-sa-guard.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT; fail=0
eq() { if [ "$1" = "$2" ]; then echo "ok: $3"; else echo "FAIL: $3 — got [$1] want [$2]"; fail=1; fi; }
cat > "$T/kubectl" <<'FAKE'
#!/bin/bash
echo "$*" >> "$LOG"
[ "${API_DOWN:-0}" = 1 ] && exit 1
case "$*" in
  "get clusterrolebindings"*) printf '%b' "${CRBS:-}" ;;
  "get rolebindings"*)        printf '%b' "${RBS:-}" ;;
  *"get sa default -o jsonpath"*) printf '%s' "${AUTOMOUNT:-}" ;;
  *"get sa default"*) : ;;
  *"get pods"*) : ;;
  "delete "*|*" patch "*) : ;;
esac
exit 0
FAKE
chmod +x "$T/kubectl"; export LOG="$T/log" KUBECTL="$T/kubectl"
SOLE='ClusterRoleBinding|-|minikube-rbac|ClusterRole/cluster-admin|ServiceAccount:kube-system/default,\n'
SHARED='ClusterRoleBinding|-|shared|ClusterRole/view|ServiceAccount:kube-system/default,User:/alice,\n'
OTHER='ClusterRoleBinding|-|jenkins-deployer|ClusterRole/cluster-admin|ServiceAccount:jenkins/jenkins-deployer,\n'
RB_IMPLICIT='RoleBinding|kube-system|rb1|Role/r|ServiceAccount:/default,\n'

: > "$LOG"; out="$(CRBS="$SOLE$OTHER" "$S" --ensure)"; rc=$?
eq "$rc" 0 "ensure: sole-subject binding -> rc 0"
grep -q "^delete clusterrolebinding minikube-rbac" "$LOG" && echo "ok: minikube-rbac deleted" || { echo "FAIL: not deleted"; fail=1; }
grep -q "jenkins-deployer" <(grep '^delete' "$LOG") && { echo "FAIL: touched an unrelated binding"; fail=1; } || echo "ok: unrelated binding untouched"
grep -q "patch sa default" "$LOG" && echo "ok: SA automount patched" || { echo "FAIL: no patch"; fail=1; }

: > "$LOG"; out="$(CRBS="$SHARED" AUTOMOUNT=false "$S" --ensure)"; rc=$?
eq "$rc" 1 "ensure: shared binding -> rc 1"
echo "$out" | grep -q REFUSED && echo "ok: shared binding reported REFUSED" || { echo "FAIL: no REFUSED"; fail=1; }
eq "$(grep -c '^delete' "$LOG")" 0 "shared binding NOT deleted"

: > "$LOG"; out="$(RBS="$RB_IMPLICIT" AUTOMOUNT=false "$S" --ensure)"
grep -q "^delete rolebinding -n kube-system rb1" "$LOG" && echo "ok: RoleBinding with implicit-namespace subject caught" || { echo "FAIL: rb1 [$(cat "$LOG")]"; fail=1; }

: > "$LOG"; out="$(AUTOMOUNT=false "$S" --ensure)"; rc=$?
eq "$rc" 0 "ensure: enforced -> rc 0"
echo "$out" | grep -q "already enforced" && echo "ok: quiet no-op says 'already enforced'" || { echo "FAIL: no-op text"; fail=1; }
eq "$(grep -cE '^delete| patch ' "$LOG")" 0 "no-op mutated nothing"

: > "$LOG"; API_DOWN=1 CRBS="$SOLE" "$S" --ensure >/dev/null; eq $? 2 "API down -> ensure rc 2"
eq "$(grep -cE '^delete| patch ' "$LOG")" 0 "API down -> nothing mutated (fail closed)"
API_DOWN=1 "$S" --status >/dev/null; eq $? 2 "API down -> status rc 2"

: > "$LOG"; CRBS="$SOLE" "$S" --dry-run >/dev/null; CRBS="$SOLE" "$S" --status >/dev/null; eq $? 1 "status: offender -> rc 1"
eq "$(grep -cE '^delete| patch ' "$LOG")" 0 "dry-run + status mutated nothing"
AUTOMOUNT=false "$S" --status >/dev/null; eq $? 0 "status: enforced -> rc 0"
CRBS="" AUTOMOUNT="" "$S" --status >/dev/null; eq $? 1 "status: automount unset -> rc 1"

[ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
