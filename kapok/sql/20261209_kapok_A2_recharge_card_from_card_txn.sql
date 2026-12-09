-- =====================================================================
-- KAPOK 接入 · RPS 迁移 A2 · 修正 fm.v_onecard_recharge_txn 的 KAPOK 分支取卡号方式
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 粘贴执行。
-- 根因（2026-12-09 生产首轮采集后只读核对）：
--   KAPOK 账户流水接口里 LOAD 行的 cardId 一律为 0（47/47），A1 的写法
--   「a.card_id is not null」于是把所有 KAPOK 充值都滤掉，视图里 KAPOK 行 = 0。
--   同一笔 LOAD 在卡交易接口里有 cardId，且 transactionId 与账户流水完全一致
--   （47/47 同号，金额逐笔相等，合计 812600 分）。
-- 改法：只改 KAPOK 分支——卡号取 coalesce(账户流水 cardId, 同号卡交易 cardId)；
--   金额/状态/时间仍以账户流水为准（入账口径）。万卡分支逐字不变；列名/类型不变。
-- 不含 drop，不会触发 destructive 弹窗。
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
       coalesce(a.card_id, c.card_id)                     as card_no,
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
left join raw.raw_kapok_card_txn c
       on c.transaction_id = a.transaction_id
where a.transaction_type = 'LOAD'
  and coalesce(a.card_id, c.card_id) is not null;

commit;

-- 执行后核对（只读）—— 期望：kapok_rows = 47（或更多，采集器每小时会新增）、
--   kapok_no_card = 0、onecard_only_new = 0、onecard_only_old = 0
select
  (select count(*) from fm.v_onecard_recharge_txn v
     where exists (select 1 from raw.raw_kapok_account_txn a where a.transaction_id = v.txn_no)) as kapok_rows,
  (select count(*) from raw.raw_kapok_account_txn a
     where a.transaction_type = 'LOAD'
       and not exists (select 1 from fm.v_onecard_recharge_txn v where v.txn_no = a.transaction_id)) as kapok_no_card,
  (select count(*) from (
     select * from fm.v_onecard_recharge_txn v
      where not exists (select 1 from raw.raw_kapok_account_txn a where a.transaction_id = v.txn_no)
     except all
     select txn_no, card_no, txn_amount, txn_currency, status, create_time_utc
       from raw.raw_onecard_transactions where txn_type = 'RECHARGE') x) as onecard_only_new,
  (select count(*) from (
     select txn_no, card_no, txn_amount, txn_currency, status, create_time_utc
       from raw.raw_onecard_transactions where txn_type = 'RECHARGE'
     except all
     select * from fm.v_onecard_recharge_txn v
      where not exists (select 1 from raw.raw_kapok_account_txn a where a.transaction_id = v.txn_no)) x) as onecard_only_old;
