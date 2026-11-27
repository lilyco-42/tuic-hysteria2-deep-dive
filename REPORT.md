# 深度研究报告：为什么 TUIC v5 与 Hysteria 2 如此之快？

> **摘要**：本文从传输层数学模型、QUIC 协议规范（RFC 9000 / RFC 9221）、用户态拥塞控制算法（Brutal 与 BBR）、Linux 内核网络缓冲机制以及跨洲实测数据五个维度，系统剖析 **TUIC v5** 与 **Hysteria 2** 在高延迟、高抖动或存在随机丢包的网络环境中显著快于传统 TCP 代理的根本原因，并给出可落地的内核调优参数与生产选型策略。

---

## 目录

1. [第一性原理：为什么传统 TCP 代理在跨境长距离链路上会“雪崩”？](#1-第一性原理为什么传统-tcp-代理在跨境长距离链路上会雪崩)
2. [共同底座：QUIC（RFC 9000）带来的五大结构性红利](#2-共同底座quicrfc-9000带来的五大结构性红利)
3. [Hysteria 2 深度剖析：Brutal 拥塞控制与丢包补偿机制](#3-hysteria-2-深度剖析brutal-拥塞控制与丢包补偿机制)
4. [TUIC v5 深度剖析：0-RTT、原生 UDP Datagram 与用户态 BBR](#4-tuic-v5-深度剖析0-rtt原生-udp-datagram-与用户态-bbr)
5. [TUIC v5 vs Hysteria 2 vs 传统 TCP 代理全景对比](#5-tuic-v5-vs-hysteria-2-vs-传统-tcp-代理全景对比)
6. [隐形天花板与实测验证：为什么 Linux 内核缓冲区能带来 +54% ~ +59% 提速？](#6-隐形天花板与实测验证为什么-linux-内核缓冲区能带来-54--59-提速)
7. [现实边界：UDP QoS、带宽假象与“低 Ping 陷阱”](#7-现实边界udp-qos带宽假象与低-ping-陷阱)
8. [生产环境选型决策树与调优清单](#8-生产环境选型决策树与调优清单)

---

## 1. 第一性原理：为什么传统 TCP 代理在跨境长距离链路上会“雪崩”？

要理解 TUIC 和 Hysteria 2 为什么快，必须先看清传统 TCP 代理（Shadowsocks-TCP、VMess/VLESS over TCP/WS/gRPC）在长距离弱网下的四个根本性物理限制。

### 1.1 Mathis 定律：丢包对传统 TCP 吞吐的毁灭性打击

以 Reno/CUBIC 为代表的传统**基于丢包（Loss-based）**的拥塞控制算法，建立在一个上世纪 80 年代的假设之上：**“任何丢包都意味着路由器队列溢出，发送端必须立即减半发送窗口（cwnd）。”**

根据经典的 **Mathis 定律**，传统 TCP 的最大吞吐量近似满足：

$$\text{Throughput}_{\max} \approx \frac{\text{MSS}}{\text{RTT} \cdot \sqrt{p}} \cdot C$$

其中：
* $\text{MSS}$ 为最大报文段长度（通常约 1460 Bytes）；
* $\text{RTT}$ 为往返时延；
* $p$ 为丢包率；
* $C$ 为常数（约 $0.93 \sim 1.22$）。

代入一个典型的跨太平洋链路数值（$\text{MSS}=1460\text{ B}$，$\text{RTT}=180\text{ ms}$）：
* 当丢包率 $p = 0.1\%$ 时，理论上限约 **2.5 MB/s**；
* 当晚高峰丢包率上升到 $p = 2\%$ 时，吞吐直接腰斩再腰斩，跌至 **~560 KB/s**；
* 若丢包达到 $p = 5\%$，单连接吞吐几乎跌破 **350 KB/s**，即便你的服务器买的是 1 Gbps 带宽也完全用不上。

### 1.2 高带宽延迟积（BDP）与慢启动惩罚

为了填满一条物理管道，在途数据量（In-flight Bytes）必须至少达到**带宽延迟积（Bandwidth-Delay Product, BDP）**：

$$\text{BDP} = \text{Bandwidth} \times \text{RTT}$$

对于一条 **100 Mbps（12.5 MB/s）、RTT = 180 ms** 的跨洋链路：

$$\text{BDP} = 12.5\text{ MB/s} \times 0.18\text{ s} = 2.25\text{ MB}$$

传统 TCP 在新建连接时需要经历：
1. **TCP 3 次握手（1 RTT）** + **TLS 1.3 握手（1~2 RTT）** = **360~540 ms** 才能发出第一个应用字节；
2. 随后进入 **Slow Start（慢启动）**，从 `initcwnd = 10`（约 14.6 KB）开始，每经过 1 个 RTT 翻倍，需要 **7~8 个 RTT（超过 1.3 秒）** 才能爬升到 2.25 MB；
3. 如果连接短暂空闲，Linux 默认的 `tcp_slow_start_after_idle = 1` 还会把好不容易爬上去的窗口**重新打回原型**。

### 1.3 队头阻塞（Head-of-Line Blocking, HOL）

TCP 将所有字节视为一条严格有序的字节流。只要序列号为 $N$ 的单个数据包丢失，即便 $N+1 \dots N+50$ 已经完好到达接收端内核，操作系统也**绝不允许**应用程序读取它们，必须苦等 $N$ 重传并到达。在多路复用（如 HTTP/2、gRPC、smux）场景下，一个丢失的包会把同一条隧道里的所有网页、API 请求、图片加载**全部卡死**。

### 1.4 TCP-over-TCP 灾难

如果代理客户端在单条 TCP 隧道内部承载另一层 TCP 流量，两层 TCP 各自维护重传计时器和拥塞窗口。一旦外层丢包触发延迟飙升，内层 TCP 会误以为丢包并触发重传，把更多重传包塞进已经拥堵的外层隧道，引发正反馈雪崩（TCP Meltdown）。

---

## 2. 共同底座：QUIC（RFC 9000）带来的五大结构性红利

**TUIC v5** 与 **Hysteria 2** 都选择了 **IETF QUIC（运行在 UDP 之上的现代传输协议）** 作为底层基座。仅这一架构选择，就一次性消除了上述大部分结构性瓶颈：

```mermaid
flowchart LR
    subgraph TCP["传统 TCP/TLS 代理"]
        A1["TCP 3次握手 (1 RTT)"] --> A2["TLS 握手 (1~2 RTT)"] --> A3["单一字节流<br/>丢 1 包阻塞全局"]
        A3 --> A4["内核拥塞控制<br/>受限且难定制"]
    end

    subgraph QUIC["TUIC v5 / Hysteria 2 (基于 QUIC/UDP)"]
        B1["QUIC + TLS 1.3 合并握手<br/>(0-RTT / 1-RTT)"] --> B2["多路独立 Stream<br/>流 A 丢包不阻塞流 B/C"]
        B2 --> B3["用户态拥塞控制<br/>(BBR / Brutal 可插拔)"]
        B2 --> B4["RFC 9221 原生 Datagram<br/>UDP 流量零阻塞直传"]
    end
```

1. **握手合并（0-RTT / 1-RTT）**：QUIC 将传输层握手与 TLS 1.3 加密握手融为一体，首次建连仅需 **1 RTT**，会话恢复（Session Resumption）时甚至可达 **0-RTT**，首包延迟直接砍半。
2. **彻底消除跨流队头阻塞**：QUIC 在同一连接内原生支持多个相互独立的逻辑流（Stream）。浏览网页时并行加载的 JS、CSS、API 请求各自走独立 Stream，单个 UDP 包丢失只会暂停对应 Stream，其余请求丝毫不受影响。
3. **用户态可插拔拥塞控制**：因为 QUIC 协议栈运行在用户态（如 `quic-go`、`quinn`），开发者无需修改操作系统内核即可自由实现或替换拥塞控制算法——这正是 Hysteria 2 引入 **Brutal**、TUIC 引入可调 **BBR** 的前提。
4. **RFC 9221 原生不可靠数据报（QUIC Datagram）**：QUIC 允许在加密通道内发送不需要可靠重传的 `DATAGRAM` 帧（Frame Type `0x30`/`0x31`）。转发 DNS、游戏、WebRTC、HTTP/3 等 UDP 流量时，不再需要强行塞进可靠流里忍受重传卡顿。
5. **连接迁移（Connection Migration）**：QUIC 使用 64 位 Connection ID 而非“IP+端口四元组”标识连接，移动设备在 Wi-Fi 与 4G/5G 之间切换时连接不断开、无需重新握手。

---

## 3. Hysteria 2 深度剖析：Brutal 拥塞控制与丢包补偿机制

如果说 QUIC 解决了“结构性延迟”，那么 **Hysteria 2** 之所以在恶劣丢包网络下被称为“暴力拉满带宽的神器”，核心在于其独创的 **Brutal（野蛮）拥塞控制算法**。

### 3.1 设计哲学：把“丢包”与“拥塞”彻底解耦

Brutal 借鉴了 IBM Aspera（FASP）等高速广域网传输协议的思路，彻底抛弃了“靠丢包试探带宽”的传统范式，改为**用户声明目标速率 + 恒定 Pacing 发包**：

1. **握手协商速率**：Hysteria 2 在协议层伪装成标准 HTTP/3 服务器，客户端通过 `POST /auth` 请求头中的 `Hysteria-CC-RX` 字段告知服务端自己的最大接收带宽（`down_mbps` / `up_mbps`）。服务端同样返回自身的接收能力。
2. **动态切换**：若两端协商出了有效带宽值，连接启用 **Brutal**；若未配置带宽（为 0），则自动回退到标准 **BBR**。

### 3.2 Brutal 的核心数学模型：丢包补偿公式

假设你配置了目标带宽 $R_{\text{target}} = 100\text{ Mbps}$，但当前跨境链路存在 $10\%$ 的随机丢包（即确认率 $\text{ackRate} = 0.9$）。如果发送端只按 $100\text{ Mbps}$ 发送，接收端实际有效吞吐只有 $90\text{ Mbps}$，且丢包重传还会挤占正常数据。

Brutal 通过滑动时间窗口持续统计真实收包确认率 $\text{ackRate} \in (0, 1]$，并反向放大物理发包速率 $R_{\text{send}}$，使有效交付速率始终贴近 $R_{\text{target}}$：

$$\text{Effective Throughput} = R_{\text{send}} \times \text{ackRate} \approx R_{\text{target}}$$

$$R_{\text{send}} = \frac{R_{\text{target}}}{\max(\text{ackRate},\ \text{ackRate}_{\min})}$$

其中：
* **安全下限保护（`minAckRate`，典型值为 `0.8`）**：防止链路彻底瘫痪（如 50% 丢包）时发送端无限制倍增发包，引发全网拥塞崩溃或被运营商防火墙判定为 UDP Flood。
* **平滑 Pacing（步调发包）**：Brutal 不是一次性把整个窗口的包瞬间打出去（Burst 极易打爆沿途路由器浅缓冲），而是根据 $R_{\text{send}}$ 计算相邻数据包的精确发送间隔，均匀“泵”入网络，丢失的包则交由 QUIC 的快速重传机制补齐。

### 3.3 为什么 Hysteria 2 体感“快得离谱”？

* **零慢启动、零丢包降速**：只要连接建立，Brutal 几乎立刻以目标速率发包，遇到 5%~15% 的晚高峰随机丢包**完全不降窗**。
* **HTTP/3 伪装与 Salamander 混淆**：未认证的主动探测者只会看到一个普通 HTTP/3 网站；针对深度包检测（DPI）较强的环境，可选配 `Salamander` 混淆器对 UDP 载荷做随机化加扰。

> **代价与注意事项**：Brutal 是一种**非公平（Non-TCP-Friendly）**的激进算法。如果把 `up_mbps`/`down_mbps` 填得远超真实物理带宽，会造成严重的自致丢包（Self-inflicted Loss）与延迟暴涨，甚至触发运营商 UDP QoS 限速。**最佳实践是将参数设为真实物理带宽的 80%~90%**。

---

## 4. TUIC v5 深度剖析：0-RTT、原生 UDP Datagram 与用户态 BBR

与 Hysteria 2 偏重“暴力吞吐”不同，**TUIC v5** 的设计哲学是**极致的协议精简、最低的交互延迟（TTFB）与最贴近现代 IETF 标准的 QUIC 工程实现**。

### 4.1 极简二进制帧与控制/数据分离

TUIC v5 抛弃了 HTTP/3 语义包装，直接将 QUIC 作为原生多路复用传输层，仅定义极少数紧凑的二进制命令帧：
* `Authenticate`（UUID + Password，随首包立即认证，无需额外 RTT）
* `Connect`（映射为独立双向 QUIC Stream，承载 TCP 转发）
* `Packet`（承载 UDP 转发，包含 `ASSOC_ID`、`PKT_ID`、`FRAG_TOTAL`、`FRAG_ID`、目标地址与载荷）
* `Dissociate` / `Heartbeat`

极简的封装意味着更低的 CPU 序列化开销与更少的协议字节膨胀。

### 4.2 0-RTT 极速建连

TUIC v5 深度集成了 QUIC 的 **0-RTT Early Data** 机制：
* 首次握手完成后缓存 TLS 1.3 Session Ticket 与传输参数；
* 后续新建连接或断线重连时，客户端在**第一个 UDP 飞行包（First Flight）**里即可同时携带加密的认证信息与 `Connect`/`Packet` 请求，真正做到**近似 0 ms 的额外握手开销**。
* 这也是为什么在日常网页浏览、API 调用、高频短连接场景下，TUIC 的首字节响应（TTFB）体感往往比任何 TCP 代理甚至 Hysteria 2 还要清脆。

### 4.3 双模式 UDP 转发与内置应用层分片

TUIC v5 提供两种 UDP 转发模式：
1. **`udp_relay_mode = native`（推荐）**：直接映射到 **RFC 9221 QUIC Datagram**。丢包不重传、不阻塞后续 UDP 包，完美契合实时游戏、语音、DNS 与 QUIC-in-QUIC 场景；同时内置了 `FRAG_TOTAL / FRAG_ID` 应用层分片机制，防止超大 UDP 包在复杂 MTU 链路上被静默丢弃。
2. **`udp_relay_mode = quic`**：每个 UDP 包走独立单向 QUIC Stream（可靠传输），仅作为中间盒子拦截 Datagram 帧时的兜底方案。

### 4.4 用户态 BBR：吞吐与延迟的黄金平衡

TUIC v5 默认推荐使用用户态 **BBR（Bottleneck Bandwidth and Round-trip propagation time）**：
* BBR 不把丢包等同于拥塞，而是通过周期性探测**最大交付带宽（BtlBw）**与**最小往返时延（RTprop）**，将链路在途数据量精准控制在 $1 \times \text{BDP}$ 附近；
* 相比 CUBIC：在 1%~5% 随机丢包下依然能保持极高吞吐；
* 相比 Brutal：无需手动填写带宽上限，能自适应网络波动，**不会造成严重的 Bufferbloat（缓冲膨胀）**，对运营商 UDP 限速的触发概率也通常低于配置过激的 Brutal。

---

## 5. TUIC v5 vs Hysteria 2 vs 传统 TCP 代理全景对比

| 对比项 | VLESS / AnyTLS (TCP) | **TUIC v5 (QUIC)** | **Hysteria 2 (QUIC)** |
| :--- | :--- | :--- | :--- |
| **底层协议** | TCP + TLS 1.3 | UDP + IETF QUIC | UDP + QUIC / HTTP/3 |
| **核心加速机制** | 内核 BBR、无双重加密 | 0-RTT + 用户态 BBR + 原生 Datagram | Brutal 固定速率 + 丢包率倒数补偿 |
| **抗丢包能力（1~5%）** | 较弱（CUBIC 暴跌，BBR 尚可） | **强**（BBR 忽略轻中度随机丢包） | **极强**（无视丢包强行维持速率） |
| **抗高丢包能力（5~20%）** | 极弱（几乎不可用） | 中等（BBR 吞吐开始下降） | **极强**（直到触及 `minAckRate` 上限） |
| **首字节延迟 (TTFB)** | 中（需 TCP+TLS 握手） | **极低**（支持 0-RTT） | 低（1-RTT，无队列膨胀时表现优秀） |
| **UDP 转发体验** | 差（TCP-over-UDP 阻塞） | **极佳**（RFC 9221 + 内置分片） | **极佳**（RFC 9221 Datagram） |
| **抗运营商 UDP QoS** | **极强**（纯 TCP 443） | 中等（依赖线路 UDP 策略） | 弱~中等（激进发包易触发 UDP 限速） |
| **配置复杂度** | 低 | 低（无需估算带宽） | 中（需合理配置 `up`/`down` 带宽） |

---

## 6. 隐形天花板与实测验证：为什么 Linux 内核缓冲区能带来 +54% ~ +59% 提速？

很多人在部署完 TUIC 或 Hysteria 2 后发现速度远不如预期，甚至不如普通 TCP。**最常见却最容易被忽略的元凶，是 Linux 内核默认的 UDP Socket 缓冲区大小。**

### 6.1 为什么 208 KB 的默认 `rmem_max` 会锁死 QUIC？

Linux 内核（未调优状态）默认的 `net.core.rmem_max` 和 `net.core.wmem_max` 通常仅为 **`212992` 字节（约 208 KB）**。

对比我们在第 1.2 节算出的跨洋链路 BDP：
* 一条 50 Mbps、RTT = 180 ms 的链路，BDP 约为 **1.125 MB**；
* 一条 100 Mbps、RTT = 180 ms 的链路，BDP 约为 **2.25 MB**。

而 QUIC 是用户态进程通过**单个 UDP Socket** 承载成百上千个并发 Stream 的所有读写。当接收缓冲区只有 208 KB 时：
1. 只要用户态程序（`sing-box` / `hysteria`）在某几毫秒内被 CPU 调度稍有延迟，或者对端以 Brutal/BBR 高速率突发到达，内核 UDP 接收队列瞬间溢出；
2. 内核在协议栈底层直接静默丢包（可在 `/proc/net/snmp` 的 `Udp: RcvbufErrors` 中观察到暴涨）；
3. 对端 QUIC 收到丢包反馈，BBR 误判瓶颈带宽很低，或 Brutal 陷入无意义的疯狂重传，导致实际有效吞吐被锁死。

### 6.2 真实跨洲链路调优前后对比（已脱敏）

我们在真实跨洋 VPS 节点上，针对同一 10 MB CDN 下载测试负载进行了对照实验（测试客户端为本机单连接 `curl`，其余软硬件与路由完全不变，**仅修改服务端 `sysctl` 内核网络参数**）：

#### 调优改动内容
* `net.core.default_qdisc`: `fq_codel` → **`fq`**（配合 BBR 精确 Pacing）
* `net.core.rmem_max` / `wmem_max`: `212992` (208 KB) → **`67108864` (64 MB)**（大洋洲节点设为 32 MB）
* `net.ipv4.tcp_slow_start_after_idle`: `1` → **`0`**
* `net.ipv4.tcp_mtu_probing`: **`1`**

#### 实测结果

| 节点区域（脱敏） | 测试协议 | 调优前下载速度 | 调优后下载速度 | 吞吐提升 | TTFB |
| :--- | :--- | :---: | :---: | :---: | :---: |
| **美西北部（跨太平洋 ~160ms）** | Hysteria 2 | 3.33 MB/s | **5.29 MB/s** | **+59%** | 0.57s |
| **大洋洲（跨洋 ~200ms+）** | TUIC v5 | 1.57 MB/s | **2.42 MB/s** | **+54%** | 0.87s |
| **美西南部（预调优 64MB 缓冲）** | TUIC v5 | 5.33 MB/s | **5.33 MB/s** | 基准对照组 | 0.50s |
| **美西南部（预调优 64MB 缓冲）** | AnyTLS (TCP) | 5.26 MB/s | **5.26 MB/s** | 基准对照组 | 0.55s |

> **结论非常清晰**：在同样物理线路与同一机房商条件下，仅仅解除 Linux 默认 208 KB 缓冲区和 `fq_codel` 的限制，就让跨太平洋 Hysteria 2 与大洋洲 TUIC 获得了 **54% ~ 59%** 的真实吞吐飞跃。

---

## 7. 现实边界：UDP QoS、带宽假象与“低 Ping 陷阱”

协议再先进，也必须服从物理链路与运营商策略的边界。实测中还暴露了两个极具工程价值的反直觉现象：

### 7.1 “低 Ping 陷阱”：延迟最低的节点往往不是最快的节点

在同期实测中，某东亚近海节点与美西节点的对比极具代表性：

| 节点区域（脱敏） | 协议 | 首字节 TTFB | 实测单流吞吐 | 适合用途 |
| :--- | :--- | :---: | :---: | :--- |
| 东亚近海节点 | TUIC v5 | **0.14s** | 0.39 MB/s | 网页交互、聊天、SSH、API 请求 |
| 美西南部节点 | TUIC v5 | 0.50s | **5.33 MB/s** | 4K 视频、大文件下载、镜像拉取 |

如果客户端（Clash / Mihomo / sing-box）仅使用基于 HTTP 204 延迟的 `url-test` 选路，流量会永远被锁死在 **0.14s 但只有 0.39 MB/s** 的近海节点上，造成“测速延迟很绿，但看视频和下载慢如蜗牛”的错觉。

### 7.2 运营商/云厂商的跨境 UDP QoS 限速

在部分国内云厂商 ECS 或校园网/移动晚高峰环境中，出口防火墙会对长连接大流量的跨境 UDP（包括 QUIC、TUIC、Hysteria 2）实施激进的限速（实测某些国内云服务器出向跨境单流会被硬压至 **~100 KB/s**）甚至直接丢弃 UDP 包。

因此，**生产架构绝不能“只部署 UDP 协议”**，而应坚持 **QUIC（TUIC / Hysteria 2）+ 现代 TCP（AnyTLS / VLESS-Reality）双栈互补**：
* 网络通畅或轻中度丢包 → 优先 TUIC v5 / Hysteria 2 享受高吞吐与 0-RTT；
* 遭遇严格 UDP QoS 或防火墙干扰 → 无缝回退至 TCP 443（AnyTLS / VLESS-Reality）。

---

## 8. 生产环境选型决策树与调优清单

### 8.1 协议选型决策树

```mermaid
flowchart TD
    Start["确定网络场景与核心需求"] --> Q1{"当前网络是否存在<br/>严格 UDP QoS / 阻断?"}
    Q1 -- "是 (如部分校园网/政企网/限速云)" --> TCP["首选 TCP 443 协议<br/>AnyTLS / VLESS-Reality + 内核 BBR"]
    Q1 -- "否 (常规宽带/4G/5G)" --> Q2{"链路丢包率是否持续 > 5%<br/>或晚高峰严重拥塞?"}
    Q2 -- "是 (高丢包/跨洋弱网)" --> HY2["首选 Hysteria 2 (Brutal)<br/>带宽设为物理上限的 80%~90%"]
    Q2 -- "否 (低~中丢包)" --> Q3{"主要流量类型?"}
    Q3 -- "网页/API/游戏/综合日常" --> TUIC["首选 TUIC v5<br/>0-RTT + BBR + udp_relay_mode=native"]
    Q3 -- "大文件下载/4K流媒体" --> BOTH["TUIC v5 或 Hysteria 2<br/>策略组按吞吐分级而非仅按 Ping"]
```

### 8.2 服务端 Linux 内核必做调优清单

可使用本仓库提供的 [scripts/sysctl-quic-tuning.sh](./scripts/sysctl-quic-tuning.sh) 一键部署，核心参数如下：

```ini
# 1. 启用 fq 队列调度与 BBR 拥塞控制（对 TCP 代理与系统整体吞吐均有益）
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

# 2. 扩大 Socket 收发缓冲区上限（解决 QUIC/TUIC/Hy2 的 RcvbufErrors 瓶颈）
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.core.rmem_default = 262144
net.core.wmem_default = 262144

# 3. 扩大 TCP 动态缓冲上限并关闭空闲后慢启动重置
net.ipv4.tcp_rmem = 4096 131072 67108864
net.ipv4.tcp_wmem = 4096 131072 67108864
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
```

### 8.3 客户端策略组分流建议

1. **交互组（网页 / API / SSH）**：允许低延迟近海节点优先（TTFB < 200 ms）。
2. **吞吐组（大文件下载 / YouTube / GitHub Release / Docker / HF）**：**不要只按 Ping 排序**，应以真实带宽分级（Exit Tier）把高带宽跨洋节点（TUIC v5 / Hysteria 2）置于 Tier 0。
3. **容错组（稳定优先）**：将 `TCP (AnyTLS / VLESS)` 与 `QUIC (TUIC / Hysteria 2)` 混编，避免单一协议遭遇运营商临时策略调整时断网。

---

## 参考资料

* RFC 9000 — *QUIC: A UDP-Based Multiplexed and Secure Transport*
* RFC 9002 — *QUIC Loss Detection and Congestion Control*
* RFC 9221 — *An Unreliable Datagram Extension to QUIC*
* Hysteria 2 Protocol Specification & Brutal Congestion Control — [hysteria.network](https://v2.hysteria.network/)
* TUIC v5 Protocol Specification — [EAimTY/tuic](https://github.com/EAimTY/tuic)
* Google BBR Congestion Control — Cardwell et al., ACM Queue / IETF ICCRG
