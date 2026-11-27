# TUIC v5 与 Hysteria 2 高速原理深度研究报告

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

> 为什么在跨太平洋、晚高峰、高延迟或存在随机丢包的网络环境中，**TUIC v5** 与 **Hysteria 2** 的实测吞吐往往能比传统 TCP/TLS 代理快数倍甚至一个数量级？又为什么同一台服务器仅调整 Linux 内核 UDP/TCP 缓冲区就能让 Hysteria 2 / TUIC 提速 **+54% ~ +59%**？

本仓库整理了一份面向网络工程师与自建运维者的深度技术研究报告，结合 **RFC 9000 / RFC 9221 协议规范**、**Brutal / BBR 拥塞控制数学模型**、**Linux 内核 Socket 缓冲机制**以及**跨洲实测数据**，系统拆解 TUIC v5 与 Hysteria 2 “快”的底层原因、适用边界与生产调优方法。

---

## 核心结论速览

| 维度 | 传统 TCP/TLS 代理 (VLESS/VMess/SS) | **TUIC v5** | **Hysteria 2** |
| :--- | :--- | :--- | :--- |
| **传输底座** | TCP + TLS (内核态) | IETF QUIC over UDP (用户态) | IETF QUIC / HTTP/3 over UDP (用户态) |
| **建连握手** | 2~3 RTT (TCP + TLS) | **0-RTT / 1-RTT** (TLS 1.3 会话恢复) | **1-RTT** (HTTP/3 `/auth` 升级) |
| **队头阻塞 (HOL)** | 单连接丢包阻塞全局 | **流级独立**，无跨流队头阻塞 | **流级独立**，无跨流队头阻塞 |
| **默认拥塞控制** | 内核 CUBIC / BBR (丢包敏感) | **用户态 BBR** (模型驱动，低延迟优先) | **Brutal** (速率驱动 + 丢包补偿，抗高丢包) |
| **UDP 转发** | TCP 隧道封装 (易雪崩) | **RFC 9221 Native Datagram** (原生零阻塞) | **RFC 9221 Native Datagram** (原生零阻塞) |
| **核心优势场景** | 抗 UDP QoS 强、极稳兼容 | 极低首字节延迟 (TTFB)、网页/游戏/流媒体 | 高丢包/长距离/晚高峰强行拉满带宽 |
| **主要短板** | 丢包时吞吐按 $1/\sqrt{p}$ 暴跌 | 极端高丢包下略逊于 Brutal；受 UDP QoS 影响 | 需合理配置带宽上限；易受严格 UDP QoS 限速 |

---

## 实测调优亮点（跨洲链路，已脱敏）

在实测中，我们发现**默认 208 KB 的 Linux UDP Socket 缓冲区**会成为高 BDP（带宽延迟积）跨洲链路的隐形天花板。仅通过 `bbr + fq + 增大 rmem_max/wmem_max + 关闭 tcp_slow_start_after_idle` 调优后，同一台服务器在同一时段下载 10 MB 测试负载的实测变化：

| 链路区域（脱敏） | 协议 | 调优前 | 调优后 | 提升 |
| :--- | :--- | :---: | :---: | :---: |
| 美西北部（跨太平洋 ~160ms） | Hysteria 2 | 3.33 MB/s | **5.29 MB/s** | **+59%** |
| 大洋洲（跨洋 ~200ms+） | TUIC v5 | 1.57 MB/s | **2.42 MB/s** | **+54%** |
| 美西南部（已预调优 64 MB 缓冲） | TUIC v5 / AnyTLS | 5.26 ~ 5.33 MB/s | **5.26 ~ 5.33 MB/s** | 跑满基准 |

> 同时实测也揭示了两个常见误区：
> 1. **低 Ping ≠ 高吞吐**：部分近海节点 TTFB 仅 `0.14s`，但单流吞吐被线路限在 `0.3~0.4 MB/s`；盲目用纯延迟 `url-test` 会锁死在慢速节点上。
> 2. **UDP QoS 边界**：部分国内云厂商/运营商对跨境 UDP 有严格限速（甚至压到 `~100 KB/s`），此时需要自动回退至 TCP 协议（如 AnyTLS / VLESS-Reality）。

---

## 仓库目录

* **[REPORT.md](./REPORT.md)**：完整深度研究报告（协议原理、数学模型、内核调优、实测数据、选型决策树）
* **[scripts/sysctl-quic-tuning.sh](./scripts/sysctl-quic-tuning.sh)**：一键式 Linux 内核 QUIC/TUIC/Hysteria2 调优脚本（支持 `--dry-run` 与持久化配置）
* **[scripts/benchmark.sh](./scripts/benchmark.sh)**：可复现的代理 TTFB 与单流吞吐测速脚本

---

## 快速开始

```bash
# 1. 预览内核调优参数（不修改系统）
bash scripts/sysctl-quic-tuning.sh --dry-run

# 2. 在代理服务端应用并持久化调优（需要 root）
sudo bash scripts/sysctl-quic-tuning.sh --buffer-mb 64

# 3. 测速验证本地代理出口
bash scripts/benchmark.sh http://127.0.0.1:7890 10000000
```

## License

[MIT](./LICENSE)
