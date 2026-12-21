# CCS A 层 · KAPOK 执行通道方案（D6 A 层）· 草案 v0.1

> 状态：**A1–A5 已拍板（2026-12-16，全部按建议）**；开始实施，未改生产、未写库。
> 依据（2026-12-16 只读）：
> - CCS：生产运行版本 `e197ea0`（在 `handoff` 分支上；`main` 是它的祖先）。本稿读的是 `ccs/docs-fix-1216`，代码与 `e197ea0` 相同，只多了文档。
> - kapok-loader：main `beb9719`。
> - ARS：main `2dbd7aa`。
> - RPS：`emeajpxhvbodhbolgete`。
>
> 关联文档：
> - `CCS-ARS联锁方案.md`：§4「A 层」、§10 Q4 配套、§11 Q5 数据。
> - `CCS-接手与KAPOK兼容清单.md`：§4.3、§7.1 B1–B5、§7.5、§8.2。

---

## 1. 要做什么

把联锁方案 §4 的 A 层落成代码：

> 加锁 → 等 ≥2 分钟 → 复核（两边 AMS 都非 active、队列无在途、卡 ACTIVE；FROZEN 就自动解冻）→ 转出全部 `available` → 确认余额 0 → 注销 → 轮询到 CLOSED → 释放锁。

B 层（KAPOK 充值领单查锁）和 C 层（ARS 判定与视图）12-16 已上线。所以 A 层一上锁，ARS 和 kapok-loader 都会自动让路。

## 2. 复查核对到的事实

| # | 事实 | 出处 |
|---|---|---|
| E1 | **执行器对 KAPOK 卡现在会直接转人工**。按商户号选万卡凭证，`KAPOK:PROD` 选不到，于是写 `MANUAL/MERCHANT_NO_CREDENTIAL`。这一步发生在任何外部调用之前。 | `executor/engine.py` `_execute_locked` ⓪ |
| E2 | **执行器整套是同步的**：一张卡在一跳里做完「查 → 落单 → 发 → 轮询（30 秒 × 20 次）」，锁在同一跳内释放。跳间隔 5 分钟，只在北京 08:00–20:00、总闸开、当天资料齐时出手；**一天只占一轮**（`claim_exec_round`）。恢复扫描每跳都跑，闸下也跑。 | `engine.py` `run_executor_cycle`；`scripts/run_shadow.py:68、172–250` |
| E3 | **锁表现状**：`acquire_cancel_lock` 只写 `card_no`，`intent_id` 一直为空。**孤儿锁回收**会把「没有在途意向单」的锁当场放掉。所以跨跳持锁，必须同时有一张在途意向单。 | `store_pg_exec.py:280–297`；`engine.py` `recover_open_intents` |
| E4 | **意向单**：状态 CHECK 只允许 PENDING / SENT / POLLING / SUCCESS / FAILED / VOID / MANUAL；防双销唯一索引的谓词是 `status in (PENDING,SENT,POLLING) and mode='live'`；`request_id` 是 uuid。**没有「转出成功、注销失败」这种状态**（即兼容清单 B3）。 | RPS 只读 |
| E5 | **恢复扫描完全依赖「按 requestId 直查」**：PENDING 查无就作废，SENT 连续两轮查无且卡还在世就作废，POLLING 查无绝不作废。KAPOK 没有按幂等键查单的接口，这套用不上，要换成「队列行 + 卡详情」作证据。 | `engine.py` `recover_open_intents`；兼容清单 §4.3 |
| E6 | **私钥只在 Mac 上**。kapok-loader 已经在跑两种队列：充值 `fm.kapok_load_*`、冻结 `fm.kapok_freeze_*`。 | kapok-loader `runner.py` |
| E7 | kapok-loader 客户端现有能力：load、freeze、unfreeze（注释写着「生产解冻走人工，只给沙箱用」）、卡详情只取状态码（验证码当场丢弃）。**没有 unload、close，卡详情也不取余额和备注**。 | `kapok.py:455–518` |
| E8 | ARS 已经有同款做法（B2/B3，12-11 上线）：**不直连 KAPOK**；余额读宝塔采集器每 5 分钟的快照，并有超龄和「早于最近一次成功充值」两道护栏；卡状态读名录；写动作走队列，同一跳内轮询结果。 | ARS `kapok_queue_client.py` |
| E9 | 快照新鲜度（05:03 UTC 现查）：`fm.v_kapok_card_balance` 最新 05:00（120 行）；`raw.kapok_card_note_history` 最新 04:17（每小时一次，188 行）。`fm_service` 对余额、名录有 SELECT。**更正（12-16 第 3 批复查）**：`fm_service` 对 `raw` schema 没有 USAGE，读不到 `raw.kapok_card_note_history`；备注改读 `fm.v_card_directory.card_nickname`（来源同为 KAPOK `card_note`），与 Mac 端 md5 同一规则比对。 | RPS 只读 |
| E10 | CCS 与 ARS 用同一个连库角色 `fm_service`。kapok-loader 的角色 `kapok_loader` **没有 aos schema 的 USAGE**。 | RPS 只读 |
| E11 | 熔断按「当日意向单数」计（100 张/天）；连续失败刹车阈值 3。 | `hardlimits.py`；`engine.py` |
| E12 | 冻结卡（万卡 SUSPENDED）现在在出手前最后一关转人工（#81）。KAPOK 的 FROZEN 按 Q4 改为自动解冻。 | `engine.py` ⑤；联锁方案 Q4 |

## 3. 关键约束（推出架构的理由）

1. **CCS 发不了 KAPOK 请求**（E6），所有写动作必须交给 Mac 执行。
2. **Q4 要求「解冻后立刻转出，中间不插入其他等待」**。如果每一步都是一张单、跨跳推进（每跳 5 分钟），解冻到转出之间会隔 5 分钟，违反 Q4。所以 **解冻 → 转出 → 确认 → 注销必须在 Mac 上一口气做完**。
3. **Q5 要求加锁后至少等 2 分钟**。执行器一天只占一轮，所以等待不能放在逐卡循环里（100 张 × 2 分钟太久）。要拆成两段：今天这一轮负责「判定 + 上锁 + 落单」，之后每跳的推进段负责「满 2 分钟复核 + 交给 Mac」。
4. **没有按幂等键查单的接口**（E5）。KAPOK 书面答复「同键重发返回第一次结果」，沙箱也实测过。所以 Mac 端崩了、重领时，用**同一组键**重做一遍，就能安全拿回结果。证据以卡详情（状态 + 余额）为准。

## 4. 方案

### 4.1 总体流程（每张 KAPOK 卡）

```
[判定轮]           照旧判 READY（前提项见 §6）
[执行轮·一天一轮]   出手前检查（快照版）全过 → 加锁 + 落意向单 LOCKED，本跳结束
[之后每跳·推进段]   LOCKED 满 2 分钟 → 复核 → 提交「注销任务」给 Mac → 意向单 SENT
[Mac·kapok-loader]  领任务 → 现读卡详情 → 护栏 → (FROZEN→解冻→等 ACTIVE) → 转出 available
                    → 再读 = 0 → close → 轮询 CLOSED → 回写结果
[之后每跳·推进段]   读任务结果 → 收口：记账、差额核对、卡状态、意向单终态 → 释放锁
```

### 4.2 CCS 侧

**执行轮（对 KAPOK 卡走新分支，万卡分支一个字不改）**
- ⓪–④ 的检查全部照旧：未收口单、ARS 在途、作废单复查、昵称（R. / hold / verify / 空）、闸②、AMS / 租约、静默期 / 未结授权、绑定、7 天消耗、币种、≥$500 大额。只把「现读万卡」换成读快照：
  - 卡状态和掩码：`fm.v_card_directory`；
  - 余额：`fm.v_kapok_card_balance`，超过 10 分钟、或早于本卡最近一次充值，就当作读不到，**推迟 `DEFERRED/KAPOK_BALANCE_STALE`、次日重判**（第 3 批实现时由「转人工」改为推迟：快照过期是暂时状态，不该占人工队列）；
  - 备注：`fm.v_card_directory.card_nickname`（`fm_service` 无 `raw` 权限，见 E9 更正；这是兼容清单 B1 的修法）。
- 冻结卡：万卡照旧转人工；~~**KAPOK 的 FROZEN 不拦**，交给 Mac 解冻（Q4）~~ → **✅12-16 Owner「冻结卡先转人工」**：生产接口解冻测通前 KAPOK 冻结卡也转人工（两边开关默认关，见 §9 第 5 行）。
- 全部通过后：检查 kapok-loader 心跳（超过 10 分钟就不上锁，免得锁住了却没人执行）→ 加锁 → 落意向单 `LOCKED`。意向单的 `gate_snapshot` 记下：快照余额、快照时刻、备注 md5、卡状态。**算 1 个熔断名额。**

**推进段（每跳都跑，放在恢复扫描里）**
- 对 `LOCKED` 且满 2 分钟的单，复核以下几条：
  - AMS 两边都非 active：CCS 快照和 ARS `fm.ams_account_service.in_use`，都要确认；
  - `fm.kapok_load_inflight(card)=0`；
  - ARS `log_recharge_action` 里没有在途单。
- 复核结果怎么处理：
  - 全过：提交注销任务，意向单改 `SENT`；
  - 有在途：保持 `LOCKED`，下跳再看；
  - AMS 翻回 active：作废意向单（VOID）、释放锁、卡回 DEFERRED（一分钱没动）。
- **总闸拉下、或在执行窗外**：`LOCKED` 的单不提交新任务。总闸拉下时直接作废并放锁（没动过钱，安全）；已提交的任务照常收口。
- `SENT` / `POLLING` 的单读任务结果，按 §4.4 收口。
- `LOCKED` 超过 2 小时、或任务超过 1 小时没有终态，就报 P2（锁超龄告警，联锁方案 §6）。

### 4.3 RPS 侧（新迁移，放在 aos schema）

- `aos.cancel_intent`：
  - 状态 CHECK 加 `LOCKED`；
  - 防双销唯一索引的谓词加 `LOCKED`（否则同卡可以落第二张单）；
  - `ix_cancel_intent_status` 同样加上。
- 新表 `aos.kapok_cancel_job`：一张意向单对应一个任务。
  - 列：`intent_id`、`card_id`、`request_id`、状态、`attempts`、`next_try_at`、`claimed_at`、护栏参数（备注 md5、转出上限）、各步结果（解冻、每次转出的金额和 transactionId、注销状态）、错误码。
  - 不存卡号以外的卡面信息，不存验证码。
- 函数：
  - CCS 调：`submit`（卡号、单号一律取自意向单，意向单须 LOCKED、锁须在），授权给 `fm_service`；CCS 对任务表只有读权限；
  - Mac 调：`claim` / `report_step` / `report`，授权给 `kapok_loader`，并补 aos 的 USAGE。都是 SECURITY DEFINER，`search_path=''`。
  - **`claim` 当场复核**：锁仍在，且 `fm.kapok_load_inflight=0`，才发出去，否则延后。
  - CLAIMED 超过 5 分钟没回写，就重新发出（同一组键）。

### 4.4 Mac 侧（kapok-loader 新增「注销任务」，与充值、冻结同一主循环）

幂等键都由意向单的 `request_id` 派生，并且固定：
- `ccs-unfreeze-<rid>`
- `ccs-unload-<rid>-<n>`（n = 1..3）
- `ccs-close-<rid>`

| 步 | 动作 | 不满足时 |
|---|---|---|
| 1 | 现读卡详情。只取状态、`available`、备注 md5，验证码当场丢弃 | 读不到 → 任务 UNKNOWN，稍后同键重来 |
| 2 | 护栏：备注 md5 = 落单时的值；`available` ≤ 转出上限（A3） | 不等 / 超限 → ABORTED，**一分钱没动** |
| 3 | 状态是 FROZEN → 解冻 → 每 2 秒回查，最多 20 秒，直到 ACTIVE | 解冻不了 → ABORTED（转人工） |
| 4 | 状态是 ACTIVE 且 `available` > 0 → 转出全额 → 回写本步结果 → 再读：不为 0 就 n+1，最多 3 次 | 3 次后仍不为 0 → FAILED_AFTER_UNLOAD |
| 5 | 余额为 0 → close → 每 2 秒回查，最多 60 秒，直到 CLOSED；回 `FAILED_PRECONDITION` 时也先回查，状态是 CLOSED 就算成功 | 没到 CLOSED → UNKNOWN（同键重来）；明确失败 → FAILED_AFTER_UNLOAD |
| — | 一开始就读到 CLOSED | ALREADY_CLOSED（不转出） |
| — | 读到其他状态（BLOCKED / EXPIRED 等） | ABORTED（转人工） |

- 每一步完成后先写回库再做下一步（`report_step`），这样 Mac 崩了也只是用同一组键重做。
- 开关 `KL_CCS_ENABLED`，默认关。`unfreeze_card` 的注释要改成「CCS 注销任务可用」。

**CCS 收口**

| 任务结果 | 意向单 | 卡状态 | 锁 | 告警 |
|---|---|---|---|---|
| CLOSED（转出合计 X） | SUCCESS，实退 = X | 照现有规则：差额 0 → CANCELED/OK；<$100 → P2；≥$100 → P1 + REFUND_MISMATCH | 放 | 照现有 |
| ALREADY_CLOSED | VOID | ALREADY_CANCELED | 放 | — |
| ABORTED（没动钱） | VOID | MANUAL 或 DEFERRED（备注变了就 DEFERRED，交给判定轮重判） | 放 | P2 |
| FAILED_AFTER_UNLOAD（钱已退回钱包，卡没销） | FAILED，`fail_code=CLOSE_FAILED_AFTER_UNLOAD` | MANUAL 粘住 | **不放**（防 ARS 往这张卡再充值） | P2，人工在 KAPOK 后台注销后用 `aos_hold` 记结论 |
| 还在跑 / UNKNOWN | POLLING | CANCELING | 不放 | 超过 1 小时报 P2 |

转出的 transactionId 写进 `refund_ledger`。熔断、连续失败刹车都按意向单计，与万卡同一口径。

## 5. 改动清单（估算）

| # | 仓库 | 内容 |
|---|---|---|
| ① | CCS 迁移 `0015_aos_kapok_cancel.sql`（up / down） | §4.3 |
| ② | CCS `src/aos/client/kapok_port.py`（新） | 快照读取 + 任务提交 / 读取 |
| ③ | CCS `executor/engine.py`、`store_pg_exec.py`、`scripts/run_shadow.py` | KAPOK 分支、推进段、收口、心跳门、开关 `AOS_KAPOK_EXEC`（默认关） |
| ④ | CCS `scripts/aos_hold.py` | 能输入 KAPOK 卡号（19 位 cardId），用来清 `CLOSE_FAILED_AFTER_UNLOAD` 粘住卡。要和「禁传全卡号」那道闸一起重新设计（兼容清单 §8.2-3） |
| ⑤ | kapok-loader `kapok.py`（unload / close / 卡详情取余额和备注 md5）、`runner.py`、`queue.py`、`config.py` | §4.4。函数都放在 ①（aos schema，由 CCS 迁移统一管），kapok-loader 不另建迁移 |
| ⑥ | 测试 | CCS：Mock 按 KAPOK 真实返回写，含故障注入（转出成功后注销失败、PROCESSING 卡住、备注变化、超额、Mac 崩后重领）；突变测试 `scripts/mutate.sh`；对抗审查。kapok-loader：单测；沙箱实测「冻结 → 解冻 → 转出 → 注销」（要先开一张新沙箱卡） |
| ⑦ | 文档 | CCS PRD、ADD §1.2（唯一写动作不再只是注销）、外部契约、台账；kapok-loader ADD；联锁方案 §5-⑤ |

## 6. 前提：A 层写完也不能开闸，还差这些（兼容清单 §7.5 第 2–4 步）

| 项 | 为什么挡 |
|---|---|
| 覆盖率门、AUTH 入库门按卡商分开算（TD-01） | 现在两道门永远不过，执行器零出手（这是 fail-closed，不会误销） |
| B1：KAPOK 备注来源 + 修掉写死的 `nickname_unverified=False` | R. / hold 认不出，会误销保留卡 |
| B5：新卡规则（零消费 + 卡龄 < 7 天 + Meta 正常 → 转人工） | 现在 READY 名单里有不该销的卡 |
| `ALREADY_GONE` 认 KAPOK 的 `CLOSED`（两票制） | 已注销的卡会一直列为待注销 |
| D5 零行放行补丁 | 刚开始刷卡的户可能落在零行区间 |

建议：A 层和这些前提项**并行写**，A 层用开关保持关闭，一起过测试和审查后再开。开闸后，**第一张真卡的转出和注销由 Owner 逐笔批准**。

## 7. 风险与不知道的事

- **快照代替现读**：CCS 侧判定用的余额最长 10 分钟前、备注最长约 1 小时前。由 Mac 出手前现读 + 护栏（备注 md5、余额上限、状态）兜底。这改变了 CCS 铁律 3「实时三重查禁缓存」的落实方式，要 Owner 确认（A2）。
- **解冻后的几秒窗口**：Q4 已接受。
- **备注 md5**：备注是 AM 在 KAPOK 后台写的；采集器每小时同步一次。AM 刚改备注、采集还没跟上时，Mac 会因 md5 不一致中止，这张卡回 DEFERRED 等重判。代价是慢，不会误销。
- **未实测**：卡详情 GET 是否必须签名（不影响本方案：卡详情由 Mac 读）；KAPOK 幂等键的长度上限（`ccs-unload-<uuid>-1` 约 48 字符，充值键 `ars-<uuid>` 已在生产用过）；close 在生产上的耗时（沙箱约 3 秒）。
- **ARS 解冻提醒**（联锁方案 §10）：CCS 解冻并注销 ARS 冻过的卡后，ARS 可能还会发「请人工解冻」。本稿没有核对 ARS 的分支，放进实施时一并处理。
- **工作量**：三个仓库、两份迁移，加 Mock、突变测试和对抗审查。按现有规矩分批交付，每批先给 Owner 看。

## 8. 需要 Owner 拍板

| # | 问题 | 建议 |
|---|---|---|
| A1 | 执行架构：①Mac 上一个「注销任务」一口气做完解冻 → 转出 → 确认 → 注销；②每一步一张单，CCS 跨跳推进 | ✅ **已拍板（12-16，按建议）**：**①**。②会让解冻到转出之间隔一跳（5 分钟），违反 Q4「立刻」，也多出 3 倍的中间状态 |
| A2 | CCS 侧判定改用快照（余额 ≤10 分钟、备注 ≤约 1 小时、状态读名录），由 Mac 出手前现读 + 护栏兜底，可以吗？ | ✅ **已拍板（12-16，按建议）**：**可以**。ARS 12-11 起就是这样做的；Mac 现读才是真正的出手前检查 |
| A3 | 转出上限：Mac 现读的 `available` 超过「落单时快照 + $100」就不转，转人工；≥$500 大额规则按「快照和现读取大」判 | ✅ **已拍板（12-16，按建议）**：**按建议**。$100 与退款差额 P1 线一致；上限只拦异常多的钱，不拦少的 |
| A4 | 开关与顺序：A 层先写、默认关闭；与 §6 前提项并行；全部通过测试和审查后再开；第一张真卡逐笔批准 | ✅ **已拍板（12-16，按建议）**：**按建议** |
| A5 | 人工工具：`aos_hold` 同批支持 KAPOK 卡号（清粘住卡要用）；`g1_cancel_one`（手动单卡注销）的 KAPOK 版本先不做，人工注销仍在 KAPOK 后台「先转出、再注销」 | ✅ **已拍板（12-16，按建议）**：**按建议** |

## 9. 实施进度

| 批 | 内容 | 状态 |
|---|---|---|
| 1 | ① CCS 迁移 `0015_aos_kapok_cancel.sql` / `_down.sql`（CCS 本地分支 `ccs/a-layer-kapok-1216`） | 12-16 已写；第 2 批时补一处：领取结果加 `unfrozen`（这单解冻过，Mac 中止时据此把卡冻回去），重跑全过。本地 PG16 实测：9 项自检全过；行为测试全过（提交校验、唯一索引、在途充值推迟、各步护栏、转出累计上限、Mac 崩溃重领同键同额、UNKNOWN 回退与 12 次上限、总闸闸下只收尾动过钱的任务、锁不见了中止、心跳）；回滚在有未结任务时正确中止，收口后回滚与重装都成功。**未提交、未落库** |
| 2 | ⑤ kapok-loader 注销任务（kapok-loader 本地分支 `ccs/a-layer-1216`） | 12-16 已写：`kapok.py` 卡详情摘要（状态 / 可用余额 / 备注 md5，其余字段含验证码当场丢掉）、转出、注销；`runner.py` 一单走完「现读 → 守门 → 解冻 → 全额转出（≤3 次）→ 复读 0 → 注销 → 回查 CLOSED」，每步先写库、写不上就停；中止时卡是这单解冻的就冻回去；`queue.py` 领取 / 记步 / 回写（数据库版 + 内存版）；开关 `KL_CCS_ENABLED` 默认关，顺序冻卡 → 注销 → 充值；沙箱命令 `e2e-sandbox-ccs`。单元测试 135 个全过（新增 36 个：正常路径、守门、各类故障与重领、写库失败、开关与顺序）。**未提交、未部署** |
| 3 | ②③ CCS 执行器 KAPOK 分支、推进段、收口（CCS 本地分支 `ccs/a-layer-kapok-1216`） | 12-16 已写：`executor/engine.py` 执行轮 KAPOK 分支（心跳超 10 分钟不上锁 + P2；KAPOK 冻结卡不拦；AMS 为 active 一律推迟，不走万卡「租约已结束照销」；上锁落 `LOCKED` 单，快照记 channel / 备注 md5 / 转出上限 = 快照 + $100（租约未确证结束时上限压到 $500 以下）），推进段（满 2 分钟复核 ARS 在途、充值在途、AMS 再次 active、`in_use` 后交给 Mac；窗口外或数据未就绪就等；总闸闸下或开关关就作废放锁；锁超 2 小时 P2），收口（CLOSED 走万卡同一套成功 / 差额规则；ALREADY_CLOSED 记已注销；ABORTED 备注变 / 超上限推迟重判，其余粘住转人工；转出成功但注销失败粘住转人工且**不放锁**，孤儿锁清扫在 SQL 里豁免；任务卡住超 1 小时 P2）；新文件 `client/kapok_port.py`（全部只读快照 + `aos.kapok_cancel_submit`，`cancel` 直接报错）；开关 `AOS_KAPOK_EXEC` 默认关，关时 KAPOK 卡照旧转人工。测试：新增 33 个，全套 1375 过 / 103 跳过；ruff、mypy 全过。**未提交** |
| 4 | ④ `aos_hold`、⑥ Mock 故障注入 / 突变 / 对抗审查、⑦ 文档、沙箱实测 | 12-16 已写（除沙箱实测）：`holds.py` 收 KAPOK 卡号（19 位、首位 1；RPS 实查 120 张全部如此，卡面号码首位不会是 1，贴错照样拒绝不回显），「转出后注销没成」记结论时同一事务放停充锁（只放该卡最近一张实弹单就是这类失败的锁）；`--void-intent` 与 g1 仍只管万卡；故障注入：执行轮 5 个读口、推进段 4 个口逐个注入异常，都不多销、不漏锁；突变 25 处全部见红；本地 PG16 真跑放锁 SQL、孤儿锁豁免、`LOCKED` 落单 / 重复落单被唯一索引挡住；文档：CCS ADD §十四 + §1.2 第 7 条、外部契约、台账 #92；kapok-loader ADD §8.5、部署运维手册 §14（草案）、告警目录。测试全套 1396 过 / 103 跳过；ruff、mypy 全过。对抗审查（独立子代理只读审两个仓库）：没发现多转出、钱去错地方的路径；修了 3 处——① 余额 0 的卡注销被拒原先回 UNKNOWN、重放同一个拒绝直到卡死，改成 ABORTED（0015 约束与回写、kapok-loader、内存队列三处同改；本地 PG 新增 T10 全过，原行为测试全过，回滚重装成功）；② 提交成功、改 SENT 前进程没了，闸下会把已在 Mac 手里的单作废放锁，改成先查任务表；③ 复核读的是意向单上的旧户号，改成当前映射，AMS 查无此户不再放行。未闭环 4 项中「重试用完没有人工出口」已按 Owner「同意，写 aos_hold kapok-retry」补上：迁移 0015 加函数 `aos.kapok_cancel_rearm`（只授 fm_service；操作员名单内、原因必填、每任务最多 3 次、审计同事务、卡状态不变）、审计表结论加 `kapok_retry`；`aos_hold kapok-retry` + list 一段；本地 PG 自检 10 项、新增 T11、端到端、回滚 / 重装全过；CCS 测试 1406 过。其余 3 项仍待拍板（CCS ADD §14.6）。kapok-loader 测试 136 过。**沙箱实测要 Owner 在 Mac 上跑（部署运维手册 §14.1）。未提交** |
| 5 | 沙箱实测受阻后的待拍板项（12-16 Owner「按建议，冻结卡先转人工，其余三项照办。第四的我已经问kapok客服了，等他们回复。」） | 12-16 已写：① 冻结卡先转人工——CCS `executor/engine.py` `KAPOK_AUTO_UNFREEZE`、kapok-loader `runner.CCS_AUTO_UNFREEZE` 两个代码常量默认 False；关着时 CCS 把冻结的 KAPOK 卡转人工 `CARD_SUSPENDED_NEED_UNFREEZE`（不粘住）+ `P2_CARD_FROZEN`（KAPOK 措辞），Mac 读到 FROZEN 不解冻（没动过卡 → ABORTED `CARD_FROZEN`，CCS 回待重判；动过卡 → FAILED_AFTER_UNLOAD 人工）；沙箱 `--freeze-first` 只在该进程里打开。② 迁移 0015：「动过卡」含解冻过（闸下继续收尾、锁不见了只延后不中止）。③ 领取超时 5 → 15 分钟。④ 卡已注销时补发转出被拒怎么记：~~等 KAPOK 答复，未改~~ ✅12-16 KAPOK 答复「返回第一次的结果」→ 现有代码正确，不改（见第 8 行）。验证：CCS 测试 1408 过 / 103 跳过，ruff、mypy 全过；kapok-loader 139 过；本地 PG16 自检 10 项、behave / T10 / T11 / 新增 T12 全过（T5 补 6 / 14 / 16 分钟三档）；手动突变代码 7 处、SQL 2 处全部见红。**未提交** |
| 6 | 上线第 1 步：RPS 执行迁移 0015（Owner「给我 0015 完整 SQL，我去 Supabase 执行」） | ✅ 12-16 下午 Owner 在 Supabase SQL Editor 执行（提交 8fe13d9 版，确认框里的 4 条 drop 都是删旧约束 / 索引后立刻重建）：自检 10 行全 true；开发者北京 14:3x 只读复核——意向单约束与两个索引带 LOCKED、审计约束带 kapok_retry、领取函数含 15 分钟超时与「解冻过算动过卡」、aos 下 KAPOK 函数 6 个、原有意向单 1258 张未动、任务表 / 审计表 / LOCKED 单都是 0、总闸未拉。两个开关（KL_CCS_ENABLED、AOS_KAPOK_EXEC）仍关，不会注销任何卡。 下一步按 kapok-loader 部署运维手册 §14.2 第 2 步（每步等 Owner 批准）。 |
| 7 | 上线第 2 步：Mac 部署新版 kapok-loader（Owner「开始第 2 步，给我 Mac 部署命令」） | ✅ 12-16 北京约 14:38 Owner 在 Mac 部署：生产目录 ~/FOS/kapok-loader 由 main（2303d65，与 main 最新只差文档 / SQL，无代码差）切到 c8a444a（分离状态，不动 main；沙箱工作目录占着分支名）；.env 无 KL_CCS_ENABLED（默认关）；Mac 的 Python 3.9.6 跑测试 139 个 OK；check 显示 freeze=开、token_shared=开、ccs=关；launchctl 重启后 state = running。开发者只读核对：重启后心跳 14:39–15:24 每 5 分钟一条全 SUCCESS；新代码处理充值 2 笔全 SUCCESS（最近 15:24）；注销任务表 0 条。回滚：git checkout main 后 launchctl bootout / bootstrap。 下一步：第 3 步 CCS 部署新版、AOS_KAPOK_EXEC=0、观察一天（等 Owner 批准）。 |
| 8 | 上线第 3 步：宝塔部署新版 CCS（Owner「开始第 3 步，给我 CCS 部署命令」「等锁释放再换容器」）+ KAPOK 12-16 答复 | ✅ 12-16 北京 17:44 Owner 在宝塔换容器：镜像由 c27b66b 打包构建（BUILD_INFO 对、依赖 pip freeze md5 新旧一致、`kapok_exec_enabled()` = False）；等判定锁 90813001 在 16:52 释放后换容器（中途多跑了一次 `docker rm -f`，随即重新 `docker run`，短暂停机）；`docker ps` 为 Up，日志 `[build] sha=c27b66b`，启动即跑每日刷新。开发者只读核对：`aos.config_param.build_sha` = c27b66b（17:44 写入）；无在途意向单，注销任务表 0 条；过去一小时唯一的新告警是换容器前 16:50 的 P2_EXEC_DATA_STALE（今天资料未齐，旧问题）。回滚镜像 `aos-shadow:e197ea0`。观察一天后再走第 4 步。 KAPOK 12-16 答复（Owner 转述）：① 卡已注销后用同一幂等键重发转出 → 返回第一次的结果（与 12-11 书面答复「idempotencyKey＋client_id 永久唯一」一致），现有代码（卡已 CLOSED 时同键补发：成功记转出、被拒按钱没动）就是对的，不改；② 生产卡能解冻 → 两个自动解冻开关仍关，等沙箱或生产一张卡逐步批准验证通过后再开；③ webhook 不一定要接 → 方案不依赖 webhook（以 Mac 读卡详情为准），不改；④ 沙箱卡能否解冻 / 换新卡：等 KAPOK 回复，沙箱实测仍受阻。 |
| 9 | 沙箱实测（尾号 0600）→ kapok-loader 转出后复读修正（Owner「同意，写转出后复读余额的修正」「提交并推送修正和文档」） | 12-17 沙箱实测（尾号 0600，$20）：第 1 笔转出成功（12:13:53）后 3 秒读到的仍是旧余额，程序又发一笔全额转出，KAPOK 回 INTERNAL（5xx），两遍各原地重发 4 次 → 8 笔失败流水，钱没多动，卡余额 0、仍 ACTIVE（结论 UNKNOWN `UNLOAD_INTERNAL`）。修正：转出成功后每 2 秒复读，等余额比转出前低才往下走（≤60 秒；Owner 12-17：生产约 30 秒更新余额、转出无手续费），等不到 → UNKNOWN `UNLOAD_NOT_REFLECTED`，不发新转出、15 分钟后重领。沙箱交易明细每笔记 -18.50 USD（发的是 2000 分），Owner 说生产转出无手续费，按沙箱现象记录、代码不改。 kapok-loader 测试 141 过（新增 2 个），两处改坏各被 2 个测试抓到；待 Mac 部署后沙箱复测。 |
| 10 | 修正部署与沙箱复测（Owner「已切到 7bf37c8 并重启，复测结果」） | ✅ 12-17 北京约 12:3x 复测通过：Owner 在 Mac 把生产目录 ~/FOS/kapok-loader 由 c8a444a 切到 7bf37c8（分离状态），Mac 测试 141 个 OK，launchctl 重启后 state = running；沙箱后台给尾号 0600 的卡转入 $20 后跑 `e2e-sandbox-ccs --live`：起始 ACTIVE 可用 2000 分 → 转出 1 次共 2000 分、1 个流水号 → 注销 → 回查 CLOSED；同一任务再跑仍 CLOSED、转出次数不变（✓）。开发者只读核对：重启后心跳 12:32 SUCCESS，重启前 12:16 一轮充值 2 笔全 SUCCESS。生产 CCS 开关仍关，未注销任何真卡。冻结卡解冻路径仍待 KAPOK 答复沙箱能否解冻。 |
| 11 | 冻结卡路径沙箱实测（Owner「沙箱能解冻」） | ✅ 12-17 冻结卡路径沙箱实测通过（KAPOK 答复「沙箱能解冻」；Owner 在沙箱开新卡、转入 $20）：`e2e-sandbox-ccs --freeze-first --live` 起始 ACTIVE 可用 2000 分 → 先冻结 FROZEN → （只在该进程打开自动解冻）解冻 → 转出 1 次共 2000 分、1 个流水号 → 注销 → 回查 CLOSED；同一任务再跑仍 CLOSED、转出次数不变（✓）。至此 A 层各步骤在沙箱都已实测。生产两个自动解冻开关（CCS `KAPOK_AUTO_UNFREEZE`、本程序 `CCS_AUTO_UNFREEZE`）仍关：先按第 4 步用一张未冻结的真卡逐步批准跑通，再挑一张生产冻结卡逐步批准验证解冻，通过后经 Owner 批准再改。 |
| 12 | 第一张真卡改走白名单（Owner「走白名单方案」「提交并推送白名单」） | CCS 提交 297b436：新增 `AOS_KAPOK_ONLY_CARDS`——没设 / 空 / 格式不对 = 一张都不放，填卡 ID = 只放这几张，`ALL` = 不限；不在名单上的 KAPOK 卡 `DEFERRED/KAPOK_NOT_ALLOWLISTED`（CCS ADD §14.4）。原因：`AOS_KAPOK_EXEC` 是全局开关，RPS 现有 15 张 KAPOK 卡已判 READY；Owner 提议的那张生产卡所在账户 AMS 为 Active，CCS 不会排期。CCS 测试 1414 过 / 103 跳过，ruff、mypy 全过，两处突变见红。建议的第一张真卡见 CCS 台账 #92 续九。✅12-17 北京约 13:50 部署 5979ecd，之后执行开关打开、白名单放 1 张。 |
| 13 | 刷卡流水按渠道分开判（Owner「先复查再写修正」「提交并推送修正」） | 首张真卡 15:05 那轮没跑：执行器出手前的刷卡流水检查只看万卡两个商户，万卡休眠后两商户已停更 33 / 175 小时（上限 6 小时），整轮不新销（12-12 起如此），KAPOK 流水其实是新鲜的。CCS 提交 bb559d7：`AOS_KAPOK_EXEC=1` 时万卡、KAPOK 两组分开判，只停一组 = 那组的卡 `DEFERRED/AUTH_MIRROR_STALE`，两组都停照旧整轮不新销，开关关着完全不变（CCS ADD §14.4）。CCS 测试 1425 过 / 103 跳过，ruff、mypy 全过，四处突变见红。✅12-17 北京 15:38 部署；换容器时判定锁占用、判定轮被打断后重跑，只读核对无在途单、无新告警。首张真卡结果待记。 |
| 14 | 余额探针读 KAPOK 余额快照（Owner「先复查再写修正」「提交推送并给部署」） | 首张真卡第二道拦截：每日刷新的余额探针只认万卡，在服 46 张卡全是 KAPOK → 覆盖 0/46，刷新反复重跑，执行器走不到。CCS 提交 4739146：KAPOK 卡改读余额快照，只写余额、不写卡状态 / 备注（CCS ADD §14.4）。CCS 测试 1428 过 / 103 跳过，四处突变见红。✅12-17 北京 17:34 部署，17:45 覆盖 46/46。 |
| 15 | 封户确认名单加 1 户（Owner「把这个户加进封户确认名单」） | 首张真卡第三道拦截：出手前现查 Meta 报 200（没权限）→ `MANUAL/G2_API_ERROR`。该户 AMS Disable，Owner 确认已封。CCS 提交 c824787：`BANNED_CONFIRMED_ACCOUNTS` 共 17 户。CCS 测试 1429 过。✅12-17 北京 17:57 部署，18:19 该卡回到 READY。 |
| 16 | 第一张真卡注销成功 | ✅12-18 md5 771934（$20）：14:26 上锁建单（意向单 #1287）→ 14:33 Mac 转出 1 笔 $20、注销、回读 CLOSED → 14:39 收口，应退 = 实退，差额 0。同日发现 RPS 对账 DATA_GAP 让 32 张卡转人工，根因是 K7 万卡休眠开关被失败授权误唤醒，RPS K11 修正（`RPS-迁移变更记录.md` §16），12-19 对账重跑后消除。 |
| 17 | 白名单放到 ALL，正式上线（Owner「方案 A，先放 3 张测试卡」「第 2 轮白名单改成 ALL」） | 12-19 两次人工清当日执行占位（Owner 在 RPS 执行，与 `release_exec_round` 同效）当天加跑两轮：第 1 轮 3 张均被检查拦下（1 张早已注销、1 张近 7 天有消耗、1 张 AMS 卡段对不上转人工）；第 2 轮 `ALL`：5df776 余额 0 直接注销成功（意向单 #1288），4 张早已注销收口，Meta 读不到 8 张、卡段对不上 2 张转人工，有消耗的暂缓。现状：执行开关开、白名单 `ALL`、Mac 开关开，自动解冻仍关，每天北京 08:00 后一轮。遗留：15 张 KAPOK 卡 AMS 登记卡段与实际不符（待 AMS 修正后人工放回）；8 张 Meta 读不到的卡待 Owner 决定是否加封户名单；带零头金额的转出待生产自然实测。详见 CCS 台账 #92 续十三。 |
| 18 | 封户卡提前转出余额（Owner 12-21「全部按建议」「改用单独表」） | 只转出、不注销，不过 3 道门；与本通道共用停充锁和 Mac 执行链，注销任务表与函数不改。方案、拍板、改动、上线顺序见 `kapok/docs/CCS-KAPOK封户卡提前转出方案.md`。代码已写完、测试通过，未部署 |
