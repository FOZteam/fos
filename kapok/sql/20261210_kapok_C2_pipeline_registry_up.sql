-- =====================================================================
-- KAPOK 接入 · RPS 迁移 批次 C（C2）· 把 KAPOK 两条采集流水线登记进 ops.pipeline_registry
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 粘贴执行。
-- 前提：宝塔 rps_kapok_sync 已用带心跳的新版采集器跑过至少一轮（库里有 kapok_sync 的 SUCCESS 心跳）；
--       没有就中止，避免一登记 A14 就报 FAIL。
--
-- 登记后由现有断言 A14（ops.assert_pipeline_heartbeat）/ A14b 每 6 小时检查：
--   · 超过 expected_every 没心跳 → FAIL（有证人表且证人新鲜时降为 WARN）
--   · 心跳是 FAILED（含 KAPOK 401/403、Supabase 写入失败）→ A14b 报
--
--   kapok_sync       宝塔 rps_kapok_sync，每小时，回看 48h → expected_every 3 小时
--                    证人：raw.kapok_card_note_history.last_seen_at（每轮每张卡都会刷新）
--   kapok_sync_wide  宝塔 rps_kapok_sync_wide，每天 03:37（宝塔本地时间），回看 168h → expected_every 26 小时
--                    不设证人：与 kapok_sync 写同一批表，证人新鲜也证明不了宽窗口那趟跑过
-- 不含 drop。
-- =====================================================================
begin;

do $chk$
begin
  if not exists (select 1 from ops.pipeline_heartbeat
                 where pipeline_name = 'kapok_sync' and status = 'SUCCESS'
                   and ran_at > now() - interval '3 hours') then
    raise exception 'C2 中止：近 3 小时没有 kapok_sync 的 SUCCESS 心跳 —— 先确认宝塔新版采集器已跑过一轮';
  end if;
end
$chk$;

insert into ops.pipeline_registry (pipeline_name, expected_every, owner, enabled, note, witness_table, witness_col, witness_note)
values
  ('kapok_sync', interval '3 hours', 'Owner', true,
   '宝塔计划任务 rps_kapok_sync（每小时），run_job.sh kapok_sync → /www/fm_recon/kapok/sync_kapok_to_supabase.py --job all，回看 48 小时；'
   || '拉 KAPOK card/list、card/transaction/list、account/transaction/list 写 raw.kapok_card_note_history / raw.raw_kapok_card_txn / raw.raw_kapok_account_txn。'
   || '任一任务失败（含 KAPOK 401/403）心跳记 FAILED。3 小时 = 1 小时周期 + 2 轮容差。2026-12-10 KAPOK 接入批次 C2 纳入监控。',
   'raw.kapok_card_note_history'::regclass, 'last_seen_at',
   'KAPOK 卡快照：每轮每张卡都刷新 last_seen_at（备注没变也刷）。心跳只证明脚本上报过，证人证明卡快照真的写进来了。'),
  ('kapok_sync_wide', interval '26 hours', 'Owner', true,
   '宝塔计划任务 rps_kapok_sync_wide（每天 03:37 宝塔本地时间），同一脚本，KAPOK_LOOKBACK_HOURS=168（7 天宽窗口回补，补每小时那趟漏掉/迟到/改状态的交易）。'
   || '回看 >48 小时 → 心跳名自动为 kapok_sync_wide。26 小时 = 24 小时周期 + 2 小时容差。2026-12-10 KAPOK 接入批次 C2 纳入监控。',
   null, null, null);

commit;

-- 执行后核对（只读，很快）—— 期望 2 行，enabled 都是 true
select pipeline_name, expected_every, owner, enabled, witness_table
from ops.pipeline_registry where pipeline_name like 'kapok%' order by 1;
