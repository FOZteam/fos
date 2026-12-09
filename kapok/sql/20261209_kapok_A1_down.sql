-- =====================================================================
-- KAPOK 接入 · RPS 迁移 批次 A（A1）· 回滚脚本
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 粘贴执行。
-- 作用：把 fm.card_directory() 与 fm.v_onecard_recharge_txn 恢复为 A1 之前的原定义
--       （原文取自 2026-12-09 只读导出），再删除 A1 新增的全部对象。
-- 警告：会删除三张 KAPOK 表及其中数据。只在 A1 需要整体撤回时使用。
--       若批次 B 已上线（认号函数读 raw.v_card_mapping_source），必须先回滚批次 B，
--       否则第 3 步 drop view 会因依赖而报错，整份回滚自动作废、不留半截。
-- =====================================================================
begin;

-- 1) 恢复 fm.card_directory()（A1 之前原文）
create or replace function fm.card_directory()
 returns table(card_no text, mask_card_number text, card_nickname text, card_status text, merchant_id text)
 language sql
 security definer
 set search_path to ''
as $function$
  select distinct on (card_no) card_no, mask_card_number, card_nickname,
         card_status, merchant_id
  from raw.onecard_card_profile_history
  where is_current
  order by card_no, updated_at desc
$function$;

-- 2) 恢复 fm.v_onecard_recharge_txn（A1 之前原文）
create or replace view fm.v_onecard_recharge_txn as
 select raw_onecard_transactions.txn_no,
    raw_onecard_transactions.card_no,
    raw_onecard_transactions.txn_amount,
    raw_onecard_transactions.txn_currency,
    raw_onecard_transactions.status,
    raw_onecard_transactions.create_time_utc
   from raw.raw_onecard_transactions
  where raw_onecard_transactions.txn_type = 'RECHARGE'::text;

-- 3) 删除 A1 新增对象（不用 cascade，有意外依赖就整体报错回滚）
drop view raw.v_card_mapping_source;

drop function public.upsert_kapok_card_note_history(text, text, text, text, text, timestamptz, text, timestamptz, text);
drop function public.upsert_kapok_card_txn(jsonb, text);
drop function public.upsert_kapok_account_txn(jsonb, text);

drop table raw.raw_kapok_account_txn;
drop table raw.raw_kapok_card_txn;
drop table raw.kapok_card_note_history;

drop function raw.kapok_norm_card_status(text);
drop function raw.kapok_merchant_id();

commit;
