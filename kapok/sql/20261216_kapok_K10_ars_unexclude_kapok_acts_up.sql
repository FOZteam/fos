-- =====================================================================
-- 2026-12-16 KAPOK K10 · 8 个广告户移出充值排除名单，恢复 ARS 自动充值（KAPOK 卡）
-- 执行位置：Supabase SQL Editor（RPS 项目 emeajpxhvbodhbolgete），整份粘贴，点一次 Run
-- 回滚文件：20261216_kapok_K10_ars_unexclude_kapok_acts_down.sql
-- ---------------------------------------------------------------------
-- 背景
--   2026-12-09 13:13:02 UTC 注销万卡时，同一批把 8 个广告户加进了 fm.act_recharge_exclude
--   （户级充值排除名单）。这 8 户随后都换上了 KAPOK 卡，但排除名单没撤，ARS 从 12-11 起
--   对它们一直记 ACT_EXCLUDED（不充值）。Owner 决定：8 户全部恢复自动充值。
--
-- 做什么
--   1. 把这 8 行原样（act_id、reason、created_at）存进新表 ops.kapok_k10_backup（只有 postgres 能读写），
--      作为删除的审计记录，回滚脚本靠它恢复。这张表不随本脚本删除。
--   2. 从 fm.act_recharge_exclude 删除这 8 行。排除名单里另外 2 行（07-29、12-08 加的）不动。
--
-- 不改什么：任何视图、函数、表结构、权限、映射、卡状态、充值参数都不动。
--
-- 2026-12-16 只读核对（以执行时数据为准）
--   - 这 8 户在 fm.v_active_mapping 里各只有 1 张卡，都是 KAPOK:PROD、状态 ACTIVE；万卡卡已不在映射里。
--   - 去掉排除条件后，fm.v_chargeable_cards 的其余条件（48 小时封禁、停卡/冷却、户状态、AMS 在用、
--     币种、绑卡尾号）8 户全部通过，即删除后每户恰好 1 张 KAPOK 卡进入可充名单。
--   - 只有 fm.v_chargeable_cards 一个视图读这张表，没有函数或断言读它，所以本脚本不设断言时间闸。
--
-- 安全设计
--   - 先核对：表结构和权限与核对时一样、没有触发器、这 8 行都在且 created_at 都是那一批、
--     表里正好 10 行、备份表还不存在、每户映射里正好 1 张卡且是 KAPOK:PROD。全部通过才动手。
--   - 删完立刻核对：8 户不在排除名单里；可充名单里这 8 户不出现任何非 KAPOK 卡。不符合就整块回滚。
--   - 全部在同一个 DO 块里，要么全成功，要么全不改。拿锁最多等 30 秒；不用临时表；整块不到 1 秒。
--   - 不输出 reason 内容（里面有卡号片段）。
--
-- 执行后预期
--   - 消息里有一条 NOTICE「K10 完成：…」。
--   - 最后一条 SELECT 输出 1 行，前 5 列全部为 true，第 6 列是数字（这 8 户现在进入可充名单的 KAPOK 卡数，预期 8）。
--   - ARS 下一轮决策起按正常规则对这 8 张 KAPOK 卡判断是否充值（余额低于下线才充）。
-- =====================================================================

set statement_timeout = '1min';
set lock_timeout = '30s';

do $k10$
declare
  c_batch timestamptz := '2026-12-09 13:13:02.821145+00';
  c_acts text[] := array['act_1418178755355262', 'act_1802269336856538', 'act_1822340715761792', 'act_258739868367083',
                         'act_3083709915200614', 'act_421095356538973', 'act_725811548415064', 'act_969077943803033'];
  c_acl text := '{postgres=arwdDxtm/postgres,fm_service=arwd/postgres,fm_readonly=r/postgres,fm_rps_app=r/postgres}';
  v_bad text; v_n int; v_k int;
  g record;
begin
  if current_user <> 'postgres' then
    raise exception 'K10 中止：当前角色是 %，必须用 postgres 执行（SQL Editor 默认就是），什么都没改', current_user;
  end if;
  perform set_config('search_path', '"$user", public, extensions', true);

  -- ① 核对，全部通过才动手
  if to_regclass('ops.kapok_k10_backup') is not null then
    raise exception 'K10 中止：备份表 ops.kapok_k10_backup 已存在（K10 已执行过？），什么都没改';
  end if;
  if (select string_agg(column_name || ':' || data_type, ',' order by ordinal_position)
        from information_schema.columns where table_schema = 'fm' and table_name = 'act_recharge_exclude')
     is distinct from 'act_id:text,reason:text,created_at:timestamp with time zone' then
    raise exception 'K10 中止：fm.act_recharge_exclude 的列与核对时不同，什么都没改，请让开发者重新核对';
  end if;
  if (select relacl::text from pg_class where oid = 'fm.act_recharge_exclude'::regclass) is distinct from c_acl then
    raise exception 'K10 中止：fm.act_recharge_exclude 的权限与核对时不同，什么都没改，请让开发者重新核对';
  end if;
  if exists (select 1 from pg_trigger where tgrelid = 'fm.act_recharge_exclude'::regclass and not tgisinternal) then
    raise exception 'K10 中止：fm.act_recharge_exclude 上有触发器（核对时没有），什么都没改，请让开发者重新核对';
  end if;

  lock table fm.act_recharge_exclude in share row exclusive mode;

  select count(*) into v_n from fm.act_recharge_exclude;
  if v_n <> 10 then
    raise exception 'K10 中止：排除名单现有 % 行，核对时是 10 行（有人改过？），什么都没改，请让开发者重新核对', v_n;
  end if;
  select string_agg(x, '，' order by x) into v_bad
    from unnest(c_acts) x
   where not exists (select 1 from fm.act_recharge_exclude e where e.act_id = x and e.created_at = c_batch);
  if v_bad is not null then
    raise exception 'K10 中止：这些户不在排除名单里，或不是 12-09 13:13 那一批加的：%。什么都没改', v_bad;
  end if;
  select string_agg(x, '，' order by x) into v_bad
    from unnest(c_acts) x
   where (select count(distinct m.card_no) from fm.v_active_mapping m where m.ad_account_id = x) <> 1
      or exists (select 1 from fm.v_active_mapping m where m.ad_account_id = x and m.merchant_id is distinct from 'KAPOK:PROD');
  if v_bad is not null then
    raise exception 'K10 中止：这些户在映射里不是「正好 1 张 KAPOK 卡」：%。移出后 ARS 可能充错卡，什么都没改，请让开发者核对', v_bad;
  end if;

  -- ② 备份（只有 postgres 能读写）
  create table ops.kapok_k10_backup (
    act_id text primary key,
    reason text,
    created_at timestamptz,
    saved_at timestamptz not null default now()
  );
  for g in select distinct a.grantee from pg_class c, aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a
            where c.oid = 'ops.kapok_k10_backup'::regclass and a.grantee <> c.relowner loop
    execute format('revoke all on table ops.kapok_k10_backup from %s',
                   case when g.grantee = 0 then 'public' else quote_ident(pg_get_userbyid(g.grantee)) end);
  end loop;
  comment on table ops.kapok_k10_backup is '2026-12-16 KAPOK K10 从 fm.act_recharge_exclude 移出的 8 行原样备份（删除审计），回滚脚本 20261216_kapok_K10_ars_unexclude_kapok_acts_down.sql 用它恢复，回滚后自动删除。reason 里有卡号片段，只有 postgres 能读写。';
  insert into ops.kapok_k10_backup (act_id, reason, created_at)
  select e.act_id, e.reason, e.created_at from fm.act_recharge_exclude e
   where e.act_id = any (c_acts) and e.created_at = c_batch;
  get diagnostics v_n = row_count;
  if v_n <> 8 then
    raise exception 'K10 中止：备份了 % 行，应为 8 行，整块回滚，什么都没改', v_n;
  end if;

  -- ③ 删除
  delete from fm.act_recharge_exclude e where e.act_id = any (c_acts) and e.created_at = c_batch;
  get diagnostics v_n = row_count;
  if v_n <> 8 then
    raise exception 'K10 中止：删除了 % 行，应为 8 行，整块回滚，什么都没改', v_n;
  end if;

  -- ④ 删完核对
  if exists (select 1 from fm.act_recharge_exclude where act_id = any (c_acts)) then
    raise exception 'K10 中止：删除后排除名单里仍有这 8 户之一，整块回滚，什么都没改';
  end if;
  if (select count(*) from fm.act_recharge_exclude) <> 2 then
    raise exception 'K10 中止：删除后排除名单不是 2 行，整块回滚，什么都没改';
  end if;
  if exists (select 1 from fm.v_chargeable_cards v
              where v.ad_account_id = any (c_acts) and v.merchant_id is distinct from 'KAPOK:PROD') then
    raise exception 'K10 中止：可充名单里这 8 户出现了非 KAPOK 卡，整块回滚，什么都没改，请让开发者核对';
  end if;
  select count(*) into v_k from fm.v_chargeable_cards v where v.ad_account_id = any (c_acts);

  raise notice 'K10 完成：8 户已移出排除名单（原行已存 ops.kapok_k10_backup），排除名单剩 2 行；这 8 户现在进入可充名单的 KAPOK 卡 % 张（预期 8）', v_k;
end
$k10$;

-- 自检（只读）：1 行，前 5 列应全部为 true，第 6 列预期 8
-- 若上面的 DO 块报错中止，这里会报「relation "ops.kapok_k10_backup" does not exist」，属正常，把 DO 块的报错发给开发者即可
select
  not exists (select 1 from fm.act_recharge_exclude where act_id in ('act_1418178755355262', 'act_1802269336856538',
    'act_1822340715761792', 'act_258739868367083', 'act_3083709915200614', 'act_421095356538973',
    'act_725811548415064', 'act_969077943803033'))                                            as "8户已移出排除名单",
  (select count(*) from fm.act_recharge_exclude) = 2                                          as "其余2行未动",
  to_regclass('ops.kapok_k10_backup') is not null
  and (select count(*) from ops.kapok_k10_backup) = 8                                         as "8行原样已备份",
  not has_table_privilege('anon', 'ops.kapok_k10_backup', 'select')
  and not has_table_privilege('authenticated', 'ops.kapok_k10_backup', 'select')
  and not has_table_privilege('fm_rps_app', 'ops.kapok_k10_backup', 'select')
  and not has_table_privilege('fm_service', 'ops.kapok_k10_backup', 'select')                as "备份表不外露",
  not exists (select 1 from fm.v_chargeable_cards v
    where v.ad_account_id in ('act_1418178755355262', 'act_1802269336856538', 'act_1822340715761792',
      'act_258739868367083', 'act_3083709915200614', 'act_421095356538973', 'act_725811548415064',
      'act_969077943803033') and v.merchant_id is distinct from 'KAPOK:PROD')                  as "没有万卡卡进可充名单",
  (select count(*) from fm.v_chargeable_cards v
    where v.ad_account_id in ('act_1418178755355262', 'act_1802269336856538', 'act_1822340715761792',
      'act_258739868367083', 'act_3083709915200614', 'act_421095356538973', 'act_725811548415064',
      'act_969077943803033'))                                                                  as "可充KAPOK卡数";
