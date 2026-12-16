-- =====================================================================
-- 2026-12-16 KAPOK K10 回滚 · 把 8 个广告户原样放回充值排除名单（ARS 停止对它们自动充值）
-- 执行位置：Supabase SQL Editor（RPS 项目 emeajpxhvbodhbolgete），整份粘贴，点一次 Run
-- 对应上线文件：20261216_kapok_K10_ars_unexclude_kapok_acts_up.sql
-- ---------------------------------------------------------------------
-- 做什么
--   1. 按 ops.kapok_k10_backup 把 8 行原样（act_id、reason、created_at）插回 fm.act_recharge_exclude。
--   2. 核对无误后删除备份表 ops.kapok_k10_backup。
--
-- 安全设计
--   - 先核对：备份表在且正好 8 行；这 8 户现在都不在排除名单里（若有人已手工加回其中某户，
--     整块中止，请让开发者核对，避免覆盖手工写的 reason）。
--   - 全部在同一个 DO 块里，要么全成功，要么全不改。拿锁最多等 30 秒；不用临时表。
--   - 不输出 reason 内容（里面有卡号片段）。
--
-- 执行后预期
--   - 消息里有一条 NOTICE「K10 回滚完成：…」。
--   - 最后一条 SELECT 输出 1 行，3 列全部为 true。
-- =====================================================================

set statement_timeout = '1min';
set lock_timeout = '30s';

do $k10d$
declare
  c_batch timestamptz := '2026-12-09 13:13:02.821145+00';
  c_acts text[] := array['act_1418178755355262', 'act_1802269336856538', 'act_1822340715761792', 'act_258739868367083',
                         'act_3083709915200614', 'act_421095356538973', 'act_725811548415064', 'act_969077943803033'];
  v_bad text; v_n int;
begin
  if current_user <> 'postgres' then
    raise exception 'K10 回滚中止：当前角色是 %，必须用 postgres 执行（SQL Editor 默认就是），什么都没改', current_user;
  end if;
  perform set_config('search_path', '"$user", public, extensions', true);

  if to_regclass('ops.kapok_k10_backup') is null then
    raise exception 'K10 回滚中止：备份表 ops.kapok_k10_backup 不存在（K10 没执行过，或已回滚），什么都没改';
  end if;
  if (select count(*) from ops.kapok_k10_backup) <> 8
     or exists (select 1 from ops.kapok_k10_backup where not (act_id = any (c_acts)) or created_at is distinct from c_batch) then
    raise exception 'K10 回滚中止：备份表内容不是预期的 8 行，什么都没改，请让开发者核对';
  end if;

  lock table fm.act_recharge_exclude in share row exclusive mode;

  select string_agg(e.act_id, '，' order by e.act_id) into v_bad
    from fm.act_recharge_exclude e where e.act_id = any (c_acts);
  if v_bad is not null then
    raise exception 'K10 回滚中止：这些户已经在排除名单里（有人手工加回过？）：%。什么都没改，请让开发者核对', v_bad;
  end if;

  insert into fm.act_recharge_exclude (act_id, reason, created_at)
  select b.act_id, b.reason, b.created_at from ops.kapok_k10_backup b;
  get diagnostics v_n = row_count;
  if v_n <> 8 then
    raise exception 'K10 回滚中止：插回了 % 行，应为 8 行，整块回滚，什么都没改', v_n;
  end if;

  if exists (select 1 from ops.kapok_k10_backup b
              where not exists (select 1 from fm.act_recharge_exclude e
                                 where e.act_id = b.act_id and e.reason is not distinct from b.reason
                                   and e.created_at = b.created_at)) then
    raise exception 'K10 回滚中止：插回后与备份不一致，整块回滚，什么都没改';
  end if;

  drop table ops.kapok_k10_backup;

  raise notice 'K10 回滚完成：8 户已原样放回排除名单，备份表已删除';
end
$k10d$;

-- 自检（只读）：1 行，3 列应全部为 true
select
  (select count(*) from fm.act_recharge_exclude
    where created_at = '2026-12-09 13:13:02.821145+00'
      and act_id in ('act_1418178755355262', 'act_1802269336856538', 'act_1822340715761792', 'act_258739868367083',
                     'act_3083709915200614', 'act_421095356538973', 'act_725811548415064', 'act_969077943803033')) = 8
                                                                                 as "8户已放回排除名单",
  not exists (select 1 from fm.v_chargeable_cards
    where ad_account_id in ('act_1418178755355262', 'act_1802269336856538', 'act_1822340715761792', 'act_258739868367083',
                            'act_3083709915200614', 'act_421095356538973', 'act_725811548415064', 'act_969077943803033'))
                                                                                 as "8户已不在可充名单",
  to_regclass('ops.kapok_k10_backup') is null                                    as "备份表已删除";
