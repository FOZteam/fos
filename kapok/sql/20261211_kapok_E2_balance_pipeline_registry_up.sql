-- =====================================================================
-- KAPOK 接入 · RPS 迁移 批次 E（E2）· 把余额采集流水线 kapok_balance 登记进 ops.pipeline_registry
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 粘贴执行。
-- 前提：E1 已执行，宝塔 rps_kapok_balance 已用新版采集器跑过至少一轮
--       （库里有 kapok_balance 的 SUCCESS 心跳，且卡余额表有数）；没有就中止，避免一登记 A14 就报 FAIL。
--
--   kapok_balance  宝塔 rps_kapok_balance，每 5 分钟，KAPOK_JOB=balances → expected_every 30 分钟
--                  （5 分钟周期 + 宽松容差；A14 本身每 6 小时检查一次，所以断更最晚 6 小时内会被报出来）
--                  证人：raw.kapok_card_balance_latest.observed_at（每轮每张卡都会刷新，余额没变也刷）
-- 不含 drop。
-- =====================================================================
begin;

do $chk$
begin
  if to_regclass('raw.kapok_card_balance_latest') is null then
    raise exception 'E2 中止：raw.kapok_card_balance_latest 不存在 —— 先执行 E1';
  end if;
  if not exists (select 1 from ops.pipeline_heartbeat
                 where pipeline_name = 'kapok_balance' and status = 'SUCCESS'
                   and ran_at > now() - interval '30 minutes') then
    raise exception 'E2 中止：近 30 分钟没有 kapok_balance 的 SUCCESS 心跳 —— 先确认宝塔 rps_kapok_balance 已跑过一轮';
  end if;
  if not exists (select 1 from raw.kapok_card_balance_latest
                 where observed_at > now() - interval '30 minutes') then
    raise exception 'E2 中止：近 30 分钟卡余额表没有新数据';
  end if;
end
$chk$;

insert into ops.pipeline_registry (pipeline_name, expected_every, owner, enabled, note, witness_table, witness_col, witness_note)
values
  ('kapok_balance', interval '30 minutes', 'Owner', true,
   '宝塔计划任务 rps_kapok_balance（每 5 分钟），run_job.sh kapok_balance → /www/fm_recon/kapok/sync_kapok_to_supabase.py（KAPOK_JOB=balances）；'
   || '拉 KAPOK card/list 的 balance.available 与 account/list?accountCategory=PREPAID 的钱包余额，'
   || '写 raw.kapok_card_balance_latest / _snapshot、raw.kapok_wallet_latest / _snapshot（ARS 经 fm.v_kapok_card_balance / fm.v_kapok_wallet_balance 读）。'
   || '任一步失败（含 KAPOK 401/403、没读到 PREPAID 钱包）心跳记 FAILED。2026-12-11 KAPOK 接入批次 E2 纳入监控。',
   'raw.kapok_card_balance_latest'::regclass, 'observed_at',
   'KAPOK 卡余额最新值：每轮每张卡都刷新 observed_at（余额没变也刷）。心跳只证明脚本上报过，证人证明余额真的写进来了。');

commit;

-- 执行后核对（只读，很快）—— 期望 4 行（kapok_balance / kapok_sync / kapok_sync_wide / kapok_txn_projector），enabled 都是 true
select pipeline_name, expected_every, owner, enabled, witness_table
from ops.pipeline_registry where pipeline_name like 'kapok%' order by 1;
