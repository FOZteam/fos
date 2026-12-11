-- =====================================================================
-- KAPOK 接入 · RPS 迁移 批次 E（E1）· 卡余额 / 钱包余额快照（回滚脚本）
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 粘贴执行。
-- 前提：宝塔计划任务 rps_kapok_balance 已停用（否则采集器会一直报 RPC 失败）；
--       E2（流水线登记）如已执行，先执行 E2_down。
-- 会删除：4 张余额表（含已采集的数据）、写入函数、2 个 fm 视图。
-- 有 drop，Supabase 控制台会弹「destructive operations」确认，属正常。
-- =====================================================================
begin;

do $chk$
begin
  if to_regclass('ops.pipeline_registry') is not null
     and exists (select 1 from ops.pipeline_registry where pipeline_name = 'kapok_balance') then
    raise exception 'E1 回滚中止：kapok_balance 还登记在 ops.pipeline_registry，先执行 E2_down';
  end if;
end
$chk$;

drop view if exists fm.v_kapok_wallet_balance;
drop view if exists fm.v_kapok_card_balance;
drop function if exists public.upsert_kapok_balance_snapshot(jsonb, jsonb, timestamptz, text);
drop table if exists raw.kapok_wallet_snapshot;
drop table if exists raw.kapok_wallet_latest;
drop table if exists raw.kapok_card_balance_snapshot;
drop table if exists raw.kapok_card_balance_latest;

commit;

-- 执行后核对（只读）—— 期望 3 行，ok 全部 true
select * from (values
  (1, '4 张表已删',
      to_regclass('raw.kapok_card_balance_latest') is null and to_regclass('raw.kapok_card_balance_snapshot') is null
      and to_regclass('raw.kapok_wallet_latest') is null and to_regclass('raw.kapok_wallet_snapshot') is null),
  (2, '写入函数已删',
      to_regprocedure('public.upsert_kapok_balance_snapshot(jsonb,jsonb,timestamptz,text)') is null),
  (3, '2 个 fm 视图已删',
      to_regclass('fm.v_kapok_card_balance') is null and to_regclass('fm.v_kapok_wallet_balance') is null)
) t(no, check_item, ok)
order by no;
