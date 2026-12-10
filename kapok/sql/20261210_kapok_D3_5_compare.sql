-- =====================================================================
-- KAPOK 接入 · 批次 D3 第 5 步（共 5 步）：只读对比 —— 重算前（快照）vs 重算后，按日期
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 粘贴执行。只读，可反复执行。
-- 每个日期、每个账户都取最新版本比较。
--   accts_before / accts_after          有对账行的账户数
--   card_payment_net_before / _after    全部账户的卡付款净额合计（KAPOK 进来后应增加）
--   meta_billing_before / _after        Meta 账单合计（不应变化；变了说明期间 Meta 账单也有新数据）
--   match_before / match_after          recon_status = MATCH 的账户数（其余为 PENDING_CLEARING / CARD_ONLY_CLEARING / DELTA_MISMATCH 等）
--   kapok_card_net                      当日 KAPOK 投影清算 − 撤销（上海日，只算有绑定的账户）
--   status_changes                      recon_status 有变化的账户数
-- =====================================================================
with b as (
  select distinct on (recon_date, ad_account_id) recon_date, ad_account_id, card_payment_net, meta_billing_amount, recon_status
  from public.recon_backfill_shadow_snapshot
  where snapshot_tag = 'kapok_d3_20261210'
  order by recon_date, ad_account_id, version desc nulls last, id desc
), a as (
  select distinct on (recon_date, ad_account_id) recon_date, ad_account_id, card_payment_net, meta_billing_amount, recon_status
  from public.recon_result_daily
  where recon_date between date '2026-12-05' and (now() at time zone 'Asia/Shanghai')::date
  order by recon_date, ad_account_id, version desc nulls last, id desc
), k as (
  select t.create_time_local::date as d,
         sum(case when t.txn_type = 'CLEARING' then t.txn_amount when t.txn_type = 'AUTH_CANCEL' then -t.txn_amount else 0 end) as net
  from raw.raw_onecard_transactions t
  where t.id >= 9000000000000 and t.status = 'SUCCESS'
    and exists (select 1 from public.card_account_mapping m where m.card_no = t.card_no)
  group by 1
)
select coalesce(a.recon_date, b.recon_date)                                                   as recon_date,
       count(b.ad_account_id)                                                                  as accts_before,
       count(a.ad_account_id)                                                                  as accts_after,
       round(sum(b.card_payment_net), 2)                                                       as card_payment_net_before,
       round(sum(a.card_payment_net), 2)                                                       as card_payment_net_after,
       round(sum(b.meta_billing_amount), 2)                                                    as meta_billing_before,
       round(sum(a.meta_billing_amount), 2)                                                    as meta_billing_after,
       count(*) filter (where b.recon_status = 'MATCH')                                        as match_before,
       count(*) filter (where a.recon_status = 'MATCH')                                        as match_after,
       round(max(k.net), 2)                                                                    as kapok_card_net,
       count(*) filter (where a.recon_status is distinct from b.recon_status)                  as status_changes
from a
full join b on b.recon_date = a.recon_date and b.ad_account_id = a.ad_account_id
left join k on k.d = coalesce(a.recon_date, b.recon_date)
group by 1
order by 1;
