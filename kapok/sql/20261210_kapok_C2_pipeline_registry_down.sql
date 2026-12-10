-- =====================================================================
-- KAPOK 接入 · 批次 C（C2）· 回滚：从 ops.pipeline_registry 移除 KAPOK 两条流水线
-- 执行位置：Supabase 控制台 → SQL Editor，Owner 粘贴执行。只在需要撤回 C2 时用。
-- 只删登记行，不动心跳历史（ops.pipeline_heartbeat）。
-- =====================================================================
begin;
delete from ops.pipeline_registry where pipeline_name in ('kapok_sync', 'kapok_sync_wide');
commit;
