-- =====================================================================
-- 2026-12-14 KAPOK K9 回滚 · 撤回 KAPOK 原始表的数据契约登记、列注释，恢复 11 个 dtl 函数原权限
-- 执行位置：Supabase SQL Editor（RPS 项目 emeajpxhvbodhbolgete），整份粘贴，点一次 Run
-- 只在 K9 出问题、需要撤回时执行。
-- ---------------------------------------------------------------------
-- 做什么
--   1. 删除 K9 在 ops.data_contract 登记的 7 行（只删带「K9 登记」标记的行）。
--   2. 3 张 money 表的 47 列注释恢复为空（K9 之前都没有注释）。
--   3. 11 个 dtl 函数恢复 K9 之前的权限：重新授予 PUBLIC 执行权，撤掉 K9 新加的显式授权
--      （K9 之前就有的 postgres/service_role/fm_rps_app/fm_plan_ro/retool_reader 授权保留）。
--
-- 安全设计
--   - 时间闸同 K9：请在每小时 :38 ～ 次小时 :14 之间执行，避开 UTC 01:00–01:45、05:00–05:50，
--     以及 00/06/12/18 点的 :38–:55；ops.run_all 正在跑也拒绝执行。
--   - 先核对：7 行契约确实是 K9 登记的、11 个函数权限确实是 K9 之后的样子，全部通过才动手。
--   - 全部在一个 DO 块里，要么全成功，要么全不改。
--
-- 执行后预期：消息里有一条 NOTICE「K9 回滚完成」；最后一条 SELECT 输出 1 行，3 列全部为 true。
-- =====================================================================

set statement_timeout = '5min';
set lock_timeout = '30s';

do $k9d$
declare
  c_objs text[] := array['raw.raw_kapok_card_txn', 'raw.raw_kapok_account_txn', 'raw.kapok_card_note_history',
                         'raw.kapok_card_balance_latest', 'raw.kapok_wallet_latest',
                         'raw.kapok_card_balance_snapshot', 'raw.kapok_wallet_snapshot'];
  c_money text[] := array['raw.raw_kapok_card_txn', 'raw.raw_kapok_account_txn', 'raw.kapok_card_note_history'];
  c_fns text[] := array[
    'dtl.effective_ads_rate(text,date,text)',
    'dtl.effective_ads_rate_scoped(text,date,text)',
    'dtl.handover_negative_tolerance()',
    'dtl.norm_entity_name(text)',
    'dtl.replace_account_customer_history(jsonb)',
    'dtl.report_default_month(text)',
    'dtl.report_months(text)',
    'dtl.resolve_ads_entity(text,date,integer)',
    'dtl.resolve_customer(text,text,date,integer)',
    'dtl.spend_from_date(date,boolean,date,boolean,boolean)',
    'dtl.trg_revenue_entry_month_closed()'];
  -- K9 之前每个函数的授权对象（与 K9 up 的 c_pre 相同）
  c_pre text[] := array[
    'PUBLIC,fm_rps_app,postgres,service_role',
    'PUBLIC,fm_rps_app,postgres,service_role',
    'PUBLIC,fm_plan_ro,fm_rps_app,postgres,service_role',
    'PUBLIC,fm_plan_ro,fm_rps_app,postgres,service_role',
    'PUBLIC,fm_rps_app,postgres,service_role',
    'PUBLIC,fm_rps_app,postgres,retool_reader,service_role',
    'PUBLIC,fm_rps_app,postgres,retool_reader,service_role',
    'PUBLIC,fm_rps_app,postgres,retool_reader,service_role',
    'PUBLIC,fm_rps_app,postgres,retool_reader,service_role',
    'PUBLIC,fm_plan_ro,fm_rps_app,postgres,service_role',
    'PUBLIC,fm_rps_app,postgres,service_role'];
  c_post text := 'fm_looker,fm_plan_ro,fm_rps_app,fm_service,postgres,retool_reader,service_role,supabase_etl_admin,supabase_read_only_user';
  i int; v_fn regprocedure; v_got text; v_n int; v_drop text; r record;
begin
  -- ── 时间闸、角色 ──────────────────────────────────────────────────
  if extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC') between 100 and 145
     or extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC') between 500 and 550 then
    raise exception 'K9 回滚中止：现在是 UTC %，在自动对账时段，请过了再执行，什么都没改', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
  if extract(minute from now() at time zone 'UTC') between 15 and 37 then
    raise exception 'K9 回滚中止：现在是 UTC %，看门狗（:17）、断言跑批（:30）、KAPOK 投影可能在跑，请在每小时 :38 ～ 次小时 :14 之间执行，什么都没改', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
  if extract(hour from now() at time zone 'UTC')::int in (0, 6, 12, 18) and extract(minute from now() at time zone 'UTC') between 38 and 55 then
    raise exception 'K9 回滚中止：现在是 UTC %，断言跑批（00/06/12/18 点 :30 开始，约 20 分钟）可能还没跑完，请过了 :55 再执行，什么都没改', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
  if exists (select 1 from pg_stat_activity where query like '%ops.run_all%' and pid <> pg_backend_pid() and state <> 'idle') then
    raise exception 'K9 回滚中止：断言跑批 ops.run_all 正在跑，请等它跑完再执行，什么都没改';
  end if;
  if current_user <> 'postgres' then
    raise exception 'K9 回滚中止：当前角色是 %，必须用 postgres 执行（SQL Editor 默认就是），什么都没改', current_user;
  end if;
  perform set_config('search_path', '"$user", public, extensions', true);

  -- ── 核对现状是 K9 之后的样子 ─────────────────────────────────────
  select count(*) into v_n from ops.data_contract
   where obj = any (c_objs) and disposition_note like '%K9 登记%';
  if v_n <> 7 then
    raise exception 'K9 回滚中止：ops.data_contract 里带「K9 登记」标记的 KAPOK 行有 % 行（应 7），K9 没执行过或已被改动，什么都没改，请让开发者核对', v_n;
  end if;
  for i in 1 .. array_length(c_fns, 1) loop
    v_fn := c_fns[i]::regprocedure;
    select string_agg(case when a.grantee = 0 then 'PUBLIC' else a.grantee::regrole::text end, ','
                      order by case when a.grantee = 0 then 'PUBLIC' else a.grantee::regrole::text end)
      into v_got
      from pg_proc p, aclexplode(p.proacl) a where p.oid = v_fn;
    if v_got is distinct from (select string_agg(x, ',' order by x) from unnest(string_to_array(c_post, ',')) x) then
      raise exception 'K9 回滚中止：% 现在的权限是 %，不是 K9 之后的样子，什么都没改，请让开发者核对', c_fns[i], v_got;
    end if;
  end loop;

  -- ── ① 删除 7 行契约登记 ──────────────────────────────────────────
  delete from ops.data_contract where obj = any (c_objs) and disposition_note like '%K9 登记%';

  -- ── ② 列注释恢复为空 ─────────────────────────────────────────────
  for r in
    select x as tbl, a.attname
      from unnest(c_money) x
      join pg_attribute a on a.attrelid = x::regclass and a.attnum > 0 and not a.attisdropped
  loop
    execute format('comment on column %s.%I is null', r.tbl, r.attname);
  end loop;

  -- ── ③ 恢复 11 个函数的原权限 ─────────────────────────────────────
  for i in 1 .. array_length(c_fns, 1) loop
    v_fn := c_fns[i]::regprocedure;
    select string_agg(quote_ident(x), ', ') into v_drop
      from unnest(string_to_array(c_post, ',')) x
     where x <> all (string_to_array(c_pre[i], ','));
    execute format('grant execute on function %s to public', v_fn);
    if v_drop is not null then
      execute format('revoke execute on function %s from %s', v_fn, v_drop);
    end if;

    select string_agg(case when a.grantee = 0 then 'PUBLIC' else a.grantee::regrole::text end, ','
                      order by case when a.grantee = 0 then 'PUBLIC' else a.grantee::regrole::text end)
      into v_got
      from pg_proc p, aclexplode(p.proacl) a where p.oid = v_fn;
    if v_got is distinct from (select string_agg(x, ',' order by x) from unnest(string_to_array(c_pre[i], ',')) x) then
      raise exception 'K9 回滚中止：% 恢复后权限是 %，不是 K9 之前的样子，全部回滚，什么都没改', c_fns[i], v_got;
    end if;
  end loop;

  raise notice 'K9 回滚完成：7 行契约登记已删，47 列注释已清空，11 个 dtl 函数权限已恢复为 K9 之前';
end
$k9d$;

-- 自检（只读）：1 行，3 列应全部为 true
select
  not exists (select 1 from ops.data_contract
               where obj in ('raw.raw_kapok_card_txn', 'raw.raw_kapok_account_txn', 'raw.kapok_card_note_history',
                             'raw.kapok_card_balance_latest', 'raw.kapok_wallet_latest',
                             'raw.kapok_card_balance_snapshot', 'raw.kapok_wallet_snapshot'))      as "7行契约登记已删",
  (select count(*) from pg_attribute a
    where a.attrelid in ('raw.raw_kapok_card_txn'::regclass, 'raw.raw_kapok_account_txn'::regclass, 'raw.kapok_card_note_history'::regclass)
      and a.attnum > 0 and not a.attisdropped and col_description(a.attrelid, a.attnum) is not null) = 0 as "列注释已清空",
  (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'dtl' and has_function_privilege('anon', p.oid, 'execute')) = 11             as "11个函数已恢复PUBLIC执行权";
