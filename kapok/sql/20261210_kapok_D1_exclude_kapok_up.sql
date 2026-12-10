-- =====================================================================
-- KAPOK 接入 · RPS 迁移 批次 D（D1）· 让「只该看万卡」的对象先排除 KAPOK 行
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 粘贴执行。
--
-- 背景：批次 D2 会把 KAPOK 卡交易投影进 raw.raw_onecard_transactions（merchant_id='KAPOK:PROD'，
--   txn_no 前缀 'KAPOK:'），让对账引擎看得到 KAPOK 的钱。但下面这些对象的本意是「只看万卡」，
--   KAPOK 行一进来就会：掩盖万卡断供 / 误判数据就绪 / 弄乱认号与卡目录 / 算错卡余额。
--   D1 先给它们加上排除条件。现在表里还没有任何 KAPOK 行，所以 D1 执行后所有结果与现在完全相同。
--
-- 改动清单（13 处，全部只加「merchant_id is distinct from 'KAPOK:PROD'」或等价条件）：
--   函数（读现行定义 → 核对指纹 → 锚点必须恰好出现预期次数 → 替换 → 重建；属主/权限/SECURITY DEFINER 不变）
--     1  health.collect_freshness                    万卡采集断供（CRIT）/ 万卡最近业务时间（WARN）两行
--     2  ops.watchdog_selfcheck                      ④ 万卡交易入库
--     3  public.run_data_quality_checks              万卡当日条数、万卡入库间隔/最新事件时间
--     4  public.check_daily_recon_inputs_ready       对账输入就绪：万卡当日条数
--     5  public.refresh_alert_job_failure_issues     RAW_SOURCE_GAP（万卡缺天）
--     6  ops.assert_onecard_wide_backfill (P143)     万卡宽窗回补反推（两处）
--     7  ops.assert_clearing_time_drift (P105)       KAPOK 行没有万卡 txnTime，会永久 WARN
--     8  public.etl_refresh_fact_onecard_financial_daily(date,date)
--                                                    只改「卡余额净额」：KAPOK 充值不在本表，余额口径扣掉 KAPOK；
--                                                    主对账口径 card_payment_net 照常包含 KAPOK
--     9  public.refresh_onecard_card_profile_history 不让 KAPOK 交易行生成「万卡卡资料」（会盖住卡目录里 KAPOK 的真实状态）
--   视图（CREATE OR REPLACE VIEW，列不变；属主/权限/注释不变）
--    10  raw.v_card_mapping_source                   认号来源的万卡分支排除 KAPOK（KAPOK 认号只走卡备注历史）
--    11  ops.v_card_charge_floor (P97)               卡扣款下限只看万卡卡（KAPOK 卡在本表无充值行）
--   监控
--    12  新视图 raw.v_onecard_wanka_txn_ingest       只含万卡行的入库时间（给心跳证人用）
--    13  ops.pipeline_registry                       onecard_txn_from_funds_ledger 的证人改指 12
--
-- 整个脚本一个事务：任何一处指纹/锚点不符 → 全部撤销、什么都不改。
-- 不含 drop（helper 是会话临时函数 pg_temp，执行完自动消失）。
-- =====================================================================
begin;

create function pg_temp.kd1_fn(p_sig text, p_md5 text, p_old text[], p_new text[], p_hits int[])
returns text language plpgsql as $f$
declare v text; i int; h int;
begin
  v := pg_get_functiondef(p_sig::regprocedure);
  if md5(v) <> p_md5 then
    raise exception 'D1 中止：% 现行指纹 % 与核对时的 % 不同（已被改过），请让开发者重新核对', p_sig, md5(v), p_md5;
  end if;
  for i in 1 .. array_length(p_old, 1) loop
    h := (length(v) - length(replace(v, p_old[i], ''))) / length(p_old[i]);
    if h <> p_hits[i] then
      raise exception 'D1 中止：% 第 % 个锚点出现 % 次（应为 %）', p_sig, i, h, p_hits[i];
    end if;
    v := replace(v, p_old[i], p_new[i]);
  end loop;
  execute v;
  return md5(pg_get_functiondef(p_sig::regprocedure));
end $f$;

create function pg_temp.kd1_view(p_view text, p_md5 text, p_old text, p_new text)
returns text language plpgsql as $f$
declare v text; h int;
begin
  v := pg_get_viewdef(p_view::regclass);
  if md5(v) <> p_md5 then
    raise exception 'D1 中止：视图 % 现行指纹 % 与核对时的 % 不同，请让开发者重新核对', p_view, md5(v), p_md5;
  end if;
  h := (length(v) - length(replace(v, p_old, ''))) / length(p_old);
  if h <> 1 then
    raise exception 'D1 中止：视图 % 锚点出现 % 次（应为 1）', p_view, h;
  end if;
  execute format('create or replace view %s as %s', p_view, replace(v, p_old, p_new));
  return md5(pg_get_viewdef(p_view::regclass));
end $f$;

-- 1) health.collect_freshness
select pg_temp.kd1_fn('health.collect_freshness()', 'b165c72f053760da73e36fc271a86ed6',
  array[$o$(select max(created_at) from raw.raw_onecard_transactions)$o$,
        $o$(select max(create_time_utc) from raw.raw_onecard_transactions)$o$],
  array[$n$(select max(created_at) from raw.raw_onecard_transactions where merchant_id is distinct from 'KAPOK:PROD')$n$,
        $n$(select max(create_time_utc) from raw.raw_onecard_transactions where merchant_id is distinct from 'KAPOK:PROD')$n$],
  array[1, 1]);

-- 2) ops.watchdog_selfcheck
select pg_temp.kd1_fn('ops.watchdog_selfcheck()', 'c417fa73d33abbc4936683ec65ce42a6',
  array[$o$select max(created_at) into v_oc_last from public.raw_onecard_transactions;$o$],
  array[$n$select max(created_at) into v_oc_last from public.raw_onecard_transactions where merchant_id is distinct from 'KAPOK:PROD';$n$],
  array[1]);

-- 3) public.run_data_quality_checks
select pg_temp.kd1_fn('public.run_data_quality_checks(uuid,timestamptz,timestamptz)', '0c8cbaf49a48eeb6d77f64f53c5742b9',
  array[$o$where create_time_local::date = v_recon_date;$o$,
        $o$from raw.raw_onecard_transactions;$o$],
  array[$n$where create_time_local::date = v_recon_date and merchant_id is distinct from 'KAPOK:PROD';$n$,
        $n$from raw.raw_onecard_transactions where merchant_id is distinct from 'KAPOK:PROD';$n$],
  array[1, 1]);

-- 4) public.check_daily_recon_inputs_ready
select pg_temp.kd1_fn('public.check_daily_recon_inputs_ready(date)', 'fd27a5731d24c366f6a9838dc159b159',
  array[$o$and create_time_local <  (p_recon_date + 1)::timestamp;$o$],
  array[$n$and create_time_local <  (p_recon_date + 1)::timestamp and merchant_id is distinct from 'KAPOK:PROD';$n$],
  array[1]);

-- 5) public.refresh_alert_job_failure_issues
select pg_temp.kd1_fn('public.refresh_alert_job_failure_issues(date)', 'f98480d66bc7690b878d92e1a68c456e',
  array[$o$where create_time_local::date = p_recon_date$o$],
  array[$n$where create_time_local::date = p_recon_date and merchant_id is distinct from 'KAPOK:PROD'$n$],
  array[1]);

-- 6) ops.assert_onecard_wide_backfill (P143)：两处相同条件，一起替换
select pg_temp.kd1_fn('ops.assert_onecard_wide_backfill(uuid)', 'ddff1f8f620c4938358c1004940288d8',
  array[$o$where t.created_at > now() - interval '7 days'$o$],
  array[$n$where t.created_at > now() - interval '7 days' and t.merchant_id is distinct from 'KAPOK:PROD'$n$],
  array[2]);

-- 7) ops.assert_clearing_time_drift (P105)
select pg_temp.kd1_fn('ops.assert_clearing_time_drift(uuid)', '89908af11ac405105c2f818416f359d7',
  array[$o$where t.status = 'SUCCESS' and t.txn_type in ('CLEARING','AUTH')$o$],
  array[$n$where t.status = 'SUCCESS' and t.txn_type in ('CLEARING','AUTH') and t.merchant_id is distinct from 'KAPOK:PROD'$n$],
  array[1]);

-- 8) public.etl_refresh_fact_onecard_financial_daily(date,date)：只改余额口径
select pg_temp.kd1_fn('public.etl_refresh_fact_onecard_financial_daily(date,date)', '7a2483b56dbce15e96b19dce8518a7af',
  array[$o$t.card_no, t.mask_card_number, t.txn_no, t.create_time_utc$o$,
        $o$max(create_time_utc) as source_max_event_time_utc$o$,
        $o$- coalesce(return_amount,0) - coalesce(card_cancel_amount,0),$o$],
  array[$n$t.card_no, t.mask_card_number, t.txn_no, t.create_time_utc,
            (t.merchant_id is not distinct from 'KAPOK:PROD') as is_kapok$n$,
        $n$max(create_time_utc) as source_max_event_time_utc,
            -- [KAPOK D1] KAPOK 充值不在本表，余额口径把 KAPOK 的授权/清算/退款/撤销抵掉
            sum(case when status='SUCCESS' and is_kapok and txn_type in ('AUTH','CLEARING') then txn_amount
                     when status='SUCCESS' and is_kapok and txn_type in ('REFUND','AUTH_CANCEL') then -txn_amount
                     else 0 end) as kapok_balance_out$n$,
        $n$- coalesce(return_amount,0) - coalesce(card_cancel_amount,0)
        + coalesce(kapok_balance_out,0),$n$],
  array[1, 1, 1]);

-- 9) public.refresh_onecard_card_profile_history
select pg_temp.kd1_fn('public.refresh_onecard_card_profile_history()', 'ea7ae198a57d8e999c660f02740047d3',
  array[$o$where card_no is not null$o$],
  array[$n$where card_no is not null and merchant_id is distinct from 'KAPOK:PROD'$n$],
  array[1]);

-- 10) raw.v_card_mapping_source：万卡分支排除 KAPOK
select pg_temp.kd1_view('raw.v_card_mapping_source', '3f43352e0e6d26f15ae640a8c2f287f0',
  $o$FROM raw.raw_onecard_transactions t$o$,
  $n$FROM raw.raw_onecard_transactions t
  WHERE t.merchant_id IS DISTINCT FROM 'KAPOK:PROD'$n$);

-- 11) ops.v_card_charge_floor (P97)
select pg_temp.kd1_view('ops.v_card_charge_floor', 'b37df611e8cba290f3b4352b175cf717',
  $o$FROM v_onecard_txn_attributed v$o$,
  $n$FROM v_onecard_txn_attributed v
          WHERE v.merchant_id IS DISTINCT FROM 'KAPOK:PROD'$n$);

-- 12) 只含万卡行的入库时间视图（给心跳证人用；只留 postgres，撤掉 raw 模式默认授予 service_role / fm_rps_app 的权限）
create view raw.v_onecard_wanka_txn_ingest as
select t.created_at, t.create_time_utc
from raw.raw_onecard_transactions t
where t.merchant_id is distinct from 'KAPOK:PROD';
revoke all on raw.v_onecard_wanka_txn_ingest from public, anon, authenticated, service_role, fm_rps_app;
comment on view raw.v_onecard_wanka_txn_ingest is
  '2026-12-10 KAPOK D1：raw.raw_onecard_transactions 里只属于万卡的行（排除 KAPOK 投影行）。给 ops.pipeline_registry 证人用，避免 KAPOK 每小时写入掩盖万卡断供。';

-- 13) 万卡交易投影流水线的证人改指新视图
do $w$
begin
  if (select witness_table::text from ops.pipeline_registry where pipeline_name = 'onecard_txn_from_funds_ledger')
     is distinct from 'raw.raw_onecard_transactions' then
    raise exception 'D1 中止：onecard_txn_from_funds_ledger 的证人已不是 raw.raw_onecard_transactions，请让开发者重新核对';
  end if;
  update ops.pipeline_registry
     set witness_table = 'raw.v_onecard_wanka_txn_ingest'::regclass,
         witness_note  = coalesce(witness_note, '') || ' ｜2026-12-10 KAPOK D1：改指 raw.v_onecard_wanka_txn_ingest（只含万卡行），KAPOK 投影行不能冒充万卡入库。'
   where pipeline_name = 'onecard_txn_from_funds_ledger';
end
$w$;

commit;

-- 执行后核对（只读、很快）—— 期望 14 行 ok 全是 true
select obj, ok from (values
  ('1 collect_freshness',       pg_get_functiondef('health.collect_freshness()'::regprocedure) like '%raw_onecard_transactions where merchant_id is distinct from ''KAPOK:PROD'')%'),
  ('2 watchdog_selfcheck',      pg_get_functiondef('ops.watchdog_selfcheck()'::regprocedure) like '%KAPOK:PROD%'),
  ('3 run_data_quality_checks', pg_get_functiondef('public.run_data_quality_checks(uuid,timestamptz,timestamptz)'::regprocedure) like '%KAPOK:PROD%'),
  ('4 check_daily_recon_inputs_ready', pg_get_functiondef('public.check_daily_recon_inputs_ready(date)'::regprocedure) like '%KAPOK:PROD%'),
  ('5 refresh_alert_job_failure_issues', pg_get_functiondef('public.refresh_alert_job_failure_issues(date)'::regprocedure) like '%KAPOK:PROD%'),
  ('6 P143',                    pg_get_functiondef('ops.assert_onecard_wide_backfill(uuid)'::regprocedure) like '%KAPOK:PROD%'),
  ('7 P105',                    pg_get_functiondef('ops.assert_clearing_time_drift(uuid)'::regprocedure) like '%KAPOK:PROD%'),
  ('8 etl card_balance_net',    pg_get_functiondef('public.etl_refresh_fact_onecard_financial_daily(date,date)'::regprocedure) like '%kapok_balance_out%'),
  ('9 card_profile_history',    pg_get_functiondef('public.refresh_onecard_card_profile_history()'::regprocedure) like '%KAPOK:PROD%'),
  ('10 v_card_mapping_source',  pg_get_viewdef('raw.v_card_mapping_source'::regclass) like '%KAPOK:PROD%'),
  ('11 v_card_charge_floor',    pg_get_viewdef('ops.v_card_charge_floor'::regclass) like '%KAPOK:PROD%'),
  ('12 wanka ingest view',      to_regclass('raw.v_onecard_wanka_txn_ingest') is not null),
  ('13 witness switched',       (select witness_table::text from ops.pipeline_registry where pipeline_name='onecard_txn_from_funds_ledger') = 'raw.v_onecard_wanka_txn_ingest'),
  ('14 still no KAPOK rows',    not exists (select 1 from raw.raw_onecard_transactions where txn_no like 'KAPOK:%'))
) v(obj, ok);
