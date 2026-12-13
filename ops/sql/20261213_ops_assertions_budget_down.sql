-- =====================================================================
-- RPS · 断言跑批预算调整 · 回滚（cron: ops-assertions）
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 整份粘贴执行。
-- 时间：不要在断言跑批进行中执行（UTC 00:30–00:59、06:30–06:59、12:30–12:59、18:30–18:59）；脚本会自己检查并拦住。
-- 做什么：把 ops-assertions 的命令改回
--   set statement_timeout = '30min'; select ops.run_all(1100);
-- =====================================================================
do $chg$
declare
  c_old text := $c$set statement_timeout = '35min'; select ops.run_all(1500);$c$;
  c_new text := $c$set statement_timeout = '30min'; select ops.run_all(1100);$c$;
  v_id bigint; v_cmd text; v_run int;
begin
  select jobid, command into v_id, v_cmd from cron.job where jobname = 'ops-assertions';
  if v_id is null then
    raise exception '回滚中止：cron 里找不到 ops-assertions';
  end if;
  if v_cmd is distinct from c_old then
    raise exception '回滚中止：ops-assertions 现行命令不是调整后的版本（现为：%），请让开发者重新核对', v_cmd;
  end if;
  select count(*) into v_run from cron.job_run_details
   where jobid = v_id and status in ('running', 'starting') and start_time > now() - interval '2 hours';
  if v_run > 0 then
    raise exception '回滚中止：ops-assertions 正在跑，请等它结束再执行';
  end if;
  perform cron.alter_job(job_id := v_id, command := c_new);
end
$chg$;

-- 执行后核对（只读）—— 期望 3 行 ok 全是 true
select obj, ok, detail from (values
  ('1 command restored',
     (select command = $c$set statement_timeout = '30min'; select ops.run_all(1100);$c$ from cron.job where jobname = 'ops-assertions'),
     (select command from cron.job where jobname = 'ops-assertions')),
  ('2 schedule unchanged',
     (select schedule = '30 0,6,12,18 * * *' from cron.job where jobname = 'ops-assertions'),
     (select schedule from cron.job where jobname = 'ops-assertions')),
  ('3 still active',
     (select active from cron.job where jobname = 'ops-assertions'), null)
) v(obj, ok, detail);
