-- =====================================================================
-- 2026-12-14 KAPOK K8 回滚 · 恢复 K8 之前的 KAPOK 卡成本口径
-- 执行位置：Supabase SQL Editor（RPS 项目 emeajpxhvbodhbolgete），整份粘贴，点一次 Run
-- 只在 K8 出问题、需要撤回时执行。
-- ---------------------------------------------------------------------
-- 做什么（全部按 K8 存的备份表 ops.kapok_k8_backup 恢复）
--   1. 删 cvm.mv_customer_month 级联链和 party.v_party_profit_daily，按 K8 之前的定义重建，权限、注释、索引原样恢复。
--   2. dtl.v_revenue_monthly、dtl.refresh_onecard_fees_attributed()、P147 恢复 K8 之前的定义；卡费表注释恢复。
--   3. 删 P150（函数 + 登记行）、两个 KAPOK 新视图、kapok_deposit_fee_rate 参数；A13 卡费表恢复每日连续性检查。
--   4. 立即重建内部卡台账（去掉 KAPOK 开卡费）、刷新 cvm；最后删除备份表。
--
-- 安全设计
--   - 时间闸同 K8：请在每小时 :38 ～ 次小时 :14 之间执行，避开 UTC 01:00–01:45、05:00–05:50。
--   - 先核对备份表完整、备份里的原定义指纹正确、现行定义确实是 K8 之后的样子、没有新的链外依赖，全部通过才动手。
--   - 全部在一个 DO 块里，要么全成功，要么全不改。
--
-- 执行后预期：最后一条 SELECT 输出 1 行，7 列全部为 true。
-- =====================================================================

set statement_timeout = '15min';
set lock_timeout = '30s';  -- 拿不到锁（有长查询在读 cvm）就整块中止，不排队堵别人

do $k8d$
declare
  c_chain text[] := array['cvm.mv_customer_month', 'cvm.v_full_set', 'cvm.v_eligible_set', 'cvm.v_customer_monthly', 'cvm.v_revenue_movement', 'cvm.v_scored_set', 'cvm.v_active_set', 'cvm.v_customer_scorecard', 'cvm.v_revenue_concentration', 'cvm.v_revenue_waterfall', 'cvm.v_customer_grade'];
  v text; o text; n text; h int; i int; j int;
  a_name text; a_old text[]; a_new text[];
  r record; g record;
  v_obj text; v_acl aclitem[]; v_tc text; v_cc jsonb; v_kind text;
  v_bad text; v_n int; v_m int; v_s text; v_st text;
  v_rows_before bigint; v_rows_after bigint;
  v_rid uuid := gen_random_uuid();
  b record;
begin
  -- ⓪ 时间闸（放在主 DO 块里：不管 SQL Editor 怎么分句，时间不对就整块不执行）
  if extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC') between 100 and 145
     or extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC') between 500 and 550 then
    raise exception 'K8 回滚 中止：现在是 UTC %，在自动对账时段，请过了再执行，什么都没改', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
  if extract(minute from now() at time zone 'UTC') between 15 and 37 then
    raise exception 'K8 回滚 中止：现在是 UTC %，看门狗（:17）、断言跑批（:30）、KAPOK 投影可能在跑，请在每小时 :38 ～ 次小时 :14 之间执行，什么都没改', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
  if current_user <> 'postgres' then
    raise exception 'K8 回滚 中止：当前角色是 %，必须用 postgres 执行（SQL Editor 默认就是），什么都没改', current_user;
  end if;
  perform set_config('search_path', '"$user", public, extensions', true);

  if to_regclass('ops.kapok_k8_backup') is null then
    raise exception 'K8 回滚中止：备份表 ops.kapok_k8_backup 不存在（K8 没执行过，或已回滚），什么都没改';
  end if;
  if (select count(*) from ops.kapok_k8_backup) <> 17 then
    raise exception 'K8 回滚中止：备份表行数不是 17，什么都没改，请让开发者核对';
  end if;
  -- 备份里的原定义必须是 K8 之前的指纹
  for r in select * from (values
      ('party.v_party_profit_daily', '6208361340c0dcccb5e069fd164420da'),
      ('cvm.mv_customer_month', '4a63b410986773ddc288505a2b0172ad'),
      ('dtl.v_revenue_monthly', 'cfa058658876c6572f1e5c3780c08de6'),
      ('dtl.refresh_onecard_fees_attributed()', '940f82e69b850df34ec15d34460a9037'),
      ('ops.assert_kapok_projection_parity(uuid)', '90460482bf5f6b25488334e5873b59cf')) t(obj, m) loop
    if (select md5(def) from ops.kapok_k8_backup where obj = r.obj) is distinct from r.m then
      raise exception 'K8 回滚中止：备份里 % 的定义指纹不对，什么都没改，请让开发者核对', r.obj;
    end if;
  end loop;
  -- 现行定义必须是 K8 之后的（带 K8 的改动）
  if position('dtl.v_kapok_payment_daily' in pg_get_viewdef('party.v_party_profit_daily'::regclass)) = 0
     or position('kshare_m' in pg_get_viewdef('cvm.mv_customer_month'::regclass)) = 0
     or position('''DEPOSIT_FEE''::text)' in pg_get_viewdef('dtl.v_revenue_monthly'::regclass)) = 0
     or position('v_kapok_issuance_fee_attributed' in pg_get_functiondef('dtl.refresh_onecard_fees_attributed()'::regprocedure)) = 0
     or position('K8 改口径' in pg_get_functiondef('ops.assert_kapok_projection_parity(uuid)'::regprocedure)) = 0 then
    raise exception 'K8 回滚中止：现行定义不是 K8 之后的样子（被别的改动覆盖过？），什么都没改，请让开发者核对';
  end if;
  select string_agg(distinct r2.ev_class::regclass::text, '，') into v_bad
    from pg_depend pd join pg_rewrite r2 on r2.oid = pd.objid
   where pd.classid = 'pg_rewrite'::regclass and pd.refclassid = 'pg_class'::regclass
     and pd.refobjid in ('party.v_party_profit_daily'::regclass, 'dtl.v_kapok_payment_daily'::regclass, 'dtl.v_kapok_issuance_fee_attributed'::regclass)
     and r2.ev_class not in ('party.v_party_profit_daily'::regclass, 'cvm.mv_customer_month'::regclass,
                             'dtl.v_kapok_payment_daily'::regclass, 'dtl.v_kapok_issuance_fee_attributed'::regclass);
  if v_bad is not null then
    raise exception 'K8 回滚中止：K8 之后又有视图依赖 party.v_party_profit_daily 或 KAPOK 新视图（%），什么都没改，请让开发者核对', v_bad;
  end if;
  -- 级联链必须是封闭的：11 个对象都在、都归 postgres、没有链外的视图/函数/触发器/策略依赖它们
  if (select count(*) from unnest(c_chain) x where to_regclass(x) is not null) <> 11 then
    raise exception 'K8 回滚 中止：cvm 级联链 11 个对象不全，什么都没改';
  end if;
  select string_agg(distinct rw.ev_class::regclass::text, '，') into v_bad
    from pg_depend pd join pg_rewrite rw on rw.oid = pd.objid
   where pd.classid = 'pg_rewrite'::regclass and pd.refclassid = 'pg_class'::regclass
     and pd.refobjid in (select to_regclass(x)::oid from unnest(c_chain) x)
     and rw.ev_class not in (select to_regclass(x)::oid from unnest(c_chain) x);
  if v_bad is not null then
    raise exception 'K8 回滚 中止：有链外视图依赖 cvm 级联链（%），重建会把它们删掉。什么都没改，请让开发者把它们加进脚本', v_bad;
  end if;
  if exists (select 1 from pg_depend pd
              where pd.refclassid = 'pg_class'::regclass
                and pd.refobjid in (select to_regclass(x)::oid from unnest(c_chain) x)
                and pd.classid not in ('pg_rewrite'::regclass, 'pg_class'::regclass, 'pg_type'::regclass))
     or exists (select 1 from pg_depend pd join pg_class c on c.reltype = pd.refobjid
                 where pd.refclassid = 'pg_type'::regclass
                   and c.oid in (select to_regclass(x)::oid from unnest(c_chain) x)
                   and not (pd.classid in ('pg_type'::regclass, 'pg_class'::regclass) and pd.deptype = 'i'))
     or exists (select 1 from pg_trigger where tgrelid in (select to_regclass(x)::oid from unnest(c_chain) x))
     or exists (select 1 from pg_policy where polrelid in (select to_regclass(x)::oid from unnest(c_chain) x))
     or exists (select 1 from pg_class where oid in (select to_regclass(x)::oid from unnest(c_chain) x)
                  and (reloptions is not null or relowner <> 'postgres'::regrole))
     or exists (select 1 from pg_attribute where attrelid in (select to_regclass(x)::oid from unnest(c_chain) x) and attacl is not null)
  then
    raise exception 'K8 回滚 中止：cvm 级联链上有脚本没覆盖的依赖（函数/触发器/策略/选项/列权限/属主），什么都没改，请让开发者核对';
  end if;
  if (select count(*) from pg_index where indrelid = 'cvm.mv_customer_month'::regclass) <> 2
     or not exists (select 1 from pg_index where indrelid = 'cvm.mv_customer_month'::regclass and indisunique) then
    raise exception 'K8 回滚 中止：cvm.mv_customer_month 的索引不是预期的 2 个（含 1 个唯一索引），什么都没改';
  end if;

  v_rows_before := (select count(*) from cvm.mv_customer_month);

  -- ① 删掉 cvm 级联链和 party 视图（party 视图少了一列，不能 create or replace）
  drop materialized view cvm.mv_customer_month cascade;
  drop view party.v_party_profit_daily;
  select * into b from ops.kapok_k8_backup where seq = 20;
  execute 'create view party.v_party_profit_daily as ' || b.def;
  v_obj := b.obj; v_acl := b.acl; v_tc := b.tcomment; v_cc := b.ccomments; v_kind := b.kind;
    for g in select distinct a.grantee from pg_class c, aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a
              where c.oid = v_obj::regclass and a.grantee <> c.relowner loop
      execute format('revoke all on table %s from %s', v_obj, case when g.grantee = 0 then 'public' else quote_ident(pg_get_userbyid(g.grantee)) end);
    end loop;
    for g in select a.grantee, a.privilege_type, a.is_grantable from pg_class c, aclexplode(v_acl) a
              where c.oid = v_obj::regclass and a.grantee <> c.relowner loop
      execute format('grant %s on table %s to %s%s', g.privilege_type, v_obj,
                     case when g.grantee = 0 then 'public' else quote_ident(pg_get_userbyid(g.grantee)) end,
                     case when g.is_grantable then ' with grant option' else '' end);
    end loop;
    if v_tc is not null then
      execute format('comment on %s %s is %L', case when v_kind = 'm' then 'materialized view' else 'view' end, v_obj, v_tc);
    end if;
    for g in select key, value from jsonb_each_text(coalesce(v_cc, '{}'::jsonb)) loop
      execute format('comment on column %s.%I is %L', v_obj, g.key, g.value);
    end loop;
    if coalesce((select array_agg(x::text order by x::text) from pg_class c, unnest(c.relacl) x where c.oid = v_obj::regclass), '{}')
       is distinct from coalesce((select array_agg(x::text order by x::text) from unnest(v_acl) x), '{}') then
      raise exception 'K8 回滚 中止：% 的权限没能恢复成原样（现在 %，原来 %），全部回滚，什么都没改',
        v_obj, (select relacl::text from pg_class where oid = v_obj::regclass), v_acl::text;
    end if;

  -- ② 按备份重建 cvm 级联链（原定义），权限、注释、索引原样恢复
  for r in select * from ops.kapok_k8_backup where seq between 1 and 11 order by seq loop
    if r.kind = 'm' then
      execute 'create materialized view ' || r.obj || ' as ' || rtrim(btrim(r.def), ';') || ' with data';
      foreach v in array r.idx loop
        execute v;
      end loop;
    else
      execute 'create view ' || r.obj || ' as ' || r.def;
    end if;
  end loop;
  for r in select * from ops.kapok_k8_backup where seq between 1 and 11 order by seq loop
    v_obj := r.obj; v_acl := r.acl; v_tc := r.tcomment; v_cc := r.ccomments; v_kind := r.kind;
    for g in select distinct a.grantee from pg_class c, aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a
              where c.oid = v_obj::regclass and a.grantee <> c.relowner loop
      execute format('revoke all on table %s from %s', v_obj, case when g.grantee = 0 then 'public' else quote_ident(pg_get_userbyid(g.grantee)) end);
    end loop;
    for g in select a.grantee, a.privilege_type, a.is_grantable from pg_class c, aclexplode(v_acl) a
              where c.oid = v_obj::regclass and a.grantee <> c.relowner loop
      execute format('grant %s on table %s to %s%s', g.privilege_type, v_obj,
                     case when g.grantee = 0 then 'public' else quote_ident(pg_get_userbyid(g.grantee)) end,
                     case when g.is_grantable then ' with grant option' else '' end);
    end loop;
    if v_tc is not null then
      execute format('comment on %s %s is %L', case when v_kind = 'm' then 'materialized view' else 'view' end, v_obj, v_tc);
    end if;
    for g in select key, value from jsonb_each_text(coalesce(v_cc, '{}'::jsonb)) loop
      execute format('comment on column %s.%I is %L', v_obj, g.key, g.value);
    end loop;
    if coalesce((select array_agg(x::text order by x::text) from pg_class c, unnest(c.relacl) x where c.oid = v_obj::regclass), '{}')
       is distinct from coalesce((select array_agg(x::text order by x::text) from unnest(v_acl) x), '{}') then
      raise exception 'K8 回滚 中止：% 的权限没能恢复成原样（现在 %，原来 %），全部回滚，什么都没改',
        v_obj, (select relacl::text from pg_class where oid = v_obj::regclass), v_acl::text;
    end if;
  end loop;

  -- ③ 收入视图、卡费刷新函数、P147 恢复原定义
  execute 'create or replace view dtl.v_revenue_monthly as ' || (select def from ops.kapok_k8_backup where seq = 21);
  execute (select def from ops.kapok_k8_backup where seq = 22);
  execute (select def from ops.kapok_k8_backup where seq = 23);
  execute format('comment on table dtl.onecard_fees_attributed_daily is %L', (select tcomment from ops.kapok_k8_backup where seq = 25));

  -- ④ 删 P150、两个新视图、参数；A13 恢复
  delete from ops.assertion_registry where fn = 'ops.assert_kapok_fee_attribution';
  drop function ops.assert_kapok_fee_attribution(uuid);
  drop view dtl.v_kapok_issuance_fee_attributed;
  drop view dtl.v_kapok_payment_daily;
  delete from dtl.revenue_params where param_key = 'kapok_deposit_fee_rate';
  update ops.data_contract dc
     set daily_continuity_expected = (b2.extra ->> 'daily_continuity_expected')::boolean,
         disposition_note = b2.extra ->> 'disposition_note'
    from ops.kapok_k8_backup b2
   where b2.seq = 24 and dc.obj = 'dtl.onecard_fees_attributed_daily';

  -- ⑤ 立即生效：内部卡台账去掉 KAPOK 开卡费、cvm 按原口径刷新
  perform dtl.refresh_onecard_fees_attributed();
  perform cvm.refresh_customer_month();

  v_rows_after := (select count(*) from cvm.mv_customer_month);
  if v_rows_after = 0 or v_rows_after < v_rows_before * 0.9 or v_rows_after > v_rows_before * 1.1 then
    raise exception 'K8 回滚中止：cvm.mv_customer_month 重建后 % 行，重建前 % 行，差太多，全部回滚，什么都没改', v_rows_after, v_rows_before;
  end if;

  -- ⑥ 删除备份表
  drop table ops.kapok_k8_backup;
  raise notice 'K8 回滚完成：cvm.mv_customer_month 重建前 % 行、重建后 % 行', v_rows_before, v_rows_after;
end
$k8d$;

-- 自检（只读）：1 行，7 列应全部为 true
select
  md5(pg_get_viewdef('party.v_party_profit_daily'::regclass)) = '6208361340c0dcccb5e069fd164420da'  as "party视图已恢复",
  md5(pg_get_viewdef('cvm.mv_customer_month'::regclass)) = '4a63b410986773ddc288505a2b0172ad'        as "cvm已恢复",
  md5(pg_get_viewdef('dtl.v_revenue_monthly'::regclass)) = 'cfa058658876c6572f1e5c3780c08de6'       as "收入视图已恢复",
  md5(pg_get_functiondef('dtl.refresh_onecard_fees_attributed()'::regprocedure)) = '940f82e69b850df34ec15d34460a9037'
  and md5(pg_get_functiondef('ops.assert_kapok_projection_parity(uuid)'::regprocedure)) = '90460482bf5f6b25488334e5873b59cf' as "卡费函数与P147已恢复",
  (select count(*) from unnest(array['cvm.mv_customer_month', 'cvm.v_full_set', 'cvm.v_eligible_set', 'cvm.v_customer_monthly',
     'cvm.v_revenue_movement', 'cvm.v_scored_set', 'cvm.v_active_set', 'cvm.v_customer_scorecard',
     'cvm.v_revenue_concentration', 'cvm.v_revenue_waterfall', 'cvm.v_customer_grade']) x
    where to_regclass(x) is not null) = 11
  and (select count(*) from pg_index where indrelid = 'cvm.mv_customer_month'::regclass) = 2     as "cvm级联链11个对象和索引齐全",
  to_regclass('dtl.v_kapok_payment_daily') is null and to_regclass('dtl.v_kapok_issuance_fee_attributed') is null
  and to_regprocedure('ops.assert_kapok_fee_attribution(uuid)') is null and to_regclass('ops.kapok_k8_backup') is null
  and not exists (select 1 from ops.assertion_registry where fn = 'ops.assert_kapok_fee_attribution')
  and not exists (select 1 from dtl.revenue_params where param_key = 'kapok_deposit_fee_rate')    as "K8对象已清除",
  (select daily_continuity_expected from ops.data_contract where obj = 'dtl.onecard_fees_attributed_daily') as "A13卡费表已恢复";
