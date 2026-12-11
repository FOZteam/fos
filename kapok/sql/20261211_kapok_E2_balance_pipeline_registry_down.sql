-- =====================================================================
-- KAPOK 接入 · 批次 E（E2）· 回滚：从 ops.pipeline_registry 移除 kapok_balance
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 粘贴执行。只在需要撤回 E2 时用。
-- 只删登记行，不动心跳历史（ops.pipeline_heartbeat）。
-- =====================================================================
begin;
delete from ops.pipeline_registry where pipeline_name = 'kapok_balance';
commit;

-- 执行后核对（只读）—— 期望 0 行
select pipeline_name from ops.pipeline_registry where pipeline_name = 'kapok_balance';
