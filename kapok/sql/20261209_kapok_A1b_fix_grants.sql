-- =====================================================================
-- KAPOK 接入 · RPS 迁移 批次 A（A1b）· 补丁：收回 fm_rps_app 对三个 KAPOK 写入函数的执行权
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 粘贴执行。
-- 根因：public 模式的默认权限（postgres 建的函数自动给 postgres/service_role/fm_rps_app 执行权），
--       A1_up 只收回了 public/anon/authenticated，漏了 fm_rps_app。
-- 影响：无实际写入风险（函数以调用者身份运行，fm_rps_app 对 KAPOK 表只有 SELECT，调用会报错），
--       本补丁只为让权限与设计一致：写入只给 service_role。
-- 无 drop，不会触发“destructive operations”弹窗。
-- =====================================================================
begin;

revoke all on function public.upsert_kapok_card_note_history(text, text, text, text, text, timestamptz, text, timestamptz, text)
  from fm_rps_app;
revoke all on function public.upsert_kapok_card_txn(jsonb, text)    from fm_rps_app;
revoke all on function public.upsert_kapok_account_txn(jsonb, text) from fm_rps_app;

commit;

-- 执行后核对（只读）—— 期望 fm_rps_app 三列全 false，service_role 三列全 true
select r.rolname,
       has_function_privilege(r.rolname, 'public.upsert_kapok_card_note_history(text,text,text,text,text,timestamptz,text,timestamptz,text)', 'execute') as exec_note,
       has_function_privilege(r.rolname, 'public.upsert_kapok_card_txn(jsonb,text)', 'execute')    as exec_ctxn,
       has_function_privilege(r.rolname, 'public.upsert_kapok_account_txn(jsonb,text)', 'execute') as exec_atxn
from pg_roles r where r.rolname in ('fm_rps_app','service_role') order by 1;
