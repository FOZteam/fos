-- =====================================================================
-- 2026-12-14 KAPOK K7 回滚 · 撤销万卡休眠开关
-- 执行位置：Supabase SQL Editor（RPS 项目 emeajpxhvbodhbolgete），整份粘贴，点一次 Run
-- 对应：20261214_kapok_K7_wanka_dormancy_up.sql
-- ---------------------------------------------------------------------
-- 做什么
--   1. 核对 7 个函数都是 K7 之后的指纹、K7 加的每段文字恰好出现 1 次；不符就中止，什么都不改。
--   2. 把 7 个函数恢复成 K7 之前的原文（恢复后指纹与 K7 之前一致）。
--   3. 删除 ops.wanka_dormant / ops.wanka_dormant_label / ops.wanka_dormancy_resumed 和开关表 ops.source_dormancy。
--   全部在同一个 DO 块里，要么全成功，要么全不改。
-- 回滚后：万卡断供类监控恢复成 K7 之前的样子（万卡没交易就会报警）。
-- 时间闸同 up：UTC 01:00–01:45、05:00–05:50、每小时 :15–:37 拒绝执行。
-- 只想让万卡监控恢复原判定、不想删东西：不用跑本文件，执行
--   delete from ops.source_dormancy where source = 'wanka';
-- =====================================================================

set statement_timeout = '10min';


do $k7d$
declare
  f_sig text[] := array['health.collect_freshness()', 'ops.watchdog_selfcheck()', 'public.run_data_quality_checks(uuid,timestamptz,timestamptz)', 'public.refresh_alert_job_failure_issues(date)', 'ops.assert_onecard_wide_backfill(uuid)', 'ops.assert_pipeline_heartbeat(uuid)', 'ops.assert_freshness(uuid)'];
  f_md5 text[] := array['c696880ac5f80eb1db5649d9d4056486', '43bfca6b6cefa91d49e1910b0b90bc93', '2c662a05a96baaddebf96930511f64a5', 'e2775a0d17e456d3ec2c51c63ea4bac5', '7c41170c80f411b5070cfc21b7da52d5', '42f28c78b196bc6240ae3adc8e2abfb7', 'c13932f4b7a3c7bde33cd6c964e5def8'];
  f_new text[] := '{}';
  e_sig text[] := array['health.collect_freshness()', 'health.collect_freshness()', 'health.collect_freshness()', 'ops.watchdog_selfcheck()', 'ops.watchdog_selfcheck()', 'public.run_data_quality_checks(uuid,timestamptz,timestamptz)', 'public.run_data_quality_checks(uuid,timestamptz,timestamptz)', 'public.run_data_quality_checks(uuid,timestamptz,timestamptz)', 'public.run_data_quality_checks(uuid,timestamptz,timestamptz)', 'public.refresh_alert_job_failure_issues(date)', 'ops.assert_onecard_wide_backfill(uuid)', 'ops.assert_onecard_wide_backfill(uuid)', 'ops.assert_pipeline_heartbeat(uuid)', 'ops.assert_pipeline_heartbeat(uuid)', 'ops.assert_freshness(uuid)', 'ops.assert_freshness(uuid)'];
  e_old text[] := array[
$o0$interval '9 hours',case when ops.wanka_dormant() then 'INFO' else 'CRIT' end,coalesce(ops.wanka_dormant_label() || '。', '') || '万卡交易采集断供（每小时；此表幂等重写，只判采集活性不判业务新鲜度）'$o0$,
$o1$interval '30 hours',case when ops.wanka_dormant() then 'INFO' else 'WARN' end,coalesce(ops.wanka_dormant_label() || '。', '') || '万卡最近一笔交易的业务时间'$o1$,
$o2$  from c where c.ts is null or now()-c.ts > c.max_lag;
  -- [KAPOK K7] 万卡休眠开关还开着、却又有万卡交易入库 → 提醒 Owner 清开关（相关监控此时已自动恢复原判定）
  return query
  select 'freshness'::text, 'WARN'::text, 'wanka_dormancy:resumed'::text,
         '万卡休眠开关还开着，但万卡又有新交易入库'::text,
         format('ops.source_dormancy 登记万卡自 %s UTC 起休眠；之后最近一笔万卡入库 %s UTC。万卡相关监控已自动恢复原来的判定。'
                || '若万卡已恢复使用：delete from ops.source_dormancy where source = ''wanka''；若只是零星回传：把 dormant_since 改到最近那笔之后。',
                to_char(d.dormant_since at time zone 'UTC', 'YYYY-MM-DD HH24:MI'),
                to_char((select max(t.created_at) from raw.raw_onecard_transactions t where t.merchant_id is distinct from 'KAPOK:PROD') at time zone 'UTC', 'YYYY-MM-DD HH24:MI')),
         null::numeric
  from ops.source_dormancy d
  where d.source = 'wanka' and ops.wanka_dormancy_resumed();
$o2$,
$o3$    'bad',  (not ops.wanka_dormant() and (v_oc_last is null or now() - v_oc_last > v_oc_thr)),  -- [KAPOK K7] 万卡休眠时不判断供$o3$,
$o4$              || ' 小时前），容忍上限 ' || v_oc_thr || coalesce('。' || ops.wanka_dormant_label(), ''));$o4$,
$o5$        case when v_raw_onecard_txn_count = 0 and not ops.wanka_dormant() then 'ERROR' when v_raw_onecard_txn_count = 0 then 'INFO' else 'OK' end,  -- [KAPOK K7] 万卡休眠时 0 笔记 INFO$o5$,
$o6$'count_basis', 'create_time_local::date', 'wanka_dormant', ops.wanka_dormant_label()$o6$,
$o7$             when v_onecard_ingest_gap_minutes > 180 then case when ops.wanka_dormant() then 'INFO' else 'WARNING' end  -- [KAPOK K7] 万卡休眠时记 INFO$o7$,
$o8$'basis', 'now() - max(created_at)', 'wanka_dormant', ops.wanka_dormant_label(),$o8$,
$o9$  -- [KAPOK K7] 万卡休眠（ops.source_dormancy 登记、之后没有新的万卡交易入库）时不开万卡 RAW_SOURCE_GAP
  if not ops.wanka_dormant() and not exists (
    select 1
    from raw.raw_onecard_transactions
$o9$,
$o10$  -- [KAPOK K7] 万卡休眠时本项判 PASS，原判定写进说明
  values (p_run_id, 'P143_onecard_wide_backfill', 'wide_window',
          case when ops.wanka_dormant() then 'PASS' else v_st end,
          case when ops.wanka_dormant() then ops.wanka_dormant_label() || '，本项暂不判定（原判定 ' || v_st || '：' || v_msg || '）' else v_msg end,
          round(v_gap_h,2));$o10$,
$o11$  -- [KAPOK K7] 万卡休眠时本项判 PASS，原判定写进说明
  values (p_run_id, 'P143_onecard_wide_backfill', 'lookback_separation',
          case when ops.wanka_dormant() then 'PASS' else v_st end,
          case when ops.wanka_dormant() then ops.wanka_dormant_label() || '，本项暂不判定（原判定 ' || v_st || '：' || v_msg || '）' else v_msg end,
          round(v_reg_max,2));$o11$,
$o12$      elsif v_status='PASS' and v_wit_age > r.expected_every
            and not (r.pipeline_name = 'onecard_txn_from_funds_ledger' and ops.wanka_dormant()) then  -- [KAPOK K7] 万卡休眠时万卡产出表陈旧不算异常$o12$,
$o13$        v_detail := v_detail || case when r.pipeline_name = 'onecard_txn_from_funds_ledger' then coalesce('。' || ops.wanka_dormant_label(), '') else '' end || format('（产出表 %s 最新 %s 小时前）',$o13$,
$o14$      v_status := case when r.obj = 'raw.onecard_card_profile_history' and ops.wanka_dormant() then 'PASS'  -- [KAPOK K7] 万卡卡资料只随万卡交易更新
                       when r.disposition = 'DEPRECATED'    then 'WARN'$o14$,
$o15$                  || case when r.obj = 'raw.onecard_card_profile_history' and ops.wanka_dormant() then '【' || ops.wanka_dormant_label() || '：万卡卡资料只随万卡交易更新，暂不判停更】' else '' end
                  || case when r.disposition = 'DEPRECATED'$o15$];
  e_new text[] := array[
$n0$interval '9 hours','CRIT','万卡交易采集断供（每小时；此表幂等重写，只判采集活性不判业务新鲜度）'$n0$,
$n1$interval '30 hours','WARN','万卡最近一笔交易的业务时间'$n1$,
$n2$  from c where c.ts is null or now()-c.ts > c.max_lag;
$n2$,
$n3$    'bad',  (v_oc_last is null or now() - v_oc_last > v_oc_thr),$n3$,
$n4$              || ' 小时前），容忍上限 ' || v_oc_thr);$n4$,
$n5$        case when v_raw_onecard_txn_count = 0 then 'ERROR' else 'OK' end,$n5$,
$n6$'count_basis', 'create_time_local::date'$n6$,
$n7$             when v_onecard_ingest_gap_minutes > 180 then 'WARNING'$n7$,
$n8$'basis', 'now() - max(created_at)',$n8$,
$n9$  if not exists (
    select 1
    from raw.raw_onecard_transactions
$n9$,
$n10$  values (p_run_id, 'P143_onecard_wide_backfill', 'wide_window', v_st, v_msg, round(v_gap_h,2));$n10$,
$n11$  values (p_run_id, 'P143_onecard_wide_backfill', 'lookback_separation', v_st, v_msg, round(v_reg_max,2));$n11$,
$n12$      elsif v_status='PASS' and v_wit_age > r.expected_every then$n12$,
$n13$        v_detail := v_detail || format('（产出表 %s 最新 %s 小时前）',$n13$,
$n14$      v_status := case when r.disposition = 'DEPRECATED'    then 'WARN'$n14$,
$n15$                  || case when r.disposition = 'DEPRECATED'$n15$];
  v text; o text; n text; h int; i int; j int;
begin
  -- ⓪ 时间闸（放在主 DO 块里：不管 SQL Editor 怎么分句，时间不对就整块不执行）
  if extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC') between 100 and 145
     or extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC') between 500 and 550 then
    raise exception 'K7 回滚 中止：现在是 UTC %，在自动对账时段，请过了再执行，什么都没改', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
  if extract(minute from now() at time zone 'UTC') between 15 and 37 then
    raise exception 'K7 回滚 中止：现在是 UTC %，看门狗（:17）、断言跑批（:30）、KAPOK 投影可能在跑，请在每小时 :38 ～ 次小时 :14 之间执行，什么都没改', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;

  -- ① 先核对 7 个函数都是 K7 之后的指纹、锚点都在

  for i in 1 .. array_length(f_sig, 1) loop
    v := pg_get_functiondef(f_sig[i]::regprocedure);
    if md5(v) <> f_md5[i] then
      raise exception 'K7 回滚 中止：% 现行指纹 % 与核对时的 % 不同，什么都没改，请让开发者重新核对', f_sig[i], md5(v), f_md5[i];
    end if;
    for j in 1 .. array_length(e_sig, 1) loop
      continue when e_sig[j] <> f_sig[i];
      o := replace(e_old[j], E'\r\n', E'\n');      -- 粘贴时可能带 CRLF，先统一成 LF
      n := replace(e_new[j], E'\r\n', E'\n');
      h := (length(v) - length(replace(v, o, ''))) / length(o);
      if h = 0 and position(E'\n' in o) > 0 and position(E'\r\n' in v) > 0 then   -- 函数体是 CRLF：锚点也换成 CRLF
        o := replace(o, E'\n', E'\r\n');
        n := replace(n, E'\n', E'\r\n');
        h := (length(v) - length(replace(v, o, ''))) / length(o);
      end if;
      if h <> 1 then
        raise exception 'K7 回滚 中止：% 的第 % 个锚点出现 % 次（应为 1），什么都没改', f_sig[i], j, h;
      end if;
      v := replace(v, o, n);
    end loop;
    f_new[i] := v;
  end loop;

  -- ② 7 个函数恢复原样（恢复后不再引用休眠函数）
  for i in 1 .. array_length(f_sig, 1) loop
    execute f_new[i];
  end loop;

  -- ③ 删除休眠函数和开关表
  drop function ops.wanka_dormancy_resumed();
  drop function ops.wanka_dormant_label();
  drop function ops.wanka_dormant();
  drop table ops.source_dormancy;
end
$k7d$;

-- 自检（只读）：1 行，3 个检查列应全部为 true
select
  (select count(*) from (values
    ('health.collect_freshness()', '8f879bf38fc3b9f472241a3c5e669067'),
    ('ops.watchdog_selfcheck()', '50c0a3e24b2d9c31fbee3df8d1d7b89f'),
    ('public.run_data_quality_checks(uuid,timestamptz,timestamptz)', '536c94fc86c57a08868a9b01eef10650'),
    ('public.refresh_alert_job_failure_issues(date)', '2860392fc4b4bf479983615eb068e151'),
    ('ops.assert_onecard_wide_backfill(uuid)', '5320f55f1af0176103f93a71ba2d9218'),
    ('ops.assert_pipeline_heartbeat(uuid)', '3846ceb0bf390abff82a004679aae152'),
    ('ops.assert_freshness(uuid)', '37c8e5d50311a5fd5e59be61ea9b42f8')
   ) v(sig, m) where md5(pg_get_functiondef(v.sig::regprocedure)) = v.m) = 7 as "7个函数恢复K7前指纹",
  to_regclass('ops.source_dormancy') is null                                 as "开关表已删",
  to_regprocedure('ops.wanka_dormant()') is null
  and to_regprocedure('ops.wanka_dormant_label()') is null
  and to_regprocedure('ops.wanka_dormancy_resumed()') is null                as "休眠函数已删";
