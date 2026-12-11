# KAPOK 出站隧道（tun95）完整说明

> 写给：之后接 ARS / RPS 的新对话（AI 或开发者）。和《KAPOK 接手上下文-2026-12-08》一起看。
> 状态日期：2026-12-08。代码版本：fwf 仓库 main `e9f305e`（tun95 那次提交）。
> 文档只写角色（Owner / 开发者），不写人名；不含任何密钥、token、卡号。

---

## 1. 为什么要有这条隧道

- KAPOK 的 API（沙箱和生产）都启用了 **IP 白名单**。白名单只收**单个 IPv4 地址**，一般最多 5 个；变更要在群里找 KAPOK，以后会有 API 可以改。
- 跑工作台的 Mac mini 走马来西亚 Maxis 宽带（AS9534），出口 IP 是**动态的**。2026-12-08 当天就从 113.211.213.91 变成了 113.211.215.142，KAPOK 随即返回 `403 text/html`。
- 解决办法：Mac 发往 KAPOK 的请求经 SSH 隧道，从宝塔服务器出去。宝塔的出口 IP 是固定的 **111.90.150.207**，白名单只报这一个。
- 备选方案是 Maxis Business 固定 IP（价格没查），现在不需要。

---

## 2. 整体结构

```
Mac mini（fwfbot 用户）                                 宝塔服务器 111.90.150.207              KAPOK
┌────────────────────────────┐                         ┌──────────────────────┐
│ 工作台 / 探针 / 联调脚本    │                         │ sshd（端口 20203）    │
│  kapok.make_client()        │                         │ 账号 kapoktun         │
│   └ https_opener()          │                         │ （只许转发，不能登录） │
│      FWF_KAPOK_CONNECT 有值 │                         │                      │
│      → 连 127.0.0.1:1844x   │                         │                      │
│                             │  SSH（ed25519 钥匙）     │                      │   TLS（端到端）
│ launchd: kapok-tunnel ──────┼────────────────────────▶│ 转发 ────────────────┼──▶ sandbox-open.kapokmumian.com:443
│   127.0.0.1:18443 ──────────┤                         │                      │
│   127.0.0.1:18444 ──────────┤                         │ 转发 ────────────────┼──▶ api.kapokmumian.com:443
└────────────────────────────┘                         └──────────────────────┘
                                                        KAPOK 看到的来源 IP = 111.90.150.207
```

要点：
- **TLS 是 Mac 和 KAPOK 端到端的。** 宝塔只转发加密字节，看不到请求内容（token、卡号密文、签名），也没法冒充 KAPOK：证书按 KAPOK 的真实域名校验。
- 隧道**只管出站**，也就是 Mac → KAPOK。KAPOK → 我们的 **Webhook 推送是反方向的，这条隧道不管**，见第 9 节。

---

## 3. 各部件清单

### 3.1 Mac mini（用户 fwfbot）

| 东西 | 位置 | 说明 |
|---|---|---|
| 隧道私钥 | `~/.ssh/kapok_tunnel` | ed25519，注释 `mac-mini kapok tunnel`。⛔ **永不离开这台 Mac** |
| 隧道公钥 | `~/.ssh/kapok_tunnel.pub` | 已放到宝塔 kapoktun 的 authorized_keys |
| 宝塔主机指纹 | `~/.ssh/known_hosts` | ED25519 指纹第一次连接时和宝塔面板上的截图核对过才接受 |
| launchd 配置 | `~/Library/LaunchAgents/com.foz.fwf.kapok-tunnel.plist` | 由管理脚本从仓库模板生成，模板里的 `__HOME__` 会被替换成家目录 |
| 管理脚本 | `~/FOS/fwf/scripts/launchd/kapok_tunnel.sh` | install / uninstall / restart / status / logs |
| 日志 | `~/FOS/logs/kapok-tunnel.log` | 目录权限 700、文件 600；只有 ssh 自己的报错，不含凭据 |
| 路由配置 | `~/FOS/fwf/.env` 中的 `FWF_KAPOK_CONNECT=…` | 见 3.3。这一行不是密钥 |

launchd 启动的命令，以 plist 为准：
```
/usr/bin/ssh -i ~/.ssh/kapok_tunnel -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes
  -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=3
  -p 20203 -N
  -L 127.0.0.1:18443:sandbox-open.kapokmumian.com:443
  -L 127.0.0.1:18444:api.kapokmumian.com:443
  kapoktun@111.90.150.207
```
- `RunAtLoad` + `KeepAlive`：开机或登录后自动起，进程退出就重新拉起，两次之间至少隔 30 秒（ThrottleInterval）。
- `ServerAlive 30 秒 × 3`：线路断了，ssh 最多 90 秒后自己退出，再由 launchd 拉起，所以会自动重连。
- `BatchMode` + `StrictHostKeyChecking=yes`：不问密码，不认陌生主机。宝塔的主机指纹一变就直接连不上，**不会悄悄接受新指纹**。
- `ExitOnForwardFailure`：端口被占用或转发失败时直接退出，不会留下一个「SSH 连着、实际没转发」的假隧道。
- 两个端口只监听本机回环地址 `127.0.0.1`，局域网里的其他机器用不了。

### 3.2 宝塔服务器 111.90.150.207

| 项 | 值 |
|---|---|
| SSH 端口 | 20203 |
| OpenSSH | 7.4p1；`allowtcpforwarding yes`，`permitopen any` |
| 出口 IP | 111.90.150.207，就是报给 KAPOK 白名单的地址 |
| 隧道专用账号 | `kapoktun`：家目录 `/home/kapoktun`，shell `/sbin/nologin`，不能登录终端 |
| 授权文件 | `/home/kapoktun/.ssh/authorized_keys`（目录 700，属主 kapoktun） |

authorized_keys 里只有一行。限制都写在这一行里：
```
no-pty,no-agent-forwarding,no-X11-forwarding,permitopen="sandbox-open.kapokmumian.com:443",permitopen="api.kapokmumian.com:443",command="/sbin/nologin" ssh-ed25519 AAAA…（Mac 的公钥） mac-mini kapok tunnel
```
- 这把钥匙**只能**转发到 KAPOK 的这两个 443 端口，不能开终端，也不能执行命令。
- 即使 Mac 上的隧道私钥泄露，拿到的人也只能用它连 KAPOK 的两个地址，碰不到服务器上的其他东西。
- 服务器端的任何改动都要 Owner 确认。宝塔面板的网页终端会把长行粘贴弄乱，所以给服务器的命令要拆成**短行，一行一行执行**。

### 3.3 代码（fwf 仓库）

**配置 `FWF_KAPOK_CONNECT`**，写在 `~/FOS/fwf/.env`：
```
FWF_KAPOK_CONNECT=sandbox-open.kapokmumian.com=127.0.0.1:18443,api.kapokmumian.com=127.0.0.1:18444
```

`src/fwf/kapok.py` 里的实现：
- `parse_connect(v)`：解析上面这一行，得到 `{主机名: ('127.0.0.1', 端口)}`。
  - 只接受 `127.0.0.1`，端口必须在 1024–65535 之间，同一个主机名不能重复。格式不对就报错，不去猜。
- `https_opener(env)`：
  - `FWF_KAPOK_CONNECT` **有值**：走隧道 opener。
  - **没值**：照旧 IPv4 直连，和 onecard 用同一个 opener。
  - **格式不对**：抛出 `CardFetchFailed("BAD_FWF_KAPOK_CONNECT")`，不发请求。
- `_tunnel_opener(route)`：
  - 按请求的**主机名**选端口，所以沙箱请求只会进 18443，生产请求只会进 18444，**沙箱请求不会被送进生产那条隧道**。
  - 名单里没有的主机名**直接拒绝连接**，没有偷偷回退到直连这条路。
  - SNI、Host 头、证书校验都仍然用 KAPOK 的真实域名。
  - 这条路**不再叠加任何代理**：用的是 `ProxyHandler({})`，环境变量里的 https_proxy 不生效。
- `make_client(env)`：在 `_opener = https_opener(e)` 这里统一调用，所以所有经过 `kapok.make_client` 的调用都自动遵守上面的规则。

其他文件：
- `scripts/kapok_probe.py`：只读探针，也通过 `kapok.https_opener(os.environ)` 出站。
- `scripts/kapok_sandbox_e2e.py`：沙箱端到端联调，走 `make_client`。
- `tests/test_kapok_tunnel.py`：19 条检查，已接进 `ci.sh`。
  - 用本机真实的 TLS 服务模拟隧道另一头，验证这几件事：请求进了映射的端口；SNI 和 Host 是真实域名；证书域名不对就连不上，请求也不会发出去；没映射的主机不连接。
  - 还静态检查 launchd plist 和管理脚本：bash 3.2 的规则、`bash -n` 语法检查。
- `scripts/launchd/com.foz.fwf.kapok-tunnel.plist`、`scripts/launchd/kapok_tunnel.sh`：见 3.1。

---

## 4. 当前状态（2026-12-11）

| 项 | 状态 |
|---|---|
| Mac 上隧道（launchd） | ✅ 2026-12-08 装好在跑；18443 和 18444 都在监听 |
| `.env` 里的 `FWF_KAPOK_CONNECT` | ✅ 已加，只有 1 行 |
| 测试（2026-12-08 记录） | ✅ KAPOK 客户端 50/50、沙箱联调 15/15、隧道 19/19 |
| **沙箱**白名单 111.90.150.207 | ✅ 已生效。2026-12-08 经隧道端到端联调 7 步全部通过：token → 产品 → 开卡 → 卡详情 → 解密 → 充值 $20 → 流水 |
| **生产**白名单 111.90.150.207 | ✅ 已生效。2026-12-09 宝塔本机直连生产成功（RPS 采集器拉卡、卡交易、账户流水）。2026-12-08 实测的 `403 text/html` 已不再出现 |
| Mac 经隧道调**生产** | ✅ 2026-12-11 实测：kapok-loader 经本隧道在生产充值 $20 测试单 SUCCESS（三方对平），之后常驻在跑 |
| **kapok-loader**（Mac，launchd `com.fos.kapok-loader`） | ✅ 2026-12-11 起走**同一条隧道**：`~/FOS/kapok-loader/.env` 的 `KL_KAPOK_CONNECT=` 与 `FWF_KAPOK_CONNECT=` 格式相同、指向同一个本机端口。用途：执行 ARS 写进 RPS 队列的充值单（`card/load`）与冻卡单（`card/freeze` + 卡详情）。**隧道断了 ⇒ 充值和冻卡都发不出去**（心跳 FAILED、`NOT_SENT_`，P148 / P149 报积压） |
| 宝塔 RPS 采集器 | ✅ 2026-12-09 起在跑，直连生产、不经隧道：`rps_kapok_sync` 每小时（回看 48h）、`rps_kapok_sync_wide` 每天 03:37（回看 7 天）；每轮写心跳，库里 A14 监控（批次 C2） |
| 沙箱幂等键实测（2026-12-10，Mac 经隧道，`scripts/kapok_sandbox_q.py idem`） | 同一 `idempotencyKey`、同一请求体对 `card/load` 重发：两次都 `200 SUCCESS`，第二次返回的 `transactionId` 与第一次相同，卡余额只涨一笔（2500 → 4500，单笔 2000），流水里只有 1 条 LOAD。只测了 1 次、只在沙箱；生产是否一致未测 |
| 工作台 workers | 还**没接** KAPOK；隧道的使用方：kapok-loader（生产，常驻）＋ 探针、联调和沙箱测试脚本 |

---

## 5. 日常操作（全部在 Mac 终端执行）

```bash
bash ~/FOS/fwf/scripts/launchd/kapok_tunnel.sh status     # 在不在跑、两个端口在不在听
bash ~/FOS/fwf/scripts/launchd/kapok_tunnel.sh logs       # 跟着看日志（Ctrl-C 只停止看日志，不会停隧道）
bash ~/FOS/fwf/scripts/launchd/kapok_tunnel.sh restart    # 断开后重连
bash ~/FOS/fwf/scripts/launchd/kapok_tunnel.sh uninstall  # 停掉并卸载
bash ~/FOS/fwf/scripts/launchd/kapok_tunnel.sh install    # 装上并启动（装之前 18443 和 18444 不能被占用）
```

**白名单自查**：不带凭据，也不带任何密钥：
```bash
# 生产
curl -sS -o /dev/null -w '%{http_code} %{content_type}\n' --connect-to api.kapokmumian.com:443:127.0.0.1:18444 -X POST https://api.kapokmumian.com/issuing/v1/oauth/token
# 沙箱（对照）
curl -sS -o /dev/null -w '%{http_code} %{content_type}\n' --connect-to sandbox-open.kapokmumian.com:443:127.0.0.1:18443 -X POST https://sandbox-open.kapokmumian.com/issuing/v1/oauth/token
```
| 结果 | 含义 |
|---|---|
| `400 application/json`（或 401 加 json） | 隧道通了，白名单也放行了，只是因为没带凭据被接口拒绝。**这是正常的** |
| `403 text/html` | 隧道通了，但 KAPOK 网关不放行，也就是**白名单没加上或还没生效** |
| `curl: (7) … Connection refused` | 本机端口没人监听，**隧道没在跑**。先看 status 和日志 |

---

## 6. 排障

| 现象 | 多半原因 | 处理 |
|---|---|---|
| status 显示「装着但没在跑」，或端口没在监听 | 宝塔连不上、钥匙不对、主机指纹变了 | 用 `logs` 看 ssh 的报错。launchd 30 秒后会自己重试 |
| 日志里出现 `Host key verification failed` / `REMOTE HOST IDENTIFICATION HAS CHANGED` | 宝塔的 SSH 主机钥匙变了（重装系统、换机器），或者有人在中间冒充 | **先停下，不要随手删 known_hosts。** 请 Owner 在宝塔面板执行 `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` 截图指纹，核对一致后才更新 Mac 的 known_hosts |
| 日志里出现 `Permission denied (publickey)` | 宝塔上 kapoktun 的 authorized_keys 被改了或被删了，或者权限不对 | 让 Owner 在宝塔检查 `/home/kapoktun/.ssh`（700）和 `authorized_keys`（600，属主 kapoktun） |
| 日志里出现 `open failed: administratively prohibited` | 请求的目标不在 `permitopen` 名单里（比如 KAPOK 换了域名），或者服务器的 sshd 关掉了转发 | 核对域名；需要的话改 authorized_keys 和 plist，两边要一致 |
| install 提示「端口已经有人在听」 | 终端里手动开的隧道还开着，或者装了两次 | 关掉手动开的那条（按 Ctrl-C）；要重装就先 uninstall |
| Python 报 `BAD_FWF_KAPOK_CONNECT` | `.env` 里那一行格式不对 | 照 3.3 的原样改回来 |
| Python 报 `TRANSPORT(URLError)` 之类 | 隧道没在跑，或者请求的主机不在 `FWF_KAPOK_CONNECT` 里 | 先看 status；再核对主机名 |
| Python 报 `NO_ACCESS_TOKEN(HTTP_403)` | 白名单问题，见第 5 节 | 找 KAPOK |
| 宝塔服务器宕机或重启 | 隧道断开；KAPOK 所有请求都失败，这时**不会自动改成直连** | 等宝塔恢复后，隧道会自己重连。期间 KAPOK 的业务都会失败，需要人工知晓 |

**故意没做的事**：
- 隧道断了也**不自动回退到直连**。直连的出口是 Maxis 的动态 IP，不在白名单里，回退也只会换来 403，还会让问题更难查。
- 主机指纹变了**不自动接受**新指纹。

---

## 7. 安全边界

### 7.1 Mac 这一侧（隧道、工作台）

- Mac 上的隧道私钥 `~/.ssh/kapok_tunnel`、KAPOK 签名私钥 `~/FOS/keys/kapok_private.pem`（沙箱）和 `kapok_private_prod.pem`（生产），都**不离开 Mac**，不截图，不发给任何人或 AI。
- client_id / secret 由 Owner 用 nano 写进 `~/FOS/fwf/.env`，不贴出来，也不截图。
- 宝塔能看到的只有：Mac 的 IP 连到了 KAPOK 的 443，以及传了多少字节。请求内容是端到端 TLS 加密的。
- 隧道账号只能转发到 KAPOK 的两个地址；不能登录，不能执行命令，也不能用来访问其他主机。
- 这台服务器的 root 和宝塔面板权限，同样决定了这条链路的可用性。服务器被攻破的后果是能中断这条链路，以及冒用这个出口 IP；但仍然解不开 TLS，也拿不到 Mac 上的 KAPOK 凭据和私钥。

### 7.2 宝塔这一侧（2026-12-09 起：RPS 采集器；之后：ARS）

- 宝塔**本机**直接调 KAPOK，出口就是 111.90.150.207，**不经过这条隧道**（隧道是给 Mac 用的）。
- **RPS 采集器**（`/www/fm_recon/kapok/sync_kapok_to_supabase.py`）：
  - 凭据放在 `/www/fm_recon/kapok/.env`（权限 600），是**宝塔自己的一份** client_id / secret，不从 Mac 拷。由 Owner 用 nano 写；给 AI 看只允许 `cut -d= -f1`（只看变量名）。
  - **只调 GET**（卡列表、卡交易、账户流水）外加取 token；GET 不需要签名，所以**宝塔上没有、也不需要 KAPOK 私钥**。
  - 只连生产 `https://api.kapokmumian.com`，别的地址直接拒绝；不打印 secret / token / 原始响应体；`card/list` 返回的 `balance.verificationCode` 一律不碰、不入库（库表有 CHECK 兜底）。
- **ARS**（Docker，宿主机宝塔，仓库 `/www/ars`）以后要调 `card/load`（POST，必须签名），所以 ARS 需要私钥：
  - 按《ARS 接 Kapok 需要的资料清单》：ARS **单独生成一对** RSA 密钥（2048 / PKCS8 / PEM），私钥只留在 ARS 服务器，公钥交给 KAPOK。
  - **不拷 Mac 的私钥**（Mac 私钥永不离开 Mac 这条不变）。所以 KAPOK 那边要能同时登记两把公钥（Mac 一把、ARS 一把），这一点还在等 KAPOK 答复（问题 Q26）。
  - 私钥在容器里以**只读挂载**、文件权限 600；不进镜像、不进 git、不进 Supabase。
- 服务器被攻破的影响因此**比 7.1 大**：攻击者能拿到宝塔上的 KAPOK 凭据；ARS 接入后还能拿到 ARS 的签名私钥，也就能调花钱接口。对策：宝塔凭据和 ARS 密钥单独一套、可单独吊销；出事时先请 KAPOK 吊销那一套和那把公钥，Mac 这一套不受影响。

---

## 8. ARS / RPS 接 KAPOK 时要注意的事 ⚠

1. **白名单只认 111.90.150.207 这一个出口。** 2026-12-09 已核实生产白名单对宝塔生效（RPS 采集器在宝塔上直接拉生产数据成功）。
   - **在 Mac 上跑**的程序：调 `fwf.kapok.make_client()` 或 `kapok.https_opener()`，自动走隧道，什么都不用加。
   - **在宝塔本机或宝塔上的 Docker 里跑**的程序（RPS 采集器、ARS）：直接连 `api.kapokmumian.com`，出口就是白名单里的 IP，**不需要隧道**。
     - ARS 容器经宝塔的 Docker 网络出站，出口应当也是 111.90.150.207，但**还没实测**；ARS 联调的第一步先在容器里不带凭据打一次 token 接口：返回 `400/401 application/json` 就是放行了，`403 text/html` 就是没放行。
   - **在别的机器**上跑（另一台电脑、Supabase Edge Function、Retool 直接调 KAPOK）：出口不是 111.90.150.207，**会被拒绝（403）**。办法要 Owner 定：
     - a. 改成经宝塔或 Mac 转调（推荐，凭据集中）；
     - b. 在那台机器上也建一条同样的受限隧道到宝塔；
     - c. 把那台机器的**固定** IPv4 也加进 KAPOK 白名单（一般最多 5 个）。
2. **各端各用自己的客户端，但规矩一样**：
   - Mac 上：统一用 `kapok.make_client`，不要另写 requests / curl，否则会绕开 `FWF_KAPOK_CONNECT` 的路由、证书校验和错误收口。
   - 宝塔 RPS 采集器：独立的标准库客户端（`urllib` + `ProxyHandler({})`），只读，写死生产地址。
   - ARS：在 ARS 仓库里写 `kapok_client`（接口与现有万卡客户端对齐）。共同规矩：只连写死的 KAPOK 地址；异常里只放错误码，不放响应体；不打印 secret / token / 私钥 / 卡号 / CVV / 验证码。
3. **花钱的接口（`card/load` 等）不自动重试**，只靠幂等键（`idempotencyKey`）兜底。请求超时后怎么确认结果，要等 KAPOK 答复（问题 Q14）；在那之前，超时一律按「结果未知」转人工核对，不重发。
4. **token 并发**：RPS 采集器和 ARS 用同一个 client_id 时，一方取新 token 会不会让另一方手上的 token 失效，KAPOK 还没答复（问题 Q27）。在答复之前，**建议**（待 Owner 定）宝塔上 RPS 和 ARS 各用一套 client_id / secret，互不影响。
5. 新增的 KAPOK 域名（如果以后有）：Mac 这边要**三处一起改**（plist 的 `-L`、宝塔 authorized_keys 的 `permitopen`、`.env` 的 `FWF_KAPOK_CONNECT`）；宝塔这边还要改 RPS 采集器和 ARS 里写死的地址，以及库表 `source_host` 的 CHECK。只改一处，请求会被拒绝，或者根本连不上。
6. 18443 和 18444 这两个端口（Mac 本机）被隧道占用了，别的服务不要用。

---

## 9. Webhook（RPS 阶段）和这条隧道的关系

- Webhook 是 **KAPOK 主动推送给我们**的，需要一个**公网可以访问的 HTTPS 地址**。这条出站隧道**解决不了**这件事，Mac mini 也没有公网入口。
- 目前状态：
  - 我们还**没有** Webhook 接收端。
  - KAPOK 说回调地址发给他们就行，沙箱和生产可以用同一个。
  - 验签（`X-Webhook-Signature`，RSA SHA256）用哪把公钥，KAPOK **还没回答**。
- 宝塔服务器有固定公网 IP，**可能**适合放接收端（比如用 Nginx 反向代理到一个只做验签和入库的小服务），但这**只是一个可选方向，还没评估、还没定**，要在 RPS 阶段和 Owner 一起设计。接收端无论放在哪里，都必须先验签，再处理推送内容。

---

## 10. 回滚 / 彻底拆除

需要 Owner 批准，按顺序做：
0. Mac：先停 kapok-loader（`launchctl bootout gui/$(id -u)/com.fos.kapok-loader`），并告知 ARS 侧：之后 KAPOK 充值 / 冻卡单都没人执行，P148 / P149 会报积压。
1. Mac：`bash ~/FOS/fwf/scripts/launchd/kapok_tunnel.sh uninstall`
2. Mac：从 `~/FOS/fwf/.env` 删掉 `FWF_KAPOK_CONNECT=` 那一行，代码就恢复直连。前提是 Mac 当前的出口 IP 在白名单里，否则会 403。
3. 宝塔（root 终端，一行一行执行）：`userdel -r kapoktun`。这会删掉账号和家目录，钥匙授权也一起删掉。
4. Mac（可选）：删除 `~/.ssh/kapok_tunnel` 和 `kapok_tunnel.pub`，以及 known_hosts 里那一条。
5. 群里请 KAPOK 从沙箱和生产的白名单里删掉 111.90.150.207，再换成新的出口 IP。

---

## 11. 变更记录

| 日期 | 内容 |
|---|---|
| 2026-12-08 | Mac 出口 IP 变化导致 KAPOK 返回 403，决定改走宝塔固定 IP |
| 2026-12-08 | Mac 生成隧道钥匙；宝塔建 kapoktun 账号并写入受限的 authorized_keys；在 Mac 上核对宝塔指纹；手动开隧道，curl 测试返回 403 text/html（当时还没加白名单） |
| 2026-12-08 | tun95 代码提交（fwf `e9f305e`）：`FWF_KAPOK_CONNECT` 按主机名分路，用 launchd 托管隧道，19 条测试 |
| 2026-12-08 | Mac 装好 launchd 隧道；沙箱白名单生效，端到端联调 7 步全部通过 |
| 2026-12-08 | 生产白名单：KAPOK 说已加，实测仍 403，等待确认 |
| 2026-12-10 | 第 7、8 节更新：生产白名单已对宝塔生效；RPS 采集器在宝塔本机直连（只读、无私钥、自带凭据）；ARS 单独密钥对、Q14/Q26/Q27 待 KAPOK 答复 |
| 2026-12-10 | 第 4 节更新：生产白名单已生效（宝塔直连 12-09 实测）；补 RPS 采集器运行状态；补沙箱幂等键实测结果（同键重发只记一笔、返回同一 transactionId） |
| 2026-12-11 | 第 4 节：kapok-loader（Mac 常驻充值 / 冻卡执行程序）也走这条隧道，生产经隧道已实测；第 10 节拆除前先停 kapok-loader（kapok-loader 任务 C2） |
