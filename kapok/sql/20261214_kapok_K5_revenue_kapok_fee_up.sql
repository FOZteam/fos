-- =====================================================================
-- KAPOK 接入 · RPS 迁移 批次 K（K5）· 收入视图的发卡成本按「万卡价差 + KAPOK 实际费用」算；P147 加 ⑦ 账户流水类型
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 整份粘贴执行。只执行一次。
-- 时间：避开 UTC 01:00–01:45、05:00–05:50（自动对账），以及每小时 :20–:35（投影定时任务、断言跑批）。脚本会自己检查前两段。
--
-- 背景（2026-12-14 只读核对，方案 A 已批准）：
--   dtl.v_revenue_monthly（对外出数）的 onecard_tax_cost = max(消耗 − 返点已用 − 退回 − 万卡退款, 0) × (1.005/0.98 − 1)，
--   即把全部消耗都按万卡 2.551% 价差计成本。12 月起大部分卡走 KAPOK，KAPOK 充值不收价差，
--   实际费用是账户流水里的 DEPOSIT_FEE（0.5%）、CARD_ISSUANCE_FEE（$1/张）、SMALL_TICKET_FEE。
--   12 月按现口径 3019.09，按方案 A 是 2609.84（万卡清算占比 0.7198 × 3019.09 + KAPOK 费用 $436.80）；11 月及以前不变。
--
-- 改动 1（dtl.v_revenue_monthly，列名、列顺序、类型都不变，属主/权限不变）：
--   onecard_tax_cost = 原公式 × 当月万卡清算占比 + 当月 KAPOK 费用
--     万卡清算占比 = raw.raw_onecard_transactions 当月（UTC）SUCCESS CLEARING 里万卡（merchant_id ≠ KAPOK:PROD）金额 / 全部金额；
--                    当月没有清算 → 按 1（和原来一样）。万卡全停后为 0，只剩 KAPOK 费用。
--     KAPOK 费用   = raw.raw_kapok_account_txn 当月（UTC）SUCCESS、USD、类型以 _FEE 结尾的金额合计。
--   net_revenue、gross_profit 用的是同一个中间值，随之变化；其他列每一行都不变（自检逐行核对）。
--   做法：取现行视图定义，按 5 个锚点替换后 create or replace view（锚点各须恰好出现 1 次，否则中止）。
-- 改动 2（ops.assert_kapok_projection_parity(uuid)，①～⑥ 每个字节不变）：
--   新增 ⑦ account_txn_type（WARN）：近 30 天 KAPOK 账户流水出现已知 6 类（DEPOSIT / DEPOSIT_FEE / CARD_ISSUANCE_FEE /
--   SMALL_TICKET_FEE / LOAD / UNLOAD）以外的类型，或币种不是 USD。新的 *_FEE 会自动计入收入视图，但要人确认；
--   不是 _FEE 结尾的新收费项不会计入，必须让开发者改视图。
--
-- 不在本次范围：cvm.mv_customer_month 的按客户价差成本（另行跟进）。
-- 回滚：20261214_kapok_K5_revenue_kapok_fee_down.sql。
-- =====================================================================
begin;

do $chk$
declare v_hm int := extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC');
begin
  if v_hm between 100 and 145 or v_hm between 500 and 550 then
    raise exception 'K5 中止：现在是 UTC %，在自动对账时段，请过了再执行', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
end
$chk$;

-- 注意（2026-12-14 实测）：Supabase SQL Editor 不保留跨语句的会话状态，也不把整份脚本当成一个事务。
--   本脚本末尾的自检读临时表 _k5_old，在 SQL Editor 里会报「_k5_old 不存在」；改动本身在 DO 块里，已经生效。
--   2026-12-14 执行时就是这样，自检由开发者只读核对代替（结果见迁移变更记录）。以后的脚本自检不要依赖临时表。
drop table if exists _k5_old;
create temp table _k5_old as select * from dtl.v_revenue_monthly;

-- 改动 1：收入视图；改动 2：P147 加 ⑦（同一个 DO 块）
do $fix$
declare
  c_md5  text := 'd2fd780db2ebf74deea02620196f4fce';
  c_old1 text := $o$        ), calc AS (
$o$;
  c_new1 text := $n$        ), onecard_clr AS (
         SELECT (date_trunc('month'::text, (t.create_time_utc AT TIME ZONE 'UTC'::text)))::date AS month,
            (sum(t.txn_amount) FILTER (WHERE (t.merchant_id IS DISTINCT FROM 'KAPOK:PROD'::text)) / NULLIF(sum(t.txn_amount), (0)::numeric)) AS wanka_share
           FROM raw.raw_onecard_transactions t
          WHERE ((t.status = 'SUCCESS'::text) AND (t.txn_type = 'CLEARING'::text))
          GROUP BY ((date_trunc('month'::text, (t.create_time_utc AT TIME ZONE 'UTC'::text)))::date)
        ), kapok_fee AS (
         SELECT (date_trunc('month'::text, (k.transaction_time AT TIME ZONE 'UTC'::text)))::date AS month,
            ((sum(k.amount_cents))::numeric / 100.0) AS kapok_fee
           FROM raw.raw_kapok_account_txn k
          WHERE ((k.status_code = 'SUCCESS'::text) AND (k.currency = 'USD'::text) AND (k.transaction_type ~~ '%\_FEE'::text))
          GROUP BY ((date_trunc('month'::text, (k.transaction_time AT TIME ZONE 'UTC'::text)))::date)
        ), calc AS (
$n$;
  c_old2 text := $o$ - (1)::numeric)) AS onecard_tax_raw,$o$;
  c_new2 text := $n$ - (1)::numeric)) * COALESCE(cl.wanka_share, (1)::numeric)) + COALESCE(kf.kapok_fee, (0)::numeric)) AS onecard_tax_raw,$n$;
  c_old3 text := $o$             LEFT JOIN dtl.account_cost_monthly c ON ((c.cost_month = m.month)))
        )$o$;
  c_new3 text := $n$             LEFT JOIN dtl.account_cost_monthly c ON ((c.cost_month = m.month)))
             LEFT JOIN onecard_clr cl ON ((cl.month = m.month)))
             LEFT JOIN kapok_fee kf ON ((kf.month = m.month)))
        )$n$;
  c_old4 text := $o$           FROM (((((months m$o$;
  c_new4 text := $n$           FROM (((((((months m$n$;
  c_old5 text := $o$            (GREATEST((((COALESCE(a.total_spend$o$;
  c_new5 text := $n$            (((GREATEST((((COALESCE(a.total_spend$n$;
  v text; h int; i int;
  a_old text[]; a_new text[];
  p_sig text; p_md5 text; p_old text; p_new text; pv text;
begin
  v := pg_get_viewdef('dtl.v_revenue_monthly'::regclass);
  if md5(v) <> c_md5 then
    raise exception 'K5 中止：收入视图现行指纹 % 与核对时的 % 不同，请让开发者重新核对', md5(v), c_md5;
  end if;
  a_old := array[c_old1, c_old2, c_old3, c_old4, c_old5];
  a_new := array[c_new1, c_new2, c_new3, c_new4, c_new5];
  for i in 1..5 loop
    a_old[i] := replace(a_old[i], E'\r\n', E'\n');   -- 视图定义只有 LF；脚本粘贴时可能带 CRLF，统一成 LF
    a_new[i] := replace(a_new[i], E'\r\n', E'\n');
    h := (length(v) - length(replace(v, a_old[i], ''))) / length(a_old[i]);
    if h <> 1 then
      raise exception 'K5 中止：收入视图第 % 处锚点出现 % 次（应为 1），什么都没改', i, h;
    end if;
    v := replace(v, a_old[i], a_new[i]);
  end loop;

  -- 改动 2：P147 加 ⑦（同一个 DO 块：先把两处都检查完，再一起执行）
  p_sig := 'ops.assert_kapok_projection_parity(uuid)';
  p_md5 := '467dfe7529a74eba2c5c7142f0d1535c';
  p_old := $o$          v_n);
end
$o$;
  p_new := $n$          v_n);

  -- ⑦ 账户流水类型（2026-12-14 K5）：dtl.v_revenue_monthly 把 SUCCESS、USD、*_FEE 的账户流水计为 KAPOK 发卡成本。
  --    出现已知 6 类以外的类型或非 USD → WARN：新 *_FEE 已自动计入，需确认；不是 _FEE 结尾的新收费项不会计入，要改视图。
  select count(*), pg_catalog.left(pg_catalog.string_agg(distinct a.transaction_type || '/' || coalesce(a.status_code, '?') || '/' || coalesce(a.currency, '?'), '，'), 300)
    into v_n, v_s
  from raw.raw_kapok_account_txn a
  where a.transaction_time > pg_catalog.now() - interval '30 days'
    and (a.transaction_type not in ('DEPOSIT','DEPOSIT_FEE','CARD_ISSUANCE_FEE','SMALL_TICKET_FEE','LOAD','UNLOAD')
         or a.currency is distinct from 'USD');
  insert into ops.assertion_result (run_id, assertion, obj, status, detail, metric)
  values (p_run_id, 'P147_kapok_projection', 'account_txn_type',
          case when v_n = 0 then 'PASS' else 'WARN' end,
          case when v_n = 0 then '近 30 天 KAPOK 账户流水只有 DEPOSIT / DEPOSIT_FEE / CARD_ISSUANCE_FEE / SMALL_TICKET_FEE / LOAD / UNLOAD 六类，都是 USD。'
               else pg_catalog.format('近 30 天 %s 笔 KAPOK 账户流水类型或币种不在预期内（%s）。收入视图 dtl.v_revenue_monthly 只把 SUCCESS、USD、'
                                      '以 _FEE 结尾的流水计为 KAPOK 发卡成本：新的 _FEE 已自动计入，请确认是否该算；其他新收费项或非 USD 不会计入，请让开发者改视图。', v_n, v_s) end,
          v_n);
end
$n$;
  pv := pg_get_functiondef(p_sig::regprocedure);
  if md5(pv) <> p_md5 then
    raise exception 'K5 中止：P147 现行指纹 % 与核对时的 % 不同，什么都没改，请让开发者重新核对', md5(pv), p_md5;
  end if;
  p_old := replace(p_old, E'\r\n', E'\n');
  p_new := replace(p_new, E'\r\n', E'\n');
  if position(E'\r\n' in pv) > 0 then
    p_old := replace(p_old, E'\n', E'\r\n');
    p_new := replace(p_new, E'\n', E'\r\n');
  end if;
  h := (length(pv) - length(replace(pv, p_old, ''))) / length(p_old);
  if h <> 1 then
    raise exception 'K5 中止：P147 锚点出现 % 次（应为 1），什么都没改', h;
  end if;

  -- 两处都检查通过，一起执行
  execute 'create or replace view dtl.v_revenue_monthly as ' || v;
  execute replace(pv, p_old, p_new);
end
$fix$;

-- 自检（ok 全部应为 true；info 是给人看的数）
with d as (
  select o.month, o.onecard_tax_cost as tax_old, n.onecard_tax_cost as tax_new,
         (o.month, o.total_spend, o.ads_tax_revenue, o.onecard_paid, o.rebate_revenue, o.return_revenue, o.account_fees,
          o.product_sales, o.onecard_refunds, o.spend_missing_rate, o.account_cost)
           is not distinct from
         (n.month, n.total_spend, n.ads_tax_revenue, n.onecard_paid, n.rebate_revenue, n.return_revenue, n.account_fees,
          n.product_sales, n.onecard_refunds, n.spend_missing_rate, n.account_cost) as others_same,
         abs((n.net_revenue - o.net_revenue) + (n.onecard_tax_cost - o.onecard_tax_cost)) <= 0.02 as net_ok,
         abs((n.gross_profit - o.gross_profit) + (n.onecard_tax_cost - o.onecard_tax_cost)) <= 0.02 as gp_ok
  from _k5_old o full join dtl.v_revenue_monthly n on n.month = o.month
)
select * from (values
  ('1 月份行数不变，其他列每一行都没变',
     (select count(*) = (select count(*) from _k5_old) and bool_and(coalesce(others_same, false)) from d), ''),
  ('2 2026-12 之前的发卡成本一分不变',
     (select bool_and(tax_old = tax_new) from d where month < date '2026-12-01'), ''),
  ('3 净收入 / 毛利只随发卡成本变（差 ≤ 0.02 舍入）',
     (select bool_and(net_ok and gp_ok) from d), ''),
  ('4 列名列顺序不变',
     (select string_agg(attname, ',' order by attnum) from pg_attribute where attrelid = 'dtl.v_revenue_monthly'::regclass and attnum > 0)
       = 'month,total_spend,ads_tax_revenue,onecard_paid,onecard_tax_cost,rebate_revenue,return_revenue,account_fees,product_sales,onecard_refunds,net_revenue,spend_missing_rate,account_cost,gross_profit',
     (select '2026-12 发卡成本 ' || tax_old || ' → ' || tax_new from d where month = date '2026-12-01')),
  ('5 只读角色仍可查询',
     has_table_privilege('retool_reader', 'dtl.v_revenue_monthly', 'SELECT')
       and has_table_privilege('fm_rps_app', 'dtl.v_revenue_monthly', 'SELECT'), ''),
  ('6 P147 ⑦ 已加，①～⑥ 还在',
     position('account_txn_type' in pg_get_functiondef('ops.assert_kapok_projection_parity(uuid)'::regprocedure)) > 0
       and position('reversed_auth_cleared' in pg_get_functiondef('ops.assert_kapok_projection_parity(uuid)'::regprocedure)) > 0
       and (select p.prosecdef from pg_proc p where p.oid = 'ops.assert_kapok_projection_parity(uuid)'::regprocedure),
     ''),
  ('7 P147 新指纹 90460482',
     md5(pg_get_functiondef('ops.assert_kapok_projection_parity(uuid)'::regprocedure)) = '90460482bf5f6b25488334e5873b59cf', '')
) t(check_item, ok, info);
drop table if exists _k5_old;
commit;
