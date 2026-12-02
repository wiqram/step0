#!/bin/bash
# tests/test-backup-encryption.sh — the age block of backup-minikube-mnt.sh, with THROWAWAY keys.
# The tar/encrypt section is extracted from the real script (umask 077 … chmod) and run against a
# tiny tree, so what is tested is what cron runs. Real recipient/identity keys are never touched.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; REPO="$(cd "$HERE/.." && pwd)"
B="$REPO/backup-minikube-mnt.sh"; T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT; fail=0
eq() { if [ "$1" = "$2" ]; then echo "ok: $3"; else echo "FAIL: $3 — got [$1] want [$2]"; fail=1; fi; }
command -v age >/dev/null || export PATH="$PATH:$HOME/.local/bin"
age-keygen -o "$T/id.key" 2>/dev/null; pub="$(age-keygen -y "$T/id.key")"
mkdir -p "$T/src" "$T/dest"; echo secret-token > "$T/src/keys.json"
note_warn() { NTFY_WARNINGS="${NTFY_WARNINGS:-} $1"; }
# extract the real section
sed -n '/^umask 077$/,/^if \[ "\$ENCRYPT" != 1 \] || /p' "$B" > "$T/block.sh"
sed -i "s#\$backup_files \$backup_files2 \$backup_files3 \$backup_files4 \$backup_files5 \$backup_files6 \$backup_files7#$T/src#g; s#--exclude='[^']*'##g" "$T/block.sh"
run_block() { ( dest="$T/dest"; archive_file="$1"; ENCRYPT="$2"; AGE_BIN="${3:-$(command -v age)}"; AGE_RECIPIENTS_FILE="$T/rec"
  NTFY_WARNINGS=""; source "$T/block.sh"; echo "rc=$tar_rc"; ); }
echo "$pub" > "$T/rec"
out="$(run_block host-12-07-26.tgz.age 1)"; eq "$(echo "$out" | tail -1)" "rc=0" "encrypted run succeeds"
eq "$(head -c 22 "$T/dest/host-12-07-26.tgz.age")" "age-encryption.org/v1" "output has the age header (not plaintext)"
eq "$(stat -c %a "$T/dest/host-12-07-26.tgz.age")" "600" "archive is 0600"
eq "$(ls "$T/dest" | grep -c partial)" "0" "no .partial left behind"
eq "$(age -d -i "$T/id.key" "$T/dest/host-12-07-26.tgz.age" | tar -xzO --wildcards '*keys.json' 2>/dev/null)" "secret-token" "round trip with the identity"
eq "$(age -d -i <(age-keygen 2>/dev/null) "$T/dest/host-12-07-26.tgz.age" >/dev/null 2>&1; echo $?)" "1" "a different key cannot open it"
# fail closed
out="$(run_block host-12-14-26.tgz.age 1 /nonexistent/age 2>/dev/null)"; eq "$(echo "$out" | tail -1 | grep -cE "rc=(98|99)")" "1" "age missing/unrunnable -> fails closed (rc 98/99)"
eq "$(ls "$T/dest" | grep -c '12-14')" "0" "...and writes NO archive, plaintext or otherwise"
echo "not-a-recipient" > "$T/rec"; out="$(run_block host-12-21-26.tgz.age 1 2>/dev/null)"
eq "$(echo "$out" | tail -1 | grep -c 'rc=0')" "0" "bad recipient -> nonzero"
eq "$(ls "$T/dest" | grep -c '12-21')" "0" "...no archive / partial left"
# plaintext path unchanged
out="$(run_block host-12-28-26.tgz 0)"; eq "$(echo "$out" | tail -1)" "rc=0" "unconfigured: plaintext .tgz still written"
eq "$(stat -c %a "$T/dest/host-12-28-26.tgz")" "600" "...and chmod 0600"
# prune/count patterns accept both
eq "$(grep -c '\\.tgz(\\.age)?\$ \]\]' "$B")" "8" "all prune regexes accept .tgz and .tgz.age"
eq "$(grep -c -- "-\*\.tgz\.age" "$B")" "10" "all globs/counts include .tgz.age"
[ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
