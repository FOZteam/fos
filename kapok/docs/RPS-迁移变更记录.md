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
- D1 的其他 12 处 KAPOK 排除，在万卡停后是否还合理，待只读复查。
- `cvm.mv_customer_month` 的 KAPOK 成本口径（见 7.3）。
- 事实表函数的执行权限（见 8.4）。
- 下一轮断言跑批：确认 P146 ④ PASS、P147 ⑦ PASS。
