-- =====================================================================
-- KAPOK 接入 · 批次 D3 第 1 步（共 5 步）：拍快照 + 首次全量投影
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 粘贴执行。只执行一次。
-- 时间：避开 UTC 01:00–01:45、05:00–05:50（= 北京 09:00–09:45、13:00–13:50，自动对账在跑）。脚本会自己检查。
--
-- 做什么（一个事务，几秒钟）：
--   1) 把 recon_result_daily 里 2026-12-05 到今天（上海日）的所有行（所有版本、整行）
--      存进 public.recon_backfill_shadow_snapshot，snapshot_tag = 'kapok_d3_20261210'。
--      以后要还原某天：select public.recon_restore_result_daily_from_snapshot('kapok_d3_20261210', '日期', false);
--   2) 跑一次全量投影 ops.kapok_txn_projection_run(true, false)，把 KAPOK 卡交易写进万卡交易表。
-- 这一步不重算对账；对账结果要到第 3 步才变。定时任务仍是停用状态（第 4 步才打开）。
-- =====================================================================
begin;

do $chk$
declare v_hm int := extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC');
begin
  if v_hm between 100 and 145 or v_hm between 500 and 550 then
    raise exception 'D3-1 中止：现在是 UTC %，在自动对账时段（01:00–01:45 / 05:00–05:50），请过了再执行', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
  if to_regprocedure('ops.kapok_txn_projection_run(boolean,boolean)') is null then
    raise exception 'D3-1 中止：D2 没装（找不到投影器），请先执行 D2';
  end if;
  if exists (select 1 from raw.raw_onecard_transactions where id >= 9000000000000) then
    raise exception 'D3-1 中止：已经有 KAPOK 投影行 —— 第 1 步已执行过，不要重复执行，接着做第 2 步';
  end if;
  if exists (select 1 from public.recon_backfill_shadow_snapshot where snapshot_tag like 'kapok_d3_20261210%') then
    raise exception 'D3-1 中止：快照 kapok_d3_20261210 已存在，请让开发者核对';
  end if;
end
$chk$;

insert into public.recon_backfill_shadow_snapshot
  (snapshot_tag, recon_date, ad_account_id, meta_billing_amount, card_payment_net,
   recon_status, final_reason_code, version, row_json)
select 'kapok_d3_20261210', r.recon_date, r.ad_account_id, r.meta_billing_amount, r.card_payment_net,
       r.recon_status, r.final_reason_code, r.version, to_jsonb(r)
from public.recon_result_daily r
where r.recon_date between date '2026-12-05' and (now() at time zone 'Asia/Shanghai')::date;

select ops.kapok_txn_projection_run(true, false) as projection_result;

commit;

-- 结果（只读）—— 期望：snapshot_rows 与 rrd_rows 相等且 > 0；projected_rows > 0；status = OK
select (select count(*) from public.recon_backfill_shadow_snapshot where snapshot_tag = 'kapok_d3_20261210') as snapshot_rows,
       (select count(*) from public.recon_result_daily
         where recon_date between date '2026-12-05' and (now() at time zone 'Asia/Shanghai')::date)     as rrd_rows,
       (select count(*) from raw.raw_onecard_transactions where id >= 9000000000000)                   as projected_rows,
       (select string_agg(txn_type || '/' || status || '=' || n, '，' order by txn_type, status)
          from (select txn_type, status, count(*) n from raw.raw_onecard_transactions
                where id >= 9000000000000 group by 1, 2) x)                                             as by_type;
