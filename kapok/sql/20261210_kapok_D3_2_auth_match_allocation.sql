-- =====================================================================
-- KAPOK 接入 · 批次 D3 第 2 步（共 5 步）：重刷授权匹配分配（2026-12-05 到今天）
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 粘贴执行。只执行一次（多执行也无害）。
-- 前提：第 1 步已执行（已有 KAPOK 投影行）。时间同样避开 UTC 01:00–01:45、05:00–05:50。
-- 做什么：调用生产同一个函数 public.refresh_recon_auth_match_allocation，范围从 12-05 起
--   （覆盖 allocation 认领窗口 D-2~D+2），让 KAPOK 授权/清算进入匹配结果。平时每天 01:05 / 01:35 只刷 D-2~D。
--   实测每天的刷新 12~18 秒；这里约 6 天，预计 1 分钟内。
-- =====================================================================
set statement_timeout = '10min';

do $chk$
declare v_hm int := extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC');
begin
  if v_hm between 100 and 145 or v_hm between 500 and 550 then
    raise exception 'D3-2 中止：现在是 UTC %，在自动对账时段，请过了再执行', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
  if not exists (select 1 from raw.raw_onecard_transactions where id >= 9000000000000) then
    raise exception 'D3-2 中止：还没有 KAPOK 投影行，请先执行第 1 步';
  end if;
end
$chk$;

select public.refresh_recon_auth_match_allocation(date '2026-12-05', (now() at time zone 'UTC')::date) as allocation_result;
