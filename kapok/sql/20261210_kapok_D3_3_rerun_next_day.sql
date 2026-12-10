-- =====================================================================
-- KAPOK 接入 · 批次 D3 第 3 步（共 5 步）：按日期从早到晚逐日重算对账 —— 每执行一次只算「下一天」
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 粘贴执行。
-- 反复执行同一个脚本，直到结果里 remaining = 0（12-07 到昨天，现在是 3 天：12-07、12-08、12-09）。
-- 前提：第 1、2 步已执行。时间避开 UTC 01:00–01:45、05:00–05:50；回填队列有待跑任务时也不跑（防止与 recon-backfill-tick 并发）。
--
-- 做什么：找出 2026-12-07 到上海昨天之间、还没重算过的最早一天，调用生产同一个入口
--   public.daily_recon_job_runner(该日)（与 daily-recon-main / catchup / backfill-tick 完全相同），
--   成功后在快照表记一行完成标记（snapshot_tag = 'kapok_d3_20261210_done'，row_json 为空，还原函数不会读到它）。
--   必须升序：allocation 认领跨日排他，乱序会造成认领泄漏（recon_backfill_tick 的注释有实测）。
--   单日实测 30~60 秒。失败 → 整个事务撤销、不记完成标记，把报错截图发开发者。
-- =====================================================================
set statement_timeout = '25min';

do $run$
declare
  v_hm   int  := extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC');
  v_end  date := (now() at time zone 'Asia/Shanghai')::date - 1;
  v_day  date;
begin
  if v_hm between 100 and 145 or v_hm between 500 and 550 then
    raise exception 'D3-3 中止：现在是 UTC %，在自动对账时段，请过了再执行', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
  if not exists (select 1 from public.recon_backfill_shadow_snapshot where snapshot_tag = 'kapok_d3_20261210') then
    raise exception 'D3-3 中止：没有快照 kapok_d3_20261210，请先执行第 1 步';
  end if;
  if exists (select 1 from public.recon_backfill_queue where status in ('PENDING','RUNNING')) then
    raise exception 'D3-3 中止：回填队列有 PENDING/RUNNING 任务，recon-backfill-tick 可能正在重算，请 15 分钟后再试';
  end if;

  select min(d)::date into v_day
  from generate_series(date '2026-12-07', v_end, interval '1 day') d
  where not exists (select 1 from public.recon_backfill_shadow_snapshot s
                    where s.snapshot_tag = 'kapok_d3_20261210_done' and s.recon_date = d::date);

  if v_day is null then
    raise notice 'D3-3：12-07 到 % 都已重算完，可以执行第 4 步', v_end;
    return;
  end if;

  perform public.daily_recon_job_runner(v_day);

  insert into public.recon_backfill_shadow_snapshot (snapshot_tag, recon_date, ad_account_id, row_json)
  values ('kapok_d3_20261210_done', v_day, '__KAPOK_D3_RERUN_DONE__', null);
end
$run$;

-- 进度（只读）—— 反复执行直到 remaining = 0
select (select string_agg(recon_date::text, '，' order by recon_date) from public.recon_backfill_shadow_snapshot
         where snapshot_tag = 'kapok_d3_20261210_done')                                                   as done_dates,
       (select count(*) from generate_series(date '2026-12-07', (now() at time zone 'Asia/Shanghai')::date - 1, interval '1 day') d
         where not exists (select 1 from public.recon_backfill_shadow_snapshot s
                           where s.snapshot_tag = 'kapok_d3_20261210_done' and s.recon_date = d::date))    as remaining;
