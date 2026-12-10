-- =====================================================================
-- KAPOK 接入 · 批次 D1 回滚：把 D1 改过的 11 个对象还原成 D1 之前的原样，删除万卡证人视图，证人改回原表
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 粘贴执行。
-- 前提：批次 D2（KAPOK 交易投影）必须先回滚 / 表里没有 KAPOK 行。否则回滚后 KAPOK 行会被当作万卡数据。
--       本脚本开头会检查，有 KAPOK 行就中止。
-- 校验方式：函数 —— 把 D1 加的文字原样换回去，换回后的全文指纹必须等于 D1 之前的指纹才执行；
--           视图 —— 直接用 D1 之前的原定义重建，重建后指纹必须等于 D1 之前的指纹。
-- 整个脚本一个事务，任何一处不符 → 全部撤销。
-- =====================================================================
begin;

do $g$
begin
  if exists (select 1 from raw.raw_onecard_transactions where txn_no like 'KAPOK:%' or merchant_id = 'KAPOK:PROD') then
    raise exception 'D1 回滚中止：raw.raw_onecard_transactions 里还有 KAPOK 行，请先回滚 D2';
  end if;
end
$g$;

create function pg_temp.kd1r_fn(p_sig text, p_orig_md5 text, p_new text[], p_old text[], p_hits int[])
returns void language plpgsql as $f$
declare v text; i int; h int;
begin
  v := pg_get_functiondef(p_sig::regprocedure);
  for i in reverse array_length(p_new, 1) .. 1 loop
    h := (length(v) - length(replace(v, p_new[i], ''))) / length(p_new[i]);
    if h <> p_hits[i] then
      raise exception 'D1 回滚中止：% 第 % 处 D1 文字出现 % 次（应为 %），请让开发者核对', p_sig, i, h, p_hits[i];
    end if;
    v := replace(v, p_new[i], p_old[i]);
  end loop;
  if md5(v) <> p_orig_md5 then
    raise exception 'D1 回滚中止：% 换回后指纹 % ≠ D1 之前的 %（D1 之后又被改过），请让开发者核对', p_sig, md5(v), p_orig_md5;
  end if;
  execute v;
  if md5(pg_get_functiondef(p_sig::regprocedure)) <> p_orig_md5 then
    raise exception 'D1 回滚中止：% 重建后指纹不符', p_sig;
  end if;
end $f$;

-- 1) health.collect_freshness
select pg_temp.kd1r_fn('health.collect_freshness()', 'b165c72f053760da73e36fc271a86ed6',
  array[$n$(select max(created_at) from raw.raw_onecard_transactions where merchant_id is distinct from 'KAPOK:PROD')$n$,
        $n$(select max(create_time_utc) from raw.raw_onecard_transactions where merchant_id is distinct from 'KAPOK:PROD')$n$],
  array[$o$(select max(created_at) from raw.raw_onecard_transactions)$o$,
        $o$(select max(create_time_utc) from raw.raw_onecard_transactions)$o$],
  array[1, 1]);

-- 2) ops.watchdog_selfcheck
select pg_temp.kd1r_fn('ops.watchdog_selfcheck()', 'c417fa73d33abbc4936683ec65ce42a6',
  array[$n$select max(created_at) into v_oc_last from public.raw_onecard_transactions where merchant_id is distinct from 'KAPOK:PROD';$n$],
  array[$o$select max(created_at) into v_oc_last from public.raw_onecard_transactions;$o$],
  array[1]);

-- 3) public.run_data_quality_checks
select pg_temp.kd1r_fn('public.run_data_quality_checks(uuid,timestamptz,timestamptz)', '0c8cbaf49a48eeb6d77f64f53c5742b9',
  array[$n$where create_time_local::date = v_recon_date and merchant_id is distinct from 'KAPOK:PROD';$n$,
        $n$from raw.raw_onecard_transactions where merchant_id is distinct from 'KAPOK:PROD';$n$],
  array[$o$where create_time_local::date = v_recon_date;$o$,
        $o$from raw.raw_onecard_transactions;$o$],
  array[1, 1]);

-- 4) public.check_daily_recon_inputs_ready
select pg_temp.kd1r_fn('public.check_daily_recon_inputs_ready(date)', 'fd27a5731d24c366f6a9838dc159b159',
  array[$n$and create_time_local <  (p_recon_date + 1)::timestamp and merchant_id is distinct from 'KAPOK:PROD';$n$],
  array[$o$and create_time_local <  (p_recon_date + 1)::timestamp;$o$],
  array[1]);

-- 5) public.refresh_alert_job_failure_issues
select pg_temp.kd1r_fn('public.refresh_alert_job_failure_issues(date)', 'f98480d66bc7690b878d92e1a68c456e',
  array[$n$where create_time_local::date = p_recon_date and merchant_id is distinct from 'KAPOK:PROD'$n$],
  array[$o$where create_time_local::date = p_recon_date$o$],
  array[1]);

-- 6) ops.assert_onecard_wide_backfill (P143)
select pg_temp.kd1r_fn('ops.assert_onecard_wide_backfill(uuid)', 'ddff1f8f620c4938358c1004940288d8',
  array[$n$where t.created_at > now() - interval '7 days' and t.merchant_id is distinct from 'KAPOK:PROD'$n$],
  array[$o$where t.created_at > now() - interval '7 days'$o$],
  array[2]);

-- 7) ops.assert_clearing_time_drift (P105)
select pg_temp.kd1r_fn('ops.assert_clearing_time_drift(uuid)', '89908af11ac405105c2f818416f359d7',
  array[$n$where t.status = 'SUCCESS' and t.txn_type in ('CLEARING','AUTH') and t.merchant_id is distinct from 'KAPOK:PROD'$n$],
  array[$o$where t.status = 'SUCCESS' and t.txn_type in ('CLEARING','AUTH')$o$],
  array[1]);

-- 8) public.etl_refresh_fact_onecard_financial_daily(date,date)
select pg_temp.kd1r_fn('public.etl_refresh_fact_onecard_financial_daily(date,date)', '7a2483b56dbce15e96b19dce8518a7af',
  array[$n$t.card_no, t.mask_card_number, t.txn_no, t.create_time_utc,
            (t.merchant_id is not distinct from 'KAPOK:PROD') as is_kapok$n$,
        $n$max(create_time_utc) as source_max_event_time_utc,
            -- [KAPOK D1] KAPOK 充值不在本表，余额口径把 KAPOK 的授权/清算/退款/撤销抵掉
            sum(case when status='SUCCESS' and is_kapok and txn_type in ('AUTH','CLEARING') then txn_amount
                     when status='SUCCESS' and is_kapok and txn_type in ('REFUND','AUTH_CANCEL') then -txn_amount
                     else 0 end) as kapok_balance_out$n$,
        $n$- coalesce(return_amount,0) - coalesce(card_cancel_amount,0)
        + coalesce(kapok_balance_out,0),$n$],
  array[$o$t.card_no, t.mask_card_number, t.txn_no, t.create_time_utc$o$,
        $o$max(create_time_utc) as source_max_event_time_utc$o$,
        $o$- coalesce(return_amount,0) - coalesce(card_cancel_amount,0),$o$],
  array[1, 1, 1]);

-- 9) public.refresh_onecard_card_profile_history
select pg_temp.kd1r_fn('public.refresh_onecard_card_profile_history()', 'ea7ae198a57d8e999c660f02740047d3',
  array[$n$where card_no is not null and merchant_id is distinct from 'KAPOK:PROD'$n$],
  array[$o$where card_no is not null$o$],
  array[1]);

-- 10) raw.v_card_mapping_source：用 D1 之前的原定义重建
create or replace view raw.v_card_mapping_source as
 SELECT t.id,
    t.merchant_id,
    t.card_no,
    t.mask_card_number,
    t.owner_full_name,
    t.created_at,
    t.card_create_time_local,
    t.create_time_local,
    t.create_time_utc
   FROM raw.raw_onecard_transactions t
UNION ALL
 SELECT (- s.id) AS id,
    raw.kapok_merchant_id() AS merchant_id,
    s.card_id AS card_no,
    s.mask_card_number,
    s.card_note AS owner_full_name,
    s.seg_start AS created_at,
    NULL::timestamp without time zone AS card_create_time_local,
    (s.seg_start AT TIME ZONE 'Asia/Shanghai'::text) AS create_time_local,
    s.seg_start AS create_time_utc
   FROM ( SELECT h.id,
            h.card_id,
            h.mask_card_number,
            h.card_note,
                CASE
                    WHEN (h.rn = 1) THEN LEAST(h.valid_from, COALESCE(h.card_create_time_utc, h.valid_from))
                    ELSE h.valid_from
                END AS seg_start
           FROM ( SELECT x.id,
                    x.card_id,
                    x.mask_card_number,
                    x.card_note,
                    x.card_status_raw,
                    x.card_create_time_utc,
                    x.profile_hash,
                    x.valid_from,
                    x.valid_to,
                    x.is_current,
                    x.first_seen_at,
                    x.last_seen_at,
                    x.observed_source,
                    x.source_host,
                    x.created_at,
                    x.updated_at,
                    row_number() OVER (PARTITION BY x.card_id ORDER BY x.valid_from, x.id) AS rn,
                    lag(x.card_note) OVER (PARTITION BY x.card_id ORDER BY x.valid_from, x.id) AS prev_note
                   FROM raw.kapok_card_note_history x) h
          WHERE ((h.rn = 1) OR (h.card_note IS DISTINCT FROM h.prev_note))) s;

-- 11) ops.v_card_charge_floor：用 D1 之前的原定义重建（原定义里 v_onecard_txn_attributed / fact_meta_spend_daily 不带模式名，按 SQL Editor 默认 search_path 解析到 public，与原视图一致）
create or replace view ops.v_card_charge_floor as
 WITH auth_rows AS (
         SELECT v.card_no,
            v.txn_type,
            v.status,
            v.txn_amount,
            v.txn_true_time_local,
            replace(v.attributed_ad_account_id, 'act_'::text, ''::text) AS ads_id,
            v.attributed_ad_account_id AS raw_acct
           FROM v_onecard_txn_attributed v
        ), first_real AS (
         SELECT a_1.card_no,
            min(a_1.txn_true_time_local) FILTER (WHERE ((a_1.txn_type = 'AUTH'::text) AND (a_1.status = 'SUCCESS'::text) AND (a_1.txn_amount > 1.00))) AS t_first_real
           FROM auth_rows a_1
          GROUP BY a_1.card_no
        ), per_card AS (
         SELECT a_1.card_no,
            max(a_1.ads_id) FILTER (WHERE (a_1.raw_acct IS NOT NULL)) AS ads_id,
            count(DISTINCT a_1.raw_acct) AS n_acct,
            (COALESCE(sum(a_1.txn_amount) FILTER (WHERE ((a_1.txn_type = 'CREATE_CARD'::text) AND (a_1.status = 'SUCCESS'::text))), (0)::numeric) + COALESCE(sum(a_1.txn_amount) FILTER (WHERE ((a_1.txn_type = 'RECHARGE'::text) AND (a_1.status = 'SUCCESS'::text))), (0)::numeric)) AS loaded,
            COALESCE(sum(a_1.txn_amount) FILTER (WHERE ((a_1.txn_type = 'AUTH'::text) AND (a_1.status = 'SUCCESS'::text))), (0)::numeric) AS auth_gross,
            COALESCE(sum(a_1.txn_amount) FILTER (WHERE ((a_1.txn_type = 'AUTH_CANCEL'::text) AND (a_1.status = 'SUCCESS'::text))), (0)::numeric) AS auth_cancel,
            COALESCE(sum(a_1.txn_amount) FILTER (WHERE ((a_1.txn_type = 'AUTH'::text) AND (a_1.status = 'SUCCESS'::text) AND (a_1.txn_amount = 1.00) AND ((fr.t_first_real IS NULL) OR (a_1.txn_true_time_local <= fr.t_first_real)))), (0)::numeric) AS bind_auth,
            sum(a_1.txn_amount) FILTER (WHERE ((a_1.txn_type = 'RETURN'::text) AND (a_1.status = 'SUCCESS'::text))) AS returned,
            (max(a_1.txn_true_time_local) FILTER (WHERE ((a_1.txn_type = 'AUTH'::text) AND (a_1.status = 'SUCCESS'::text) AND (a_1.txn_amount > 1.00))))::date AS last_auth_date
           FROM (auth_rows a_1
             JOIN first_real fr ON ((fr.card_no = a_1.card_no)))
          GROUP BY a_1.card_no
        ), tagged AS (
         SELECT c.card_no,
            c.ads_id,
            c.n_acct,
            c.loaded,
            c.auth_gross,
            c.auth_cancel,
            c.bind_auth,
            c.returned,
            c.last_auth_date,
            GREATEST((c.bind_auth - c.auth_cancel), (0)::numeric) AS bind_uncancelled,
            round(((c.loaded - c.auth_gross) - COALESCE(c.returned, (0)::numeric)), 2) AS card_fee,
            ((c.returned IS NOT NULL) AND (c.n_acct = 1) AND (round(((c.loaded - c.auth_gross) - COALESCE(c.returned, (0)::numeric)), 2) = ANY (ARRAY[4.00, 5.00]))) AS self_proving
           FROM per_card c
          WHERE (c.ads_id IS NOT NULL)
        ), per_acct AS (
         SELECT t.ads_id,
            count(*) AS n_cards,
            bool_and(t.self_proving) AS all_self_proving,
            string_agg(t.card_no, ','::text ORDER BY t.card_no) AS card_nos,
            sum(((t.auth_gross - t.auth_cancel) - t.bind_uncancelled)) AS card_net_auth,
            sum(t.bind_uncancelled) AS bind_auth,
            max(t.last_auth_date) AS last_auth_date
           FROM tagged t
          GROUP BY t.ads_id
        ), sp AS (
         SELECT replace(f.ad_account_id, 'act_'::text, ''::text) AS ads_id,
            sum(f.spend) AS fact_spend,
            max(f.spend_date) AS last_fact_date
           FROM fact_meta_spend_daily f
          GROUP BY (replace(f.ad_account_id, 'act_'::text, ''::text))
        )
 SELECT a.ads_id,
    a.card_nos AS card_no,
    a.n_cards,
    i.slot_name,
    i.customer_name,
    i.party_id,
    round(a.card_net_auth, 2) AS card_net_auth,
    round(a.bind_auth, 2) AS bind_auth_excluded,
    round(COALESCE(s.fact_spend, (0)::numeric), 2) AS fact_spend,
    round((a.card_net_auth - COALESCE(s.fact_spend, (0)::numeric)), 2) AS gap,
    s.last_fact_date,
    a.last_auth_date
   FROM ((per_acct a
     LEFT JOIN sp s ON ((s.ads_id = a.ads_id)))
     LEFT JOIN LATERAL ( SELECT m.slot_name,
            m.customer_name,
            m.party_id
           FROM dtl.mv_ads_slot_interval m
          WHERE (m.ads_id = a.ads_id)
          ORDER BY m.eff_start DESC
         LIMIT 1) i ON (true))
  WHERE (a.all_self_proving AND ((a.card_net_auth - COALESCE(s.fact_spend, (0)::numeric)) >= 1.00));

do $v$
begin
  if md5(pg_get_viewdef('raw.v_card_mapping_source'::regclass)) <> '3f43352e0e6d26f15ae640a8c2f287f0' then
    raise exception 'D1 回滚中止：raw.v_card_mapping_source 重建后指纹不符';
  end if;
  if md5(pg_get_viewdef('ops.v_card_charge_floor'::regclass)) <> 'b37df611e8cba290f3b4352b175cf717' then
    raise exception 'D1 回滚中止：ops.v_card_charge_floor 重建后指纹不符';
  end if;
end
$v$;

-- 13) 证人改回原表（先改证人，再删视图）
update ops.pipeline_registry
   set witness_table = 'raw.raw_onecard_transactions'::regclass,
       witness_note  = nullif(replace(witness_note, ' ｜2026-12-10 KAPOK D1：改指 raw.v_onecard_wanka_txn_ingest（只含万卡行），KAPOK 投影行不能冒充万卡入库。', ''), '')
 where pipeline_name = 'onecard_txn_from_funds_ledger';

-- 12) 删除万卡证人视图
drop view if exists raw.v_onecard_wanka_txn_ingest;

commit;

-- 回滚后核对（只读）—— 期望 3 行 ok 全是 true
select obj, ok from (values
  ('no KAPOK:PROD left in functions',
     not exists (select 1 from pg_proc p where p.oid in (
       'health.collect_freshness()'::regprocedure, 'ops.watchdog_selfcheck()'::regprocedure,
       'public.run_data_quality_checks(uuid,timestamptz,timestamptz)'::regprocedure,
       'public.check_daily_recon_inputs_ready(date)'::regprocedure,
       'public.refresh_alert_job_failure_issues(date)'::regprocedure,
       'ops.assert_onecard_wide_backfill(uuid)'::regprocedure, 'ops.assert_clearing_time_drift(uuid)'::regprocedure,
       'public.etl_refresh_fact_onecard_financial_daily(date,date)'::regprocedure,
       'public.refresh_onecard_card_profile_history()'::regprocedure)
       and p.prosrc like '%KAPOK:PROD%')),
  ('wanka view dropped', to_regclass('raw.v_onecard_wanka_txn_ingest') is null),
  ('witness restored', (select witness_table::text from ops.pipeline_registry where pipeline_name='onecard_txn_from_funds_ledger') = 'raw.raw_onecard_transactions')
) v(obj, ok);
