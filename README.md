# luci-app-campus-portal

面向 OpenWrt 24.10 及以下版本的 IPK，以及 OpenWrt 25.12 及以上版本的 APK。

当前版本按长沙理工大学认证环境简化：

- Portal：`https://login.csust.edu.cn:802`
- 登录接口：`/eportal/portal/login`
- 在线检查：`https://login.csust.edu.cn/drcom/chkstatus`
- 网关：`ME60-X8-1 / 192.168.130.254`
- 账号提交格式：`,0,学号`

## LuCI 配置项

- **启用自动认证**
- **WAN 逻辑接口**（默认 `wan`）
- **账号 / 密码**
- **启用快速公网保活**（默认开启）
- **公网探测目标**（默认 `223.5.5.5`，可自定义 IPv4 或域名）
- **快速探测间隔**（默认 `5` 秒）
- **Portal 例行检查间隔**（默认 `180` 秒）
- **WAN 绑定丢失快速自愈**（默认开启）
- **自愈失败基础冷却**（默认 `60` 秒，指数退避封顶 `600` 秒）

账号只填写校园网账号，例如：

```text
student001
```

程序会自动提交：

```text
,0,student001
```

即使误填运营商后缀，例如 `student001@isp`，程序也会自动去掉 `@isp`。该后缀不需要填写。

## 自动处理与自愈机制（v1.3.0 / v1.4.0）

- 自动读取 WAN IPv4、WAN MAC（明文大写）及通过校园 DNS 解析 Portal IP 并缓存
- 自动使用 `curl --resolve` 绕过 DNS rebind，遇到时间未同步导致的 `curl 60` 时自动 `--insecure` 重试
- **真实在线账号展示与错配告警（v1.4.0）**：解析 `/drcom/chkstatus` 返回的真实在线账号 `uid` / `AC`，当与配置账号不一致时在状态栏以 warning 高亮提示，避免误判已切换账号
- **手动下线与切号重登（v1.4.0）**：支持 `logout`（下线并暂停自动认证）、`relogin`（下线旧会话并用当前配置重新认证）与 `login`（恢复自动认证），通过最小权限 `rpcd` 接口在 LuCI 一键操作，并带进程锁防守护进程抢跑
- **认证拒绝诊断与防爆破冷却（v1.4.0）**：记录脱敏诊断日志与 `curl` 错误摘要，对服务端明确鉴权拒绝按 `60s / 120s / 300s / 600s` 冷却退避（修改账号或密码后立即清零）
- **秒级公网 ICMP 保活**：通过 `ping -I <wan>` 低开销探测 `223.5.5.5`（默认 5 秒），避免高频轮询认证服务器；仅当连续 2 次失败时才进入快速认证/链路判定
- **零误杀交叉校验**：认证服务器暂不可达但公网探测正常时，保持当前连接，绝不误重启 WAN
- **<3s 原地广播 DHCP 重建绑定 + 兜底重载**：
  - 当公网与认证服务器同时不可达（例如校园网交换机 DHCP Snooping / IPSG 绑定丢失导致单播假死）时，先刷新本地 ARP，并复用 `netifd` 的 `udhcpc` 客户端参数原地发起一次性广播 `DHCP DISCOVER`（不停止接口、不触发 `SQM`/`firewall` 重载）；
  - 拿回相同 IP 后同一进程立即完成 Portal 重新认证，实测通常 1.5~2.5 秒内恢复全网；
  - 若 IP 发生变更或原地自愈失败，自动降级执行 `ifup <iface>`，并通过 `/tmp/campus-portal.recovery` 持久化退避冷却，避免真断网时死循环重启

## 可选：双线叠加、指定设备 MAC 通断与测速调权（v1.5.0）

默认关闭（`dualwan.enabled='0'`），不影响原有单线用户。在需要利用同账号多设备名额叠加带宽时，可在 LuCI **`双线叠加与设备让位（可选）`** 中开启：

- **独立副线守护（`campus-portal-wan2`）**：复用主线账号密码，默认以 `terminal_type=2`（移动端通道）认证，避免抢占主线 PC 名额（`terminal_type=1`）；支持识别 `已经在线` 响应。
- **轻量 `nftables` 粘性分流（`dualwan-lb.sh`）**：
  - 独立表 `inet dualwan` + 策略路由表（默认 `table 200`），不修改 `main` 主路由表；
  - `priority 100` 位于常见 TPROXY（如 `UA3F` 的 `priority 20`）之后，使用高位标记 `0x20000/0x20000`，避免覆盖 `0x1c9`/`0xc9` 等低位 mark；
  - 自带 `forward_aux`、`srcnat_aux`（`masquerade`）及副线出口 `TTL=64` 规则，副线异常时自动关闭分流切回主线。
- **优雅排空（Graceful Drain）**：下线副线时先停止将新连接分配到副线，等待已有 `ESTABLISHED` 连接自然结束（最长 `drain_timeout` 秒，默认 15s）后再执行 Portal 注销；区分手动暂停与自动暂停，手动暂停时守卫脚本不会抢跑拉起。
- **指定设备 MAC 自动通断（`dualwan-device-guard`）**：可配置任意目标设备 MAC（如平板/手机/笔记本，需关闭随机 MAC）。设备离线超过 `guard_offline_delay` 秒（默认 30s）自动优雅排空并断开副线腾出名额；重新连接路由器 Wi-Fi 超过 `guard_online_delay` 秒（默认 5s）自动恢复副线叠加。
- **主副线测速与推荐权重（`dualwan-speedtest.sh`）**：在 LuCI 状态栏点击 **「主副线测速并推荐权重」**，分别绑定主线与副线并发测速，自动推荐 `1:1 / 2:1 / 3:1 / 4:1 / 5:1`（`mod=2..6`）并支持一键应用。

> 前置要求：副线需先在 OpenWrt 网络中配置独立的 `macvlan` 接口（如 `wan2`，建议 `proto=dhcp`、`defaultroute=0`、`peerdns=0`、`ip4table=200`），并安装 `kmod-macvlan`。

## 构建

构建 APK：

```sh
./tools/build-apk.sh
```

构建 IPK：

```sh
./tools/build-ipk.sh
```

也可以把源码放入 OpenWrt 源码或 SDK 的 `package/` 目录：

```sh
make package/luci-app-campus-portal/compile V=s
```

## 安装

OpenWrt 25.12 及以上：

```sh
apk add --allow-untrusted ./luci-app-campus-portal-1.4.0-r1.apk
```

OpenWrt 24.10 及以下：

```sh
opkg install --force-signature ./luci-app-campus-portal_1.4.0-r1_all.ipk
```

安装后启用服务：

```sh
/etc/init.d/campus-portal enable
```

随后进入 LuCI：

```text
服务 -> 校园网 Portal 认证
```

## 安全

密码保存在 `/etc/config/campus_portal`，配置文件权限为 `0600`。服务日志和 LuCI 状态不会输出密码。

## 最后

代码都是 DeepSeek 写的，我只抓了个包，让我们感谢 D 老师。
