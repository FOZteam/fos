-- =====================================================================
-- KAPOK 接入 · RPS 迁移 批次 B（B1）· 认号函数改读 raw.v_card_mapping_source
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 粘贴执行。
--
-- 改动：map.sync_card_account_mapping 里唯一一处
--         from raw.raw_onecard_transactions t
--       改成
--         from raw.v_card_mapping_source t
--       其余每一个字节不变（脚本读出现行定义、核对指纹、做字符串替换后重建）。
--
-- 安全闸：
--   · 现行定义的 md5 必须等于 2026-12-09 导出时的 d413320b2b6b8eb8ead9d3297e089679，
--     否则说明函数在此期间被别人改过 → 直接报错，什么都不做。
--   · 旧串必须恰好出现 1 次，否则报错。
--   · create or replace 保留属主/权限/安全定义者/search_path（定义文本里自带）。
-- 对万卡零影响：视图的万卡分支与原表逐行一致（A1 核对 V8：271962 = 271962），
--   KAPOK 行 merchant_id='KAPOK:PROD'，分组/时间线/CLOSE/SUPERSEDE 都按 merchant+card 隔开。
-- =====================================================================
do $mig$
declare
  v_old_def text;
  v_new_def text;
  v_old_str constant text := 'from raw.raw_onecard_transactions t';
  v_new_str constant text := 'from raw.v_card_mapping_source t';
  v_hits int;
begin
  select pg_get_functiondef(p.oid) into v_old_def
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'map' and p.proname = 'sync_card_account_mapping';

  if v_old_def is null then
    raise exception 'B1 中止：找不到 map.sync_card_account_mapping';
  end if;
  if md5(v_old_def) <> 'd413320b2b6b8eb8ead9d3297e089679' then
    raise exception 'B1 中止：现行定义指纹 % 与导出时不同（函数已被改过），请先让开发者重新核对', md5(v_old_def);
  end if;

  v_hits := (length(v_old_def) - length(replace(v_old_def, v_old_str, ''))) / length(v_old_str);
  if v_hits <> 1 then
    raise exception 'B1 中止：旧串出现 % 次（应为 1 次）', v_hits;
  end if;

  v_new_def := replace(v_old_def, v_old_str, v_new_str);
  execute v_new_def;

  raise notice 'B1 完成：认号函数已改读 raw.v_card_mapping_source，新指纹 %',
    md5((select pg_get_functiondef(p.oid) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
         where n.nspname = 'map' and p.proname = 'sync_card_account_mapping'));
end
$mig$;

-- 执行后核对（只读）—— 期望 reads_new_view=true, reads_raw_onecard=false, acl={postgres=X/postgres}, secdef=true
select position('from raw.v_card_mapping_source t' in pg_get_functiondef(p.oid)) > 0       as reads_new_view,
       position('from raw.raw_onecard_transactions t' in pg_get_functiondef(p.oid)) > 0    as reads_raw_onecard,
       p.proacl::text as acl, p.prosecdef as secdef, pg_get_userbyid(p.proowner) as owner
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'map' and p.proname = 'sync_card_account_mapping';
