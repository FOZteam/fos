-- =====================================================================
-- KAPOK 接入 · RPS 迁移 批次 B（B1）· 回滚：认号函数改回读 raw.raw_onecard_transactions
-- 执行位置：Supabase 控制台 → SQL Editor，Owner 粘贴执行。只在需要撤回 B1 时用。
-- 注意：回滚只让认号函数不再新建/维护 KAPOK 绑定；已写进 public.card_account_mapping 的
--       KAPOK 行不会被删除（它们会作为「不在本轮时间线」的行留着，不会被 CLOSE，
--       因为 CLOSE 只看本轮时间线里出现过的卡）。如需删除，另行由开发者给出带归档的 SQL。
-- =====================================================================
do $mig$
declare
  v_def text;
  v_old_str constant text := 'from raw.v_card_mapping_source t';
  v_new_str constant text := 'from raw.raw_onecard_transactions t';
  v_hits int;
begin
  select pg_get_functiondef(p.oid) into v_def
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'map' and p.proname = 'sync_card_account_mapping';

  v_hits := (length(v_def) - length(replace(v_def, v_old_str, ''))) / length(v_old_str);
  if v_hits <> 1 then
    raise exception 'B1 回滚中止：新串出现 % 次（应为 1 次）', v_hits;
  end if;

  execute replace(v_def, v_old_str, v_new_str);

  if md5((select pg_get_functiondef(p.oid) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
          where n.nspname = 'map' and p.proname = 'sync_card_account_mapping')) <> 'd413320b2b6b8eb8ead9d3297e089679' then
    raise exception 'B1 回滚中止：恢复后指纹与 B1 之前不一致，已整体撤销';
  end if;
  raise notice 'B1 回滚完成：认号函数已恢复为 B1 之前的定义（指纹一致）';
end
$mig$;
