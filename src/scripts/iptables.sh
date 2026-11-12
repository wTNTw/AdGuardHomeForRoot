. /data/adb/agh/settings.conf
. /data/adb/agh/scripts/base.sh

iptables_w="iptables -w 64"
ip6tables_w="ip6tables -w 64"

check_ipv6_nat_support() {
  if ! $ip6tables_w -t nat -L >/dev/null 2>&1; then
    # IPv6 NAT is not supported, we cannot use REDIRECT target
    return 1
  fi

  local redirect_ok=false
  if $ip6tables_w -t nat -A PREROUTING -p tcp --dport 65534 -j REDIRECT --to-port 65534 >/dev/null 2>&1; then
    redirect_ok=true
    $ip6tables_w -t nat -D PREROUTING -p tcp --dport 65534 -j REDIRECT --to-port 65534 >/dev/null 2>&1
  fi

  if $redirect_ok; then
    # IPv6 NAT is supported, we can use REDIRECT target
    return 0
  else
    # IPv6 NAT is not supported, we cannot use REDIRECT target
    return 1
  fi
}

chain_is_complete() {
  # A chain can exist and still be useless: it may have been flushed by another
  # tool, or left half-built by a run that failed midway. "the chain exists" is
  # not proof that port 53 is redirected, so verify the rules themselves.
  local iptables_cmd=$1
  local chain_name=$2

  $iptables_cmd -t nat -C $chain_name -m owner --uid-owner $adg_user --gid-owner $adg_group -j RETURN >/dev/null 2>&1 || return 1
  $iptables_cmd -t nat -C $chain_name -p udp --dport 53 -j REDIRECT --to-ports $redir_port >/dev/null 2>&1 || return 1
  $iptables_cmd -t nat -C $chain_name -p tcp --dport 53 -j REDIRECT --to-ports $redir_port >/dev/null 2>&1 || return 1
  $iptables_cmd -t nat -C OUTPUT -j $chain_name >/dev/null 2>&1 || return 1

  return 0
}

enable_iptables_chain() {
  local iptables_cmd=$1
  local chain_name=$2

  if $iptables_cmd -t nat -L $chain_name >/dev/null 2>&1 && chain_is_complete "$iptables_cmd" "$chain_name"; then
    log "$chain_name chain already exists" "$chain_name 链已经存在"
    return 0
  fi

  if $iptables_cmd -t nat -L $chain_name >/dev/null 2>&1; then
    log "Rebuilding incomplete $chain_name chain" "重建不完整的 $chain_name 链"
    $iptables_cmd -t nat -F $chain_name >/dev/null 2>&1
    $iptables_cmd -t nat -D OUTPUT -j $chain_name >/dev/null 2>&1
  else
    log "Creating $chain_name chain and adding rules" "创建 $chain_name 链并添加规则"
    $iptables_cmd -t nat -N $chain_name || return 1
  fi
  $iptables_cmd -t nat -A $chain_name -m owner --uid-owner $adg_user --gid-owner $adg_group -j RETURN || return 1

  for subnet in $ignore_dest_list; do
    if ! $iptables_cmd -t nat -A $chain_name -d $subnet -j RETURN >/dev/null 2>&1; then
      log "Warning: Failed to add bypass for $subnet (DNS resolution likely failed)" "警告：无法为 $subnet 添加绕过规则（可能由于 DNS 解析失败）"
    fi
  done

  for subnet in $ignore_src_list; do
    if ! $iptables_cmd -t nat -A $chain_name -s $subnet -j RETURN >/dev/null 2>&1; then
      log "Warning: Failed to add bypass for source $subnet" "警告：无法为源 $subnet 添加绕过规则"
    fi
  done

  $iptables_cmd -t nat -A $chain_name -p udp --dport 53 -j REDIRECT --to-ports $redir_port || return 1
  $iptables_cmd -t nat -A $chain_name -p tcp --dport 53 -j REDIRECT --to-ports $redir_port || return 1
  $iptables_cmd -t nat -I OUTPUT -j $chain_name || return 1

  log "Applied iptables rules successfully" "成功应用 iptables 规则"
}

disable_iptables_chain() {
  local iptables_cmd=$1
  local chain_name=$2

  log "Deleting $chain_name chain and rules" "删除 $chain_name 链及规则"
  $iptables_cmd -t nat -D OUTPUT -j $chain_name >/dev/null 2>&1
  $iptables_cmd -t nat -F $chain_name >/dev/null 2>&1
  $iptables_cmd -t nat -X $chain_name >/dev/null 2>&1
  return 0
}

add_block_ipv6_dns() {
  if $ip6tables_w -t filter -L ADGUARD_BLOCK_DNS >/dev/null 2>&1; then
    log "ADGUARD_BLOCK_DNS chain already exists" "ADGUARD_BLOCK_DNS 链已经存在"
    if ! $ip6tables_w -t filter -C OUTPUT -j ADGUARD_BLOCK_DNS >/dev/null 2>&1; then
      $ip6tables_w -t filter -I OUTPUT -j ADGUARD_BLOCK_DNS
    fi
    return 0
  fi

  log "Creating ADGUARD_BLOCK_DNS chain and adding rules" "创建 ADGUARD_BLOCK_DNS 链并添加规则"
  $ip6tables_w -t filter -N ADGUARD_BLOCK_DNS || return 1

  # Reject rather than drop. A silently dropped query leaves the client waiting
  # out its full timeout before retrying over IPv4, which surfaces as random
  # "connected, no internet" stalls on IPv6-native carriers (issue #71). An
  # explicit refusal makes the resolver fall back to IPv4 straight away.
  if ! $ip6tables_w -t filter -A ADGUARD_BLOCK_DNS -p udp --dport 53 -j REJECT --reject-with icmp6-port-unreachable 2>/dev/null; then
    log "REJECT unavailable, falling back to DROP for udp" "REJECT 不可用，udp 回退到 DROP"
    $ip6tables_w -t filter -A ADGUARD_BLOCK_DNS -p udp --dport 53 -j DROP || return 1
  fi
  if ! $ip6tables_w -t filter -A ADGUARD_BLOCK_DNS -p tcp --dport 53 -j REJECT --reject-with tcp-reset 2>/dev/null; then
    log "REJECT unavailable, falling back to DROP for tcp" "REJECT 不可用，tcp 回退到 DROP"
    $ip6tables_w -t filter -A ADGUARD_BLOCK_DNS -p tcp --dport 53 -j DROP || return 1
  fi

  $ip6tables_w -t filter -I OUTPUT -j ADGUARD_BLOCK_DNS || return 1

  log "Applied ipv6 iptables rules successfully" "成功应用 ipv6 iptables 规则"
}

del_block_ipv6_dns() {
  log "Deleting ADGUARD_BLOCK_DNS chain and rules" "删除 ADGUARD_BLOCK_DNS 链及规则"
  $ip6tables_w -t filter -D OUTPUT -j ADGUARD_BLOCK_DNS >/dev/null 2>&1
  $ip6tables_w -t filter -F ADGUARD_BLOCK_DNS >/dev/null 2>&1
  $ip6tables_w -t filter -X ADGUARD_BLOCK_DNS >/dev/null 2>&1
  return 0
}

enable_ipv6_iptables() {
  if ! check_ipv6_nat_support; then
    log "IPv6 NAT is not supported, skipping IPv6 DNS hijack" "IPv6 NAT 不支持，跳过 IPv6 DNS 劫持"
    return 0
  fi

  enable_iptables_chain "$ip6tables_w" "ADGUARD_REDIRECT_DNS6"
}

disable_ipv6_iptables() {
  if ! check_ipv6_nat_support; then
    log "IPv6 NAT is not supported, skipping IPv6 DNS hijack cleanup" "IPv6 NAT 不支持，跳过 IPv6 DNS 劫持清理"
    return 0
  fi

  disable_iptables_chain "$ip6tables_w" "ADGUARD_REDIRECT_DNS6"
}

# ---------------------------------------------------------------------------
# DNS-over-TLS blocking (block_dot_dns)
#
# Port 53 is redirected to AdGuard Home, but an app that speaks DoT to a resolver
# on 853 never touches it and silently bypasses every rule. Blocking 853 (and the
# DoQ port, same number) pushes those clients back to plain DNS, which is
# hijacked.
#
# Off by default, and it has a sharp edge worth knowing: Android's Private DNS
# also uses 853, so turning this on while Private DNS is active makes the device
# lose DNS instead of falling back. The docs say to turn Private DNS off anyway;
# this setting just makes forgetting it visible.
#
# The exemption is by credential, not by purpose: every process started with the
# module's adg_user:adg_group is left alone. That covers the core itself (its
# upstream may be a DoT server, tls://1.1.1.1) and any other resolver sharing that
# identity - measured on the test phone, a second resolver module running as
# root:net_raw kept using tls://dns.google untouched while app traffic was
# refused. Loopback is excluded at the jump as well, so a local DoT proxy works.
#
# REJECT rather than DROP: a refused SYN makes the client fall back immediately, a
# dropped one leaves it waiting out the connect timeout.
# ---------------------------------------------------------------------------
DOT_CHAIN="ADGUARD_BLOCK_DOT"
DOT_CHAIN6="ADGUARD_BLOCK_DOT6"

# Is the protocol/port pair refused, in either shape (REJECT preferred, DROP when
# the kernel lacks the reject type)?
dot_reject_present() {  # $1 = cmd, $2 = chain, $3 = proto, $4 = reject type
  $1 -t filter -C "$2" -p "$3" --dport 853 -j REJECT --reject-with "$4" >/dev/null 2>&1 && return 0
  $1 -t filter -C "$2" -p "$3" --dport 853 -j DROP >/dev/null 2>&1 && return 0
  return 1
}

dot_chain_is_complete() {  # $1 = cmd, $2 = chain, $3 = udp reject type
  local cmd=$1 chain=$2 udp_reject=$3

  $cmd -t filter -C "$chain" -m owner --uid-owner $adg_user --gid-owner $adg_group \
    -j RETURN >/dev/null 2>&1 || return 1
  dot_reject_present "$cmd" "$chain" tcp tcp-reset || return 1
  dot_reject_present "$cmd" "$chain" udp "$udp_reject" || return 1
  $cmd -t filter -C OUTPUT '!' -o lo -p tcp --dport 853 -j "$chain" >/dev/null 2>&1 || return 1
  $cmd -t filter -C OUTPUT '!' -o lo -p udp --dport 853 -j "$chain" >/dev/null 2>&1 || return 1
  return 0
}

dot_add_reject() {  # $1 = cmd, $2 = chain, $3 = proto, $4 = reject type
  $1 -t filter -A "$2" -p "$3" --dport 853 -j REJECT --reject-with "$4" 2>/dev/null && return 0
  log "REJECT --reject-with $4 unavailable, falling back to DROP on $3/853" \
    "REJECT --reject-with $4 不可用，$3/853 回退到 DROP"
  $1 -t filter -A "$2" -p "$3" --dport 853 -j DROP
}

enable_dot_chain() {  # $1 = cmd, $2 = chain, $3 = udp reject type
  local cmd=$1 chain=$2 udp_reject=$3

  if dot_chain_is_complete "$cmd" "$chain" "$udp_reject"; then
    log "$chain chain already exists" "$chain 链已经存在"
    return 0
  fi

  delete_chain_jumps "$cmd" "$chain"
  $cmd -t filter -F "$chain" >/dev/null 2>&1
  $cmd -t filter -N "$chain" >/dev/null 2>&1

  $cmd -t filter -A "$chain" -m owner --uid-owner $adg_user --gid-owner $adg_group \
    -j RETURN || return 1
  dot_add_reject "$cmd" "$chain" tcp tcp-reset || return 1
  dot_add_reject "$cmd" "$chain" udp "$udp_reject" || return 1

  # Loopback stays reachable so a local DoT proxy keeps working.
  $cmd -t filter -I OUTPUT 1 '!' -o lo -p tcp --dport 853 -j "$chain" || return 1
  $cmd -t filter -I OUTPUT 1 '!' -o lo -p udp --dport 853 -j "$chain" || return 1

  log "Applied $chain rules, outbound DoT is refused" "成功应用 $chain 规则，已拒绝出站 DoT"
}

enable_dot_block() {
  enable_dot_chain "$iptables_w" "$DOT_CHAIN" "icmp-port-unreachable" || return 1
  enable_dot_chain "$ip6tables_w" "$DOT_CHAIN6" "icmp6-port-unreachable" || return 1
}

disable_dot_block() {
  # disable_filter_chain, not disable_iptables_chain: the latter is hardcoded to
  # the nat table while this chain lives in filter. Using it silently left the
  # rules behind, and the leftover check then reported a broken state forever
  # (caught on device: 12 rules still listed after switching the option off).
  disable_filter_chain "$iptables_w" "$DOT_CHAIN"
  disable_filter_chain "$ip6tables_w" "$DOT_CHAIN6"
  return 0
}

# ---------------------------------------------------------------------------
# SNI hijack (automatic, no configuration)
#
# Upstream AdGuard Home cannot block by TLS SNI; the liuzq2002 fork can
# (filtering.blocking_mode: strong, driven by the sni_filter section). That fork
# deliberately does not touch netfilter itself - it only opens a named queue and
# waits for somebody else to feed it:
#
#   [info] snifilter: waiting for the packets; the netfilter rules are installed
#          by the operator chain=AGH_SNI queue_num=7
#
# So diverting the packets is the module's job. Instead of adding a knob, detect
# the running core: if its config declares sni_filter AND it has actually bound
# the queue, install the rules; otherwise stay completely out of the way, which
# is exactly today's behaviour for the upstream binary.
#
# The chain itself is shaped by what the fork's filter can digest. Two exclusions
# matter, both taken from the fork's own deployment notes:
#
#   * the core's own TLS. Its DoH upstreams live on 443, so without an owner
#     RETURN the resolver queues its own upstream traffic back to itself and
#     waits for its own verdict before it can resolve anything.
#   * pure ACKs. They carry no payload, so the filter has nothing to parse; on the
#     test phone 3416 of 4452 packets on 443 were ACKs (about 77%) and never
#     needed to leave the kernel.
#
# sni_filter.drop_quic is descriptive on the core side - it logs "the operator's
# script decides" and installs nothing - so rejecting UDP on the inspected ports
# is also this script's job, see the QUIC section below.
# ---------------------------------------------------------------------------

SNI_CHAIN="AGH_SNI"
SNI_CHAIN6="AGH_SNI6"
SNI_QUIC_CHAIN="AGH_SNI_QUIC"
SNI_QUIC_CHAIN6="AGH_SNI_QUIC6"
SNI_YAML="$BIN_DIR/AdGuardHome.yaml"
# How much of each connection is inspected. Only the ClientHello matters, so a
# small window keeps the cost near zero while still covering a fragmented hello.
SNI_CONNBYTES="0:20000"
# Overridable so tests/iptables.test.sh can run the chain builder without a
# kernel queue; production never sets it.
SNI_QUEUE_FILE="${SNI_QUEUE_FILE:-/proc/net/netfilter/nfnetlink_queue}"

# Prints "<queue> <drop_quic 0|1> <port> <port> ..." for the running core, or
# returns non-zero when the core has no SNI filter at all. sni_filter.enabled may
# legitimately be false while strong mode keeps the filter alive, so it is only a
# hint; the bound queue below is the actual proof.
sni_params() {
  [ -r "$SNI_YAML" ] || return 1

  awk '
    /^sni_filter:[[:space:]]*$/ { inf = 1; next }
    /^[a-zA-Z_]/                { inf = 0 }
    !inf                        { next }
    /^[[:space:]]*queue_num:/   { q = $2; next }
    /^[[:space:]]*drop_quic:/   { d = $2; next }
    /^[[:space:]]*ports:/       {
      v = $0
      sub(/.*ports:[[:space:]]*/, "", v)
      if (v ~ /\[/) {
        gsub(/[][,]/, " ", v)
        p = p " " v
      }
      next
    }
    /^[[:space:]]*-[[:space:]]*[0-9]+[[:space:]]*$/ { p = p " " $2 }
    END {
      if (q !~ /^[0-9]+$/ || p !~ /[0-9]/) exit 1
      gsub(/[[:space:]]+/, " ", p)
      sub(/^ /, "", p)
      sub(/ $/, "", p)
      # drop_quic is descriptive on the core side: it logs that the operator
      # script decides and installs nothing itself, so it is read here.
      if (d == "true") d = 1; else d = 0
      print q " " d " " p
    }
  ' "$SNI_YAML" 2>/dev/null
}

# Loads SNI_QUEUE / SNI_DROP_QUIC / SNI_PORTS, failing when the core has no SNI
# filter.
#
# Splitting with "set --" instead of ${var%%...} on purpose: this device's
# /system/bin/sh is mksh, which reads a bare "|" inside a ${...} pattern as an
# extglob alternation, so a "|"-separated value silently collapses. busybox sh
# behaves the other way, which makes it an intermittent bug depending on which
# shell happens to run the script. Word splitting is the same in both.
sni_load() {
  local info
  info=$(sni_params) || return 1
  set -- $info
  SNI_QUEUE=$1
  SNI_DROP_QUIC=$2
  shift 2
  SNI_PORTS="$*"
  [ -n "$SNI_QUEUE" ] && [ -n "$SNI_PORTS" ] || return 1
  return 0
}

# Is queue $1 bound by the running AdGuard Home? /proc/net/netfilter/nfnetlink_queue
# holds one line per listener: the queue number, then the netlink port id (which
# is the owning PID). A bound queue is the one signal that cannot lie - it means
# the core really is asking the kernel for those packets.
sni_queue_bound() {
  local pid
  pid=$(cat "$PID_FILE" 2>/dev/null)
  [ -n "$pid" ] || return 1
  [ -r "$SNI_QUEUE_FILE" ] || return 1
  awk -v q="$1" -v p="$pid" '$1 == q && $2 == p { f = 1 } END { exit !f }' \
    "$SNI_QUEUE_FILE" 2>/dev/null
}

# The core binds the queue a few moments after it starts, so give it a window
# instead of racing it.
sni_queue_bound_wait() {
  local i=0
  while [ "$i" -lt 6 ]; do
    sni_queue_bound "$1" && return 0
    sleep 1
    i=$((i + 1))
  done
  return 1
}

# Can this kernel build the rule at all? Probe inside a throw-away chain that no
# hook can reach, so the test cannot affect a single packet. Cheap insurance for
# ROMs built without xt_connbytes or NFQUEUE, where a silently missing rule would
# otherwise look like "SNI blocking does nothing".
sni_kernel_supports() {
  local cmd=$1 ok=1
  $cmd -t filter -N AGH_SNI_PROBE >/dev/null 2>&1 ||
    $cmd -t filter -F AGH_SNI_PROBE >/dev/null 2>&1
  $cmd -t filter -A AGH_SNI_PROBE -p tcp --dport 443 -m connbytes \
    --connbytes "$SNI_CONNBYTES" --connbytes-dir original --connbytes-mode bytes \
    -j NFQUEUE --queue-num 65000 --queue-bypass >/dev/null 2>&1 && ok=0
  $cmd -t filter -F AGH_SNI_PROBE >/dev/null 2>&1
  $cmd -t filter -X AGH_SNI_PROBE >/dev/null 2>&1
  return $ok
}

sni_chain_is_complete() {
  local cmd=$1 chain=$2 queue=$3
  shift 3
  local port

  # The resolver's own TLS must never be queued back to itself: a DoH upstream on
  # port 443 would otherwise make the core wait for its own verdict before it can
  # resolve anything. Upstream's module carries the same RETURN rule.
  $cmd -t filter -C "$chain" -m owner --uid-owner $adg_user --gid-owner $adg_group \
    -j RETURN >/dev/null 2>&1 || return 1

  for port in "$@"; do
    # Pure ACKs carry no payload, so the core has nothing to parse. Returning them
    # before the queue keeps the majority of the packets out of userspace (measured
    # on a phone: 3416 ACKs returned against 1036 queued, about 77%). The rule has
    # to be verified here as well, otherwise a chain that only misses this RETURN
    # looks complete and never gets it.
    $cmd -t filter -C "$chain" -p tcp --dport "$port" --tcp-flags ALL ACK \
      -j RETURN >/dev/null 2>&1 || return 1
    $cmd -t filter -C "$chain" -p tcp --dport "$port" -m connbytes \
      --connbytes "$SNI_CONNBYTES" --connbytes-dir original --connbytes-mode bytes \
      -j NFQUEUE --queue-num "$queue" --queue-bypass >/dev/null 2>&1 || return 1
    $cmd -t filter -C OUTPUT '!' -o lo -p tcp --dport "$port" -j "$chain" >/dev/null 2>&1 || return 1
  done

  return 0
}

# Removes every OUTPUT jump to $chain by line number. Deleting by rule spec would
# need the exact port list a previous run used, and the list may have changed.
delete_chain_jumps() {
  local cmd=$1 chain=$2 num
  while :; do
    num=$($cmd -t filter -L OUTPUT -n --line-numbers 2>/dev/null |
      awk -v c="$chain" '$2 == c { print $1; exit }')
    [ -n "$num" ] || break
    $cmd -t filter -D OUTPUT "$num" >/dev/null 2>&1 || break
  done
  return 0
}

sni_enable_chain() {
  local cmd=$1 chain=$2 queue=$3
  shift 3
  local port

  if sni_chain_is_complete "$cmd" "$chain" "$queue" "$@"; then
    log "$chain chain already exists" "$chain 链已经存在"
    return 0
  fi

  delete_chain_jumps "$cmd" "$chain"
  $cmd -t filter -F "$chain" >/dev/null 2>&1
  $cmd -t filter -N "$chain" >/dev/null 2>&1

  # Order matters and is mirrored by sni_chain_is_complete above: skip our own
  # resolver, then skip pure ACKs, and only then send what is left to the queue.
  $cmd -t filter -A "$chain" -m owner --uid-owner $adg_user --gid-owner $adg_group \
    -j RETURN || return 1

  for port in "$@"; do
    $cmd -t filter -A "$chain" -p tcp --dport "$port" --tcp-flags ALL ACK \
      -j RETURN || return 1
  done

  # connbytes stays on purpose: upstream's module queues every data segment of a
  # long-lived connection (a 10 MB download is ~7000 packets), while the SNI filter
  # only ever looks at the ClientHello. Both limits together are the cheapest
  # combination.
  for port in "$@"; do
    $cmd -t filter -A "$chain" -p tcp --dport "$port" -m connbytes \
      --connbytes "$SNI_CONNBYTES" --connbytes-dir original --connbytes-mode bytes \
      -j NFQUEUE --queue-num "$queue" --queue-bypass || return 1
  done

  # Loopback is left alone so local proxies keep working. One rule per port on
  # purpose: -m multiport is missing on plenty of Android kernels, and a rule
  # that fails to load is invisible - SNI blocking would just look broken.
  #
  # --queue-bypass is not optional either: without it a missing listener turns
  # every TLS connection into a blackhole instead of a no-op.
  for port in "$@"; do
    $cmd -t filter -I OUTPUT 1 '!' -o lo -p tcp --dport "$port" -j "$chain" || return 1
  done

  log "Applied $chain rules (queue $queue)" "成功应用 $chain 规则（队列 $queue）"
}

disable_filter_chain() {
  local cmd=$1 chain=$2
  delete_chain_jumps "$cmd" "$chain"
  $cmd -t filter -F "$chain" >/dev/null 2>&1
  $cmd -t filter -X "$chain" >/dev/null 2>&1
  return 0
}

# ---------------------------------------------------------------------------
# QUIC fallback (sni_filter.drop_quic)
#
# QUIC encrypts the server name, so a QUIC connection can never be inspected. The
# core documents the setting as descriptive - it logs "the operator's script
# decides" and installs no netfilter rules itself - so rejecting UDP on the
# inspected ports is our job, and without it the setting silently does nothing.
#
# REJECT rather than DROP, for the same reason the IPv6 DNS blocking rejects: a
# dropped datagram leaves the client waiting out its timeout before it falls back
# to TCP, which shows up as a stalled page load.
# ---------------------------------------------------------------------------

sni_quic_chain_is_complete() {
  local cmd=$1 chain=$2 reject=$3
  shift 3
  local port

  $cmd -t filter -C "$chain" -m owner --uid-owner $adg_user --gid-owner $adg_group \
    -j RETURN >/dev/null 2>&1 || return 1

  for port in "$@"; do
    # Either shape counts: REJECT when the kernel has the type, DROP as the
    # fallback. Accepting both keeps this check free of a probe chain, which the
    # watchdog would otherwise create every minute.
    if ! $cmd -t filter -C "$chain" -p udp --dport "$port" -j REJECT --reject-with "$reject" >/dev/null 2>&1 &&
      ! $cmd -t filter -C "$chain" -p udp --dport "$port" -j DROP >/dev/null 2>&1; then
      return 1
    fi
    $cmd -t filter -C OUTPUT '!' -o lo -p udp --dport "$port" -j "$chain" >/dev/null 2>&1 || return 1
  done

  return 0
}

sni_enable_quic_chain() {
  local cmd=$1 chain=$2 reject=$3
  shift 3
  local port

  if sni_quic_chain_is_complete "$cmd" "$chain" "$reject" "$@"; then
    log "$chain chain already exists" "$chain 链已经存在"
    return 0
  fi

  delete_chain_jumps "$cmd" "$chain"
  $cmd -t filter -F "$chain" >/dev/null 2>&1
  $cmd -t filter -N "$chain" >/dev/null 2>&1

  $cmd -t filter -A "$chain" -m owner --uid-owner $adg_user --gid-owner $adg_group \
    -j RETURN || return 1

  # One rule per port: -m multiport is missing on plenty of Android kernels, and a
  # rule that fails to load is invisible except as "QUIC still works".
  #
  # The target is spelled out here rather than passed as one string: `-j "REJECT
  # --reject-with icmp-port-unreachable"` is a single argument to iptables, the
  # rule never loads, and the fallback below then silently degrades every client
  # to waiting out its QUIC timeout.
  for port in "$@"; do
    if ! $cmd -t filter -A "$chain" -p udp --dport "$port" -j REJECT --reject-with "$reject" 2>/dev/null; then
      log "REJECT --reject-with $reject unavailable, falling back to DROP on udp/$port" \
        "REJECT --reject-with $reject 不可用，udp/$port 回退到 DROP"
      $cmd -t filter -A "$chain" -p udp --dport "$port" -j DROP || return 1
    fi
  done

  for port in "$@"; do
    $cmd -t filter -I OUTPUT 1 '!' -o lo -p udp --dport "$port" -j "$chain" || return 1
  done

  log "Applied $chain rules, UDP to $* is rejected" "成功应用 $chain 规则，已拒绝到 $* 的 UDP 流量"
}

sni_disable_quic_chains() {
  disable_filter_chain "$iptables_w" "$SNI_QUIC_CHAIN"
  disable_filter_chain "$ip6tables_w" "$SNI_QUIC_CHAIN6"
  return 0
}

enable_sni_hijack() {
  local queue ports

  if ! sni_load; then
    # Upstream AdGuard Home. Nothing to divert, and nothing to complain about.
    log "Core has no SNI filter configured, skipping SNI hijack" "内核未配置 SNI 过滤，跳过 SNI 劫持"
    return 0
  fi
  queue=$SNI_QUEUE
  ports=$SNI_PORTS

  if ! sni_queue_bound_wait "$queue"; then
    log "SNI filter configured but queue $queue is not bound, skipping" "配置了 SNI 过滤但内核未绑定队列 $queue，跳过"
    return 0
  fi

  # QUIC first: it needs no queue, and the queue probe below would otherwise make
  # the fallback conditional on a feature it does not use.
  if [ "$SNI_DROP_QUIC" = 1 ]; then
    sni_enable_quic_chain "$iptables_w" "$SNI_QUIC_CHAIN" "icmp-port-unreachable" $ports ||
      disable_filter_chain "$iptables_w" "$SNI_QUIC_CHAIN"
    sni_enable_quic_chain "$ip6tables_w" "$SNI_QUIC_CHAIN6" "icmp6-port-unreachable" $ports ||
      disable_filter_chain "$ip6tables_w" "$SNI_QUIC_CHAIN6"
  fi

  if ! sni_kernel_supports "$iptables_w"; then
    log "Kernel lacks connbytes/NFQUEUE, skipping SNI hijack" "内核缺少 connbytes/NFQUEUE，跳过 SNI 劫持"
    return 0
  fi

  # SNI hijack is a bonus on top of DNS hijacking: it must never be able to take
  # the working DNS setup down with it.
  if ! sni_enable_chain "$iptables_w" "$SNI_CHAIN" "$queue" $ports; then
    log "Failed to apply SNI rules, rolling back" "SNI 规则应用失败，正在回滚"
    disable_filter_chain "$iptables_w" "$SNI_CHAIN"
    return 0
  fi

  if sni_kernel_supports "$ip6tables_w"; then
    sni_enable_chain "$ip6tables_w" "$SNI_CHAIN6" "$queue" $ports ||
      disable_filter_chain "$ip6tables_w" "$SNI_CHAIN6"
  fi

  return 0
}

disable_sni_hijack() {
  # Unconditional: rules left behind after a settings change or an uninstall
  # would silently keep diverting TLS traffic to a queue nobody reads.
  disable_filter_chain "$iptables_w" "$SNI_CHAIN"
  disable_filter_chain "$ip6tables_w" "$SNI_CHAIN6"
  sni_disable_quic_chains
  return 0
}

case "$1" in
enable)
  log "Enabling iptables and ipv6 DNS blocking if configured" "启用 iptables 和 ipv6 DNS 阻断（如果已配置）"
  enable_iptables_chain "$iptables_w" "ADGUARD_REDIRECT_DNS" || exit 1

  if [ "$block_ipv6_dns" = true ]; then
    log "IPv6 DNS mode: block (REJECT IPv6 DNS traffic)" "IPv6 DNS 模式: block (拒绝 IPv6 DNS 流量)"
    add_block_ipv6_dns || exit 1
  else
    log "IPv6 DNS mode: hijack (NAT REDIRECT to AdGuard Home)" "IPv6 DNS 模式: hijack (劫持 IPv6 到 AdGuard Home)"
    enable_ipv6_iptables || exit 1
  fi

  # Also removes rules left behind by a previous run with the option on, so
  # flipping block_dot_dns=false heals without a reboot.
  if [ "$block_dot_dns" = true ]; then
    log "DoT mode: block (REJECT outbound DNS-over-TLS)" "DoT 模式: block (拒绝出站 DNS-over-TLS)"
    enable_dot_block || exit 1
  else
    disable_dot_block
  fi

  # Last, so a slow queue handshake can never delay getting DNS working.
  enable_sni_hijack
  ;;
disable)
  log "Disabling iptables and ipv6 DNS blocking" "禁用 iptables 和 ipv6 DNS 阻断"
  # First, so no TLS packet can be queued while the rest is being torn down.
  disable_sni_hijack

  disable_iptables_chain "$iptables_w" "ADGUARD_REDIRECT_DNS" || exit 1

  del_block_ipv6_dns || exit 1
  disable_ipv6_iptables || exit 1
  disable_dot_block
  ;;
check)
  # Exit 0 only when the DNS hijack is genuinely in place, so callers can tell
  # "the rules are gone" apart from "the resolver is merely running".
  chain_is_complete "$iptables_w" "ADGUARD_REDIRECT_DNS" || exit 1

  # The IPv6 half is verified in whichever shape the module actually applied:
  # blocking when block_ipv6_dns=true, redirecting when it is false. Skipping the
  # redirect case let the watchdog report "hijack is fine" for a chain that had
  # been flushed by another tool, which is the silent IPv6 bypass this whole
  # check exists to catch.
  if [ "$enable_iptables" = true ]; then
    if [ "$block_ipv6_dns" = true ]; then
      $ip6tables_w -t filter -C OUTPUT -j ADGUARD_BLOCK_DNS >/dev/null 2>&1 || exit 1
    elif check_ipv6_nat_support; then
      chain_is_complete "$ip6tables_w" "ADGUARD_REDIRECT_DNS6" || exit 1
    fi

    # A chain that exists while the option is off is a leftover from when it was
    # on; report it so ensure() can take it back down within one watchdog tick.
    if [ "$block_dot_dns" = true ]; then
      dot_chain_is_complete "$iptables_w" "$DOT_CHAIN" "icmp-port-unreachable" || exit 1
      if $ip6tables_w -t filter -L "$DOT_CHAIN6" >/dev/null 2>&1; then
        dot_chain_is_complete "$ip6tables_w" "$DOT_CHAIN6" "icmp6-port-unreachable" || exit 1
      fi
    elif $iptables_w -t filter -L "$DOT_CHAIN" >/dev/null 2>&1; then
      exit 1
    fi
  fi

  # Only verified while the core actually holds the queue. When it does not, the
  # SNI rules are not supposed to exist and the watchdog has nothing to repair -
  # otherwise it would rebuild them forever.
  if sni_load && sni_queue_bound "$SNI_QUEUE"; then
    # The QUIC fallback does not depend on the queue, only on the setting.
    if [ "$SNI_DROP_QUIC" = 1 ]; then
      sni_quic_chain_is_complete "$iptables_w" "$SNI_QUIC_CHAIN" \
        "icmp-port-unreachable" $SNI_PORTS || exit 1
      if $ip6tables_w -t filter -L "$SNI_QUIC_CHAIN6" >/dev/null 2>&1; then
        sni_quic_chain_is_complete "$ip6tables_w" "$SNI_QUIC_CHAIN6" \
          "icmp6-port-unreachable" $SNI_PORTS || exit 1
      fi
    fi
    sni_chain_is_complete "$iptables_w" "$SNI_CHAIN" "$SNI_QUEUE" $SNI_PORTS || exit 1
    if $ip6tables_w -t filter -L "$SNI_CHAIN6" >/dev/null 2>&1; then
      sni_chain_is_complete "$ip6tables_w" "$SNI_CHAIN6" "$SNI_QUEUE" $SNI_PORTS || exit 1
    fi
  fi

  exit 0
  ;;
*)
  echo "Usage: $0 {enable|disable|check}"
  exit 1
  ;;
esac