-- =====================================================================
-- 2026-12-14 KAPOK K7 · 万卡休眠开关（自动恢复）
-- 执行位置：Supabase SQL Editor（RPS 项目 emeajpxhvbodhbolgete），整份粘贴，点一次 Run
-- 回滚文件：20261214_kapok_K7_wanka_dormancy_down.sql
-- ---------------------------------------------------------------------
-- 背景
--   万卡最后一笔业务交易 2026-12-11 23:08 UTC，最后一次入库 2026-12-12 00:00 UTC；
--   主卡平台已改为 KAPOK，万卡留作备用。D1 给 12 处检查加了「排除 KAPOK:PROD」，
--   万卡停了以后，这些「万卡断供」类监控每天都在报警（体检 CRIT/WARN、看门狗、DQ、
--   RAW_SOURCE_GAP、P143、A14、A1 卡资料停更），会把真正的问题淹掉。
--
-- 做什么
--   1. 新建开关表 ops.source_dormancy（只有 postgres 能读写），登记「万卡自 2026-12-12 01:00 UTC 起休眠」。
--   2. 新建 3 个只读函数：
--        ops.wanka_dormant()          万卡是否休眠中
--        ops.wanka_dormant_label()    休眠说明文字（不休眠时为 null）
--        ops.wanka_dormancy_resumed() 开关还在、但万卡又有新交易入库
--   3. 改 7 个函数，只在「万卡休眠中」时降级，其他逻辑一字不动：
--        health.collect_freshness()                 万卡两行 CRIT/WARN → INFO；开关没清但万卡恢复 → 另报 WARN
--        ops.watchdog_selfcheck()                   万卡采集一项判健康，说明里带休眠说明
--        public.run_data_quality_checks(...)        万卡 0 笔 ERROR → INFO；入库间隔 WARNING → INFO
--        public.refresh_alert_job_failure_issues()  不开万卡 RAW_SOURCE_GAP
--        ops.assert_onecard_wide_backfill()  P143  两项判 PASS，原判定写进说明
--        ops.assert_pipeline_heartbeat()     A14   万卡产出表陈旧不再抬 WARN
--        ops.assert_freshness()              A1    raw.onecard_card_profile_history 判 PASS
--
-- 自动恢复
--   「休眠」= 开关表有万卡行，并且 dormant_since 之后没有新的万卡交易入库（KAPOK 投影行不算）。
--   只要万卡再有一笔新交易入库，上面 7 处立即恢复原来的判定，不用改任何东西；
--   体检另报一条 WARN「wanka_dormancy:resumed」提醒清开关。
--   清开关（以后要用时，也在 SQL Editor）：delete from ops.source_dormancy where source = 'wanka';
--
-- 安全设计
--   - 时间闸：UTC 01:00–01:45、05:00–05:50（自动对账），以及每小时 :15–:37（看门狗 :17、断言 :30、
--     KAPOK 投影 :23/:27）拒绝执行。请在每小时 :38 ～ 次小时 :14 之间执行。
--   - 先核对 7 个函数的现行指纹、每个锚点恰好出现 1 次，全部通过才动手；任何一项不符就中止，什么都不改。
--   - 全部改动 + 试跑在同一个 DO 块里，要么全成功，要么全不改。
--   - 试跑 5 个函数（P143、A14、DQ、告警、看门狗），试跑写入的记录全部回滚，不会真发 Slack。
--     （回滚的试跑会让几张日志表的自增 id 跳号，无其他影响。）
--   - 本脚本不用临时表（SQL Editor 不保留会话状态，临时表在下一条语句就没了）。
--
-- 执行后预期
--   - 最后一条 SELECT 输出 1 行，6 个检查列全部为 true。
--   - 下一次看门狗（每小时 :17）会在 Slack 发一条「✅ onecard_txn_ingest 已恢复 — …万卡休眠中…」，属正常。
-- =====================================================================

set statement_timeout = '10min';


do $k7$
declare
  f_sig text[] := array['health.collect_freshness()', 'ops.watchdog_selfcheck()', 'public.run_data_quality_checks(uuid,timestamptz,timestamptz)', 'public.refresh_alert_job_failure_issues(date)', 'ops.assert_onecard_wide_backfill(uuid)', 'ops.assert_pipeline_heartbeat(uuid)', 'ops.assert_freshness(uuid)'];
  f_md5 text[] := array['8f879bf38fc3b9f472241a3c5e669067', '50c0a3e24b2d9c31fbee3df8d1d7b89f', '536c94fc86c57a08868a9b01eef10650', '2860392fc4b4bf479983615eb068e151', '5320f55f1af0176103f93a71ba2d9218', '3846ceb0bf390abff82a004679aae152', '37c8e5d50311a5fd5e59be61ea9b42f8'];
  f_new text[] := '{}';
  e_sig text[] := array['health.collect_freshness()', 'health.collect_freshness()', 'health.collect_freshness()', 'ops.watchdog_selfcheck()', 'ops.watchdog_selfcheck()', 'public.run_data_quality_checks(uuid,timestamptz,timestamptz)', 'public.run_data_quality_checks(uuid,timestamptz,timestamptz)', 'public.run_data_quality_checks(uuid,timestamptz,timestamptz)', 'public.run_data_quality_checks(uuid,timestamptz,timestamptz)', 'public.refresh_alert_job_failure_issues(date)', 'ops.assert_onecard_wide_backfill(uuid)', 'ops.assert_onecard_wide_backfill(uuid)', 'ops.assert_pipeline_heartbeat(uuid)', 'ops.assert_pipeline_heartbeat(uuid)', 'ops.assert_freshness(uuid)', 'ops.assert_freshness(uuid)'];
  e_old text[] := array[
$o0$interval '9 hours','CRIT','万卡交易采集断供（每小时；此表幂等重写，只判采集活性不判业务新鲜度）'$o0$,
$o1$interval '30 hours','WARN','万卡最近一笔交易的业务时间'$o1$,
$o2$  from c where c.ts is null or now()-c.ts > c.max_lag;
$o2$,
$o3$    'bad',  (v_oc_last is null or now() - v_oc_last > v_oc_thr),$o3$,
$o4$              || ' 小时前），容忍上限 ' || v_oc_thr);$o4$,
$o5$        case when v_raw_onecard_txn_count = 0 then 'ERROR' else 'OK' end,$o5$,
$o6$'count_basis', 'create_time_local::date'$o6$,
$o7$             when v_onecard_ingest_gap_minutes > 180 then 'WARNING'$o7$,
$o8$'basis', 'now() - max(created_at)',$o8$,
$o9$  if not exists (
    select 1
    from raw.raw_onecard_transactions
$o9$,
$o10$  values (p_run_id, 'P143_onecard_wide_backfill', 'wide_window', v_st, v_msg, round(v_gap_h,2));$o10$,
$o11$  values (p_run_id, 'P143_onecard_wide_backfill', 'lookback_separation', v_st, v_msg, round(v_reg_max,2));$o11$,
$o12$      elsif v_status='PASS' and v_wit_age > r.expected_every then$o12$,
$o13$        v_detail := v_detail || format('（产出表 %s 最新 %s 小时前）',$o13$,
$o14$      v_status := case when r.disposition = 'DEPRECATED'    then 'WARN'$o14$,
$o15$                  || case when r.disposition = 'DEPRECATED'$o15$];
  e_new text[] := array[
$n0$interval '9 hours',case when ops.wanka_dormant() then 'INFO' else 'CRIT' end,coalesce(ops.wanka_dormant_label() || '。', '') || '万卡交易采集断供（每小时；此表幂等重写，只判采集活性不判业务新鲜度）'$n0$,
$n1$interval '30 hours',case when ops.wanka_dormant() then 'INFO' else 'WARN' end,coalesce(ops.wanka_dormant_label() || '。', '') || '万卡最近一笔交易的业务时间'$n1$,
$n2$  from c where c.ts is null or now()-c.ts > c.max_lag;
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
$n2$,
$n3$    'bad',  (not ops.wanka_dormant() and (v_oc_last is null or now() - v_oc_last > v_oc_thr)),  -- [KAPOK K7] 万卡休眠时不判断供$n3$,
$n4$              || ' 小时前），容忍上限 ' || v_oc_thr || coalesce('。' || ops.wanka_dormant_label(), ''));$n4$,
$n5$        case when v_raw_onecard_txn_count = 0 and not ops.wanka_dormant() then 'ERROR' when v_raw_onecard_txn_count = 0 then 'INFO' else 'OK' end,  -- [KAPOK K7] 万卡休眠时 0 笔记 INFO$n5$,
$n6$'count_basis', 'create_time_local::date', 'wanka_dormant', ops.wanka_dormant_label()$n6$,
$n7$             when v_onecard_ingest_gap_minutes > 180 then case when ops.wanka_dormant() then 'INFO' else 'WARNING' end  -- [KAPOK K7] 万卡休眠时记 INFO$n7$,
$n8$'basis', 'now() - max(created_at)', 'wanka_dormant', ops.wanka_dormant_label(),$n8$,
$n9$  -- [KAPOK K7] 万卡休眠（ops.source_dormancy 登记、之后没有新的万卡交易入库）时不开万卡 RAW_SOURCE_GAP
  if not ops.wanka_dormant() and not exists (
    select 1
    from raw.raw_onecard_transactions
$n9$,
$n10$  -- [KAPOK K7] 万卡休眠时本项判 PASS，原判定写进说明
  values (p_run_id, 'P143_onecard_wide_backfill', 'wide_window',
          case when ops.wanka_dormant() then 'PASS' else v_st end,
          case when ops.wanka_dormant() then ops.wanka_dormant_label() || '，本项暂不判定（原判定 ' || v_st || '：' || v_msg || '）' else v_msg end,
          round(v_gap_h,2));$n10$,
$n11$  -- [KAPOK K7] 万卡休眠时本项判 PASS，原判定写进说明
  values (p_run_id, 'P143_onecard_wide_backfill', 'lookback_separation',
          case when ops.wanka_dormant() then 'PASS' else v_st end,
          case when ops.wanka_dormant() then ops.wanka_dormant_label() || '，本项暂不判定（原判定 ' || v_st || '：' || v_msg || '）' else v_msg end,
          round(v_reg_max,2));$n11$,
$n12$      elsif v_status='PASS' and v_wit_age > r.expected_every
            and not (r.pipeline_name = 'onecard_txn_from_funds_ledger' and ops.wanka_dormant()) then  -- [KAPOK K7] 万卡休眠时万卡产出表陈旧不算异常$n12$,
$n13$        v_detail := v_detail || case when r.pipeline_name = 'onecard_txn_from_funds_ledger' then coalesce('。' || ops.wanka_dormant_label(), '') else '' end || format('（产出表 %s 最新 %s 小时前）',$n13$,
$n14$      v_status := case when r.obj = 'raw.onecard_card_profile_history' and ops.wanka_dormant() then 'PASS'  -- [KAPOK K7] 万卡卡资料只随万卡交易更新
                       when r.disposition = 'DEPRECATED'    then 'WARN'$n14$,
$n15$                  || case when r.obj = 'raw.onecard_card_profile_history' and ops.wanka_dormant() then '【' || ops.wanka_dormant_label() || '：万卡卡资料只随万卡交易更新，暂不判停更】' else '' end
                  || case when r.disposition = 'DEPRECATED'$n15$];
  v text; o text; n text; h int; i int; j int;
  v_rid uuid := gen_random_uuid();
  v_d date := (now() at time zone 'Asia/Shanghai')::date - 1;
  v_n int; v_m int; v_k int; v_msg text; v_bad text := '';
begin
  -- ⓪ 时间闸（放在主 DO 块里：不管 SQL Editor 怎么分句，时间不对就整块不执行）
  if extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC') between 100 and 145
     or extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC') between 500 and 550 then
    raise exception 'K7 中止：现在是 UTC %，在自动对账时段，请过了再执行，什么都没改', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
  if extract(minute from now() at time zone 'UTC') between 15 and 37 then
    raise exception 'K7 中止：现在是 UTC %，看门狗（:17）、断言跑批（:30）、KAPOK 投影可能在跑，请在每小时 :38 ～ 次小时 :14 之间执行，什么都没改', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;

  if to_regclass('ops.source_dormancy') is not null or to_regprocedure('ops.wanka_dormant()') is not null then
    raise exception 'K7 中止：开关表或休眠函数已存在（K7 已执行过？），什么都没改';
  end if;

  -- ① 先把 7 个函数的指纹、锚点全部核对完，再动任何东西

  for i in 1 .. array_length(f_sig, 1) loop
    v := pg_get_functiondef(f_sig[i]::regprocedure);
    if md5(v) <> f_md5[i] then
      raise exception 'K7 中止：% 现行指纹 % 与核对时的 % 不同，什么都没改，请让开发者重新核对', f_sig[i], md5(v), f_md5[i];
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
        raise exception 'K7 中止：% 的第 % 个锚点出现 % 次（应为 1），什么都没改', f_sig[i], j, h;
      end if;
      v := replace(v, o, n);
    end loop;
    f_new[i] := v;
  end loop;

  -- ② 开关表、3 个休眠函数、万卡开关行

  -- 开关表：一行 = 一个数据源休眠中。只有 postgres 能读写（监控函数都是 SECURITY DEFINER）
  create table ops.source_dormancy (
    source        text primary key check (source in ('wanka')),
    dormant_since timestamptz not null,
    reason        text not null,
    set_at        timestamptz not null default now()
  );
  comment on table ops.source_dormancy is
    '2026-12-14 KAPOK K7：数据源休眠开关。万卡行存在、且 dormant_since 之后没有新的万卡交易入库 → 万卡断供类监控降级为 INFO/PASS；'
    '一旦有新的万卡交易入库，监控自动恢复原判定，体检另报 WARN 提醒清开关。清开关：delete from ops.source_dormancy where source = ''wanka''。';
  revoke all on ops.source_dormancy from public, anon, authenticated, service_role, fm_rps_app;

  create function ops.wanka_dormant() returns boolean
    language sql stable security definer set search_path = ''
  as $f$
    select exists (
      select 1 from ops.source_dormancy d
      where d.source = 'wanka'
        and not exists (select 1 from raw.raw_onecard_transactions t
                        where t.created_at > d.dormant_since
                          and t.merchant_id is distinct from 'KAPOK:PROD'))
  $f$;
  comment on function ops.wanka_dormant() is
    '2026-12-14 KAPOK K7：万卡是否处于休眠（ops.source_dormancy 有万卡行，且之后没有新的万卡交易入库）。KAPOK 投影行不算。';

  create function ops.wanka_dormant_label() returns text
    language sql stable security definer set search_path = ''
  as $f$
    select '万卡休眠中（' || to_char(d.dormant_since at time zone 'UTC', 'YYYY-MM-DD HH24:MI')
           || ' UTC 起，ops.source_dormancy 登记；此后没有新的万卡交易入库）'
    from ops.source_dormancy d
    where d.source = 'wanka' and ops.wanka_dormant()
  $f$;

  create function ops.wanka_dormancy_resumed() returns boolean
    language sql stable security definer set search_path = ''
  as $f$
    select exists (select 1 from ops.source_dormancy d where d.source = 'wanka') and not ops.wanka_dormant()
  $f$;

  revoke all on function ops.wanka_dormant(), ops.wanka_dormant_label(), ops.wanka_dormancy_resumed() from public, anon, authenticated;
  grant execute on function ops.wanka_dormant(), ops.wanka_dormant_label(), ops.wanka_dormancy_resumed() to service_role, fm_rps_app;

  insert into ops.source_dormancy (source, dormant_since, reason)
  values ('wanka', timestamptz '2026-12-12 01:00:00+00',
          '万卡 2026-12-11 23:08 UTC 后无新交易（最后一次入库 2026-12-12 00:00 UTC），主卡平台改为 KAPOK，万卡留作备用。Owner 2026-12-14 批准 K7。');

  -- ③ 7 个函数一起替换
  for i in 1 .. array_length(f_sig, 1) loop
    execute f_new[i];
  end loop;

  -- ④ 试跑 5 个改过的函数。每个试跑都在子块里，最后故意 raise 'K7_PROBE_ROLLBACK'，
  --    所以试跑写进去的断言结果、DQ 记录、告警、看门狗状态、Slack 请求全部撤销，只把核对结果留在变量里。
  --    任何一项不符合预期 → 整个脚本中止，什么都不改。
  --    health.collect_freshness() 单跑超过 1 分钟，不在这里试跑，执行后由开发者只读核对。

  -- 4a. P143：两项都应判 PASS，说明以「万卡休眠中」开头
  begin
    perform ops.assert_onecard_wide_backfill(v_rid);
    select count(*), count(*) filter (where status = 'PASS' and detail like '万卡休眠中%')
      into v_n, v_m
      from ops.assertion_result where run_id = v_rid and assertion = 'P143_onecard_wide_backfill';
    v_msg := v_n || '行/' || v_m || '行PASS';
    raise exception 'K7_PROBE_ROLLBACK';
  exception when others then
    if sqlerrm <> 'K7_PROBE_ROLLBACK' then v_msg := '出错 ' || sqlerrm; end if;
  end;
  raise notice 'K7 试跑 P143：%', v_msg;
  if v_msg <> '2行/2行PASS' then v_bad := v_bad || ' [P143 ' || v_msg || ']'; end if;

  -- 4b. A14：万卡流水线那一行不应再出现「上报成功却没出数」，说明里应带「万卡休眠中」
  begin
    perform ops.assert_pipeline_heartbeat(v_rid);
    select count(*),
           count(*) filter (where detail like '%上报成功却没出数%'),
           count(*) filter (where detail like '%万卡休眠中%')
      into v_n, v_m, v_k
      from ops.assertion_result
     where run_id = v_rid and assertion = 'A14_pipeline_heartbeat' and obj = 'onecard_txn_from_funds_ledger';
    v_msg := v_n || '行/陈旧' || v_m || '/带休眠说明' || v_k;
    raise exception 'K7_PROBE_ROLLBACK';
  exception when others then
    if sqlerrm <> 'K7_PROBE_ROLLBACK' then v_msg := '出错 ' || sqlerrm; end if;
  end;
  raise notice 'K7 试跑 A14：%', v_msg;
  if v_msg <> '1行/陈旧0/带休眠说明1' then v_bad := v_bad || ' [A14 ' || v_msg || ']'; end if;

  -- 4c. DQ：万卡 0 笔、入库间隔两项都应记 INFO（原来是 ERROR / WARN）
  begin
    perform public.run_data_quality_checks(v_rid, now() - interval '1 day', now());
    select count(*),
           count(*) filter (where upper(status) = 'INFO')
      into v_n, v_m
      from public.data_quality_monitor_log
     where job_run_id = v_rid and metric_name in ('raw_onecard_txn_count', 'onecard_ingest_gap_minutes');
    v_msg := v_n || '行/' || v_m || '行INFO';
    raise exception 'K7_PROBE_ROLLBACK';
  exception when others then
    if sqlerrm <> 'K7_PROBE_ROLLBACK' then v_msg := '出错 ' || sqlerrm; end if;
  end;
  raise notice 'K7 试跑 DQ：%', v_msg;
  if v_msg <> '2行/2行INFO' then v_bad := v_bad || ' [DQ ' || v_msg || ']'; end if;

  -- 4d. 告警：上海昨天（万卡 0 笔）不应再开万卡 RAW_SOURCE_GAP
  begin
    perform public.refresh_alert_job_failure_issues(v_d);
    select count(*) into v_n
      from public.alert_job_failure_issues
     where check_time = now() and issue_code = 'RAW_SOURCE_GAP' and source_name = 'raw_onecard_transactions';
    v_msg := '新开万卡 RAW_SOURCE_GAP ' || v_n || ' 条';
    raise exception 'K7_PROBE_ROLLBACK';
  exception when others then
    if sqlerrm <> 'K7_PROBE_ROLLBACK' then v_msg := '出错 ' || sqlerrm; end if;
  end;
  raise notice 'K7 试跑 告警（%）：%', v_d, v_msg;
  if v_msg <> '新开万卡 RAW_SOURCE_GAP 0 条' then v_bad := v_bad || ' [告警 ' || v_msg || ']'; end if;

  -- 4e. 看门狗：万卡采集一项应判健康（发 Slack 的请求在子块里一起撤销，不会真发）
  begin
    perform ops.watchdog_selfcheck();
    select count(*) filter (where not is_unhealthy and last_detail like '%万卡休眠中%') into v_n
      from ops.watchdog_state where check_key = 'onecard_txn_ingest';
    v_msg := '万卡采集判健康且带休眠说明 ' || v_n || ' 行';
    raise exception 'K7_PROBE_ROLLBACK';
  exception when others then
    if sqlerrm <> 'K7_PROBE_ROLLBACK' then v_msg := '出错 ' || sqlerrm; end if;
  end;
  raise notice 'K7 试跑 看门狗：%', v_msg;
  if v_msg <> '万卡采集判健康且带休眠说明 1 行' then v_bad := v_bad || ' [看门狗 ' || v_msg || ']'; end if;

  if v_bad <> '' then
    raise exception 'K7 中止：试跑结果不符合预期%，什么都没改，请把这行报错发给开发者', v_bad;
  end if;
end
$k7$;

-- 自检（只读）：1 行，6 个检查列应全部为 true
-- 若上面的 DO 块报错中止，这里会报「function ops.wanka_dormant() does not exist」，属正常，把 DO 块的报错发给开发者即可
select
  ops.wanka_dormant()                                                        as "万卡判为休眠",
  ops.wanka_dormant_label() like '万卡休眠中（2026-12-12 01:00 UTC 起%'          as "休眠说明正确",
  not ops.wanka_dormancy_resumed()                                           as "未误报恢复",
  (select count(*) from (values
    ('health.collect_freshness()', 'c696880ac5f80eb1db5649d9d4056486'),
    ('ops.watchdog_selfcheck()', '43bfca6b6cefa91d49e1910b0b90bc93'),
    ('public.run_data_quality_checks(uuid,timestamptz,timestamptz)', '2c662a05a96baaddebf96930511f64a5'),
    ('public.refresh_alert_job_failure_issues(date)', 'e2775a0d17e456d3ec2c51c63ea4bac5'),
    ('ops.assert_onecard_wide_backfill(uuid)', '7c41170c80f411b5070cfc21b7da52d5'),
    ('ops.assert_pipeline_heartbeat(uuid)', '42f28c78b196bc6240ae3adc8e2abfb7'),
    ('ops.assert_freshness(uuid)', 'c13932f4b7a3c7bde33cd6c964e5def8')
   ) v(sig, m) where md5(pg_get_functiondef(v.sig::regprocedure)) = v.m) = 7 as "7个函数指纹符合预期",
  not has_function_privilege('anon', 'ops.wanka_dormant()', 'execute')
  and not has_function_privilege('authenticated', 'ops.wanka_dormant()', 'execute')
  and not has_function_privilege('anon', 'ops.wanka_dormant_label()', 'execute')
  and not has_function_privilege('anon', 'ops.wanka_dormancy_resumed()', 'execute') as "匿名不能调休眠函数",
  not has_table_privilege('anon', 'ops.source_dormancy', 'select')
  and not has_table_privilege('authenticated', 'ops.source_dormancy', 'select')
  and not has_table_privilege('fm_rps_app', 'ops.source_dormancy', 'select')  as "开关表不外露";
