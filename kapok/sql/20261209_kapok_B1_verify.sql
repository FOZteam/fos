-- =====================================================================
-- KAPOK 接入 · 批次 B（B1）· 上线前后对拍
-- 执行位置：Supabase 控制台 → SQL Editor。
-- 说明：p_dry_run => true 的试跑只会往 map.mapping_sync_run / map.mapping_sync_diff 记一轮结果
--       （与每小时定时任务的影子记录同一张表），不写 public.card_account_mapping。
-- 时间：请在某个整点的第 0~30 分之间做完 ①②③，避开定时任务 map-sync-hourly（每小时 42 分前后）。
-- =====================================================================

-- ① 【执行 B1 之前】先试跑一次，拿基线（结果是一段 json，截图）
select map.sync_card_account_mapping(p_dry_run => true);

-- ② 【执行 B1_up 之后】再试跑一次（截图）
--    期望：insert 比 ① 多约 33；update / close / manual_conflict / unmatched 与 ① 相同
select map.sync_card_account_mapping(p_dry_run => true);

-- ③ 对拍最近两轮试跑：万卡部分逐条一致、差异只在 KAPOK
--    期望：onecard_only_in_after = 0, onecard_only_in_before = 0；
--          kapok 一行 kind=INSERT n≈33；kapok 其他 kind 为 0
with runs as (
  select run_id, row_number() over (order by started_at desc) rn
  from map.mapping_sync_run where dry_run and finished_at is not null
), a as (select d.* from map.mapping_sync_diff d join runs r on r.run_id = d.run_id and r.rn = 1),
   b as (select d.* from map.mapping_sync_diff d join runs r on r.run_id = d.run_id and r.rn = 2),
   a1 as (select kind, merchant_id, card_no, ad_account_id, new_effective_from, new_effective_to, new_status from a where merchant_id is distinct from 'KAPOK:PROD'),
   b1 as (select kind, merchant_id, card_no, ad_account_id, new_effective_from, new_effective_to, new_status from b where merchant_id is distinct from 'KAPOK:PROD')
select 'onecard_only_in_after' as item, count(*) as n from (select * from a1 except all select * from b1) x
union all
select 'onecard_only_in_before', count(*) from (select * from b1 except all select * from a1) y
union all
select 'kapok ' || kind, count(*) from a where merchant_id = 'KAPOK:PROD' group by kind
order by 1;

-- ④ 【下一轮定时任务实写之后（每小时 42 分前后）】KAPOK 绑定落表情况
--    期望：kapok_active ≈ 33，two_open_cards = 0（同一张卡不会有两条开口绑定）
select
  (select count(*) from public.card_account_mapping where merchant_id = 'KAPOK:PROD' and status = 'ACTIVE' and effective_to is null) as kapok_active,
  (select count(*) from (select card_no from public.card_account_mapping
                          where status = 'ACTIVE' and effective_to is null group by 1 having count(*) > 1) z) as two_open_cards,
  (select max(finished_at) from map.mapping_sync_run where not dry_run) as last_live_run;

-- ⑤ 【实写后 6 小时内，下线定时任务 map-offline-6h 跑过之后】预期的下线变化
--    期望：万卡侧约 15 条 R3_FUNDING_SWITCHED 从 ONLINE 变 OFFLINE；KAPOK 侧约 5 条 R2_ALL_LEASES_CLOSED 下线，
--          其余 KAPOK 绑定为 E5_NEW_MAPPING_GRACE（头 3 天）/ E3_NO_LEASE
select case when d.card_no in (select card_id from raw.kapok_card_note_history) then 'KAPOK' else 'ONECARD' end as side,
       d.decision, d.current_status, count(*) as n
from map.v_mapping_decision d
where d.ad_account_id in (select ad_account_id from public.card_account_mapping where merchant_id = 'KAPOK:PROD')
group by 1, 2, 3
order by 1, 2, 3;
