-- =====================================================================
-- KAPOK 接入 · 批次 D3 第 4 步（共 5 步）：激活投影定时任务、心跳监控、断言 P147
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 粘贴执行。只执行一次。
-- 前提：第 3 步已做完（remaining = 0）。脚本会自己检查。
--
-- 做什么（一个事务）：
--   1) 先跑一轮投影（补上第 1 步之后新到的 KAPOK 交易），并写第一条心跳 kapok_txn_projector
--   2) 打开 pg_cron kapok-txn-projector（每小时 :23，备用 :29），ops.job_registry 同步为 enabled
--   3) 打开 ops.pipeline_registry 的 kapok_txn_projector（A14 开始查心跳，3 小时没心跳报警）
--   4) 打开 ops.assertion_registry 的 P147（下一次 ops-assertions 起每 6 小时检查）
-- =====================================================================
begin;

do $chk$
begin
  if not exists (select 1 from public.recon_backfill_shadow_snapshot where snapshot_tag = 'kapok_d3_20261210') then
    raise exception 'D3-4 中止：没有快照 kapok_d3_20261210，请先执行第 1 步';
  end if;
  if exists (select 1 from generate_series(date '2026-12-07', (now() at time zone 'Asia/Shanghai')::date - 1, interval '1 day') d
             where not exists (select 1 from public.recon_backfill_shadow_snapshot s
                               where s.snapshot_tag = 'kapok_d3_20261210_done' and s.recon_date = d::date)) then
    raise exception 'D3-4 中止：第 3 步还没做完（还有日期没重算），请继续执行第 3 步直到 remaining = 0';
  end if;
  if (select active from cron.job where jobname = 'kapok-txn-projector') then
    raise exception 'D3-4 中止：kapok-txn-projector 已经是启用状态 —— 第 4 步已执行过';
  end if;
end
$chk$;

-- 1) 跑一轮并写心跳（出错时记 FAILED 心跳、不抛错 —— 下面核对会显示）
select ops.kapok_txn_projector_cron();

-- 2) 定时任务
select cron.alter_job(job_id := (select jobid from cron.job where jobname = 'kapok-txn-projector'), active := true);
update ops.job_registry
   set enabled = true,
       note = note || ' ｜2026-12-10 D3 激活。'
 where system = 'pg_cron' and job_name = 'kapok-txn-projector';

-- 3) 心跳监控
update ops.pipeline_registry
   set enabled = true,
       note = note || ' ｜2026-12-10 D3 激活。'
 where pipeline_name = 'kapok_txn_projector';

-- 4) 断言 P147
update ops.assertion_registry
   set enabled = true,
       note = note || ' ｜2026-12-10 D3 激活。'
 where fn = 'ops.assert_kapok_projection_parity';

commit;

-- 执行后核对（只读）—— 期望 5 行 ok 全是 true
select obj, ok, detail from (values
  ('1 last heartbeat SUCCESS',
     (select status = 'SUCCESS' from ops.pipeline_heartbeat where pipeline_name = 'kapok_txn_projector' order by ran_at desc limit 1),
     (select status || '：' || coalesce(note, '') from ops.pipeline_heartbeat where pipeline_name = 'kapok_txn_projector' order by ran_at desc limit 1)),
  ('2 cron active',         (select active from cron.job where jobname = 'kapok-txn-projector'), null),
  ('3 job_registry enabled', (select enabled from ops.job_registry where system = 'pg_cron' and job_name = 'kapok-txn-projector'), null),
  ('4 heartbeat monitored', (select enabled from ops.pipeline_registry where pipeline_name = 'kapok_txn_projector'), null),
  ('5 P147 enabled',        (select enabled from ops.assertion_registry where fn = 'ops.assert_kapok_projection_parity'), null)
) v(obj, ok, detail);
