-- =====================================================================
-- RPS · 断言跑批预算调整（cron: ops-assertions）
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 整份粘贴执行。
-- 时间：不要在断言跑批进行中执行（UTC 00:30–00:59、06:30–06:59、12:30–12:59、18:30–18:59，
--       即北京时间 08:30、14:30、20:30、02:30 起的半小时）；脚本会自己检查并拦住。
--
-- 为什么改：
--   2026-12-13 UTC 00:30 那轮用到 980s 时预算（1100s）见底，末尾 19 条断言整体跳过
--   （含 P146 kapok_mapping / P147 / P148 / P149 等）。清单历史耗时约 1380s，
--   近 3 天每轮都报 X_budget_tight，ops.assert_sheet_slot_unresolved（上次实测 313s）每轮被跳过。
--
-- 改成什么（只改这一条 cron 的命令文本，排期、函数、断言清单都不动）：
--   旧：set statement_timeout = '30min'; select ops.run_all(1100);
--   新：set statement_timeout = '35min'; select ops.run_all(1500);
--   · 预算 1500s 装得下约 1380s 的完整清单；正常最晚 xx:55 跑完（UTC 00:30 那轮在 01:00 对账时段前结束）。
--   · 硬超时 35min=2100s，比预算多 600s 余量（大于清单里最长单条 313s），防止单条超估把整轮掐断回滚。
--   · 体检 health.collect_cron 的「逼近超时」门槛 = 超时 × 80%：35min → 1680s，
--     1500s 的跑批不会天天被报黄灯（若只把预算提到 1450s、超时仍 30min，门槛 1440s 会天天触发）。
-- 回滚：20261213_ops_assertions_budget_down.sql
-- =====================================================================
do $chg$
declare
  c_old text := $c$set statement_timeout = '30min'; select ops.run_all(1100);$c$;
  c_new text := $c$set statement_timeout = '35min'; select ops.run_all(1500);$c$;
  v_id bigint; v_cmd text; v_run int;
begin
  select jobid, command into v_id, v_cmd from cron.job where jobname = 'ops-assertions';
  if v_id is null then
    raise exception '中止：cron 里找不到 ops-assertions';
  end if;
  if v_cmd is distinct from c_old then
    raise exception '中止：ops-assertions 现行命令与核对时不同（现为：%），请让开发者重新核对', v_cmd;
  end if;
  select count(*) into v_run from cron.job_run_details
   where jobid = v_id and status in ('running', 'starting') and start_time > now() - interval '2 hours';
  if v_run > 0 then
    raise exception '中止：ops-assertions 正在跑，请等它结束（通常 :48 前后）再执行';
  end if;
  perform cron.alter_job(job_id := v_id, command := c_new);
end
$chg$;

-- 执行后核对（只读）—— 期望 3 行 ok 全是 true
select obj, ok, detail from (values
  ('1 command updated',
     (select command = $c$set statement_timeout = '35min'; select ops.run_all(1500);$c$ from cron.job where jobname = 'ops-assertions'),
     (select command from cron.job where jobname = 'ops-assertions')),
  ('2 schedule unchanged',
     (select schedule = '30 0,6,12,18 * * *' from cron.job where jobname = 'ops-assertions'),
     (select schedule from cron.job where jobname = 'ops-assertions')),
  ('3 still active',
     (select active from cron.job where jobname = 'ops-assertions'), null)
) v(obj, ok, detail);
