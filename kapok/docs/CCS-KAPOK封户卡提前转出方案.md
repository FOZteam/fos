# CCS · KAPOK 封户卡提前转出余额（只转出、不注销）

> 状态：代码已写完、测试通过，**未部署**（2026-12-21）。开关两边都默认关。
> 相关：`kapok/docs/CCS-A层KAPOK执行通道方案.md`（A 层注销通道，本方案复用它的停充锁和 Mac 执行链）。

## 1. 要解决什么

AMS 已停用（Disable）的户，卡里的余额原本要等 3 道门过完、注销时才转回 KAPOK 钱包。
这段时间钱一直压在卡里，钱包可用余额被掏空。例如：钱包原有 $1,000，充到 5 张卡各 $200，
这 5 张卡对应的号都停用了，钱包就是 $0，而这 $1,000 要等注销才回来。

本方案：发现号已停用，就先把卡的可用余额转回 KAPOK 钱包，**不过 3 道门，卡也不注销**。
卡以后照常由注销执行器走 3 道门注销，那时卡里基本是 0。

## 2. 拍板记录

| 日期 | 拍板内容 |
|---|---|
| 12-21 | Owner：「AMS Disable 且 Meta 非 ACTIVE」触发（Meta 读不到也算非 ACTIVE） |
| 12-21 | Owner「全部按建议」：① 任务记录方式（见下一行，已改）② 卡里至少 $1 才转 ③ 每天最多 30 张 ④ 卡里不留余量（等 KAPOK 答复结算大于授权时怎么处理再定）⑤ AMS 连续两次同步都是停用才转 ⑥ 转完不马上注销，照常走 3 道门 |
| 12-21 | 逐行核对后发现「记在现有注销任务表」要改动已上线的注销表约束和函数，CCS 孤儿锁清扫也会把转出期间的锁放掉 → Owner「改用单独表」 |

## 3. 复查时核对到的事实（12-21，RPS 只读）

- AMS 近 30 天有 114 个户从正常变成停用，之后恢复的只有 1 个，24 小时内恢复的是 0 个。
- 当时「AMS 停用、卡还在用、卡里有余额」的 KAPOK 卡：3 张，合计 $571.49。
- 12-20 北京 19:39–19:43 有 6 张卡各成功转出一次，合计 $1,727.37。这 6 笔在 CCS 任务表里没有记录，
  是在 CCS 外手动转的（谁操作的查不到）。
- AMS 同步（`aos.stg_ams_status`）每次是全量快照；两次同步之间最长隔约 12 小时，所以「连续两次停用」最多会慢约 12 小时。
- 不知道的事：KAPOK 卡如果结算金额大于授权金额（比如汇率差），而可用余额已经转走，KAPOK 会怎么处理（卡变负数还是拒付）——**还没问 KAPOK**。

## 4. 设计

### 4.1 一张卡怎么走

1. **CCS 挑卡**（执行器每一跳末尾，持判定锁）：
   - 开关 `AOS_KAPOK_EARLY_UNLOAD=1`、总闸开、北京 08:00–20:00、Mac 心跳 10 分钟内、北京日内不满 30 张。
   - 卡：KAPOK、名录状态 ACTIVE、余额快照 10 分钟内且 ≥ $1、USD。
   - 户：AMS 最近两次同步都是 Disable，ARS `in_use` 不是 true。
   - CCS 判定：卡号核实过；状态是 READY / DEFERRED / SWEEP_READY，或 MANUAL 但原因只是 Meta 读不到（G2_API_ERROR）/ 对账数据缺口（G1_UNKNOWN_STATUS）。映射对不上、人工粘住、注销账没结清的 MANUAL 不碰。
   - 卡上没有停充锁、没有在途注销单；24 小时内没提交过；因护栏中止的 7 天内不再提交。
   - 白名单 `AOS_KAPOK_SWEEP_ONLY_CARDS`（规则同注销白名单：没设 = 一张不放，`ALL` = 不限）。
2. **逐张**：Meta 现读户状态，是正常（1）就跳过，读不到照转 → 有在途充值就跳过 → 拿停充锁 → 提交任务（转出上限 = 余额快照 + $100）。库里提交函数再查一遍 AMS / ARS / 锁 / 注销单，不过就报错，CCS 放锁。
3. **Mac（kapok-loader）领任务**：库里再查总闸、锁、在途充值、AMS 最新一次同步还是 Disable（不是就中止）。
4. **Mac 执行**：现读卡 → 守门（备注 md5 没变、卡是 ACTIVE、余额不超上限；冻结的不解冻、直接中止）→ 先记库、再把整笔可用余额转回钱包（幂等键 `ccs-sweep-<任务号>`，只转 1 次）。**不注销、不冻结、不解冻。**
5. **CCS 收口**：任务到终态后，`aos.kapok_sweep_settle` 记收口并在同一事务放停充锁。转出成功的进「KAPOK 提前转出」日报（CCS 频道，同注销日报的 webhook）。

### 4.2 结果

| 结果 | 含义 | CCS 怎么做 |
|---|---|---|
| UNLOADED | 转出 1 次成功 | 收口放锁，进日报 |
| NOTHING_TO_UNLOAD | 现读余额是 0 | 收口放锁 |
| ABORTED | 护栏不过（冻结、备注变了、卡不是 ACTIVE、超上限、转出被拒），一分钱没动 | 收口放锁；户恢复（AMS_NOT_DISABLED）/ 锁被收走（LOCK_GONE）不报，其余报 P2 `P2_KAPOK_SWEEP_ABORTED`，7 天内不再提交 |
| UNKNOWN | 结果不明 | 库按 5×次数 分钟（最多 60 分钟）重新放出，同键同额重发；满 12 次停止，报 P2 `P2_KAPOK_SWEEP_STALE`，锁不放；人到 KAPOK 后台核过后 `aos_hold kapok-sweep-retry` 重新排队 |

### 4.3 与其它部分的关系

- **注销执行器**：转出期间锁在，注销那边拿不到锁就本轮 DEFERRED/LOCK_BUSY，下一轮再判。0015 注销任务表和函数一行没改。
- **ARS**：户停用时 `in_use` 为 false，本来就不充；另外 `fm.v_chargeable_cards` 排除有停充锁的卡，kapok-loader 0006 也挡住锁下的新充值领取。
- **账**：KAPOK 转出由内部台账 `dtl.v_account_ledger_daily` 自动记为 card_return_out（K2）。客户侧没有入账（同注销退款）。
- **以后注销**：卡里基本是 0，注销时应退 0；闸① 看的是消费，不含转出。

## 5. 改动

| 仓库 | 提交 | 内容 |
|---|---|---|
| CCS `nexmax63/aos`（分支 `ccs/a-layer-kapok-1216`） | fb2d06e | 迁移 `0016_aos_kapok_sweep.sql` / `_down.sql`：表 `aos.kapok_sweep_job` + 6 个函数（CCS 用 submit / settle / rearm，Mac 用 claim / step / report）。本地 PG16 临时库 12 个场景实测通过 |
| 同上 | e86d237 | 新模块 `src/aos/kapok_sweep.py`；现有代码只接线：孤儿锁清扫跳过有未收口转出任务的卡、执行器每跳末尾跑一次、两种新 P2 进 Slack 白名单、`aos_hold kapok-sweep-retry` |
| 同上 | 第 4 批 | `test/test_kapok_sweep.py` 16 个测试；全部 1445 项通过，ruff / mypy 通过 |
| kapok-loader（分支 `ccs/a-layer-1216`） | 59f6e62 | 领转出任务、只转出不注销；开关 `KL_SWEEP_ENABLED` 默认关；12 个测试，153 个全过（Python 3.12 / 3.9） |

## 6. 上线顺序（每一步等 Owner 批准）

1. **RPS 执行迁移 0016**（Supabase SQL Editor，Owner 执行），自检 8 行全 true。必须最先做：新版 CCS 的孤儿锁清扫要读新表，没表执行器会报错。
2. **Mac 部署新版 kapok-loader**，`.env` 不加 `KL_SWEEP_ENABLED`（默认关）；重启后确认充值、冻卡、注销照常。
3. **CCS 换容器**（判定锁空闲时），`.env` 不加 `AOS_KAPOK_EARLY_UNLOAD`（默认关）；确认 `build_sha`。
4. **试 1 张**：Mac `KL_SWEEP_ENABLED=1` 重启；CCS `.env` 加 `AOS_KAPOK_EARLY_UNLOAD=1`、`AOS_KAPOK_SWEEP_ONLY_CARDS=<1 张卡 ID>`，重建容器。核对任务表、KAPOK 后台、日报。
5. **放开**：`AOS_KAPOK_SWEEP_ONLY_CARDS=ALL`，重建容器。

**停**：任一侧开关改回 0（CCS 删掉或设 0 后重建容器；Mac 改 0 后重启）。CCS 关：不提交新任务，已提交的照常收口；Mac 关：不再领新任务，库里的任务原地等。
**回滚**：两边切回上一版；确认转出任务全部收口后，RPS 执行 `0016_aos_kapok_sweep_down.sql`（有没收口的任务会拒绝执行）。

## 7. 实施进度

| 步 | 内容 | 状态 |
|---|---|---|
| 1 | 复查、拍板（12-21） | ✅ |
| 2 | 第 1–4 批代码 + 测试 + 文档 | ✅ 12-21 已写、已推送 |
| 3 | 上线第 1–5 步 | 未开始 |
