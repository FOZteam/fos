-- =====================================================================
-- KAPOK 接入 · RPS 迁移 A2 · 回滚：fm.v_onecard_recharge_txn 恢复为 A1 的写法
-- 执行位置：Supabase 控制台 → SQL Editor，Owner 粘贴执行。只在需要撤回 A2 时用。
-- （要连 A1 一起撤回，直接执行 20261209_kapok_A1_down.sql，它会把视图恢复到 A1 之前的原文。）
-- =====================================================================
begin;

create or replace view fm.v_onecard_recharge_txn as
select raw_onecard_transactions.txn_no,
       raw_onecard_transactions.card_no,
       raw_onecard_transactions.txn_amount,
       raw_onecard_transactions.txn_currency,
       raw_onecard_transactions.status,
       raw_onecard_transactions.create_time_utc
from raw.raw_onecard_transactions
where raw_onecard_transactions.txn_type = 'RECHARGE'::text
union all
select a.transaction_id                                   as txn_no,
       a.card_id                                          as card_no,
       (a.amount_cents::numeric / 100)::numeric(18,6)     as txn_amount,
       a.currency                                         as txn_currency,
       case a.status_code
         when 'SUCCESS' then 'SUCCESS'
         when 'FAILED'  then 'FAILED'
         when 'PENDING' then 'PROCESS'
         else a.status_code
       end                                                as status,
       a.transaction_time                                 as create_time_utc
from raw.raw_kapok_account_txn a
where a.transaction_type = 'LOAD'
  and a.card_id is not null;

commit;
