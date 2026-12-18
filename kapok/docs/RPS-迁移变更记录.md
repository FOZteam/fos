# RPS 迁移变更记录（KAPOK 相关）

> 写给：之后接 RPS / KAPOK 对账的新对话（AI 或开发者）。
> 范围：本文件从 2026-12-12 的 K1 记起。更早的 A1、B1、C1/C2、D1–D3、E1/E2 只在各自 SQL 文件头部有说明，这里没有补记。
> 生产库：RPS = Supabase `emeajpxhvbodhbolgete`。所有迁移由开发者写好，Owner 在 Supabase SQL Editor 整份粘贴执行；开发者只做只读核对。
> 文档只写角色（Owner / 开发者），不写人名；不含任何密钥、token、卡号。卡只用 md5 前 6 位指代。

---

## 总表

| 批次 | 日期 | 文件（fos 仓库） | 改了什么 | 状态 |
|---|---|---|---|---|
| K1 | 2026-12-12 | `kapok/sql/20261212_kapok_K1_reversal_expiry_up.sql` / `_down.sql` | 冲正配对新增「约 96 小时授权到期释放」规则；投影器和 P147 改用同一个配对函数；P147 新增第 ⑥ 项 | ✅ 生产已执行并核对 |
| K2 | 2026-12-12 | `kapok/sql/20261212_kapok_K2_ledger_cardflow_up.sql` / `_down.sql` | KAPOK 卡的充值、退回按卡的归属记进内部卡台账 `dtl.v_account_ledger_daily`；P146 新增第 ④ 项 | ✅ 生产已执行并核对 |
| 断言预算 | 2026-12-13 | `ops/sql/20261213_ops_assertions_budget_up.sql` / `_down.sql` | cron `ops-assertions` 预算 1100s → 1500s，超时 30min → 35min | ✅ 生产已执行并核对 |
| K3 | 2026-12-14 | `kapok/sql/20261214_kapok_K3_recon_ready_include_kapok_up.sql` / `_down.sql` | 每日对账就绪检查把 KAPOK 交易算进去（万卡停后不再因「0 笔」卡住对账） | ✅ 生产已执行并核对 |
| K4 | 2026-12-14 | `kapok/sql/20261214_kapok_K4_p146_loading_ams_up.sql` / `_down.sql` | P146 第 ④ 项只报「AMS 已分配给客户、却归不了户」的充值 | ✅ 生产已执行并核对 |
| K5 | 2026-12-14 | `kapok/sql/20261214_kapok_K5_revenue_kapok_fee_up.sql` / `_down.sql` | 收入视图发卡成本 = 万卡价差 × 万卡清算占比 + KAPOK 实际费用；P147 新增第 ⑦ 项 | ✅ 生产已执行；自检由开发者只读核对代替（见 7.4） |
| K6 | 2026-12-14 | `kapok/sql/20261214_kapok_K6_fact_exclude_kapok_cancel_up.sql` / `_down.sql` | 事实表 `card_payment_net` 不再扣 KAPOK 撤销（与正式对账一致），余额不变 | ✅ 生产已执行；自检由开发者只读核对代替（见 8.4） |

相关提交：`cb1beef`（K1/K2 首版）、`9bad09a`（K1/K2 修 CRLF 锚点 + K2 自检第 5 行期望值）、`344d7d7`（断言预算）、`dab60f5`（K3）、`28666c3`（K4）；K5/K6 与本节记录同一次提交。

> **在 Supabase SQL Editor 执行脚本的注意事项（2026-12-14 实测）**：编辑器不保留跨语句的会话状态，也不把整份脚本当成一个事务。
> 临时表在下一条语句里就不见了（不管有没有 `on commit drop`）。所以改动要放在同一个 DO 块里才是原子的，自检不能依赖临时表。K5、K6 的末尾自检因此报「临时表不存在」，改动本身已生效。

---

## 1. K1 · 冲正配对：约 96 小时授权到期释放

### 1.1 起因
- P147 一直报 WARN：**15 笔 KAPOK 冲正（REVERSAL）找不到对应的授权**。
- 只读核对结果：15 笔全是 $1 绑卡验证授权，KAPOK 在授权后**正好约 96 小时**自动撤销（与 96h 的偏差最多 51 秒）。在那之前的 14 笔 $1 已批准授权都是同样的行为。
- 这 15 笔对应的授权都没有生成扣款（CLEARING），所以当时没有金额影响；但旧规则（24 小时内、同卡、同金额、同商户描述）配不上它们，等于漏了一类规则。
- **陷阱**：md5 前 6 位 a1688e 的卡有两笔 $1 授权。冲正属于 12-08 06:12:14 那笔（没有扣款）；12-09 07:10 那笔是真实扣款。如果按「离冲正最近的授权」配对，会误删一笔真实扣款。

### 1.2 改了什么
- **新建 `ops.kapok_reversal_pairs()`**：返回（rev_id, auth_id, pair_rule），是冲正↔授权配对的唯一出处。
  - 规则 1 `24H_SAME_MERCHANT`：与旧规则逐字一致（24 小时内、同卡、同金额、同商户描述，取最近一笔 APPROVED 授权；一笔授权只配最早那笔冲正）。
  - 规则 2 `96H_AUTH_EXPIRY`：规则 1 没配上的冲正，配同卡、同金额、在它之前 95.5–96.5 小时的 APPROVED 授权（取最接近 96 小时的那笔，商户描述不限，排除已被规则 1 用掉的授权）。
  - 权限：已从 public、anon、authenticated、service_role、fm_rps_app 收回。
- **投影器 `ops.kapok_txn_projection_run`**：原来内联的 kp_rev 配对改为读上面的函数。被配对的授权不生成 CLEARING。
- **P147 `ops.assert_kapok_projection_parity`**：
  - 第 ⑤ 项 `unpaired_reversal` 改为读同一个函数。
  - 新增第 ⑥ 项 `reversed_auth_cleared`（FAIL）：已被冲正配对的授权，如果还有 `KAPOK:C:` 扣款行就报警（只看首见超过 2 小时的冲正）。
- 执行完会重跑一次投影：`ops.kapok_txn_projection_run(false, false)`。

### 1.3 指纹

| 对象 | K1 之前 | K1 之后 |
|---|---|---|
| 投影器 `ops.kapok_txn_projection_run(boolean,boolean)` | `9ed09d11d708093aee79e94de8bcc3dc` | `9f4d0c6b14eac69ee0d79ee378468bd9` |
| P147 `ops.assert_kapok_projection_parity(uuid)` | `f64f061769f97268d320748dab356ee7` | `467dfe7529a74eba2c5c7142f0d1535c` |

### 1.4 执行经过
1. 第一次执行报「K1 中止：投影器锚点出现 0 次（应为 1）」，整个事务回滚，生产没有任何改动（只读复核：两个指纹不变、配对函数不存在）。
   - 原因：生产函数文本是 CRLF 换行。脚本会把锚点从 LF 转成 CRLF，但在 Windows 上粘进 SQL Editor 后脚本本身已经是 CRLF，再转一次变成 `\r\r\n`，所以一处都匹配不上。
   - 修复（`9bad09a`）：4 个脚本在查找前先把锚点统一回 LF，再按目标函数的换行方式转换。本地用 LF 版和 CRLF 版各跑了一遍「执行 → 回滚 → 再执行」，指纹完全一致。
2. 用修好的版本重新执行：6 行自检全部 true，「16 笔冲正已配对」。

### 1.5 执行后核对（只读）
- 指纹与本地测试结果一致；配对 16 笔（规则 1 一笔、规则 2 十五笔）；已配对授权里有扣款的 0 笔。
- 2026-12-13 UTC 06:30 那轮断言：P147 六项全部 PASS（含新的第 ⑥ 项，以及原来报 WARN 的第 ⑤ 项）。

### 1.6 回滚
`kapok/sql/20261212_kapok_K1_reversal_expiry_down.sql`：校验当前指纹等于 K1 之后的值、反向替换后的指纹等于 K1 之前的值才执行；恢复投影器和 P147、删配对函数、重跑投影。

---

## 2. K2 · KAPOK 卡流水进内部卡台账

### 2.1 范围（Owner 2026-12-12 定）
- 只改**内部卡台账** `dtl.v_account_ledger_daily`。**客户对账单不改**：dtl 的对账单类视图（`v_account_statement*`、`v_pool_statement`、`v_looker_*`、`v_customer_tree`、`party.v_party_billing` 等，递归依赖共 69 个对象）都不读卡数据，只用 `dtl.customer_wallet_ledger` 和 Meta 消费；KAPOK 的户已经全部在里面（28/28 个有消费的户）。客户成本不变。
- 从 **2026-12-07** 起算（UTC 日切，USD 记账金额）。
- **开卡费、入金费不算给客户；小额费先不算；AOS 这次不处理。**

### 2.2 改了什么
- **新建视图 `dtl.v_kapok_cardflow_attributed`**：KAPOK 的 LOAD / UNLOAD（APPROVED、USD、金额 > 0、2026-12-07 起），每笔归到一个广告户：
  - `EFFECTIVE`：交易日落在 `public.card_account_mapping` 的哪段生效映射里，就归哪个户；
  - `BEFORE_FIRST_MAPPING`：卡在第一段映射生效之前的流水，算给第一段的户；
  - 同一天有多段映射重叠时只取一段（effective_from 最晚、id 最小），不会重复计；
  - 卡至今没有映射的，`ad_account_id` 为空（归不了户），留给 P146 第 ④ 项报警。
  - 权限：已从 public、anon、authenticated、service_role、fm_rps_app 收回。
- **`dtl.v_account_ledger_daily`**：在原定义上加一段读上面视图的 KAPOK 汇总，`recharge_amount += KAPOK 充值`，`card_return_out += KAPOK 退回`，`deposits_net` 随之变化。列名、列序、列类型都不变，属主、权限、下游视图不变。
- **P146 `ops.assert_kapok_mapping`**：新增第 ④ 项 `loading_unmapped`（WARN）：最近 7 天有充值、但归不了户的 KAPOK 卡。

### 2.3 指纹

| 对象 | K2 之前 | K2 之后 |
|---|---|---|
| `dtl.v_account_ledger_daily`（`pg_get_viewdef`） | `2c360148b2d3bf41e48b29a8b6b88a1f` | `2f2aad6378a7d88998ec78ec8452a197` |
| P146 `ops.assert_kapok_mapping(uuid)` | `86cba61c9fd5380f0991516fbca6de15` | `7a34cc803883a1e5f371be4411655e30` |

### 2.4 执行结果
- 自检 6 行里 5 行 true，第 5 行「列不变」显示 false。原因是**自检的期望值写错**：生产里 `card_balance_net` 的类型本来就是 `numeric(18,6)`，期望值写成了 `numeric`（本地测试库那一列是 `numeric`，所以本地没暴露）。列实际没变，否则 `CREATE OR REPLACE VIEW` 会直接报错。`9bad09a` 已把期望值改成 `numeric(18,6)`，生产不用重跑。
- 执行时的数字：
  - 已归户：充值 $55,078.00、退回 $6,712.95；
  - 归不了户：$2,894.00（充值 $2,036 + 退回 $858，共 20 张卡）；
  - 台账充值 $4,127,014.75 = 事实表 $4,071,936.75 + KAPOK $55,078.00；
  - 台账退回 $763,106.47 = 万卡 $756,393.52 + KAPOK $6,712.95（无重复计）。
- 执行后只读复核：retool_reader 仍可读台账。

### 2.5 那 20 张归不了户的卡
- 都是在 KAPOK 后台直接充值的，没有一笔经过 ARS 充值队列；除 1 张外都没有真实广告消费。
- Owner 规则（2026-12-13）：**备注里没有「名称+账户号」的卡不是客户卡，不用理会**；真分配给客户的卡，备注会写「名称+账户号」。
- 例外：尾号 4853、7029 两张已在 AMS 登记给客户，但当时备注没跟上；2026-12-13 北京时间 14:53 两张都已生成映射。
- 已知后果：P146 第 ④ 项会因为这类卡持续报 WARN（只看最近 7 天的充值）。判断条件要不要改成「备注里有账户号却没生成映射」或与 AMS 登记交叉比对，**待 Owner 定**。

### 2.6 回滚
`kapok/sql/20261212_kapok_K2_ledger_cardflow_down.sql`：校验台账当前指纹等于 K2 之后的值，恢复原定义后指纹必须回到 K2 之前的值；P146 反向替换同样双向校验；最后删掉归户视图。

---

## 3. 断言跑批预算调整（cron `ops-assertions`）

### 3.1 起因
- 2026-12-13 UTC 00:30 那轮跑到 980 秒时预算（1100 秒）用完，**末尾 19 项断言整体跳过**，包括 P146–P149（KAPOK 映射、投影、充值队列、冻卡队列）。体检因此报「已登记断言在最近完整跑批里没有执行」。
- 当时启用的清单按历史耗时合计约 1,380 秒，前几天每轮都报 `X_budget_tight`，还都会跳过 1 项。
- `ops.assert_sheet_slot_unresolved` 按 12-01 测到的 313 秒估算，至少连续 3 天每轮都被跳过。
- 不是 K1/K2 引起的：P146 约 0.1 秒、P147 约 1.3 秒，是因为排在末尾被跳过。

### 3.2 改了什么（只改这一条 cron 的命令文本，排期和断言清单不动）

| | 命令 | md5 |
|---|---|---|
| 之前 | `set statement_timeout = '30min'; select ops.run_all(1100);` | `bff838c1005cd6b48146c9a5298f93ef` |
| 之后 | `set statement_timeout = '35min'; select ops.run_all(1500);` | `9654dca8c622f8d0b288f5422d27d6d2` |

为什么是 1500 秒 + 35 分钟，而不是只把预算提到 1450 秒：
- 体检 `health.collect_cron` 规定：耗时超过超时时间的 80% 就报「cron 逼近超时」。超时保持 30 分钟的话门槛是 1,440 秒，正常跑批会天天报黄灯；改成 35 分钟后门槛是 1,680 秒。
- 1500 秒装得下约 1,380 秒的完整清单；超时比预算多 600 秒，比最长的单项（313 秒）还长，单项超出估算时不会整轮被掐断、全部结果作废。
- 正常最晚在 UTC xx:55 前跑完；UTC 00:30 那轮在 01:00 对账时段之前结束。
- 脚本有两道检查：现行命令必须与核对时一字不差；任务正在跑时拒绝执行。

### 3.3 执行后核对（只读）
- 2026-12-13 Owner 执行，自检 3 行全部 true。
- 第一轮新预算（UTC 06:30）：cron 成功，耗时 1,251 秒；**跳过 0 项**、没有 `X_budget_tight`；P146、P147 都执行了；`assert_sheet_slot_unresolved` 这次跑到了，实测 68.7 秒。
- 这轮 FAIL 从 81 条变成 82 条，新出现 3 条，都是原来排在末尾跑不到、或和同时段任务撞上而暴露的：
  - **P143 万卡宽窗回溯 33.5 小时没跑**：万卡已停，会一直 FAIL；停用这项检查还是标记万卡采集已停用，待 Owner 定。
  - **A5 `ops-purge-inactive-recon`**：误报。这个每周日 UTC 06:30 的清理任务和断言跑批同时开始，A5 检查时它还在运行（06:50 成功结束），被算成了失败。
  - **A29 映射漂移**：当时有 1 条映射按 AMS 分配应下线但仍生效；事后查漂移视图已经找不到这一条，没能确认是哪一条。

### 3.4 回滚
`ops/sql/20261213_ops_assertions_budget_down.sql`：命令必须是调整后的版本、任务不在跑，才改回 `'30min' … run_all(1100)`。

---

## 4. 还没收尾的（与上面三批直接相关）
- ~~P146 第 ④ 项的判断条件要不要改（见 2.5）~~：已由 K4 处理（见第 6 节）。
- 两个物化视图刷新（`refresh_mv_ar_created_attr` :28、`refresh_mv_ar_reject_events_attr` :26）在 UTC 0/6/12/18 点和断言跑批同时开跑，常超时（下一小时自动恢复）。要不要把其中一边挪开，待定。
- 「KAPOK 授权约 96 小时后自动释放」是不是固定规则、已扣款的授权会不会被撤销，要问 KAPOK 客服确认。

---

## 5. K3 · 每日对账就绪检查把 KAPOK 算进去

### 5.1 起因
- 2026-12-14 RPS 看板 KPI 全是 0。cron 33 `daily-recon-main` 在 UTC 01:05、01:15 两次失败：`check_daily_recon_inputs_ready` 报「原始交易 0 笔，输入没就绪」。
- 原因：D1 给这个检查加了「排除 `KAPOK:PROD`」。万卡 12-11 23:08 UTC 之后没有交易，只剩 KAPOK，于是 12-13 被判成 0 笔。

### 5.2 改了什么
- `public.check_daily_recon_inputs_ready(date)` 去掉 `and merchant_id is distinct from 'KAPOK:PROD'`，恢复到 D1 之前的原文。
- 指纹 `7640d1f80b323487f172c605ee3346fc` → `fd27a5731d24c366f6a9838dc159b159`（就是 D1 之前的原始指纹）。

### 5.3 执行结果
- Owner 执行，自检 3 行 true。只读复核：12-13 判为就绪，权限不变。
- 其他 12 处 D1 排除在万卡停后是否还合理，尚未逐一复查（见第 9 节）。

---

## 6. K4 · P146 第 ④ 项改为和 AMS 登记交叉比对

### 6.1 起因
- P146 ④ 对「近 7 天有充值、归不了户」的 KAPOK 卡一律 WARN。12-14 有 16 张、$1,795，全是备注没写账户号、AMS 也没登记的卡；按 Owner 规则（见 2.5）不是客户卡，但 WARN 天天亮，会淹掉真正要处理的情况。

### 6.2 改了什么（只改 `ops.assert_kapok_mapping(uuid)` 第 ④ 段）
- 只对 AMS 已分配给客户的卡报 WARN。AMS 登记取 `dtl.account_customer_history_synced`（每小时整点同步的副本），条件：deepsea = Kapok；payment_card（可能是「a, b」多个尾号）含这张卡的尾号；分配期覆盖充值日。
- 不比 BIN：AMS 的 card_type 是手填的，4560、4853 实为 524964 卡却登记成 22346703。代价：同尾号的非客户卡可能误报（只会多报，不会漏报）。
- 其他归不了户的卡只在说明里计数（「另有 N 张 AMS 没登记、$X」）。AMS 副本超过 3 小时没同步 → 本项 WARN。
- 指纹 `7a34cc803883a1e5f371be4411655e30` → `dd55c59b6fb8a7cad1949de2a06c886d`。

### 6.3 执行结果
- 生产回放：7029/4853/4560 当时归不了户的 6 笔充值全部命中；12-14 那 16 张卡 0 张命中。
- Owner 执行，自检 4 行 true；只读复核指纹为 dd55c59b。下一轮断言跑批确认 ④ 为 PASS（待核）。

---

## 7. K5 · 收入视图的发卡成本按「万卡价差 + KAPOK 实际费用」算；P147 第 ⑦ 项

### 7.1 起因
- `dtl.v_revenue_monthly`（对外出数）的 `onecard_tax_cost` = max(消耗 − 返点已用 − 退回 − 万卡退款, 0) × (1.005/0.98 − 1)，即全部消耗按万卡 2.551% 价差计成本。
- 12 月起大部分消耗走 KAPOK。KAPOK 充值不收价差，实际费用在账户流水里：DEPOSIT_FEE（0.5%）、CARD_ISSUANCE_FEE（$1/张）、SMALL_TICKET_FEE。截至 12-14 共 $436.80。

### 7.2 改了什么（方案 A）
- `onecard_tax_cost` = 原公式 × 当月万卡清算占比 + 当月 KAPOK 费用。
  - 万卡清算占比 = `raw.raw_onecard_transactions` 当月（UTC）SUCCESS CLEARING 里万卡金额 / 全部金额；当月没有清算按 1；万卡全停后为 0。
  - KAPOK 费用 = `raw.raw_kapok_account_txn` 当月（UTC）SUCCESS、USD、类型以 `_FEE` 结尾的合计。
- `net_revenue`、`gross_profit` 随之变化；列名、列顺序、权限都不变。
- P147 新增第 ⑦ 项 `account_txn_type`（WARN）：近 30 天账户流水出现已知 6 类以外的类型或非 USD。新的 `_FEE` 会自动计入视图，但要人确认；不以 `_FEE` 结尾的新收费项不会计入，要改视图。
- 指纹：视图 `d2fd780db2ebf74deea02620196f4fce` → `cfa058658876c6572f1e5c3780c08de6`；P147 `467dfe7529a74eba2c5c7142f0d1535c` → `90460482bf5f6b25488334e5873b59cf`。

### 7.3 不在范围
- `cvm.mv_customer_month` 的按客户价差成本（`cost_onecard_tax_*`）仍按万卡价差算，另行跟进。
- 收入视图里消耗按 spend_date 归月、清算按 UTC 归月，月份口径本来就不完全一致，K5 没改。

### 7.4 执行结果
- Owner 执行。末尾自检报「_k5_old 不存在」（见总表下的注意事项），改动已生效。
- 开发者只读核对（用旧视图原文在生产上重算，与新视图逐月逐列比）：18 个月行数一致；其他列 0 处差异；12 月以前发卡成本、净收入、毛利 0 处差异；净收入、毛利只随发卡成本变；12 月发卡成本 3019.09 → 2609.84；4 个只读角色权限都在；没有挂起的事务。
- P147 ⑦ 首轮结果待下一次断言跑批确认（预期 PASS）。

---

## 8. K6 · 事实表 card_payment_net 不再扣 KAPOK 撤销

### 8.1 起因
- KAPOK 的 APPROVED 冲正都投影成 AUTH_CANCEL。被冲正的授权（$1 验卡、约 96 小时到期释放）投影器本来就不写 CLEARING（P147 ⑥ 保证）；只有和 Meta 账单配上的授权才有 CLEARING。所以 KAPOK 撤销没有清算可抵，再从净额里减就是少算。
- **生产对账走的是 `daily_recon_job_runner` → `run_recon_day_staged`**，它的 `card_payment_net` 取清算分配金额，本来就不减撤销（12-12 的 9 行实证：正式金额 = 清算）。旧的 `run_recon_day` 没有排进任何定时任务。
- 只有事实表 `fact_onecard_financial_daily` 减了：影响卡台账、客户月成本、收入视图 `onecard_paid`、每日利润、`v_unattributed_spend`、`aos.v_financial_daily`、`v_billing_gap_detection`。`diagnose_recon_stage_build_candidates` 只读事实表的余额，不受影响。
- 2 笔配不上的 $1 冲正，对应授权也没有 CLEARING，同样不该减。

### 8.2 改了什么（只改 `public.etl_refresh_fact_onecard_financial_daily(date,date)` 两处）
- `auth_cancel_amount` 只统计万卡撤销（`and not is_kapok`）。
- `kapok_balance_out` 不再抵 AUTH_CANCEL（只抵 REFUND），`card_balance_net` 每一行不变。
- 改完重算 2026-12-05 ～ UTC 今天+5。投影器、P147、ARS、撤销状态视图、无参版本都不动；万卡口径和 4 个旧视图（`v_card_payment_net_daily`、`payment_mode_daily`、`report_recon_txn_evidence`、`fact_onecard_txn_clean`）不改。
- 指纹 `7427abbb6cc2fe896acd18f6c8e5f259` → `ca7a018b597a43e89d292613853023f5`。

### 8.3 以后的边界
- 若出现「冲正配不上 + 对应授权有 CLEARING」，事实表和正式对账都不减撤销，会多算；P147 ⑤ 会 WARN，由开发者看。

### 8.4 执行结果
- Owner 执行（UTC 03:53 用新函数重算）。末尾自检报「_k6_old 不存在」，改动已生效。
- 开发者只读核对（从原始交易按事实表规则重算后逐行比）：12-05 起 582 行，与事实表一致；卡余额 0 行变化；`auth_cancel_amount` 每行只剩万卡撤销；`card_payment_net` 0 行不符；加回 42 行、$46。12 月卡台账支付净额与收入视图 `onecard_paid` 都是 135,865.57。
- 顺带发现（原有问题，未改）：事实表函数对 anon、authenticated、PUBLIC 开放执行权限，建议并入「收回 anon 权限」一起处理。

---

## 9. 还没收尾的（K3–K6 相关）
- ~~D1 的其他 12 处 KAPOK 排除，在万卡停后是否还合理，待只读复查。~~ 2026-12-14 只读复查完成，见第 12 节。
- ~~`cvm.mv_customer_month` 的 KAPOK 成本口径（见 7.3）。~~ 已由 K8 处理（见第 11 节）。
- 事实表函数的执行权限（见 8.4）。
- ~~下一轮断言跑批：确认 P146 ④ PASS、P147 ⑦ PASS。~~ 2026-12-14 06:30 跑批确认：P146 ④ `loading_unmapped` PASS（另有 19 张 AMS 未登记的卡只计数）、P147 ⑦ `account_txn_type` PASS。

---

## 10. K7 · 万卡休眠开关（自动恢复）

### 10.1 起因
- 万卡最后一笔业务交易 2026-12-11 23:08 UTC，最后一次入库 2026-12-12 00:00 UTC；主卡平台已改为 KAPOK，万卡留作备用。
- 万卡停了以后，「万卡断供」类监控每天都在报警（体检 CRIT/WARN、看门狗、DQ、RAW_SOURCE_GAP、P143、A14、A1 卡资料停更），会把真正的问题淹掉。

### 10.2 改了什么
- 新建开关表 `ops.source_dormancy`（只有 postgres 能读写），登记「万卡自 2026-12-12 01:00 UTC 起休眠」。
- 新建 3 个只读函数：`ops.wanka_dormant()`、`ops.wanka_dormant_label()`、`ops.wanka_dormancy_resumed()`（执行权限只给 postgres、service_role、fm_rps_app）。
- 7 个函数只在「万卡休眠中」时降级，其他逻辑不动：
  - `health.collect_freshness()`：万卡两行 CRIT/WARN → INFO；开关没清但万卡恢复 → 另报 WARN `wanka_dormancy:resumed`。
  - `ops.watchdog_selfcheck()`：万卡采集判健康，说明里带休眠说明。
  - `public.run_data_quality_checks(...)`：万卡 0 笔 ERROR → INFO；入库间隔 WARNING → INFO。
  - `public.refresh_alert_job_failure_issues()`：不开万卡 RAW_SOURCE_GAP。
  - P143 `ops.assert_onecard_wide_backfill()`：两项判 PASS，原判定写进说明。
  - A14 `ops.assert_pipeline_heartbeat()`：万卡产出表陈旧不再抬 WARN。
  - A1 `ops.assert_freshness()`：`raw.onecard_card_profile_history` 判 PASS。
- 自动恢复：「休眠」= 开关表有万卡行，且 dormant_since 之后没有新的万卡交易入库（KAPOK 投影行不算）。万卡再有一笔入库，7 处立即恢复原判定；清开关：`delete from ops.source_dormancy where source = 'wanka';`
- 脚本：`kapok/sql/20261214_kapok_K7_wanka_dormancy_up.sql` / `_down.sql`（提交 `d9311c3`）。

### 10.3 执行结果
- Owner 于 2026-12-14 04:38:44 UTC 执行，自检 6 列全 true；只读复核 7 个函数指纹与预期一致，开关行在，判为休眠、未误报恢复。
- 05:05 `daily-recon-d1-rerun` 成功，12-13 对账补上（v1，1,575 行）；DQ 的 `raw_onecard_txn_count`、`onecard_ingest_gap_minutes` 为 INFO 并带休眠说明；没有新开万卡 RAW_SOURCE_GAP / INPUT_NOT_READY。
- 看门狗 05:17、06:17 都成功；`onecard_txn_ingest` is_unhealthy=false，05:17 发了「✅ 已恢复」（预期内）。
- 06:30 断言跑批：P143 两项 PASS（说明里保留原判定）；A14 `onecard_txn_from_funds_ledger` PASS；A1 `raw.onecard_card_profile_history` PASS。
- 同一轮里仍未处理的：A13 卡费表 FAIL（无费日被当缺口，由 K8 改为事件驱动）、P146 `spending_unmapped` WARN（1 张卡备注格式不对）、P147 `unpaired_reversal` WARN（2 笔 $1 冲正）。

---

## 11. K8 · KAPOK 卡成本口径与万卡一致；P150；A13 卡费表改为事件驱动

### 11.1 起因
- 万卡的卡成本分两种：买卖价差（公司成本，cvm 按客户实付分摊，只做分析）；卡手续费（开卡/授权等，只进内部卡台账 `dtl.onecard_fees_attributed_daily`，不进客户账单、不进 cvm）。
- KAPOK 上线后有三处不一致：
  - cvm 仍按万卡价差（约 2.55%）算 KAPOK 实付的成本，算高了。
  - 收入视图把开卡费、小额费也计为成本（K5）。
  - KAPOK 开卡费没进内部卡台账。
- A13 一直对卡费表报「缺口」。实际是没有收费的日子本来就没有行，不是丢数。
- Owner 决定：
  - 入金费进 cvm；开卡费只进内部卡台账，与万卡一致。
  - A47 低毛利阈值维持万卡口径。
  - 小额费先不算。

### 11.2 改了什么（一个 DO 块，含时间闸、指纹核对、锚点核对、级联链封闭检查、试跑）
- `dtl.revenue_params` 加 `kapok_deposit_fee_rate = 0.005`（valid_from 2026-12-01；12-07 起 16 笔入金实测全部 0.5%）。
- 新建 2 个视图，只有 postgres 能读：
  - `dtl.v_kapok_payment_daily`：每个广告户每天的 KAPOK 实付（CLEARING − REFUND）。取数、归户、UTC 日切与事实表 ETL 一致。
  - `dtl.v_kapok_issuance_fee_attributed`：开卡费逐笔归卡、归户。开卡费流水不带卡号，所以按时间顺序与 12-07 起新建的卡一一配对，间隔须在 −120～900 秒内；卡归户规则同 K2。
- `party.v_party_profit_daily`：
  - `onecard_tax` = (实付 − KAPOK 部分) × 万卡价差 + KAPOK 部分 × 入金费率；`fm_ads_tax_profit` 随之变化。
  - 末尾加 `kapok_paid` 列。KAPOK 部分按广告户·天取，不超过当天实付。
- `cvm.mv_customer_month`：`cost_onecard_tax_accrued` / `_actual` 按「KAPOK 占比 × 入金费率 + 其余 × 价差」算。
  - 占比用该客户当月 KAPOK 实付 / 实付；该客户当月没有正实付时，用全体客户当月的占比。
  - 物化视图改定义只能删了重建，所以连同下游 10 个视图按原定义重建，权限（含 grant option）、表注释、列注释、2 个索引原样恢复。
- `dtl.v_revenue_monthly`：KAPOK 卡成本只算 `DEPOSIT_FEE`。
- `dtl.refresh_onecard_fees_attributed()`：内部卡台账并入已归户的 KAPOK 开卡费（与万卡同一 (账户, 日) 时相加）。
- P147 ⑦ 只改说明文字，判定不变。
- 新断言 P150 `ops.assert_kapok_fee_attribution`（登记 sort_order 1347，只有 postgres 能执行），4 项均为 WARN：
  - ① 入金费率与参数不符；
  - ② 新收费类型；
  - ③ 开卡费入库 3 小时仍配不上卡，或一卡两笔；
  - ④ 已归户开卡费没进内部卡台账。
- A13：卡费表 `daily_continuity_expected = false`，并写了依据。
- 改动前的定义、权限、注释存进 `ops.kapok_k8_backup`（只有 postgres 能读写）。回滚脚本 `_down.sql` 靠它恢复，恢复完删表。
- 脚本：`kapok/sql/20261214_kapok_K8_kapok_fee_cost_up.sql` / `_down.sql`（提交 `55f62b4`）。

### 11.3 执行前验证
- 生产只读试算新 party 视图：6,328 行一一对应，非成本列 0 差异；成本有变化的 52 行都有 KAPOK 实付。
- 生产只读试算新 cvm：540 行一一对应，非成本列 0 差异，12 月以前 0 差异。
- 本地 PostgreSQL 16 模拟库（party 视图、cvm 的定义指纹与生产一致）测了以下场景，全部符合预期：
  - up：成本按手算一致，11 个对象权限、注释、索引与改前相同；
  - down：完全恢复；
  - 重复执行、指纹不符、有链外依赖、试跑失败时都整块中止、什么都不改；
  - Windows 换行粘贴可以正常执行。

### 11.4 执行结果
- 第一次执行在 UTC 06:39 因 `lock_timeout` 整块中止，什么都没改：06:30 的断言跑批（约 20 分钟，整批一个事务）占着 party 视图和 cvm 的读锁。
  - 以后改 cvm 链：避开 UTC 00/06/12/18 点的 :30～:55；执行前先查 `pg_stat_activity` 里没有 `ops.run_all` 在跑。
- Owner 于 UTC 07:38 重新执行，自检 10 列全 true。
  - 12 月 cvm 实际卡成本 2,671.51（原 3,462.44），计提 2,297.47（原 3,026.45），与执行前试算一致。
  - 12 月收入视图卡成本 2,513.84（不再计开卡费 $105、小额费 $0.30）。
- 开发者只读复核：
  - cvm 链 11 个对象和 party 视图的权限、表注释、列注释与备份逐一相同，索引相同。
  - cvm 540 行；07:38 刷新日志 ok（A41b 新基线）。
  - 新视图、备份表只有 postgres 能读；P150 只有 postgres 能执行，已登记启用。
  - 开卡费 105 笔都配上了卡：67 笔 EFFECTIVE、9 笔 BEFORE_FIRST_MAPPING 已进台账（76 笔、$76）；29 笔的卡还没映射广告户，暂不进台账。
  - 近 30 分钟没有失败的定时任务，没有挂起事务。
- 2026-12-14 12:30 断言跑批（首轮正式结果）：
  - P150 四项都是 PASS：入金费率都等于参数 0.005；收费只有入金费、开卡费、小额费三类（小额费近 30 天 $0.30，不计成本）；开卡费 107 笔 / $107 都配上了卡，其中 30 笔的卡还没映射广告户，暂不进台账；已归户的开卡费都已进内部卡台账。
  - A13 卡费表由 FAIL 转 PASS（按事件驱动处理）。
  - A41b 两项 PASS（cvm 与 07:38 刷新的源头基线一致）。
  - P147 七项里六项 PASS，仍有 `unpaired_reversal` WARN（已知 2 笔 $1）。
  - 定时任务：p5-fees-attr-refresh（02:20）、cvm-refresh-customer-month（05:20）都成功。

---

## 12. D1 复查；K9 · KAPOK 原始表纳入数据契约，收回 dtl 函数的 PUBLIC 执行权

### 12.1 D1 其他 12 处 KAPOK 排除的复查结论（2026-12-14，只读）
- 11 处仍合理：
  - 新鲜度、看门狗、数据质量、告警刷新、P143：这些是万卡专用监控，K7 已加休眠降级；KAPOK 有自己的 5 条心跳。
  - P105：KAPOK 没有万卡的 txnTime 字段。
  - fact 余额：K6 已改。
  - profile_history：`fm.card_directory()` 有 KAPOK 分支。
  - 映射源：KAPOK 靠备注认号。
  - 万卡入库视图、万卡入库证人：本来就只针对万卡。
- 第 11 处 P97（卡实扣地板）：
  - 公式依赖万卡的 CREATE_CARD/RECHARGE，排除 KAPOK 是对的，但 KAPOK 因此没有同类检查。
  - 只读统计：KAPOK 已销卡 30 张，装载 $3,456、退回钱包 $3,438，一生净授权只有 $16；30 张卡余额都是 0。
  - 按「装载 − 退回 − 授权 + 冲正 = 余额」核对：28 张对平，2 张各差 $1。这 2 张都是「先有一笔 $1 授权，约 4 天后冲正」，疑似 P147 已知的 2 笔 $1 未配对冲正，未逐笔核对。
  - 结论：规模太小，暂不做 KAPOK 版 P97。等已销卡净授权累计到 Owner 定的门槛再评估，公式改用上面的卡账守恒。
- dtl 复查：
  - 口径上没有发现漏算或重复算 KAPOK。
  - 外部角色没有 dtl 的 schema 使用权，从 API 进不来。
  - 有两处缺口，由 K9 处理：KAPOK 原始表没登记数据契约；11 个函数带 PUBLIC 执行权。
- 「给 kapok_txn_projector / kapok_loader / kapok_sync_wide 补证人」不做，原因：
  - 投影没有新交易时本来就不写行；
  - loader 只在有充值请求时才写；
  - sync_wide 与 sync 写同一批表，没有能区分两者的列。
  - 加证人只会在没业务时误报，原登记说明里已写明。
- 另记一处更正：A13 只检查日期类型的时间列，KAPOK 表用的是 timestamptz，本来就不在 A13 范围内。

### 12.2 K9 改了什么（`20261214_kapok_K9_kapok_contract_dtl_acl_up.sql`，一个 DO 块）
1. `ops.data_contract` 登记 7 张 KAPOK 原始表：
   - 读取方式都是 `not_client_read`；`disposition_note` 带「K9 登记」标记，回滚靠这个标记识别。
   - 新鲜度阈值按 2026-12-09 起近 6 天的实测到达间隔定：

   | 表 | tier | 时间列 | 阈值 |
   |---|---|---|---|
   | raw.raw_kapok_card_txn | money | first_seen_at | 12 小时（实测最大间隔 2 小时） |
   | raw.raw_kapok_account_txn | money | first_seen_at | 48 小时（实测最大间隔 12 小时） |
   | raw.kapok_card_note_history | money | last_seen_at | 3 小时（同 A14 kapok_sync） |
   | raw.kapok_card_balance_latest / raw.kapok_wallet_latest | dashboard | observed_at | 30 分钟（同 A14 kapok_balance） |
   | raw.kapok_card_balance_snapshot / raw.kapok_wallet_snapshot | diagnostic | observed_at | EMPTY_IS_OK（余额不变不写行） |

2. 3 张 money 表补全 47 列注释。C8 规则要求 money 层每列都有注释，不补的话 C8 会变差。
3. 11 个 dtl 函数（含会写数据的 `dtl.replace_account_customer_history(jsonb)`）收回 PUBLIC 执行权：
   - 原来靠 PUBLIC 执行、且有 dtl 使用权的 8 个角色改为显式授权：fm_looker、fm_plan_ro、fm_rps_app、fm_service、retool_reader、service_role、supabase_etl_admin、supabase_read_only_user。
   - 依赖这些函数的 31 个视图，读取它们的角色都在这 8 个里。
   - dtl 其余 47 个函数早已收回 PUBLIC。
4. 保护措施：
   - 时间闸同 K8，另外 UTC 00/06/12/18 点的 :38–:55 也拒绝执行，`ops.run_all` 在跑时拒绝执行。
   - 执行前核对：契约行不存在、列注释为空、函数权限与核对时逐项相同、anon 能执行的 dtl 函数正好是这 11 个、dtl 使用权角色与核对时相同。
   - 改完后试跑 A1、A9、A9b（断言记录全部回滚），7 张表须全部 PASS；B3、C8 按规则直接核对。

### 12.3 执行前验证
- 本地 PostgreSQL 16 模拟库测了以下场景，全部符合预期：
  - up：自检 6 列全为 true，断言表没有残留；
  - up 后 down：权限、契约表、注释与执行前完全一致；
  - 重复执行、回滚两次、权限与核对时不一样、试跑 A1 FAIL（卡交易 13 小时无新数据）时，都整块中止、什么都不改；
  - Windows 换行粘贴可以正常执行。

### 12.4 执行结果
- Owner 于 UTC 08:10:52 执行成功。
- 随后又出现一次主键冲突报错（`data_contract_pkey`）：这是第二次执行，与第一次几乎同时开始，开始时第一次还没提交，所以「已执行过」检查没拦住；它整块撤销，没有改动任何东西。原因最可能是 Run 点了两次。
- 开发者只读复核：
  - 7 行契约都在；raw 层未登记表 0 张；47 列注释齐全。
  - anon、authenticated 能执行的 dtl 函数都是 0 个。
  - 11 个函数都是 9 个显式授权（postgres + 8 个角色），授权者 postgres，不能转授。
  - 试跑断言没有残留；没有挂起会话或在等锁的会话。
- 2026-12-14 12:30 断言跑批（首轮正式结果）：
  - 7 张 KAPOK 原始表：A1 新鲜度全部 PASS（卡交易落后 12 分钟、账户流水 1.2 小时、卡备注 13 分钟、余额与钱包最新值不到 1 分钟），A9 全部 PASS。
  - A9b 对 raw.raw_kapok_card_txn 由 WARN 转 PASS；B3 由 WARN 转 PASS（raw 层 19 张表全部登记）。
  - C8 缺 0 列（money 对象 33 个、599 列全有注释），仍为 WARN，原因是 K9 之前就有的 7 列「[待确认]」，与 K9 无关。
  - 与 06:30 那轮相比，新出现的问题只有两个，都与 K8/K9 无关：A14 meta_spend_sync FAIL（10:17 那轮 meta_spend job 失败，但 raw.raw_meta_spend_daily 0.7 小时前仍有新数据）、P144 FM Main 白名单同步 WARN（07:10 之后没有新一轮）。

## 13. K10 · 8 个广告户移出充值排除名单，恢复 ARS 自动充值（KAPOK 卡）

### 13.1 起因
- 2026-12-09 13:13:02 UTC 注销万卡时，同一批把 8 个广告户加进了 `fm.act_recharge_exclude`（户级充值排除名单）。
- 这 8 户随后都换上了 KAPOK 卡，但排除名单没撤。ARS 从 12-11 起对它们一直记 ACT_EXCLUDED，不充值。
  - 发现经过：act_1822340715761792 的 KAPOK 卡余额在 12-15 14:05 UTC 降到 $28.30，没有自动充值，靠手动充值补上。
- 单卡查询页「ARS 现在」一栏没有考虑排除名单，显示「正常」，有误导。这一项未修，见 13.5。
- Owner 决定：8 户全部恢复自动充值。

### 13.2 改了什么（`20261216_kapok_K10_ars_unexclude_kapok_acts_up.sql`，一个 DO 块）
1. 8 行原样（act_id、reason、created_at）存进新表 `ops.kapok_k10_backup`：
   - 只有 postgres 能读写，因为 reason 里有卡号片段；
   - 留作删除审计，回滚脚本靠它恢复。
2. 从 `fm.act_recharge_exclude` 删除这 8 行。名单里另外 2 行（07-29、12-08 加的）不动。
3. 不改任何视图、函数、表结构、权限、映射、卡状态、充值参数。
4. 8 户：act_1418178755355262、act_1802269336856538、act_1822340715761792、act_258739868367083、act_3083709915200614、act_421095356538973、act_725811548415064、act_969077943803033。
5. 保护措施：
   - 执行前核对：表结构与权限与核对时相同、没有触发器、表里正好 10 行、8 行都在且都是 12-09 13:13 那一批、备份表不存在、每户映射里正好 1 张卡且是 KAPOK:PROD。
   - 删完核对：可充名单里这 8 户不能出现非 KAPOK 卡，否则整块撤销。
   - 只有 `fm.v_chargeable_cards` 读这张表，没有函数或断言读它，所以不设断言时间闸。

### 13.3 执行前验证
- 生产只读核对：
  - 按 `fm.v_chargeable_cards` 的定义去掉排除条件模拟，8 户每户恰好 1 张 KAPOK:PROD 卡入选；
  - 其余条件（48 小时封禁、停卡/冷却、户状态、AMS 在用、币种、绑卡尾号）全部通过；
  - 万卡卡已不在 `fm.v_active_mapping` 里。
- 本地 PostgreSQL 16 模拟库测了以下场景，全部符合预期：
  - up：自检前 5 列全为 true、可充卡数 8；
  - up 后 down：8 行原样恢复，备份表删除；
  - 以下情况都整块中止、什么都不改：重复执行、回滚两次、多出 1 行、某户不是那一批、权限变了、有触发器、某户映射里还有万卡卡或没有卡、回滚时某户已被手工加回、非 postgres 角色；
  - 备份表只剩 postgres 权限；
  - Windows 换行粘贴可以正常执行。

### 13.4 执行结果
- Owner 于 UTC 01:37:18（12-16）执行成功，自检前 5 列全为 true，可充 KAPOK 卡数 8。
- 开发者只读复核：
  - 排除名单剩 2 行；备份表 8 行，仅 postgres 权限；
  - 可充名单里这 8 户各 1 张 KAPOK:PROD 卡，没有万卡卡。
- ARS 最近一轮判断在 01:35:20，早于执行，仍记 ACT_EXCLUDED。
- 执行后第一轮（01:46:47 UTC）只读复核（01:55）：
  - 3 户 ARS 自动充值成功（`fm.kapok_load_queue`，requested_by = ars，全部 SUCCESS）：
    act_1802269336856538 $125、act_3083709915200614 $30、act_258739868367083 $160。
    充后卡进入 COOLDOWN（到 07:47–07:49 UTC），所以暂时不在可充名单里，属正常。
  - act_969077943803033：ARS 同一轮按 ZERO_SPEND 把卡置为 STOPPED（连续 5 天无消费，最后一笔授权在 12-12），属 ARS 既有规则，与 K10 无关。
  - 其余 4 户在可充名单里，本轮不需要充值：
    - act_1418178755355262：余额 $253.66，高于下线 $150；
    - act_1822340715761792：余额 $2,814.18，已手动充够；
    - act_725811548415064：ARS 有判断，余额 $218.72，算出的目标额不需要充；
    - act_421095356538973：余额 $915.26，ARS 对这张卡没有判断记录。原因未查明，待后续观察。
  - 没有任何万卡卡进入可充名单或充值队列。

### 13.5 还没收尾的
- 单卡查询页「ARS 现在」一栏应把排除名单算进去。页面所在位置待 Owner 确认。

## 14. kapok-loader 0006 · KAPOK 充值领取查 CCS 注销锁（D6 B 层）

### 14.1 起因
KAPOK 销卡改为两步：先转出余额，再注销。CCS 处理一张卡期间，如果又有充值落进去，注销会被拒。领取函数是出钱前的最后一道门，所以在这里现查 CCS 锁。方案见 `kapok/docs/CCS-ARS联锁方案.md`（Owner 12-16 拍板 Q1–Q6）。

### 14.2 改了什么（kapok-loader `sql/0006_claim_ccs_lock_up.sql`，Bitbucket 分支 `ccs/0006-claim-lock-1216` @72fe575）
- `fm.kapok_load_claim`：新单分支在卡准入之后、24h 上限之前加一项检查。卡在 `aos.cancel_lock` 有未释放的锁 → REJECTED `CCS_LOCKED`。重试分支不改，其余与 0001 逐字相同。签名、属主、权限都不变。
- 新函数 `fm.kapok_load_inflight(text)`：返回该卡 PENDING / CLAIMED / UNKNOWN 的笔数，只授权给 fm_service。
- 防呆：线上领取函数的 md5 必须是 0001 版本（`2dddd78a…`）。回滚脚本在有未释放锁时中止。

### 14.3 执行前验证
- 本地 PG16 实测通过：自检 8/8；锁定卡拒单、锁已释放和无锁的卡正常领取、锁定卡上的 UNKNOWN 照常重试；在途计数正确；anon / authenticated / service_role / kapok_loader 都调不了新函数；回滚 3/3，领取函数逐字恢复成 0001。
- 执行前只读核对：领取函数确认是 0001 版本；新函数名未被占用；未释放锁 0；队列在途 0。

### 14.4 执行结果
- Owner 于 12-16 执行成功，核对表 8 行全为 true。
- 开发者只读复核：
  - 领取函数已包含 `CCS_LOCKED`，md5 现为 `71eb2434…`。日后若回滚后要重装，防呆值要以这个为准重新核对。
  - 领取函数权限仍是 postgres、kapok_loader；新函数权限是 postgres、fm_service。说明（comment）已更新。
  - 队列 REJECTED 0 笔，在途 0 笔。kapok_loader 心跳 04:08 UTC 正常。未释放锁 0 把，所以领单行为和执行前一样。

### 14.5 还没收尾的
- Bitbucket 分支 `ccs/0006-claim-lock-1216` 还没合进 kapok-loader main，合并要 Owner 批准。
- C 层已写，见 §15。A 层（CCS 执行通道）还没写。

## 15. ARS 0073 · 可充名单视图排除 CCS 注销锁（D6 C 层）

### 15.1 起因
接 §14。ARS 判定卡能不能充值时，也要认 CCS 注销锁：`eligible_for_recharge` 遇到锁定卡返回 `CCS_LOCK`。面板和各名单用的 `fm.v_chargeable_cards` 必须和它同一口径（parity 测试钉死），所以视图同批加同一条排除。

### 15.2 改了什么（ARS `supabase/migrations/0073_fm_chargeable_ccs_lock.sql`，Bitbucket 分支 `ccs/d6-ccs-lock-1216` @2dbd7aa，编号认领 @3872dbe）
- `fm.v_chargeable_cards`：在 0044 的视图定义末尾只加一条：`aos.cancel_lock` 里有这张卡未释放的锁就排除。其余逐字不变。说明（comment）更新到 v8。
- 同一分支的代码（未发版）：
  - 判定返回 `CCS_LOCK`；
  - 读锁表失败时按"无锁"继续本轮，同时报 P2 `CCS_LOCK_UNREADABLE`；
  - 自动冻卡跳过锁定卡；
  - 隔夜报告加了原因说明；
  - 新增或同步了测试。

### 15.3 执行前验证
- 本地 PG16 顺序重放全部 73 个迁移：上锁后视图只少了被锁的卡；锁释放后卡回到视图；fm_service 能读视图和锁表。
- pytest 全套与改动前基线逐条对比，没有新增失败（新增 9 条全部通过，含 parity）。ruff 通过；mypy 没有新增错误。

### 15.4 执行结果
- Owner 于 12-16 在 RPS SQL Editor 执行成功（Success. No rows returned）。
- 开发者只读复核：
  - 视图定义已包含 `aos.cancel_lock` 的排除，md5 `6a24fc64…`；说明为 v8；
  - 属主 postgres，fm_service 能读；
  - 未释放锁 0 把，视图当前 18 行，所以可充名单和执行前一样。

### 15.5 发版与收尾（12-16）
- ARS 分支 `ccs/d6-ccs-lock-1216` 快进合并到 main 并推送（main = `2dbd7aa`）。kapok-loader 分支 `ccs/0006-claim-lock-1216` 也快进合并到 main（main = `beb9719`）；这次只改 SQL，0006 已执行，不用部署。
- Owner 在宝塔终端按《部署运维手册》第 2 节发版（北京约 12:3x，避开 20:25–23:45）。
  - 发版前：在途单 0；当前版本已打 `prev` 标签留作回滚（指向 `6418b18` 的镜像）。
  - 镜像 `ars-shadow:2dbd7aa` 构建成功，`prod` 标签已改指向它。
  - 两个容器换新后 Up，启动日志显示 `真主循环启动（全天候真充…）`，告警走 Slack app，没有专注模式或非法项。
  - 容器内检查 `C层已上线 True`。
  - 满 20 分钟后已删除旧容器。
- `ARS_ALERT_ONLY_KINDS`：用只数行数的 grep 确认为空（`=$` 1 行，`=.` 0 行），`CCS_LOCK_UNREADABLE` 不会被屏蔽。
- 开发者只读复核（12-16 05:00 UTC）：
  - 判定在持续写入，最近一次 04:55，余额最近一次 04:52；第一轮 `错误 0`。
  - 判定结果 `CCS_LOCK` 0 条、未释放锁 0 把、在途单 0；没有 `CCS_LOCK_UNREADABLE`。
  - 发版后日志里的 `BALANCE_STALE`（主要是休眠的万卡，KAPOK 侧最旧读数停在 12-11）和 `POOL_FLOOR_ZERO_FLOW`，都是发版前就有的状况，与本次改动无关。
- 线上 Retool 单卡查询 `q_card_lookup`：Owner 已在「上次低于触发线时」一列加上 `CCS_LOCK` 一行，Run 无报错。
- 另：线上 Retool 版本比仓库参考版少了 `META_UNREADABLE` 一行，与本次改动无关，待另行处理。

### 15.6 还没收尾的
- A 层（CCS 执行通道：锁定 → 等待 → 复查 → 解冻 → 转出余额 → 注销 → 释放；锁超时 P2），以及沙箱实测"冻结 → 解冻 → 转出 → 注销"（需要一张新的沙箱卡）。
- §10 跟进：ARS 对已被 CCS 注销的卡的解冻提醒。

## 16. K11 · 万卡休眠开关不再被「失败的授权」唤醒

### 16.1 起因
- 2026-12-18 CCS 判定轮（UTC 06:14）有 32 张卡转 `MANUAL/G1_UNKNOWN_STATUS`：闸① 读到对账状态 `DATA_GAP`，CCS 代码里没有这个状态，按"看不懂转人工"处理。
- `DATA_GAP` 的来源：`public.run_recon_day` 在当天数据质量检查有 ERROR 时，把全部户标成 `DATA_GAP`。12-13、12-14、12-17 三天，每天约 1595 户都是 `DATA_GAP`，原因码都是 `raw_onecard_txn_count`（当天万卡 0 笔）。
- K7 本来会在万卡休眠时把"0 笔"降级为 INFO，但 K7 约定"休眠登记后只要有一笔新的万卡交易入库，就自动判为恢复"。
- 12-15 入库了 3 笔万卡交易，全部是 AUTH / FAILED / 金额 0（刷已停用的万卡被拒），`ops.wanka_dormant()` 因此从 12-15 10:00 UTC 起返回 false。
  - 后果：DQ 重新判 ERROR → 对账 DATA_GAP → CCS 32 张卡转人工；K7 降级过的另外 6 处万卡断供监控也一起恢复报警。
- 12-12 01:00 UTC 以后入库的非 KAPOK 交易只有这 3 笔 FAILED，没有 SUCCESS / PROCESS；最后一笔 SUCCESS 是 12-12 00:00 UTC 入库。万卡业务并未恢复。

### 16.2 改了什么（`20261218_kapok_K11_wanka_dormant_ignore_failed_up.sql`，一个 DO 块）
1. 只改 `ops.wanka_dormant()`：判断"休眠后有没有新的万卡交易"时，加条件 `t.status <> 'FAILED'`，其余一字不动。
2. SUCCESS、PROCESS 照样算，万卡真有业务进来时开关照旧自动恢复。
3. `ops.wanka_dormant_label()`、`ops.wanka_dormancy_resumed()` 调用它，跟着生效，不用改。
4. 不改开关表、其他函数、对账逻辑、CCS、权限。函数签名、属主、security definer、search_path、stable 与原来一样。
5. 保护措施：
   - 时间闸同 K7（避开 UTC 01:00–01:45、05:00–05:50，以及每小时 :15–:37）。
   - 执行前核对：postgres 角色、函数现行指纹（`85793c02…`）、权限、开关表万卡行 dormant_since 仍为 2026-12-12 01:00 UTC、休眠后非 FAILED 的万卡交易为 0 笔（不为 0 就中止，说明万卡可能真恢复了）。
   - 改完核对：`wanka_dormant()` = true、休眠说明不为空、不再判为恢复、权限不变；不符就整块回滚。
6. 回滚：`20261218_kapok_K11_wanka_dormant_ignore_failed_down.sql`（恢复 K7 原样）。

### 16.3 执行前验证
- 生产只读预演（UTC 07:18）：指纹一致、开关表万卡行在、休眠后非 FAILED 万卡交易 0 笔、按新条件开关判为休眠。
- 本次没有在本地模拟库测试。

### 16.4 执行结果
- Owner 于 12-18 北京 15:38 前后执行，自检 5 列全为 true。
- 开发者只读复核（北京 15:38）：`wanka_dormant()` = true，休眠说明不为空，`wanka_dormancy_resumed()` = false，新条件已在函数里。

### 16.5 还没收尾的
- 对账要等下一次自动对账（北京 13:00–13:50）重跑最近几天才会把 DATA_GAP 改掉；之后 CCS 判定轮自动重判那 32 张 MANUAL 卡。待开发者只读核对。
- CCS 侧：闸① 遇到 `DATA_GAP` 现在是转人工；以后真缺数据时会批量转人工。是否改成"暂缓等数据"另行决定，不在本次范围。
