#!/bin/bash
# tests/test-pod-egress-guard.sh — pod-egress-guard.sh against a FAKE node iptables (no root, no cluster).
# The fake keeps chain state in a file and understands the handful of verbs the script uses, so
# ordering (jump first), idempotence, repair, and the allow-exception path are really exercised.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; REPO="$(cd "$HERE/.." && pwd)"
SCRIPT="${PEG_SCRIPT:-$REPO/pod-egress-guard.sh}"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
fail=0
eq() { if [ "$1" = "$2" ]; then echo "ok: $3"; else echo "FAIL: $3 — got [$1] want [$2]"; fail=1; fi; }
cat > "$T/node" <<'FAKE'
#!/bin/bash
# fake `docker exec minikube`: $1 = iptables
[ -f "$ST/down" ] && exit 1
shift; st="$ST/ipt"; touch "$st"
case "$1" in
  -S) if [ "${2:-}" = FORWARD ]; then
        echo "-P FORWARD ACCEPT"; grep '^-A FORWARD ' "$st"; echo "-A FORWARD -m comment --comment cni -j CNI-FORWARD"
      else grep -q "^-N $2\$" "$st" || exit 1; echo "-N $2"; grep "^-A $2 " "$st"; fi ;;
  -N) grep -q "^-N $2\$" "$st" && exit 1; echo "-N $2" >> "$st" ;;
  -F) grep -q "^-N $2\$" "$st" || exit 1; sed -i "/^-A $2 /d" "$st" ;;
  -X) sed -i "/^-N $2\$/d" "$st" ;;
  -A) c="$2"; shift 2; echo "-A $c $*" >> "$st" ;;
  -I) shift 3; echo "-A FORWARD $*" | cat - "$st" > "$st.n"; mv "$st.n" "$st" ;;
  -D) c="$2"; shift 2; line="-A $c $*"; grep -qxF -- "$line" "$st" || exit 1
      grep -vxF -m0 -- "$line" "$st" >/dev/null; awk -v l="$line" 'BEGIN{d=0} !d && $0==l {d=1; next} {print}' "$st" > "$st.n"; mv "$st.n" "$st" ;;
  -L) exit 0 ;;
esac
FAKE
chmod +x "$T/node"
run() { ST="$T" NODE_EXEC="$T/node" "$SCRIPT" "$@" 2>&1; }
export ST="$T"

eq "$(run --status >/dev/null; echo $?)" 1 "fresh node: status = not enforced"
run --dry-run | grep -q DRYRUN && echo "ok: dry-run describes" || { echo "FAIL: dry-run"; fail=1; }
eq "$(grep -c . "$T/ipt" 2>/dev/null)" 0 "dry-run changed nothing"
run --ensure >/dev/null
eq "$(run --status >/dev/null; echo $?)" 0 "after ensure: enforced"
eq "$(head -1 "$T/ipt")" "-A FORWARD -j STEP0-POD-EGRESS" "jump is FIRST in FORWARD"
grep -q -- "-s 10.244.0.0/16 -d 192.168.50.0/24 -m conntrack --ctstate NEW" "$T/ipt" && echo "ok: drop rule is NEW-only pod->LAN" || { echo "FAIL: drop rule"; fail=1; }
before="$(md5sum < "$T/ipt")"; run --ensure | grep -q "already enforced" && echo "ok: idempotent" || { echo "FAIL: idempotent"; fail=1; }
eq "$(md5sum < "$T/ipt")" "$before" "idempotent run changed nothing"
# drift: jump buried, chain emptied -> repaired
sed -i '1d' "$T/ipt"; echo "-A FORWARD -j OTHER" | cat - "$T/ipt" > "$T/x"; mv "$T/x" "$T/ipt"
eq "$(run --status >/dev/null; echo $?)" 1 "jump no longer first -> status FAIL"
run --ensure >/dev/null; eq "$(run --status >/dev/null; echo $?)" 0 "ensure repairs ordering"
eq "$(grep -c -- '-j STEP0-POD-EGRESS' "$T/ipt")" 1 "exactly one jump after repair"
# allow exception
LAN_ALLOW="192.168.50.77:2049" run --ensure >/dev/null
grep -q -- "-d 192.168.50.77/32 -p tcp --dport 2049 -j ACCEPT" "$T/ipt" && echo "ok: LAN_ALLOW adds scoped accept" || { echo "FAIL: allow"; fail=1; }
a=$(grep -n 'ACCEPT' "$T/ipt" | head -1 | cut -d: -f1); d=$(grep -n 'DROP' "$T/ipt" | head -1 | cut -d: -f1)
[ "$a" -lt "$d" ] && echo "ok: allow sits before the drop" || { echo "FAIL: allow order"; fail=1; }
# node down -> exit 2, no crash
touch "$T/down"; eq "$(run --ensure >/dev/null; echo $?)" 2 "node down: ensure exits 2 (retry later)"
eq "$(run --status >/dev/null; echo $?)" 2 "node down: status exits 2"
rm "$T/down"
run --remove-rules >/dev/null; eq "$(grep -c STEP0-POD-EGRESS "$T/ipt")" 0 "remove-rules cleans jump and chain"
[ "$fail" = 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
