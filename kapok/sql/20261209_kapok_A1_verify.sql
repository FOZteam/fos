-- =====================================================================
-- KAPOK 接入 · RPS 迁移 批次 A（A1）· 只读核对
-- 执行位置：Supabase 控制台 → SQL Editor。全部是 SELECT，不写库。
-- 用法：A1_up 执行成功后，逐段运行，每段后面写了“期望”。
-- =====================================================================

-- V1 新对象都在、RLS 已开 —— 期望 3 行，rls 全为 true
select c.relname, c.relrowsecurity as rls,
       (select count(*) from pg_policies p where p.schemaname='raw' and p.tablename=c.relname) as n_policies
from pg_class c join pg_namespace n on n.oid=c.relnamespace
where n.nspname='raw' and c.relname in ('kapok_card_note_history','raw_kapok_card_txn','raw_kapok_account_txn')
order by 1;

-- V2 目录视图：去掉 KAPOK 行后与 A1 之前定义逐行一致 —— 期望 only_new=0, only_old=0
with new_v as (
  select card_no, mask_card_number, card_nickname, card_status, merchant_id
  from fm.v_card_directory where merchant_id is distinct from 'KAPOK:PROD'
), old_v as (
  select distinct on (card_no) card_no, mask_card_number, card_nickname, card_status, merchant_id
  from raw.onecard_card_profile_history where is_current
  order by card_no, updated_at desc
)
select (select count(*) from (select * from new_v except all select * from old_v) a) as only_new,
       (select count(*) from (select * from old_v except all select * from new_v) b) as only_old,
       (select count(*) from fm.v_card_directory where merchant_id = 'KAPOK:PROD') as kapok_rows;

-- V3 充值视图：去掉 KAPOK 行后与 A1 之前定义逐行一致 —— 期望 only_new=0, only_old=0
with new_v as (
  select * from fm.v_onecard_recharge_txn v
  where not exists (select 1 from raw.raw_kapok_account_txn a where a.transaction_id = v.txn_no)
), old_v as (
  select txn_no, card_no, txn_amount, txn_currency, status, create_time_utc
  from raw.raw_onecard_transactions where txn_type = 'RECHARGE'
)
select (select count(*) from (select * from new_v except all select * from old_v) a) as only_new,
       (select count(*) from (select * from old_v except all select * from new_v) b) as only_old;

-- V4 列名/类型没变 —— 期望与下列一致：
--   v_card_directory:      card_no text, mask_card_number text, card_nickname text, card_status text, merchant_id text
--   v_onecard_recharge_txn: txn_no text, card_no text, txn_amount numeric(18,6), txn_currency text, status text,
--                           create_time_utc timestamp with time zone
select c.relname, a.attnum, a.attname, format_type(a.atttypid, a.atttypmod) as typ
from pg_attribute a join pg_class c on c.oid=a.attrelid
where c.oid in ('fm.v_card_directory'::regclass, 'fm.v_onecard_recharge_txn'::regclass)
  and a.attnum > 0 and not a.attisdropped
order by 1, 2;

-- V5 权限 —— 期望：anon/authenticated 全 false；service_role 全 true；fm_rps_app/fm_service 读表 true
select r.rolname,
       has_function_privilege(r.rolname, 'public.upsert_kapok_card_note_history(text,text,text,text,text,timestamptz,text,timestamptz,text)', 'execute') as exec_note,
       has_function_privilege(r.rolname, 'public.upsert_kapok_card_txn(jsonb,text)', 'execute')    as exec_ctxn,
       has_function_privilege(r.rolname, 'public.upsert_kapok_account_txn(jsonb,text)', 'execute') as exec_atxn,
       has_table_privilege(r.rolname, 'raw.kapok_card_note_history', 'select') as sel_note,
       has_table_privilege(r.rolname, 'raw.raw_kapok_account_txn', 'select')   as sel_atxn,
       has_table_privilege(r.rolname, 'raw.v_card_mapping_source', 'select')   as sel_mapsrc
from pg_roles r
where r.rolname in ('anon','authenticated','service_role','fm_rps_app','fm_service')
order by 1;
-- 说明：service_role 的 sel_mapsrc 期望 false（认号源视图只给 postgres）

-- V6 原有权限保留 —— 期望 fm_readonly/fm_service/fm_rps_app 对两者都 true
select r.rolname,
       has_function_privilege(r.rolname, 'fm.card_directory()', 'execute')           as exec_dir,
       has_table_privilege(r.rolname, 'fm.v_onecard_recharge_txn', 'select')        as sel_rech
from pg_roles r where r.rolname in ('fm_readonly','fm_service','fm_rps_app') order by 1;

-- V7 下游视图照常可查 —— 期望能出数，且与执行前同量级
--   （执行前 2026-12-09 只读采样：dir_n=3380 rech_n=22166 chargeable_n=20 bj8_n=566，采集器每小时写入会小幅增长）
select (select count(*) from fm.v_card_directory)            as dir_n,
       (select count(*) from fm.v_onecard_recharge_txn)      as rech_n,
       (select count(*) from fm.v_chargeable_cards)          as chargeable_n,
       (select count(*) from fm.v_onecard_recharge_bj8_daily) as bj8_n,
       (select count(*) from map.v_mapping_decision)         as decision_n;

-- V8 认号源视图：万卡分支与原表一致、KAPOK 分支为空 —— 期望 onecard_src = onecard_raw, kapok_src = 0
select (select count(*) from raw.v_card_mapping_source where merchant_id is distinct from 'KAPOK:PROD') as onecard_src,
       (select count(*) from raw.raw_onecard_transactions)                                              as onecard_raw,
       (select count(*) from raw.v_card_mapping_source where merchant_id = 'KAPOK:PROD')               as kapok_src;

-- V9 认号函数未被改动（批次 A 不碰它）—— 期望 reads_raw_onecard=true, reads_new_view=false
select position('from raw.raw_onecard_transactions' in pg_get_functiondef(p.oid)) > 0 as reads_raw_onecard,
       position('v_card_mapping_source' in pg_get_functiondef(p.oid)) > 0           as reads_new_view
from pg_proc p join pg_namespace n on n.oid=p.pronamespace
where n.nspname='map' and p.proname='sync_card_account_mapping';
