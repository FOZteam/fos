-- =====================================================================
-- KAPOK 接入 · RPS 迁移 批次 K（K6）· 事实表 card_payment_net 不再扣 KAPOK 撤销（与正式对账一致）
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 整份粘贴执行。只执行一次。
-- 时间：避开 UTC 01:00–01:45、05:00–05:50（自动对账），以及每小时 :18–:37（KAPOK 投影定时任务写原始表）。
--       脚本会自己检查这三段；落在里面会直接中止、什么都不改。
--
-- 背景（2026-12-14 只读核对）：
--   KAPOK 的 APPROVED 冲正全部投影成 AUTH_CANCEL（R 行）。被冲正的授权（验卡 $1、到期释放等）
--   投影器本来就不写 CLEARING 行（P147 ⑥ 保证），只有和 Meta 账单配上的授权才有 CLEARING。
--   所以 KAPOK 的撤销没有对应的清算可抵，再从 card_payment_net 里减就成了少算。
--   · 正式对账 run_recon_day_staged 的 card_payment_net 取清算分配金额，本来就不减撤销（12-12 的 9 行实证：正式 = 清算）。
--   · 只有本事实表把它减了：目前 40 条映射行、$46，每笔少 $1，影响 dtl.v_account_ledger_daily、
--     dtl.v_customer_cost_monthly、dtl.v_revenue_monthly 的 onecard_paid、party.v_party_profit_daily、
--     dtl.v_unattributed_spend、aos.v_financial_daily、public.v_billing_gap_detection。
--   · 2 笔配不上的 $1 冲正，对应授权现在也没有 CLEARING 行，同样不该减。
--     以后若出现「配不上 + 授权有 CLEARING」，P147 ⑤ 会 WARN，由开发者看（正式对账同样不减，两边保持一致）。
--
-- 改动（一个事务，只改 public.etl_refresh_fact_onecard_financial_daily(date,date) 两处，其余每个字节不变）：
--   1) auth_cancel_amount 只统计万卡撤销（加 and not is_kapok）。→ KAPOK 的 card_payment_net = 清算 − 退款。
--   2) kapok_balance_out 不再抵 AUTH_CANCEL（只抵 REFUND）。→ card_balance_net 每一行和改之前完全一样。
--   万卡口径、KAPOK 投影器、P147、ARS、撤销状态视图都不动。无参版本 etl_refresh_fact_onecard_financial_daily() 不动。
--   改完立刻重算 2026-12-05 ～ UTC 今天+5 的事实表（和每天 daily_recon_job_runner 里那一步一样的写法），
--   自检把「旧函数算的结果」和「新函数算的结果」逐行对比。更早的日期没有 KAPOK 数据，不受影响。
--
-- 回滚：20261214_kapok_K6_fact_exclude_kapok_cancel_down.sql。
-- =====================================================================
begin;

do $chk$
declare v_hm int := extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC');
begin
  if v_hm between 100 and 145 or v_hm between 500 and 550 then
    raise exception 'K6 中止：现在是 UTC %，在自动对账时段，请过了再执行', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
  if extract(minute from now() at time zone 'UTC') between 18 and 37 then
    raise exception 'K6 中止：现在是 UTC %，KAPOK 投影定时任务可能正在写原始表，请在每小时 :38 ～ 次小时 :17 之间执行', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
end
$chk$;

-- 注意（2026-12-14 实测）：Supabase SQL Editor 不保留跨语句的会话状态，也不把整份脚本当成一个事务。
--   本脚本末尾的自检读临时表 _k6_old，在 SQL Editor 里会报「_k6_old 不存在」；改动本身在 DO 块里，已经生效。
--   2026-12-14 执行时就是这样，自检由开发者只读核对代替（结果见迁移变更记录）。以后的脚本自检不要依赖临时表。
drop table if exists _k6_old;
create temp table _k6_old as
select finance_date, ad_account_id, currency, auth_cancel_amount, card_payment_net, card_balance_net
from public.fact_onecard_financial_daily where false;

do $fix$
declare
  c_sig  text := 'public.etl_refresh_fact_onecard_financial_daily(date,date)';
  c_md5  text := '7427abbb6cc2fe896acd18f6c8e5f259';
  c_d0   date := date '2026-12-05';
  c_d1   date := (now() at time zone 'UTC')::date + 5;
  c_old1 text := $o$txn_type='AUTH_CANCEL' then txn_amount else 0 end) as auth_cancel_amount,$o$;
  c_new1 text := $n$txn_type='AUTH_CANCEL' and not is_kapok then txn_amount else 0 end) as auth_cancel_amount,  -- [KAPOK K6] KAPOK 撤销不计：撤销对应的授权没有清算行，与正式对账 run_recon_day_staged 一致$n$;
  c_old2 text := $o$is_kapok and txn_type in ('REFUND','AUTH_CANCEL') then -txn_amount$o$;
  c_new2 text := $n$is_kapok and txn_type = 'REFUND' then -txn_amount   -- [KAPOK K6] KAPOK 撤销已不进 auth_cancel_amount，这里不再抵$n$;
  v text; h int; i int;
  a_old text[]; a_new text[];
begin
  v := pg_get_functiondef(c_sig::regprocedure);
  if md5(v) <> c_md5 then
    raise exception 'K6 中止：事实表函数现行指纹 % 与核对时的 % 不同，请让开发者重新核对', md5(v), c_md5;
  end if;

  -- 先用旧函数把区间算一遍，留底做对比
  perform public.etl_refresh_fact_onecard_financial_daily(c_d0, c_d1);
  insert into _k6_old
  select finance_date, ad_account_id, currency, auth_cancel_amount, card_payment_net, card_balance_net
  from public.fact_onecard_financial_daily where finance_date between c_d0 and c_d1;

  -- 两处锚点都在单行内（不含换行），各必须恰好出现 1 次
  a_old := array[c_old1, c_old2];
  a_new := array[c_new1, c_new2];
  for i in 1..2 loop
    h := (length(v) - length(replace(v, a_old[i], ''))) / length(a_old[i]);
    if h <> 1 then
      raise exception 'K6 中止：事实表函数第 % 处锚点出现 % 次（应为 1），什么都没改', i, h;
    end if;
    v := replace(v, a_old[i], a_new[i]);
  end loop;
  execute v;

  -- 用新函数重算同一区间
  perform public.etl_refresh_fact_onecard_financial_daily(c_d0, c_d1);
end
$fix$;

-- 自检（ok 全部应为 true；info 是给人看的数）
with d as (
  select coalesce(n.finance_date, o.finance_date) as finance_date,
         coalesce(n.ad_account_id, o.ad_account_id) as ad_account_id,
         n.finance_date is null or o.finance_date is null as row_diff,
         o.card_balance_net as bal_old, n.card_balance_net as bal_new,
         n.card_payment_net - o.card_payment_net as net_up,
         o.auth_cancel_amount - n.auth_cancel_amount as ac_down
  from _k6_old o
  full join public.fact_onecard_financial_daily n
    on n.finance_date = o.finance_date and n.ad_account_id = o.ad_account_id and n.currency = o.currency
  where coalesce(n.finance_date, o.finance_date) between date '2026-12-05' and (now() at time zone 'UTC')::date + 5
), k as (   -- 按事实表同样的归户规则，算区间内 KAPOK 撤销应当加回的金额
  select t.create_time_utc::date as finance_date, m.ad_account_id, sum(t.txn_amount) as amt
  from raw.raw_onecard_transactions t
  join public.card_account_mapping m
    on t.card_no = m.card_no and t.create_time_utc::date >= m.effective_from
   and (m.effective_to is null or t.create_time_utc::date <= m.effective_to)
  where t.merchant_id = 'KAPOK:PROD' and upper(coalesce(t.status, '')) = 'SUCCESS'
    and upper(coalesce(t.txn_type, '')) = 'AUTH_CANCEL' and m.ad_account_id is not null
    and upper(coalesce(t.txn_currency, 'USD')) = 'USD'
    and t.create_time_utc::date between date '2026-12-05' and (now() at time zone 'UTC')::date + 5
  group by 1, 2
)
select * from (values
  ('1 新旧两次重算的行数一致（没有多出或少掉的行）',
     (select count(*) = 0 from d where row_diff),
     (select count(*)::text || ' 行' from _k6_old)),
  ('2 card_balance_net 每一行都没变',
     (select count(*) = 0 from d where not row_diff and bal_old is distinct from bal_new),
     ''),
  ('3 card_payment_net 只增不减，且增加额 = 撤销减少额',
     (select count(*) = 0 from d where not row_diff and (net_up < 0 or net_up is distinct from ac_down)),
     ''),
  ('4 每个户每天加回的金额 = 当天 KAPOK 撤销（万卡行一行没动）',
     (select count(*) = 0 from d full join k using (finance_date, ad_account_id)
       where not coalesce(d.row_diff, false) and coalesce(d.net_up, 0) is distinct from coalesce(k.amt, 0)),
     (select '加回 ' || count(*) filter (where net_up <> 0) || ' 行、$' || coalesce(sum(net_up), 0) from d where not row_diff)),
  ('5 区间内 KAPOK 撤销已全部不计',
     (select coalesce(sum(n.auth_cancel_amount), 0) = 0
        from public.fact_onecard_financial_daily n
        join (select distinct finance_date, ad_account_id from k) kk using (finance_date, ad_account_id)
       where not exists (select 1 from raw.raw_onecard_transactions t
                          join public.card_account_mapping m on t.card_no = m.card_no
                           and t.create_time_utc::date >= m.effective_from
                           and (m.effective_to is null or t.create_time_utc::date <= m.effective_to)
                         where m.ad_account_id = n.ad_account_id and t.create_time_utc::date = n.finance_date
                           and t.merchant_id is distinct from 'KAPOK:PROD'
                           and upper(coalesce(t.txn_type, '')) = 'AUTH_CANCEL')),
     ''),
  ('6 新指纹 ca7a018b',
     md5(pg_get_functiondef('public.etl_refresh_fact_onecard_financial_daily(date,date)'::regprocedure)) = 'ca7a018b597a43e89d292613853023f5',
     '')
) t(check_item, ok, info);
drop table if exists _k6_old;
commit;
