-- =====================================================================
-- KAPOK 接入 · RPS 迁移 批次 K（K3）· 对账输入就绪检查把 KAPOK 交易算作卡侧数据
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 整份粘贴执行。只执行一次。
-- 时间：避开 UTC 01:00–01:45、05:00–05:50（自动对账）。脚本会自己检查。
--
-- 背景（2026-12-14 只读核对）：
--   cron 33 daily-recon-main 在 2026-12-14 01:05 / 01:15 UTC 两次失败：
--     daily_recon_job_runner aborted: inputs not ready … missing_sources ["raw_onecard_transactions"]，count 0。
--   原因：D1（20261210_kapok_D1_exclude_kapok_up.sql 第 4 处）给 public.check_daily_recon_inputs_ready
--   的卡侧计数加了「merchant_id is distinct from 'KAPOK:PROD'」（当时万卡与 KAPOK 并行）。
--   万卡 12-11 23:08 UTC 后停用，上海日 2026-12-13 万卡 0 笔、KAPOK 214 笔 → 判定卡侧缺数 → 中止。
--   影响：12-13 起每日对账不产出（RPS Dashboard KPI 为 0）；cron 131 daily-recon-d1-rerun、
--   cron 47 daily-recon-catchup 调同一个 runner，也会中止；cron 131 里排在 runner 后面的告警状态刷新也跟着不跑。
--
-- 改动（一个事务，只改这一个函数的这一行）：
--   public.check_daily_recon_inputs_ready(date)：去掉卡侧计数上的「and merchant_id is distinct from 'KAPOK:PROD'」，
--   万卡 + KAPOK 都算卡侧数据。其余每个字节不变；属主/权限不变（CREATE OR REPLACE 保留）。
--   改完后的函数定义与 D1 之前逐字节相同（指纹 fd27a5731d24c366f6a9838dc159b159，即 D1 脚本里核对的原指纹）。
--   D1 的其余 12 处不在本脚本范围。
--
-- 执行后：若在 05:05 UTC（北京 13:05）之前执行，cron 131 会自动补出 2026-12-13，无需手动重跑。
-- 回滚：20261214_kapok_K3_recon_ready_include_kapok_down.sql。
-- =====================================================================
begin;

do $chk$
declare v_hm int := extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC');
begin
  if v_hm between 100 and 145 or v_hm between 500 and 550 then
    raise exception 'K3 中止：现在是 UTC %，在自动对账时段，请过了再执行', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
end
$chk$;

do $k3$
declare
  c_sig  text := 'public.check_daily_recon_inputs_ready(date)';
  c_md5  text := '7640d1f80b323487f172c605ee3346fc';
  c_old  text := $o$      and create_time_local <  (p_recon_date + 1)::timestamp and merchant_id is distinct from 'KAPOK:PROD';$o$;
  c_new  text := $n$      and create_time_local <  (p_recon_date + 1)::timestamp;$n$;
  v      text;
  v_hits int;
begin
  v := pg_get_functiondef(c_sig::regprocedure);
  if md5(v) <> c_md5 then
    raise exception 'K3 中止：就绪检查现行指纹 % 与核对时的 % 不同，请让开发者重新核对', md5(v), c_md5;
  end if;
  c_old := replace(c_old, E'\r\n', E'\n');   -- 脚本粘贴时可能带 CRLF（Windows 编辑器），先统一成 LF
  c_new := replace(c_new, E'\r\n', E'\n');
  if position(E'\r\n' in v) > 0 then
    c_old := replace(c_old, E'\n', E'\r\n');
    c_new := replace(c_new, E'\n', E'\r\n');
  end if;
  v_hits := (length(v) - length(replace(v, c_old, ''))) / length(c_old);
  if v_hits <> 1 then
    raise exception 'K3 中止：锚点出现 % 次（预期 1 次），什么都没改', v_hits;
  end if;
  v := replace(v, c_old, c_new);
  execute v;
end
$k3$;

-- 自检（全部应为 true）
select * from (values
  ('1 就绪检查不再排除 KAPOK',
     position('KAPOK:PROD' in pg_get_functiondef('public.check_daily_recon_inputs_ready(date)'::regprocedure)) = 0),
  ('2 指纹 fd27a573（= D1 之前的原样）',
     md5(pg_get_functiondef('public.check_daily_recon_inputs_ready(date)'::regprocedure)) = 'fd27a5731d24c366f6a9838dc159b159'),
  ('3 2026-12-13 已就绪',
     (public.check_daily_recon_inputs_ready('2026-12-13'::date) ->> 'is_ready')::boolean)
) t(check_item, ok);

commit;
