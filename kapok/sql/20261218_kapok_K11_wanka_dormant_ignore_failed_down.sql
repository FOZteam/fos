-- =====================================================================
-- 2026-12-18 KAPOK K11 回滚 · ops.wanka_dormant() 恢复成 K7 原样（FAILED 交易也算万卡恢复）
-- 执行位置：Supabase SQL Editor（RPS 项目 emeajpxhvbodhbolgete），整份粘贴，点一次 Run
-- 只在需要撤销 K11 时执行。执行后万卡会再次判为「已恢复」（因为 12-15 那 3 笔 FAILED），
-- DATA_GAP 和万卡断供类告警会回来。
-- 时间闸同 K11：请在每小时 :38 ～ 次小时 :14 之间、避开 UTC 01:00–01:45 / 05:00–05:50 执行。
-- =====================================================================

set statement_timeout = '1min';
set lock_timeout = '30s';

do $k11d$
declare
  c_acl text := '{postgres=X/postgres,service_role=X/postgres,fm_rps_app=X/postgres}';
  v_hm int := extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC');
begin
  if current_user <> 'postgres' then
    raise exception 'K11 回滚中止：当前角色是 %，必须用 postgres 执行，什么都没改', current_user;
  end if;
  if v_hm between 100 and 145 or v_hm between 500 and 550 then
    raise exception 'K11 回滚中止：现在是 UTC %，在自动对账时段，什么都没改', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
  if extract(minute from now() at time zone 'UTC') between 15 and 37 then
    raise exception 'K11 回滚中止：现在是 UTC %，请在每小时 :38 ～ 次小时 :14 之间执行，什么都没改', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
  if (select prosrc not like '%t.status <> ''FAILED''%' from pg_proc where oid = 'ops.wanka_dormant()'::regprocedure) then
    raise exception 'K11 回滚中止：ops.wanka_dormant() 里没有 K11 的条件（没执行过 K11，或已回滚），什么都没改';
  end if;

  create or replace function ops.wanka_dormant() returns boolean
    language sql stable security definer set search_path = ''
  as $f$
    select exists (
      select 1 from ops.source_dormancy d
      where d.source = 'wanka'
        and not exists (select 1 from raw.raw_onecard_transactions t
                        where t.created_at > d.dormant_since
                          and t.merchant_id is distinct from 'KAPOK:PROD'))
  $f$;
  comment on function ops.wanka_dormant() is
    '2026-12-14 KAPOK K7：万卡是否处于休眠（ops.source_dormancy 有万卡行，且之后没有新的万卡交易入库）。KAPOK 投影行不算。';

  if (select proacl::text from pg_proc where oid = 'ops.wanka_dormant()'::regprocedure) is distinct from c_acl then
    raise exception 'K11 回滚中止：回滚后权限变了，已全部撤销，什么都没改，请把这行报错发给开发者';
  end if;
  raise notice 'K11 回滚完成：ops.wanka_dormant() 已恢复 K7 原样';
end
$k11d$;

-- 自检（只读）：1 行，2 列应全部为 true
select
  (select prosrc not like '%t.status <> ''FAILED''%' from pg_proc where oid = 'ops.wanka_dormant()'::regprocedure) as "已恢复K7原样",
  (select proacl::text = '{postgres=X/postgres,service_role=X/postgres,fm_rps_app=X/postgres}'
     from pg_proc where oid = 'ops.wanka_dormant()'::regprocedure)                                          as "权限不变";
