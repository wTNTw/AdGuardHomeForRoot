#!/bin/bash
# Exercises the SNI chain builder in src/scripts/iptables.sh without a kernel.
#
# The rules this test pins down are the ones the SNI fork's own deployment notes
# ask for, and every one of them is invisible when wrong (traffic is still
# handled, just badly):
#
#   * the resolver's own traffic must return before the queue, or its DoH
#     upstream waits for its own verdict;
#   * pure ACKs must return before the queue (measured ~77% of the packets on
#     port 443 on a phone), and the check must know about them or the watchdog
#     rebuilds the chain forever;
#   * sni_filter.drop_quic is "the operator's script decides" on the core side,
#     so UDP on the inspected ports has to be rejected here.
#
# iptables itself is replaced by a stub that records every invocation.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
REPO=$PWD
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

pass=0
fail=0
check() {  # label, condition-command
  if eval "$2"; then pass=$((pass + 1)); echo "PASS  $1"; else fail=$((fail + 1)); echo "FAIL  $1"; fi
}

# The scripts use the `function name()` form, which dash rejects (the device runs
# busybox ash or mksh). Prefer busybox so the test stays close to the device.
if command -v busybox >/dev/null 2>&1; then
  SH="busybox sh"
else
  SH="bash"
fi

# --- stub iptables ---------------------------------------------------------
mkdir -p "$WORK/bin" "$WORK/state" "$WORK/agh/scripts" "$WORK/agh/bin"
cat > "$WORK/bin/iptables-stub" <<'STUB'
#!/bin/sh
name=$(basename "$0")
[ -n "${STUB_LOG:-}" ] && printf '%s %s\n' "$name" "$*" >> "$STUB_LOG"
# drop the -w <n> wait flag, it carries no meaning for the emulation
table=filter
args=""
while [ $# -gt 0 ]; do
  case "$1" in
    -w) shift 2 ;;
    -t) table=$2; shift 2 ;;
    *) args="$args $1"; shift ;;
  esac
done
key() { echo "$STUB_STATE/$name.$table.$1"; }
# shellcheck disable=SC2086
set -- $args
while [ $# -gt 0 ]; do
  case "$1" in
    -N) : > "$(key "$2")"; exit 0 ;;
    -X) rm -f "$(key "$2")"; exit 0 ;;
    -C) exit "${STUB_CHECK_RC:-0}" ;;
    -L)
      # `-L OUTPUT -n --line-numbers` lists jumps; there are none here.
      case "${2:-}" in
        OUTPUT|DROP|ACCEPT|RETURN|-*|FRAG) exit 0 ;;
        "") [ -f "$(key filter)" ] ;;
      esac
      [ -f "$(key "$2")" ] && exit 0 || exit 1
      ;;
  esac
  shift
done
exit 0
STUB
chmod +x "$WORK/bin/iptables-stub"
ln -s "$WORK/bin/iptables-stub" "$WORK/bin/iptables"
ln -s "$WORK/bin/iptables-stub" "$WORK/bin/ip6tables"
cat > "$WORK/bin/getprop" <<'GP'
#!/bin/sh
# English so the assertions can match the log text.
case "$1" in
  persist.sys.locale|ro.product.locale) echo en-US ;;
  *) echo "" ;;
esac
GP
chmod +x "$WORK/bin/getprop"

# --- sandbox copy of the scripts ------------------------------------------
cp "$REPO/src/scripts/base.sh" "$WORK/agh/scripts/base.sh"
cp "$REPO/src/scripts/iptables.sh" "$WORK/agh/scripts/iptables.sh"
sed -i "s#/data/adb/agh/settings.conf#$WORK/agh/settings.conf#; \
        s#/data/adb/agh/scripts/base.sh#$WORK/agh/scripts/base.sh#" \
  "$WORK/agh/scripts/iptables.sh"

cat > "$WORK/agh/settings.conf" <<'CONF'
enable_iptables=true
block_ipv6_dns=false
redir_port=5591
startup_timeout=5
adg_user=root
adg_group=net_raw
ignore_dest_list=""
ignore_src_list=""
block_dot_dns=false
timezone="Asia/Shanghai"
readonly AGH_DIR="__WORK__/agh"
readonly BIN_DIR="$AGH_DIR/bin"
readonly SCRIPT_DIR="$AGH_DIR/scripts"
readonly PID_FILE="$AGH_DIR/bin/agh.pid"
readonly MOD_PATH="__WORK__/mod"
CONF
sed -i "s#__WORK__#$WORK#g" "$WORK/agh/settings.conf"

write_yaml() {  # $1 = drop_quic value
  cat > "$WORK/agh/bin/AdGuardHome.yaml" <<YAML
http:
  address: 127.0.0.1:3000
sni_filter:
  ports:
    - 443
    - 8443
  queue_num: 7
  drop_quic: $1
clients:
  runtime_sources:
    rdns: true
YAML
}

# The queue must look bound by the PID in the pid file.
echo "42" > "$WORK/agh/bin/agh.pid"
printf '    7     42     0 2 65531     0     0      10  1\n' > "$WORK/queue"

run() {  # $1 = action, $2 = STUB_CHECK_RC
  : > "$WORK/log"
  PATH="$WORK/bin:$PATH" \
  STUB_LOG="$WORK/log" STUB_STATE="$WORK/state" STUB_CHECK_RC="$2" \
  SNI_QUEUE_FILE="$WORK/queue" \
    $SH "$WORK/agh/scripts/iptables.sh" "$1" >"$WORK/out" 2>&1
  return $?
}

echo "=== scenario 1: drop_quic true, chain not present"
write_yaml true
rm -f "$WORK/state"/*
run enable 1
rc=$?
check "enable exits 0" "[ $rc -eq 0 ]"

L="$WORK/log"
owner_line=$(grep -n -- "-A AGH_SNI -m owner --uid-owner root --gid-owner net_raw -j RETURN" "$L" | head -1 | cut -d: -f1)
ack443=$(grep -n -- "-A AGH_SNI -p tcp --dport 443 --tcp-flags ALL ACK -j RETURN" "$L" | head -1 | cut -d: -f1)
ack8443=$(grep -n -- "-A AGH_SNI -p tcp --dport 8443 --tcp-flags ALL ACK -j RETURN" "$L" | head -1 | cut -d: -f1)
queue443=$(grep -n -- "-A AGH_SNI -p tcp --dport 443 .*NFQUEUE --queue-num 7 --queue-bypass" "$L" | head -1 | cut -d: -f1)
queue8443=$(grep -n -- "-A AGH_SNI -p tcp --dport 8443 .*NFQUEUE --queue-num 7 --queue-bypass" "$L" | head -1 | cut -d: -f1)

check "resolver owner bypass is installed" "[ -n '$owner_line' ]"
check "pure ACKs are returned on 443" "[ -n '$ack443' ]"
check "pure ACKs are returned on 8443" "[ -n '$ack8443' ]"
check "owner bypass comes before the ACK skip" "[ -n '$owner_line' ] && [ -n '$ack443' ] && [ '$owner_line' -lt '$ack443' ]"
check "ACK skip comes before the NFQUEUE rule (443)" "[ -n '$ack443' ] && [ -n '$queue443' ] && [ '$ack443' -lt '$queue443' ]"
check "ACK skip comes before the NFQUEUE rule (8443)" "[ -n '$ack8443' ] && [ -n '$queue8443' ] && [ '$ack8443' -lt '$queue8443' ]"
check "connbytes window is still applied" "grep -q -- '--connbytes 0:20000' '$L'"

check "QUIC is rejected on 443 (drop_quic)" "grep -q -- '-A AGH_SNI_QUIC -p udp --dport 443 -j REJECT --reject-with icmp-port-unreachable' '$L'"
check "QUIC is rejected on 8443 (drop_quic)" "grep -q -- '-A AGH_SNI_QUIC -p udp --dport 8443 -j REJECT' '$L'"
check "QUIC chain is hooked in OUTPUT" "grep -q -- '-I OUTPUT 1 ! -o lo -p udp --dport 443 -j AGH_SNI_QUIC' '$L'"
check "IPv6 QUIC uses the icmp6 reject type" "grep -q -- '-A AGH_SNI_QUIC6 -p udp --dport 443 -j REJECT --reject-with icmp6-port-unreachable' '$L'"
check "IPv6 SNI chain gets the same two exclusions" "grep -q -- '-A AGH_SNI6 -p tcp --dport 443 --tcp-flags ALL ACK -j RETURN' '$L' && grep -q -- '-A AGH_SNI6 -m owner --uid-owner root --gid-owner net_raw -j RETURN' '$L'"

check "SNI chain is hooked in OUTPUT (tcp 443)" "grep -q -- '-I OUTPUT 1 ! -o lo -p tcp --dport 443 -j AGH_SNI' '$L'"

echo
echo "=== scenario 2: everything already present"
run enable 0
check "a complete chain is left alone" "grep -q 'AGH_SNI chain already exists' '$WORK/out'"
check "no rules are re-added for it" "! grep -q -- '-A AGH_SNI -p tcp --dport 443' '$WORK/log'"

echo
echo "=== scenario 3: drop_quic false"
write_yaml false
rm -f "$WORK/state"/*
run enable 1
check "no QUIC chain is created" "! grep -q 'AGH_SNI_QUIC' '$WORK/log'"

echo
echo "=== scenario 4: disable removes every chain it owns"
run disable 0
for c in AGH_SNI AGH_SNI6 AGH_SNI_QUIC AGH_SNI_QUIC6 ADGUARD_BLOCK_DOT ADGUARD_BLOCK_DOT6; do
  check "disable deletes $c" "grep -q -- '-X $c' '$WORK/log'"
  # ...in the filter table: -X against the wrong table is a silent no-op,
  # which is exactly the bug this second assertion exists to catch.
  check "$c is gone from the filter table" "[ ! -f '$WORK/state/iptables.filter.$c' ] && [ ! -f '$WORK/state/ip6tables.filter.$c' ]"
done

echo
echo "=== scenario 5: block_dot_dns=true"
sed -i 's/^block_dot_dns=.*/block_dot_dns=true/' "$WORK/agh/settings.conf"
rm -f "$WORK/state"/*
run enable 1
dot_owner=$(grep -n -- "-A ADGUARD_BLOCK_DOT -m owner --uid-owner root --gid-owner net_raw -j RETURN" "$WORK/log" | head -1 | cut -d: -f1)
dot_tcp=$(grep -n -- "-A ADGUARD_BLOCK_DOT -p tcp --dport 853 -j REJECT --reject-with tcp-reset" "$WORK/log" | head -1 | cut -d: -f1)
dot_udp=$(grep -n -- "-A ADGUARD_BLOCK_DOT -p udp --dport 853 -j REJECT --reject-with icmp-port-unreachable" "$WORK/log" | head -1 | cut -d: -f1)
check "the resolver is exempt from the DoT block" "[ -n '$dot_owner' ]"
check "outbound DoT on tcp/853 is reset" "[ -n '$dot_tcp' ]"
check "outbound DoT on udp/853 is refused" "[ -n '$dot_udp' ]"
check "the exemption comes first" "[ -n '$dot_owner' ] && [ -n '$dot_tcp' ] && [ '$dot_owner' -lt '$dot_tcp' ]"
check "tcp and udp are hooked in OUTPUT" "grep -q -- '-I OUTPUT 1 ! -o lo -p tcp --dport 853 -j ADGUARD_BLOCK_DOT' '$WORK/log' && grep -q -- '-I OUTPUT 1 ! -o lo -p udp --dport 853 -j ADGUARD_BLOCK_DOT' '$WORK/log'"
check "IPv6 uses the icmp6 reject type" "grep -q -- '-A ADGUARD_BLOCK_DOT6 -p udp --dport 853 -j REJECT --reject-with icmp6-port-unreachable' '$WORK/log'"

run check 0
check "check accepts the DoT chain while the option is on" "[ $? -eq 0 ]"

echo
echo "=== scenario 6: block_dot_dns turned back off"
sed -i 's/^block_dot_dns=.*/block_dot_dns=false/' "$WORK/agh/settings.conf"
run check 0
check "check reports the leftover chain" "[ $? -ne 0 ]"
run enable 1
check "enable takes the leftover chain down" "grep -q -- '-X ADGUARD_BLOCK_DOT' '$WORK/log'"
check "the DoT chains really are gone" "[ ! -f '$WORK/state/iptables.filter.ADGUARD_BLOCK_DOT' ] && [ ! -f '$WORK/state/ip6tables.filter.ADGUARD_BLOCK_DOT6' ]"

echo
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
