# Changelog

- 新增 `block_dot_dns`（默认 `false`）：开启后拒绝出站 DNS-over-TLS / DoQ（TCP/UDP `853`），把应用从加密 DNS 挤回被劫持的 53 端口。豁免按凭据生效：以模块 `adg_user:adg_group`（默认 `root:net_raw`）运行的所有进程都不受影响（含 AdGuardHome 自身与同样身份启动的其它解析器），回环地址也排除在外。**开启前必须关闭「私人 DNS」**，否则设备会失去 DNS
- New `block_dot_dns` (off by default): refuses outbound DNS-over-TLS / DoQ (TCP/UDP `853`) so apps fall back to the hijacked port 53. The exemption is by credential: everything running as the module's `adg_user:adg_group` (default `root:net_raw`) is untouched (AdGuardHome itself and any other resolver started the same way), and loopback is excluded too. **Turn Private DNS off before enabling it**, otherwise the device loses DNS
- 该选项的规则会随开关自动建立/拆除，关掉后下一次看门狗检查就会把残留链清掉，无需重启
- Its rules are installed and removed with the switch, and a leftover chain is cleaned up by the next watchdog tick after turning it off, no reboot needed
- 适配 SNI 版核心（`liuzq2002/AdguardHome-Mod`）的入队约定：`AGH_SNI`/`AGH_SNI6` 链现在先放行核心自身流量（否则它的 DoH 上游会被排回自己的队列），再放行纯 ACK，只有带载荷的数据段才进 NFQUEUE。实测手机侧 443 端口约 75% 的包不再进入用户态（`owner 400 / ACK 351 / NFQUEUE 256`）
- Adapt to the packet-queue contract of the SNI core (`liuzq2002/AdguardHome-Mod`): `AGH_SNI`/`AGH_SNI6` now let the core's own traffic through first (its DoH upstreams were being queued back to itself), then pure ACKs, and only segments that carry a payload reach NFQUEUE. Measured on a phone: about 75% of the packets on port 443 no longer leave the kernel (`owner 400 / ACK 351 / NFQUEUE 256`)
- 新增 `sni_filter.drop_quic` 支持：该字段在核心侧只是描述性的（核心日志明确写「由运维脚本决定」），所以模块现在会为被检查的端口拒绝 UDP（`AGH_SNI_QUIC`/`AGH_SNI_QUIC6`，双栈 `REJECT`，内核不支持时回退 `DROP`），并在关闭该选项时自动拆除
- Add `sni_filter.drop_quic` support: the field is descriptive on the core side (it logs that the operator's script decides), so the module now rejects UDP on the inspected ports (`AGH_SNI_QUIC`/`AGH_SNI_QUIC6`, `REJECT` for both families with a `DROP` fallback) and tears the rules down again when the option is turned off
- 核心启动参数加 `--no-check-update`：面板里的「发现新版本」会把官方版覆盖到打过补丁的核心上，SNI 过滤随之消失（核心作者自己的部署说明里就提醒过这一点）
- The core is now started with `--no-check-update`: the panel's "new version available" notice replaces a patched core with the official build and SNI filtering disappears with it (the fork's own deployment notes warn about exactly this)
- `sni_chain_is_complete` 会校验上述两条放行规则，避免守护进程把「只缺放行规则」的链判成完整而永远不补，或反过来反复重建
- `sni_chain_is_complete` verifies both exclusions, so a chain that is merely missing them is not mistaken for complete, and a correct chain is not rebuilt on every watchdog tick
- 新增 `keep_custom_core`（默认 `false`）：设为 `true` 后升级模块不再覆盖 `bin/AdGuardHome`，自编译/换装的核心不会被模块更新悄悄换成官方版
- New `keep_custom_core` (`false` by default): when set to `true` an upgrade no longer overwrites `bin/AdGuardHome`, so a self-built or swapped-in core survives module updates
- `history.log` 达到 256 KiB 后轮转为 `.bak`，不再无限增长（模块管理页会读取该文件）
- `history.log` rotates to `.bak` at 256 KiB instead of growing without bound (the module web UI loads that file)
- 新增 `tests/iptables.test.sh`：用桩替换 iptables，断言 SNI 链规则的内容与顺序、`drop_quic` 行为，以及 `disable` 会拆掉所有自定义链；CI 一并执行
- New `tests/iptables.test.sh`: iptables is stubbed out and the test pins the content and order of the SNI chain rules, the `drop_quic` behaviour, and that `disable` removes every chain this module owns; CI runs it too
