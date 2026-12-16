# CCS ↔ ARS 联锁方案（D6）· 草案 v0.1

> 状态：**方案稿；Q1–Q6 全部已拍板（2026-12-16）**。本稿只读核对、零改动：没有改 ARS / kapok-loader / CCS 任何代码，没有写库。
> 依据：ARS `nexmax63/ars` main @1506cf8（2026-12-14）、kapok-loader main、CCS `nexmax63/aos` main；RPS（emeajpxhvbodhbolgete）2026-12-16 只读查询。
> 关联：`CCS-接手与KAPOK兼容清单.md` §4.1（D1/D6、允许转出余额）、§7（B1–B5）、§9（ARS 代码核对）。

---

## 1. 要解决什么

KAPOK 销卡改成两步：**先转出余额（card/unload），再注销（card/close）**。有余额的卡不能注销（沙箱实测 `FAILED_PRECONDITION`；AM 负责人确认）。

所以 CCS 开始转出到确认 CLOSED 之间，任何一笔充值进来都会出问题：

- 充值落在转出**之后、注销之前**：注销被拒，CCS 要再转一次。这是浪费，但不会丢钱。
- 充值落在**注销之后**：沙箱实测往已注销卡充值返回 `INTERNAL 500`。钱应该没进卡，但 ARS 的队列单会变成 FAILED 或 UNKNOWN，要人工核对。
- **ARS 把 CCS 正在处理的卡又充回去**：这是 #63续二「和充值系统互相避让」要防的事。旧前提是「销卡会退款，所以钱不会丢」。改成两步之后，这个前提不再成立。

现状：ARS 全仓库零处读取 `aos.cancel_lock`（@1506cf8 grep 核实）。

## 2. 核对结果（2026-12-16，只读）

| # | 事实 | 出处 |
|---|---|---|
| F1 | **CCS 候选户在 ARS 已停充**。ARS 只给 `fm.ams_account_service.in_use` 的户充值，判据是 AMS `account_customer_history.status='Active' and end_date is null`。CCS 候选是 AMS 非 active（#78）。两者口径方向一致。 | ARS `store.py:122`、`card_state.py:446` `ACT_NOT_IN_SERVICE` |
| F2 | ARS **每轮**都同步一次 AMS 名单（tick 的 ams 段）。AMS 状态一翻，ARS 下一轮就停充。 | ARS `shadow.py:1393` |
| F3 | 今天 03:37 / 03:38 UTC 两边的 AMS 快照对比：CCS 判非 active、ARS 却判 in_use 的户 = **0**；ARS in_use 但 CCS 快照里没有的户 = **0**。 | RPS 只读 |
| F4 | `aos.cancel_lock(card_no PK, intent_id, locked_at, released_at)`：共 919 行，当前未释放 **0** 行，最近一次加锁在 12-09。`fm_service` 已有 SELECT 权限，也有 RLS 策略。 | CCS `0003_aos_write_tables.sql:95`；RPS |
| F5 | 卡号口径对得上：ARS 映射中万卡是 `VC…` 20 位（222 张），KAPOK 是 19 位纯数字 cardId（53 张）。CCS 锁表现有行全是 `VC…` 20 位。**KAPOK 加锁时必须用 cardId**，和 ARS `card_no`、队列 `card_id` 同一个值。 | RPS 只读 |
| F6 | KAPOK 充值队列已在生产运行：`fm.kapok_load_queue` 从 12-11 起共 69 笔 SUCCESS，最近一笔在今天。 | RPS 只读 |
| F7 | 队列领取函数 `fm.kapok_load_claim` 只查四项：总闸、卡映射（KAPOK:PROD）、名录 ACTIVE、24h 限额。**不查 AMS，也不查 CCS 锁**。另外 UNKNOWN 重试和超时 CLAIMED 的重领**不过任何准入**。 | kapok-loader `sql/0001_load_queue_up.sql:163-284`；线上函数里不含 `cancel_lock`（已核实） |
| F8 | `fm.v_chargeable_cards` 属主是 postgres，没有设 security_invoker，并且已经要求 `ams_account_service.in_use`。 | RPS `pg_get_viewdef` |
| F9 | ARS 有**户失权自动冻卡**（T-O76），KAPOK 卡也走冻结队列（`fm.kapok_freeze_queue` 当前 0 行）。冻结卡**不能转出、不能注销**（Owner 确认），而且「解冻先走人工」。 | ARS `auto_freeze.py`、CLAUDE.md 边界表 |
| F10 | 53 张 KAPOK 映射卡都只对一个户，没有一卡多户。 | RPS 只读 |

**结论**：常态下，ARS 已经靠 AMS 名单避开了 CCS 候选户，联锁不是从零开始。真正要补的是下面 5 个缝。

## 3. 缝隙清单

| 缝 | 场景 | 现在会怎样 | 严重度 |
|---|---|---|---|
| G1 | **在途单**：户翻成非 active 之前已经提交的队列单（PENDING），或 UNKNOWN / 超时 CLAIMED 的重试 | 领取函数不查 AMS，照样执行，钱可能在 CCS 转出后到账 | 高 |
| G2 | **反向翻转**：CCS 处理期间，AMS 又改回 Active（RMG 改回、重新出租） | ARS 下一轮恢复充值，和 CCS 的转出、注销同时进行 | 高 |
| G3 | **两边 AMS 读数不一致**：CCS 读 `aos.stg_ams_status`，ARS 读 `fm.ams_account_service`（另有 dim 交叉核对），同步时刻也不同 | 今天是 0 差异（F3），但结构上可能出现 | 中 |
| G4 | **AM 手工补款**：经 Retool「可充卡名单」，或直接在 KAPOK 后台操作 | 名单本身已经按 in_use 过滤（F8），同 G2；直接在后台操作的，任何系统都拦不住 | 中 |
| G5 | **冻结卡**：ARS 已冻结（F9），或 CCS 处理期间被 ARS 冻结 | 转出失败，CCS 卡住 | 中 |

## 4. 方案：三层，任一层单独失效都不丢钱

### A 层：CCS 侧执行顺序（必做；不动 ARS）

单卡执行顺序如下：

1. **加锁**：插入或更新 `aos.cancel_lock(card_no=cardId, released_at=null)`，并提交事务。
2. **等待**（✅Q5）：至少等 2 分钟，让加锁前 ARS 已经算好、正在提交的单落进队列，并让 B 层有机会拒掉它们（依据见 Q5）。这是下限，**是否放行由第 3b 步的条件决定，不看时间**。
3. **复核**：全部满足才继续，任一不满足就转人工或下轮再试，**并保持锁不放**。
   - a. AMS 仍是非 active：CCS 快照和 ARS 的 `fm.ams_account_service` **两边都确认**。这一条补 G3。
   - b. 这张卡在队列里没有 PENDING / CLAIMED / UNKNOWN 的单。CCS 读不到队列（RLS，只开给函数），需要一个**只返回计数**的 definer 函数，见 §5-③。这一条补 G1。
   - c. 查卡详情：`cardStatus=ACTIVE` 就继续。如果是 FROZEN（✅Q4 自动）：经 kapok-loader 调 unfreeze，然后**立刻**重新查详情，确认 ACTIVE 后马上进入第 4 步，中间不插入其他等待。解冻失败、或解冻后仍不是 ACTIVE → 保持锁，转人工。其他状态（BLOCKED / EXPIRED / UNACTIVE 等）一律保持锁、转人工。这一条补 G5。
4. **转出**：`card/unload`，金额 = 当时的 `available`，用稳定幂等键（例如 `ccs-unload-<intent_id>-<n>`）。
5. **确认余额**：重新查详情，`available` 必须为 0；不为 0 就回到第 4 步，n+1，并设上限。
6. **注销**：`card/close`，用稳定幂等键；然后轮询直到 CLOSED（沙箱约 3 秒）。
7. **结束**：两票都认 CLOSED 后，按现有语义在终态释放锁（#46）。注销失败或中止时**锁不放**，转人工。

为什么先加锁、再查在途：锁提交以后，B 层会拒掉所有新领取的单。所以加锁之后只可能剩下加锁前已领取的单，第 3b 步能完整看到它们。顺序反过来就会留一个竞态窗口。

### B 层：kapok-loader 领取函数查锁（必做；改 RPS 函数）

在 `fm.kapok_load_claim` 的**新单分支**里，准入检查加一条：

```
exists (select 1 from aos.cancel_lock l where l.card_no = r.card_id and l.released_at is null)
  → REJECTED，reject_code = 'CCS_LOCKED'（终态，一分钱没动）
```

- 这是 KAPOK 出钱前的**最后一道门**。不管 ARS 的 Python 判定什么时候算的、用的数据多旧，都绕不过去。这一层补 G1 的新单部分和 G2。
- **重试分支（UNKNOWN / 超时 CLAIMED）不加这条**。这类单可能已经在 KAPOK 扣过款，同键重发只是取回第一次的结果。拒掉它会让单永远停在 UNKNOWN，账反而对不上。这类单由 A 层第 3b 步「等它到终态」来处理。
- UNKNOWN 重试满 12 次后 `next_try_at` 会被置空、永久停在 UNKNOWN，A 层就会一直等这张卡。这种卡由 §6 的超龄锁告警转人工。
- 函数是 SECURITY DEFINER、属主 postgres，读 `aos.cancel_lock` 不用另外授权。实施前需要核实属主和 search_path 写法（函数里 `search_path=''`，必须写全名 `aos.cancel_lock`）。

### C 层：ARS 判定与面板（建议做；纵深防御 + 让 AM 看得见）

| 位置 | 改动 |
|---|---|
| `store.py` | 新增 `ccs_locked_cards() -> set[str]`：`select card_no from aos.cancel_lock where released_at is null`。InMemory 存储也要加一个对应实现。 |
| `card_state.py` `GuardContext` / `build_guard_context` | 新字段 `ccs_locked: frozenset[str]`。取数失败时（✅Q2）：降级为空集，打日志，发 P2，本轮照跑；用自己的软失败包装，**不借** `_ams_extra`（那个包装的标签和棘轮专属 AMS）。 |
| `card_state.py` `eligible_for_recharge` | 放在 `CARD_{status}` 之后、`STATE_*` 之前：`if card_no in ctx.ccs_locked: return False, "CCS_LOCK"`。这里的判定会同时作用于 shadow、overnight、manual 和恢复重发（`recharge.py:611`），四条路一处改完（见 §9）。 |
| `fm.v_chargeable_cards` | `CREATE OR REPLACE`，列不变，加一句 `and not exists (select 1 from aos.cancel_lock l where l.card_no = m.card_no and l.released_at is null)`。AM 面板就看不到锁定的卡，补 G4 的面板部分。 |
| `test/test_chargeable_parity.py` | 造一张锁定卡，两边都要判不可充；再造一张锁已释放的卡，两边都要判可充。 |
| `auto_freeze.py` | 候选卡如果有未释放的 CCS 锁，就跳过冻结，只记日志（Q3）。 |

不改 `in_ars_scope`：锁定卡大多已经因为 AMS 非 active 出界了；G2 的情况下户回来了，告警照常发是对的。

## 5. 改动清单（每一项都要先过评审，再经 Owner 批准）

| # | 仓库 / 位置 | 内容 | 谁执行 |
|---|---|---|---|
| ① | kapok-loader `sql/0006_claim_ccs_lock_up/down.sql` | `fm.kapok_load_claim` 新单分支加 `CCS_LOCKED`。**✅ 12-16 已执行（自检 8/8，开发者只读复核通过；见 RPS-迁移变更记录 §14）** | Owner 在 Supabase SQL Editor（RPS）粘贴执行 |
| ② | kapok-loader 同一迁移（已并入 0006，✅ 12-16 已执行） | 新增 `fm.kapok_load_inflight(p_card_id text) returns int`：只返回计数，不返回金额和单号；只授给 `fm_service` | 同上 |
| ③ | ARS 迁移 `0073_fm_chargeable_ccs_lock.sql` | 改视图。**12-16 已写，本地 PG16 回放 73 个迁移通过、视图拦锁定卡实测通过；✅12-16 已提交并由 Owner 在 RPS 执行，复核通过** | 同上 |
| ④ | ARS `store.py` / `card_state.py` / `shadow.py` / `alerts.py` / `overnight.py` / `auto_freeze.py` / 测试 | C 层的代码。**12-16 已写（ARS 本地分支 `ccs/d6-ccs-lock-1216`），ruff 通过、mypy 无新增；pytest 全套与改动前基线逐条对比无新增失败（新增 9 条全过，含 parity）；✅12-16 已合 main（`2dbd7aa`）并发版，0073 已执行，详见 RPS-迁移变更记录 §15** | ARS 发版（避开北京时间 20:25–23:45） |
| ⑤ | CCS | A 层执行顺序。这一项本来就在 §7.5 的「KAPOK 执行通道」里 | CCS 发版 |

**实施前要查清的事**（2026-12-16 只读核对）：

- 测试库：`test/dbutil.py` 的 `RPS_STUB_DDL` 已经预置 `aos` schema，并有先例 `aos.v_mapping_offline` 桩表（:135）。照这个先例，在桩里补一张 `aos.cancel_lock`（列按 CCS 0003）即可；迁移 0073 本身**不建** aos 表。✅ 已查清
- ARS 连库角色：真写路径用 `ARS_FM_SERVICE_DB_URL`（`config.py:221`），即 `fm_service`；它已有 `aos.cancel_lock` 的 SELECT 权限和 RLS 策略（F4）。✅ 已查清
- ARS 每轮周期：代码默认 `poll_interval_s=300`（`config.py:71`），可用环境变量 `ARS_POLL_INTERVAL_S` 覆盖。**生产服务器的实际值未核实**。Q5 定数字前要先确认。

## 6. 告警与闭环

- **超龄锁**：锁持续超过 N 小时（建议 24 小时）还没释放 → CCS 发 P2。ARS 侧也可以每天统计一次「被 CCS_LOCK 拦下的卡数」，只计数，不逐卡报警。
- **B 层拒单**：出现 `REJECTED/CCS_LOCKED` → 这说明 ARS 判定和锁之间发生了竞态，B 层成功拦住了。按每天计数记录，不打电话。
- **A 层复核不过**：保持锁、转人工清单；第二天还没过就 P2。
- 以上计数可以挂进 P148 一类的断言，口径到实施时再定。

## 7. 上线顺序与回滚

| 步 | 内容 | 对现网的影响 |
|---|---|---|
| 1 | ① ② 落库 | 当前 0 把未释放锁（F4），**零影响** |
| 2 | ARS C 层发版，③ 视图 | 同上，零影响 |
| 3 | 演练：沙箱 / Mock 加一把锁，看三处是否都拦、计数和告警是否出来，再释放 | 不碰生产卡 |
| 4 | CCS A 层上线，先 dry-run | — |
| 5 | 第一张真卡：Owner 逐笔批准转出和注销 | — |

回滚：三层互相独立。① 有 down 脚本，恢复原函数；③ 用 `CREATE OR REPLACE` 改回原定义；④ 回退 ARS 的那次提交。任何一层回滚，其余两层照常生效。

## 8. 需要 Owner 拍板

| # | 问题 | 建议 |
|---|---|---|
| Q1 | 是否授权修改 **ARS 代码**（C 层）和 **kapok-loader 领取函数**（B 层）？#72 当时说「灰度期先不改」，现在 KAPOK 是两步销卡，前提变了。 | ✅ **已拍板（12-16，按建议）**：授权 B + C。每项改动仍按「先复查再改」，落库或发版前逐项经 Owner 批准。 |
| Q2 | ARS 读锁失败时怎么办：①降级为空集，同时告警 P2，本轮照跑；②整轮停充 | ✅ **已拍板（12-16，按建议）**：①。B 层是权威拦截。 |
| Q3 | ARS 自动冻卡要不要跳过有 CCS 锁的卡？ | ✅ **已拍板（12-16）：跳过**。 |
| Q4 | 已经被 ARS 冻结的 KAPOK 卡：①转人工，AM 解冻后 CCS 再处理；②CCS 自动解冻后立刻转出 | ✅ **已拍板（12-16）：② 自动**。代价：解冻到转出之间的几秒里，卡对原户可用，这个风险已知并接受。配套事项见 §10。 |
| Q5 | 加锁后等多久再转出？ | ✅ **已拍板（12-16，按建议）**：**等 2 分钟作下限，再按条件放行**（没有任何在途单才转出）。数据依据见 §11。原先写的「两轮 ARS 判定 + 10 分钟」已作废：有 B 层之后，加锁后才提交的单都会在领取时被拒，不再需要等 ARS 跑完一整轮。 |
| Q6 | AM 直接在 KAPOK 后台充值系统拦不住：要不要写一条操作规定？ | ✅ **已拍板（12-16）：不需要**。G4 的后台手工部分作为已知、已接受的风险保留；万一发生，CCS 在第 5 步复查余额时会发现，并重新转出。 |

## 9. 本稿没有覆盖、不知道的事

- 万卡侧：万卡在休眠，D9 要等万卡通知后台恢复。万卡销卡本身会自动退款，这套两步联锁对万卡不是必需；C 层对万卡卡同样生效，没有坏处。
- KAPOK 交易列表带 cardId+UNLOAD 的查询参数还没测通（需要带 startTime/endTime，未复测）。A 层第 5 步用的是查详情余额，不依赖这个接口。
- ARS 出钱口已全仓核对：`kapok_load_submit` 只有 `KapokQueueClient.recharge` 一个调用者，后者只被 `recharge.py` 的两处调用；这两处分别来自 shadow / overnight / manual 三个入口（都先过 `eligible_for_recharge`）和恢复重发（`recharge.py:611` 也过 `eligible_for_recharge`）。所以 C 层改一处，四个入口都生效。**AM 直接在 KAPOK 后台的操作不经过 ARS**（Q6）。

## 10. Q4（CCS 自动解冻）的配套事项

- 解冻要走 kapok-loader（私钥只在 Mac 上）。kapok-loader 客户端已经有 `unfreeze_card`，CCS 的执行通道要把「解冻」作为一种动作加进去，并沿用稳定幂等键。
- **沙箱还没测过「冻结 → 解冻 → 转出 → 注销」这条路径**（12-16 的探针没有覆盖冻结卡）。上线前要补一次沙箱实测。现在沙箱里已经没有 ACTIVE 卡，需要先开一张新卡。
- ARS 冻卡台账 `meta_auto_frozen` 记的是「已冻结」。CCS 解冻并注销后，ARS 之后可能还会发一条「请人工解冻 / 卡仍冻着」的提醒，那条内容就是错的。实施时要核对 ARS 的提醒逻辑：要么让它识别名录 CLOSED 的卡并静默，要么接受这条噪音。**本稿未核实具体会走哪条分支。**

## 11. Q5 的数据依据（RPS 只读，2026-12-16）

| 量 | 样本 | 结果 |
|---|---|---|
| ARS 从决定充值（`created_at`）到提交（`submitted_at`），KAPOK | 12-11 以来 209 笔（POLL / OVERNIGHT / COLDSTART） | P50 6 秒，P90 9 秒，P99 35 秒，**最长 39 秒** |
| ARS 从决定充值到终态（`terminal_at`） | 同上 | P50 5 秒，P90 37 秒，P99 43 秒，**最长 70 秒** |
| 队列从提交到领取 | 69 笔 | P50 2.8 秒，P99 5.6 秒，最长 5.7 秒 |
| 队列从领取到完成 | 69 笔 | P50 1.4 秒，P99 3.0 秒，最长 3.2 秒 |
| 队列重试次数 | 69 笔 | 最多 1 次：**生产上至今没有出现过 UNKNOWN 重试** |
| kapok-loader 心跳间隔 | 3 天 855 次 | P50 303 秒，最长 306 秒 |
| ARS 主循环每轮间隔 | — | **从库里测不出来**。`shadow_trigger_log`、`stg_card_balance_snapshot` 每张卡只保留最新一行，算出的间隔偏大、不可用。代码默认是 300 秒，服务器上的实际值未核实。 |

推导：
- 有了 B 层，锁提交之后才被领取的新单都会被拒。会落到卡上的，只剩「加锁前已经被领取」的单。
- 这类单从领取到完成最长 3.2 秒；ARS 从决定到终态最长 70 秒。等 2 分钟能覆盖已观测到的最大值，还留有余量。
- 真正的保证不靠这 2 分钟，而靠第 3b 步「没有在途单才放行」：Mac 中途崩溃时会出现超时 CLAIMED（10 分钟后才会被重领）或 UNKNOWN 重试，这两种情况都会被 3b 看到，CCS 会一直等到终态。
- 局限：样本只有 5 天（209 / 69 笔），而且 UNKNOWN 路径在生产上从未出现过，这类单的实际耗时没有数据。
- **B 层没上线之前**，这个 2 分钟不成立：那时得等 ARS 至少跑完一整轮，而轮间隔目前测不出来。所以上线顺序必须是 B 层先于 A 层（§7 已经这样排）。

