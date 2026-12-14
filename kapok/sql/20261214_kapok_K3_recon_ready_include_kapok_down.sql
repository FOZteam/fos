-- =====================================================================
-- KAPOK 接入 · RPS 迁移 批次 K（K3）回滚 · 就绪检查恢复为「卡侧只数万卡」
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 整份粘贴执行。
-- 时间：避开 UTC 01:00–01:45、05:00–05:50（自动对账）。脚本会自己检查。
-- 注意：万卡已停用，回滚后每日对账会重新因「卡侧缺数」中止。只在 K3 本身出问题时使用。
-- =====================================================================
begin;

do $chk$
declare v_hm int := extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC');
begin
  if v_hm between 100 and 145 or v_hm between 500 and 550 then
    raise exception 'K3 回滚中止：现在是 UTC %，在自动对账时段，请过了再执行', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
end
$chk$;

do $k3d$
declare
  c_sig  text := 'public.check_daily_recon_inputs_ready(date)';
  c_md5  text := 'fd27a5731d24c366f6a9838dc159b159';
  c_old  text := $o$      and create_time_local <  (p_recon_date + 1)::timestamp;$o$;
  c_new  text := $n$      and create_time_local <  (p_recon_date + 1)::timestamp and merchant_id is distinct from 'KAPOK:PROD';$n$;
  v      text;
  v_hits int;
begin
  v := pg_get_functiondef(c_sig::regprocedure);
  if md5(v) <> c_md5 then
    raise exception 'K3 回滚中止：就绪检查现行指纹 % 与 K3 之后的 % 不同，请让开发者重新核对', md5(v), c_md5;
  end if;
  c_old := replace(c_old, E'\r\n', E'\n');   -- 脚本粘贴时可能带 CRLF（Windows 编辑器），先统一成 LF
  c_new := replace(c_new, E'\r\n', E'\n');
  if position(E'\r\n' in v) > 0 then
    c_old := replace(c_old, E'\n', E'\r\n');
    c_new := replace(c_new, E'\n', E'\r\n');
  end if;
  v_hits := (length(v) - length(replace(v, c_old, ''))) / length(c_old);
  if v_hits <> 1 then
    raise exception 'K3 回滚中止：锚点出现 % 次（预期 1 次），什么都没改', v_hits;
  end if;
  v := replace(v, c_old, c_new);
  execute v;
end
$k3d$;

-- 自检（全部应为 true）
select * from (values
  ('1 就绪检查恢复排除 KAPOK',
     position('KAPOK:PROD' in pg_get_functiondef('public.check_daily_recon_inputs_ready(date)'::regprocedure)) > 0),
  ('2 指纹 7640d1f8（= K3 之前）',
     md5(pg_get_functiondef('public.check_daily_recon_inputs_ready(date)'::regprocedure)) = '7640d1f80b323487f172c605ee3346fc')
) t(check_item, ok);

commit;
