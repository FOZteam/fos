-- =====================================================================
-- KAPOK 接入 · 批次 D2 回滚：停掉并删除 KAPOK 交易投影器，删除已投影的 KAPOK 行
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 粘贴执行。
--
-- 做什么（一个事务）：
--   1) 删除 pg_cron 任务 kapok-txn-projector，删除 ops.job_registry / ops.pipeline_registry / ops.assertion_registry 里的登记
--   2) 删除 raw.raw_onecard_transactions 里所有 KAPOK 投影行（id ≥ 9e12），
--      其中业务日 ≤ 上海今天-7 的按 ±2 天写入 public.recon_backfill_queue（recon-backfill-tick 07:04 起自动重算）
--   3) 删除投影器函数、P147 断言函数、序列
-- 衍生表（auth 匹配 / payment allocation / fact_onecard_financial_daily / recon_result_daily）：
--   · 业务日在 上海今天-6 ~ 今天-1 的：daily-recon-main(D-1) / d1-rerun / daily-recon-catchup(D-6~D-2) 次日自动重算，
--     要立刻恢复就按 D3 的「逐日重算」步骤对这些日期跑一遍 daily_recon_job_runner。
--   · 更早的：由本脚本写入回填队列自动重算。
-- 已写入的心跳 / 断言结果 / 回填日志保留（历史记录）。
-- =====================================================================
begin;

-- 1) 定时任务与登记
select cron.unschedule(j.jobid) from cron.job j where j.jobname = 'kapok-txn-projector';
delete from ops.job_registry      where system = 'pg_cron' and job_name = 'kapok-txn-projector';
delete from ops.pipeline_registry where pipeline_name = 'kapok_txn_projector';
delete from ops.assertion_registry where fn = 'ops.assert_kapok_projection_parity';

-- 2) 删除投影行；≤ 上海今天-7 的日期进回填队列
with gone as (
  delete from raw.raw_onecard_transactions t
  where t.id >= 9000000000000
  returning t.create_time_local, t.create_time_utc
), touched as (
  select distinct d from (
    select g.create_time_local::date as d from gone g
    union select (g.create_time_utc at time zone 'UTC')::date from gone g) z
  where d is not null
), pick as (
  select distinct s::date as recon_date
  from touched t
  cross join lateral generate_series(t.d - 2, t.d + 2, interval '1 day') s
  where t.d <= (now() at time zone 'Asia/Shanghai')::date - 7
    and s::date <= (now() at time zone 'Asia/Shanghai')::date - 7
    and s::date >= date '2026-12-05'
), q as (
  insert into public.recon_backfill_queue (recon_date, status, started_at, finished_at, error_msg)
  select p.recon_date, 'PENDING', null, null, null
  from pick p
  where not exists (select 1 from public.recon_backfill_queue q
                    where q.recon_date = p.recon_date and q.status in ('PENDING','RUNNING'))
  on conflict (recon_date) do update
    set status = 'PENDING', started_at = null, finished_at = null, error_msg = null
  returning 1
)
insert into public.recon_backfill_enqueue_log (recon_date, trigger_source, note)
select p.recon_date, 'kapok_projector_rollback', 'KAPOK D2 回滚删除了该日（±2 天）的投影行'
from pick p;

-- 3) 函数与序列
drop function if exists ops.kapok_txn_projector_cron();
drop function if exists ops.kapok_txn_projection_run(boolean, boolean);
drop function if exists ops.assert_kapok_projection_parity(uuid);
drop sequence if exists ops.kapok_txn_projection_id_seq;

commit;

-- 回滚后核对（只读）—— 期望 4 行 ok 全是 true
select obj, ok from (values
  ('no projected rows',  not exists (select 1 from raw.raw_onecard_transactions where id >= 9000000000000 or txn_no like 'KAPOK:%')),
  ('cron job removed',   not exists (select 1 from cron.job where jobname = 'kapok-txn-projector')),
  ('registrations removed', not exists (select 1 from ops.assertion_registry where fn = 'ops.assert_kapok_projection_parity')
                         and not exists (select 1 from ops.pipeline_registry where pipeline_name = 'kapok_txn_projector')
                         and not exists (select 1 from ops.job_registry where job_name = 'kapok-txn-projector')),
  ('functions dropped',  to_regprocedure('ops.kapok_txn_projection_run(boolean,boolean)') is null
                         and to_regprocedure('ops.assert_kapok_projection_parity(uuid)') is null
                         and to_regclass('ops.kapok_txn_projection_id_seq') is null)
) v(obj, ok);
