#!/bin/bash
# pod-egress-guard.sh — keep pods off the home LAN (SEC-ISO: tenant isolation).
#
# WHAT: inside the minikube NODE, a private iptables chain (STEP0-POD-EGRESS) jumped to from
#       the top of FORWARD drops NEW connections from the pod CIDR (10.244.0.0/16) to the LAN
#       (192.168.50.0/24). Pods can still reach the internet, other pods/services, the registry
#       (public name -> hairpin, destination is the public IP, not the LAN) and the dev box's
#       ollama (10.10.10.2, a different subnet).
#
# WHY:  a compromised tenant pod could otherwise reach every LAN device — the backup NAS
#       (NFS :2049), the router admin page, other machines. Pod egress is MASQUERADEd to the
#       host's LAN address, so restricting a LAN-side service to "the host" does NOT exclude
#       pods; the block has to sit where pod traffic is still distinguishable.
#
# ⚠️ DESIGN POINTS THAT LOOK LIKE STYLE AND ARE NOT
#    1. IN THE NODE, NOT THE HOST. By the time pod traffic reaches the host's DOCKER-USER chain
#       it has been masqueraded to the node's address (172.16.238.2), identical to the node's
#       own traffic. A host rule keyed on that source would block both. In the node the source is
#       still the pod IP.
#    2. OWN CHAIN JUMPED FROM FORWARD POSITION 1, NOT a rule in DOCKER-USER. The node's FORWARD
#       chain consults KUBE-FORWARD and CNI-FORWARD (per-pod `-s <ip> -j ACCEPT`) BEFORE
#       DOCKER-USER, so a rule placed there is dead code. Ordering is checked by --status.
#    3. ONLY `--ctstate NEW`: replies to anything the LAN initiates toward a pod keep working.
#    4. THE RULES LIVE IN THE NODE'S NETNS AND DIE WITH THE NODE CONTAINER. Unlike the host-side
#       guards there is no daemon-restart event to hook, so persistence = (a) re-asserted by
#       start-scratch.sh / restart-minikube.sh after `minikube start`, (b) re-asserted by the */10
#       cluster-autostart.sh watchdog (self-heal), (c) a host systemd unit (--install) that waits
#       for the node after boot / docker restart. Every path calls the same idempotent --ensure.
#    5. hostNetwork pods (node-exporter, kube-system) source from the node IP and are not covered;
#       the VAP in k8s/tenant-hardening denies hostNetwork in app namespaces.
#    DNS is safe: CoreDNS forwards to the node's resolver, 172.16.238.1 (the docker bridge).
#
# KNOBS (env): POD_CIDR, LAN_CIDR, LAN_ALLOW (space-separated "ip" or "ip:tcp-port" pairs that
#       are let through ahead of the drop — empty by default; nothing legitimately needs the LAN),
#       NODE_EXEC (default "docker exec minikube"; tests stub it).
#
# ADDING AN EXCEPTION LATER (e.g. the yolo datalake's off-box copy to an operator-mounted NAS):
#       export LAN_ALLOW="192.168.50.X:2049" (or a bare IP) in the environment of every caller —
#       simplest is a LAN_ALLOW=... line in STEP0's gitignored .env, which this script sources
#       when present — then run ./pod-egress-guard.sh --ensure. The allow rule is scoped to the pod
#       CIDR + that one address (+ optional tcp port) and sits ahead of the drop.
#
# USAGE:  ./pod-egress-guard.sh [--ensure]   apply idempotently (default; no root needed)
#         ./pod-egress-guard.sh --status     read-only: 0 enforced, 1 not enforced, 2 node unreachable
#         ./pod-egress-guard.sh --dry-run    print what --ensure would do
#         sudo ./pod-egress-guard.sh --install | --remove   host systemd unit that re-applies at boot
#         ./pod-egress-guard.sh --remove-rules              take the rules out of the node
set -u

POD_CIDR="${POD_CIDR:-10.244.0.0/16}"
LAN_CIDR="${LAN_CIDR:-192.168.50.0/24}"
LAN_ALLOW="${LAN_ALLOW:-}"
NODE_EXEC="${NODE_EXEC:-docker exec minikube}"
CHAIN="STEP0-POD-EGRESS"
COMMENT="tenant-isolation: pods may not reach the home LAN"

[ -f "$(dirname "${BASH_SOURCE[0]}")/.env" ] && [ -z "${LAN_ALLOW:-}" ] && LAN_ALLOW="$(sed -n 's/^LAN_ALLOW=//p' "$(dirname "${BASH_SOURCE[0]}")/.env" | tail -1 | tr -d "'\"")"

SELFDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STABLE_PATH="/usr/local/sbin/step0-pod-egress-guard.sh"
UNIT_NAME="step0-pod-egress-guard.service"
UNIT_PATH="/etc/systemd/system/$UNIT_NAME"
DRY=0

log() { echo "pod-egress-guard: $*"; }
ipt() { $NODE_EXEC iptables "$@"; }

node_up() { ipt -S FORWARD >/dev/null 2>&1; }

# The desired rule set for the chain, one iptables argument string per line, in order.
desired_rules() {
  local a ip port
  for a in $LAN_ALLOW; do
    ip="${a%%:*}"; port=""
    [ "$a" != "$ip" ] && port="${a#*:}"
    if [ -n "$port" ]; then
      echo "-s $POD_CIDR -d $ip/32 -p tcp --dport $port -j ACCEPT"
    else
      echo "-s $POD_CIDR -d $ip/32 -j ACCEPT"
    fi
  done
  echo "-s $POD_CIDR -d $LAN_CIDR -m conntrack --ctstate NEW -m comment --comment \"$COMMENT\" -j DROP"
}

jump_first() {   # is the jump the FIRST rule of FORWARD (ahead of CNI/KUBE accepts)?
  [ "$(ipt -S FORWARD 2>/dev/null | grep -E '^-A FORWARD' | head -1)" = "-A FORWARD -j $CHAIN" ]
}

chain_matches() { # does the chain hold exactly the desired rules?
  local have want
  have="$(ipt -S "$CHAIN" 2>/dev/null | grep -E "^-A $CHAIN " | sed "s/^-A $CHAIN //" | tr -d '"')"
  want="$(desired_rules | tr -d '"')"
  [ "$have" = "$want" ]
}

ensure() {
  if ! node_up; then log "minikube node not reachable — nothing applied (will retry)"; return 2; fi
  if jump_first && chain_matches; then log "already enforced"; return 0; fi
  if [ "$DRY" = 1 ]; then
    log "DRYRUN: would (re)build chain $CHAIN with:"; desired_rules | sed 's/^/    /'
    log "DRYRUN: would insert 'FORWARD -j $CHAIN' at position 1"; return 0
  fi
  ipt -N "$CHAIN" 2>/dev/null || true
  # Rebuild the chain atomically enough for a /16 -> LAN drop: flush then append. Between the
  # flush and the appends traffic is merely un-dropped for milliseconds, never wrongly dropped.
  ipt -F "$CHAIN" || return 1
  local r
  while IFS= read -r r; do
    # shellcheck disable=SC2086
    eval "$NODE_EXEC iptables -A $CHAIN $r" || return 1
  done < <(desired_rules)
  # De-dupe then insert the jump at position 1.
  while ipt -D FORWARD -j "$CHAIN" 2>/dev/null; do :; done
  ipt -I FORWARD 1 -j "$CHAIN" || return 1
  log "enforced: $POD_CIDR -> $LAN_CIDR dropped (NEW) in node chain $CHAIN, FORWARD position 1"
}

remove_rules() {
  node_up || { log "node not reachable"; return 2; }
  while ipt -D FORWARD -j "$CHAIN" 2>/dev/null; do :; done
  ipt -F "$CHAIN" 2>/dev/null || true
  ipt -X "$CHAIN" 2>/dev/null || true
  log "rules removed from the node"
}

status() {
  if ! node_up; then echo "node: UNREACHABLE (minikube container down?)"; return 2; fi
  local ok=1
  if jump_first; then echo "jump:  FORWARD position 1 -> $CHAIN"; else echo "jump:  MISSING or not first (CNI-FORWARD would accept pod traffic first)"; ok=0; fi
  if chain_matches; then echo "chain: holds the expected rules"; else echo "chain: DIFFERS from expected (--ensure to repair)"; ok=0; fi
  local drops
  drops="$(ipt -S "$CHAIN" -v 2>/dev/null | head -0; ipt -L "$CHAIN" -n -v -x 2>/dev/null | awk '/DROP/ {print $1" pkts"}' | head -1)"
  [ -n "$drops" ] && echo "hits:  $drops dropped since the node started"
  echo "unit:  $(systemctl is-enabled "$UNIT_NAME" 2>/dev/null || echo not-installed) / $(systemctl is-active "$UNIT_NAME" 2>/dev/null || echo inactive)"
  [ "$ok" = 1 ] && return 0 || return 1
}

need_root() { [ "$(id -u)" -eq 0 ] || { echo "must run as root (use sudo)" >&2; exit 1; }; }

install_unit() {
  need_root
  install -m 0755 "$SELFDIR/$(basename "${BASH_SOURCE[0]}")" "$STABLE_PATH"
  cat > "$UNIT_PATH" <<EOF
[Unit]
# Re-assert the pod->LAN egress block once the minikube node is up (the rules live in the
# node's network namespace and are lost whenever the node container restarts).
Description=Block pod egress to the home LAN (tenant isolation)
After=docker.service
Requires=docker.service
PartOf=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
User=cloud
# The node may still be starting (cold boot): retry for up to ~10 minutes, then give up quietly —
# the */10 cluster-autostart watchdog also re-asserts it.
ExecStart=/bin/bash -c 'for i in \$(seq 1 60); do $STABLE_PATH --ensure && exit 0; sleep 10; done; exit 0'

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable "$UNIT_NAME" >/dev/null
  systemctl restart "$UNIT_NAME" --no-block
  log "systemd unit installed & enabled ($UNIT_PATH)"
}

remove_unit() {
  need_root
  systemctl disable --now "$UNIT_NAME" >/dev/null 2>&1 || true
  rm -f "$UNIT_PATH"; systemctl daemon-reload
  log "systemd unit removed"
}

[ "${PEG_LIB_ONLY:-}" = 1 ] && return 0 2>/dev/null
case "${1:-}" in
  ""|--ensure) ensure ;;
  --dry-run)   DRY=1; ensure ;;
  --status)    status ;;
  --remove-rules) remove_rules ;;
  --install)   install_unit ;;
  --remove)    remove_unit ;;
  *) echo "usage: $0 [--ensure|--status|--dry-run|--remove-rules|--install|--remove]" >&2; exit 1 ;;
esac
