-- =====================================================================
-- KAPOK 接入 · 批次 C（C1）· 回滚
-- 执行位置：Supabase 控制台 → SQL Editor，Owner 粘贴执行。只在需要撤回 C1 时用。
-- 会触发 destructive 弹窗（含 drop function），属正常。
-- =====================================================================
begin;

-- 1) 断言：先注销再删函数
delete from ops.assertion_registry where fn = 'ops.assert_kapok_mapping';
drop function ops.assert_kapok_mapping(uuid);

-- 2) health.collect_freshness：去掉 C1 加的两行，并核对指纹回到 C1 之前
do $mig$
declare
  v_def text;
  v_add constant text :=
    E'\n    union all select ''raw.kapok_card_note_history'',''last_seen_at'',(select max(last_seen_at) from raw.kapok_card_note_history), interval ''9 hours'',''CRIT'',''KAPOK 卡快照采集断供（宝塔 rps_kapok_sync 每小时一轮）'''
    || E'\n    union all select ''raw.raw_kapok_card_txn'',''transaction_time'',(select max(transaction_time) from raw.raw_kapok_card_txn), interval ''30 hours'',''WARN'',''KAPOK 最近一笔卡交易的业务时间''';
  v_hits int;
begin
  v_def := pg_get_functiondef('health.collect_freshness()'::regprocedure);
  v_hits := (length(v_def) - length(replace(v_def, v_add, ''))) / length(v_add);
  if v_hits <> 1 then
    raise exception 'C1 回滚中止：KAPOK 两行出现 % 次（应为 1 次）', v_hits;
  end if;
  execute replace(v_def, v_add, '');
  if md5(pg_get_functiondef('health.collect_freshness()'::regprocedure)) <> '83d9d37406a4243f12d9895eacf14c70' then
    raise exception 'C1 回滚中止：恢复后指纹与 C1 之前不一致，已整体撤销';
  end if;
end
$mig$;

commit;
