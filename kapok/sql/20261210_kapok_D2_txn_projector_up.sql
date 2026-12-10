-- =====================================================================
-- KAPOK 接入 · RPS 迁移 批次 D（D2）· KAPOK 卡交易投影器（只安装，不激活）
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 粘贴执行。
-- 前提：D1 已执行（排除 KAPOK 的 13 处改动）。本脚本开头会检查，没执行就中止。
--
-- 做什么：把 raw.raw_kapok_card_txn（KAPOK 卡交易原始表）按万卡口径投影进 raw.raw_onecard_transactions，
--   让现有对账引擎（auth 匹配 → payment allocation → recon）不改一行就能看到 KAPOK 的钱。
--
-- 投影规则（KAPOK 没有清算类型；已核实：APPROVED 授权就是最终扣款）：
--   AUTHORIZATION / APPROVED，金额 > 0            → AUTH(SUCCESS)  txn_no = KAPOK:A:<transaction_id>
--       且没有被冲正，并且（金额 > $1，或 ≤ $1 但 ±2 小时内该卡绑定账户有同额 Meta 扣款；一笔扣款只确认最近的一笔授权）
--                                                → 再加 CLEARING(SUCCESS) txn_no = KAPOK:C:<transaction_id>
--       ≤ $1 且找不到同额 Meta 扣款（绑卡验证）     → 只有 AUTH，不产生 CLEARING（不进 card_payment_net）
--       【2026-12-10 D3 修复】CLEARING 只投 UTC 日期已过去的交易：当天只有 AUTH，UTC 00:23 那轮补上前一天的清算
--       （否则重算过去日期时，对账的「就近让位」看不到今天的账单，会把今天的 KAPOK 清算抢走）
--   AUTHORIZATION / DECLINED，金额 > 0            → AUTH(FAILED)
--   REVERSAL / APPROVED，金额 > 0                 → AUTH_CANCEL(SUCCESS) txn_no = KAPOK:R:<transaction_id>
--       配对：同卡、同金额、同商户、24 小时内最近一笔 APPROVED 授权 → 那笔授权不产生 CLEARING
--   金额 = 0                                      → 跳过
--   LOAD / UNLOAD                                 → 跳过（充值/退款走 fm.v_onecard_recharge_txn 的 KAPOK 分支，不进本表）
--   其它类型 / 状态 / 非 USD 记账 / 负金额         → 跳过并计数（P147 报警）
--   金额 = billing_amount_cents / 100（USD 记账金额；交易币种可能是 MXN 等）
--   create_time_utc = transaction_time；create_time_local = 上海时间（与万卡一致）
--   card_no = KAPOK card_id；mask_card_number / owner_full_name(卡备注) / card_status 取交易时刻有效的卡备注段
--       （交易早于第一段备注时取第一段）
--   raw_json 写 txnSellerName（= 商户描述），不写 txnTime（D 批次决定）
--   id 用独立序列 ops.kapok_txn_projection_id_seq，从 9,000,000,000,000 起（万卡 id 现在约 2,940 万，永不相交）
--
-- 每轮：全量计算期望行 → 与已投影行对比 → 只改动「源交易在 10 天内 / 源行 2 天内有更新 / 已失去源行」的部分
--   （插入新行、更新变了的行、删除不再该有的行）。改动涉及 ≤ 上海今天-7 的日期 → 按 ±2 天写入
--   public.recon_backfill_queue（同 enqueue_recon_backfill_from_billing_drift 的写法，trigger_source=kapok_projector）；
--   D-6~D-1 由每天的 daily-recon-main / d1-rerun / catchup 自动重算。
--
-- 安装内容（全部「先停用」，D3 拍快照后再激活，避免 05:05 / 05:40 的自动重算抢在快照前把 KAPOK 算进去）：
--   1) 序列 ops.kapok_txn_projection_id_seq
--   2) 函数 ops.kapok_txn_projection_run(p_full, p_dry_run)  投影本体，返回 jsonb 统计
--   3) 函数 ops.kapok_txn_projector_cron()                   定时任务入口：调用 2) 并写心跳（成功 SUCCESS / 出错 FAILED）
--   4) 函数 ops.assert_kapok_projection_parity(uuid)          断言 P147（登记但 enabled=false）
--   5) pg_cron 任务 kapok-txn-projector  每小时 :23，备用 :29（claim_hourly_slot 保证一小时只真跑一次）—— 建好后立即停用
--   6) ops.job_registry 登记 5)；ops.pipeline_registry 登记心跳 kapok_txn_projector（enabled=false）
--   函数都是 SECURITY DEFINER、search_path 为空、只有 postgres 能执行。
-- 不含 drop。整个脚本一个事务。
-- =====================================================================
begin;

do $chk$
begin
  if position('KAPOK:PROD' in pg_get_viewdef('raw.v_card_mapping_source'::regclass)) = 0
     or to_regclass('raw.v_onecard_wanka_txn_ingest') is null then
    raise exception 'D2 中止：D1 还没执行（排除 KAPOK 的改动不在），请先执行 D1';
  end if;
  if exists (select 1 from raw.raw_onecard_transactions where id >= 9000000000000 or txn_no like 'KAPOK:%') then
    raise exception 'D2 中止：raw.raw_onecard_transactions 已有 id ≥ 9e12 或 KAPOK: 前缀的行，请让开发者核对';
  end if;
  if exists (select 1 from cron.job where jobname = 'kapok-txn-projector') then
    raise exception 'D2 中止：pg_cron 已有 kapok-txn-projector 任务，请让开发者核对';
  end if;
  if exists (select 1 from ops.assertion_registry where fn = 'ops.assert_kapok_projection_parity')
     or exists (select 1 from ops.pipeline_registry where pipeline_name = 'kapok_txn_projector') then
    raise exception 'D2 中止：P147 或 kapok_txn_projector 已登记过，请让开发者核对';
  end if;
  if exists (select 1 from ops.assertion_result where assertion like 'P147%' and assertion <> 'P147_kapok_projection')
     or exists (select 1 from ops.assertion_registry where note like 'P147%') then
    raise exception 'D2 中止：断言编号 P147 已被别的断言使用，请让开发者换号';
  end if;
end
$chk$;

-- ---------------------------------------------------------------------
-- 1) 序列
-- ---------------------------------------------------------------------
create sequence ops.kapok_txn_projection_id_seq as bigint start with 9000000000000 minvalue 9000000000000 no cycle;
revoke all on sequence ops.kapok_txn_projection_id_seq from public, anon, authenticated, service_role, fm_rps_app;
comment on sequence ops.kapok_txn_projection_id_seq is
  '2026-12-10 KAPOK D2：KAPOK 投影行在 raw.raw_onecard_transactions 里的 id，从 9e12 起，与万卡 identity 序列永不相交。';

-- ---------------------------------------------------------------------
-- 2) 投影本体
-- ---------------------------------------------------------------------
create function ops.kapok_txn_projection_run(p_full boolean default false, p_dry_run boolean default false)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  c_lookback   constant interval := interval '10 days';   -- 源交易时间窗口
  c_upd_window constant interval := interval '2 days';    -- 源行更新窗口（迟到 / 改状态）
  c_min_date   constant date     := date '2026-12-05';    -- KAPOK 最早业务日（回填队列下限）
  v_today_sh   date := (pg_catalog.now() at time zone 'Asia/Shanghai')::date;
  v_cutoff     date;
  v_ins int := 0; v_upd int := 0; v_del int := 0; v_enq int := 0;
  v_unknown int; v_skip_zero int; v_skip_load int; v_unpaired_rev int; v_small_auth_only int;
  v_dates jsonb;
begin
  if not pg_catalog.pg_try_advisory_xact_lock(pg_catalog.hashtext('kapok_txn_projector')) then
    return pg_catalog.jsonb_build_object('status', 'SKIP', 'reason', 'another projector run holds the lock');
  end if;
  v_cutoff := v_today_sh - 7;

  drop table if exists pg_temp.kp_src, pg_temp.kp_rev, pg_temp.kp_small, pg_temp.kp_want, pg_temp.kp_have, pg_temp.kp_diff;

  -- 源：每笔交易 + 交易时刻有效的卡备注段
  create temp table kp_src on commit drop as
  select c.transaction_id, c.card_id, c.transaction_type, c.status, c.status_reason,
         c.transaction_amount_cents, c.transaction_currency, c.billing_amount_cents, c.billing_currency,
         c.transaction_time, c.merchant_description, c.merchant_mcc, c.merchant_country, c.version, c.updated_at,
         (c.transaction_time >= pg_catalog.now() - c_lookback or c.updated_at >= pg_catalog.now() - c_upd_window) as in_scope,
         h.mask_card_number, h.card_note, h.card_status_raw, h.card_create_time_utc
  from raw.raw_kapok_card_txn c
  left join lateral (
    select x.mask_card_number, x.card_note, x.card_status_raw, x.card_create_time_utc
    from raw.kapok_card_note_history x
    where x.card_id = c.card_id
    order by (x.valid_from <= c.transaction_time) desc,
             case when x.valid_from <= c.transaction_time then x.valid_from end desc,
             x.valid_from, x.id
    limit 1) h on true;

  -- 冲正配对：同卡、同金额、同商户、24 小时内最近一笔 APPROVED 授权；一笔授权只配一笔冲正（最早的那笔）
  create temp table kp_rev on commit drop as
  select distinct on (p.auth_id) p.rev_id, p.auth_id
  from (
    select r.transaction_id as rev_id, a.transaction_id as auth_id, r.transaction_time as rt
    from pg_temp.kp_src r
    cross join lateral (
      select a.transaction_id
      from pg_temp.kp_src a
      where a.card_id = r.card_id
        and a.transaction_type = 'AUTHORIZATION' and a.status = 'APPROVED'
        and a.billing_amount_cents = r.billing_amount_cents
        and a.merchant_description is not distinct from r.merchant_description
        and a.transaction_time <= r.transaction_time
        and a.transaction_time >  r.transaction_time - interval '24 hours'
      order by a.transaction_time desc, a.transaction_id
      limit 1) a
    where r.transaction_type = 'REVERSAL' and r.status = 'APPROVED' and r.billing_amount_cents > 0
  ) p
  order by p.auth_id, p.rt, p.rev_id;

  -- ≤ $1 授权的 Meta 佐证：该卡绑定账户 ±2 小时内同额扣款；一笔 Meta 扣款只确认时间最近的一笔授权
  create temp table kp_small on commit drop as
  select distinct on (b.id) b.id as billing_id, a.transaction_id as auth_id
  from pg_temp.kp_src a
  join public.card_account_mapping m on m.card_no = a.card_id
  join raw.raw_meta_billing_events b
    on b.ad_account_id = m.ad_account_id
   and b.event_type = 'ad_account_billing_charge'
   and b.event_time_utc between a.transaction_time - interval '2 hours' and a.transaction_time + interval '2 hours'
   and b.charge_amount = a.billing_amount_cents / 100.0
  where a.transaction_type = 'AUTHORIZATION' and a.status = 'APPROVED'
    and a.billing_currency = 'USD' and a.billing_amount_cents > 0 and a.billing_amount_cents <= 100
  order by b.id, pg_catalog.abs(extract(epoch from b.event_time_utc - a.transaction_time)), a.transaction_id;

  -- 期望行
  create temp table kp_want on commit drop as
  with base as (
    select s.*,
           (s.billing_currency = 'USD' and s.billing_amount_cents > 0
            and ((s.transaction_type = 'AUTHORIZATION' and s.status in ('APPROVED','DECLINED'))
                 or (s.transaction_type = 'REVERSAL' and s.status = 'APPROVED'))) as projectable,
           exists (select 1 from pg_temp.kp_rev r where r.auth_id = s.transaction_id) as reversed,
           exists (select 1 from pg_temp.kp_small x where x.auth_id = s.transaction_id) as small_meta_match
    from pg_temp.kp_src s
  ),
  rws as (
    select b.*, 'A' as k,
           'AUTH' as txn_type, case when b.status = 'APPROVED' then 'SUCCESS' else 'FAILED' end as out_status
    from base b where b.projectable and b.transaction_type = 'AUTHORIZATION'
    union all
    select b.*, 'C', 'CLEARING', 'SUCCESS'
    from base b where b.projectable and b.transaction_type = 'AUTHORIZATION' and b.status = 'APPROVED'
                  and not b.reversed and (b.billing_amount_cents > 100 or b.small_meta_match) and (b.transaction_time at time zone 'UTC')::date < (pg_catalog.now() at time zone 'UTC')::date
    union all
    select b.*, 'R', 'AUTH_CANCEL', 'SUCCESS'
    from base b where b.projectable and b.transaction_type = 'REVERSAL'
  )
  select 'KAPOK:' || r.k || ':' || r.transaction_id                       as txn_no,
         r.transaction_id                                                  as kapok_id,
         r.in_scope,
         r.card_id                                                         as card_no,
         r.mask_card_number,
         pg_catalog.round(r.billing_amount_cents / 100.0, 2)               as txn_amount,
         r.billing_currency                                                as txn_currency,
         r.txn_type,
         r.out_status                                                      as status,
         (r.transaction_time at time zone 'Asia/Shanghai')                 as create_time_local,
         r.transaction_time                                                as create_time_utc,
         pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
           'source', 'KAPOK',
           'kapokTransactionId', r.transaction_id,
           'kapokType', r.transaction_type,
           'kapokStatus', r.status,
           'kapokVersion', r.version,
           'txnNo', 'KAPOK:' || r.k || ':' || r.transaction_id,
           'txnType', r.txn_type,
           'status', r.out_status,
           'txnAmount', pg_catalog.round(r.billing_amount_cents / 100.0, 2),
           'txnCurrency', r.billing_currency,
           'orderAmount', pg_catalog.round(r.transaction_amount_cents / 100.0, 2),
           'orderCurrency', r.transaction_currency,
           'txnSellerName', r.merchant_description,
           'mcc', r.merchant_mcc,
           'country', r.merchant_country,
           'reason', r.status_reason,
           'cardNo', r.card_id,
           'maskCardNumber', r.mask_card_number,
           'createTime', pg_catalog.to_char(r.transaction_time at time zone 'Asia/Shanghai', 'YYYY-MM-DD HH24:MI:SS')
         ))                                                                as raw_json,
         'KAPOK:PROD'::text                                                as merchant_id,
         r.card_note                                                       as owner_full_name,
         r.card_status_raw                                                 as card_status,
         (r.card_create_time_utc at time zone 'Asia/Shanghai')             as card_create_time_local,
         r.card_create_time_utc,
         r.updated_at                                                      as source_watermark_at
  from rws r;

  -- 已投影行（id ≥ 9e12 走主键区间）
  create temp table kp_have on commit drop as
  select t.id, t.txn_no, t.card_no, t.mask_card_number, t.txn_amount, t.txn_currency, t.txn_type, t.status,
         t.create_time_local, t.create_time_utc, t.raw_json, t.merchant_id, t.owner_full_name, t.card_status,
         t.card_create_time_local, t.card_create_time_utc, t.source_watermark_at,
         pg_catalog.substr(t.txn_no, 9) as kapok_id
  from raw.raw_onecard_transactions t
  where t.id >= 9000000000000;

  -- 差异：只处理范围内的（p_full=true 时全部）
  create temp table kp_diff on commit drop as
  select coalesce(w.txn_no, h.txn_no) as txn_no,
         case when h.txn_no is null then 'INS' when w.txn_no is null then 'DEL' else 'UPD' end as op,
         h.id, h.create_time_local as old_local, h.create_time_utc as old_utc,
         w.create_time_local as new_local, w.create_time_utc as new_utc
  from pg_temp.kp_want w
  full join pg_temp.kp_have h on h.txn_no = w.txn_no
  where (w.txn_no is null or h.txn_no is null
         or (w.card_no, w.mask_card_number, w.txn_amount, w.txn_currency, w.txn_type, w.status,
             w.create_time_local, w.create_time_utc, w.raw_json, w.merchant_id, w.owner_full_name, w.card_status,
             w.card_create_time_local, w.card_create_time_utc, w.source_watermark_at)
            is distinct from
            (h.card_no, h.mask_card_number, h.txn_amount, h.txn_currency, h.txn_type, h.status,
             h.create_time_local, h.create_time_utc, h.raw_json, h.merchant_id, h.owner_full_name, h.card_status,
             h.card_create_time_local, h.card_create_time_utc, h.source_watermark_at))
    and (p_full
         or coalesce(w.in_scope, false)
         or (w.txn_no is null and (not exists (select 1 from pg_temp.kp_src s where s.transaction_id = h.kapok_id)
                                   or exists (select 1 from pg_temp.kp_src s where s.transaction_id = h.kapok_id and s.in_scope))));

  select count(*) filter (where op = 'INS'), count(*) filter (where op = 'UPD'), count(*) filter (where op = 'DEL')
    into v_ins, v_upd, v_del
  from pg_temp.kp_diff;

  select count(*) filter (where not (s.transaction_type in ('LOAD','UNLOAD'))
                            and not (s.billing_currency = 'USD' and s.billing_amount_cents >= 0
                                     and ((s.transaction_type = 'AUTHORIZATION' and s.status in ('APPROVED','DECLINED'))
                                          or (s.transaction_type = 'REVERSAL' and s.status = 'APPROVED')))),
         count(*) filter (where s.transaction_type in ('AUTHORIZATION','REVERSAL') and s.billing_amount_cents = 0),
         count(*) filter (where s.transaction_type in ('LOAD','UNLOAD')),
         count(*) filter (where s.transaction_type = 'REVERSAL' and s.status = 'APPROVED' and s.billing_amount_cents > 0
                            and not exists (select 1 from pg_temp.kp_rev r where r.rev_id = s.transaction_id))
    into v_unknown, v_skip_zero, v_skip_load, v_unpaired_rev
  from pg_temp.kp_src s;

  select count(*) into v_small_auth_only
  from pg_temp.kp_want a
  where a.txn_no like 'KAPOK:A:%' and a.status = 'SUCCESS' and a.txn_amount <= 1
    and not exists (select 1 from pg_temp.kp_want c where c.txn_no = 'KAPOK:C:' || a.kapok_id);

  -- 涉及的业务日（新旧、上海日与 UTC 日都算）
  select coalesce(pg_catalog.jsonb_agg(distinct d order by d), '[]'::jsonb) into v_dates
  from (select x.old_local::date as d from pg_temp.kp_diff x union
        select (x.old_utc at time zone 'UTC')::date from pg_temp.kp_diff x union
        select x.new_local::date from pg_temp.kp_diff x union
        select (x.new_utc at time zone 'UTC')::date from pg_temp.kp_diff x) z
  where d is not null;

  if not p_dry_run then
    delete from raw.raw_onecard_transactions t
    using pg_temp.kp_diff x
    where x.op = 'DEL' and t.id = x.id and t.id >= 9000000000000;

    update raw.raw_onecard_transactions t
       set card_no = w.card_no, mask_card_number = w.mask_card_number, txn_amount = w.txn_amount,
           txn_currency = w.txn_currency, txn_type = w.txn_type, status = w.status,
           create_time_local = w.create_time_local, create_time_utc = w.create_time_utc, raw_json = w.raw_json,
           merchant_id = w.merchant_id, owner_full_name = w.owner_full_name, card_status = w.card_status,
           card_create_time_local = w.card_create_time_local, card_create_time_utc = w.card_create_time_utc,
           source_watermark_at = w.source_watermark_at
      from pg_temp.kp_diff x
      join pg_temp.kp_want w on w.txn_no = x.txn_no
     where x.op = 'UPD' and t.id = x.id and t.id >= 9000000000000;

    insert into raw.raw_onecard_transactions
      (id, txn_no, card_no, mask_card_number, request_id, txn_amount, txn_currency, txn_type, status,
       create_time_local, create_time_utc, raw_json, merchant_id, card_nickname, owner_full_name, card_status,
       card_create_time_local, card_create_time_utc, source_watermark_at)
    select pg_catalog.nextval('ops.kapok_txn_projection_id_seq'), w.txn_no, w.card_no, w.mask_card_number, null,
           w.txn_amount, w.txn_currency, w.txn_type, w.status, w.create_time_local, w.create_time_utc, w.raw_json,
           w.merchant_id, null, w.owner_full_name, w.card_status, w.card_create_time_local, w.card_create_time_utc,
           w.source_watermark_at
    from pg_temp.kp_diff x
    join pg_temp.kp_want w on w.txn_no = x.txn_no
    where x.op = 'INS'
    order by w.create_time_utc, w.txn_no;

    -- ≤ 上海今天-7 的日期进回填队列（±2 天，与 allocation 认领窗口一致）
    with touched as (
      select (e.value #>> '{}')::date as d from pg_catalog.jsonb_array_elements(v_dates) e
    ), pick as (
      select distinct g::date as recon_date
      from touched t
      cross join lateral pg_catalog.generate_series(t.d - 2, t.d + 2, interval '1 day') g
      where t.d <= v_cutoff and g::date <= v_cutoff and g::date >= c_min_date
    ), q as (
      insert into public.recon_backfill_queue (recon_date, status, started_at, finished_at, error_msg)
      select p.recon_date, 'PENDING', null, null, null
      from pick p
      where not exists (select 1 from public.recon_backfill_queue q
                        where q.recon_date = p.recon_date and q.status in ('PENDING','RUNNING'))
      on conflict (recon_date) do update
        set status = 'PENDING', started_at = null, finished_at = null, error_msg = null
      returning recon_date
    ), l as (
      insert into public.recon_backfill_enqueue_log (recon_date, trigger_source, note)
      select p.recon_date, 'kapok_projector', 'KAPOK 投影改动涉及该日（±2 天）'
      from pick p
      returning 1
    )
    select count(*) into v_enq from q;
  end if;

  return pg_catalog.jsonb_build_object(
    'status', case when p_dry_run then 'DRY_RUN' else 'OK' end,
    'full', p_full,
    'want_rows', (select count(*) from pg_temp.kp_want),
    'have_rows', (select count(*) from pg_temp.kp_have),
    'inserted', v_ins, 'updated', v_upd, 'deleted', v_del,
    'skipped_zero_amount', v_skip_zero, 'skipped_load_unload', v_skip_load,
    'skipped_unknown', v_unknown, 'unpaired_reversals', v_unpaired_rev,
    'small_auth_without_meta_charge', v_small_auth_only,
    'touched_dates', v_dates, 'backfill_enqueued', v_enq);
end
$function$;

revoke all on function ops.kapok_txn_projection_run(boolean, boolean) from public, anon, authenticated, service_role, fm_rps_app;
comment on function ops.kapok_txn_projection_run(boolean, boolean) is
  '2026-12-10 KAPOK D2：把 raw.raw_kapok_card_txn 投影进 raw.raw_onecard_transactions（merchant_id=KAPOK:PROD，txn_no KAPOK:A|C|R:<id>，id≥9e12）。'
  '规则见 kapok/sql/20261210_kapok_D2_txn_projector_up.sql 头部。p_dry_run=true 只算不写。';

-- ---------------------------------------------------------------------
-- 3) 定时任务入口（写心跳）
-- ---------------------------------------------------------------------
create function ops.kapok_txn_projector_cron()
returns void
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_t0  timestamptz := pg_catalog.clock_timestamp();
  v_res jsonb;
  v_err text;
begin
  begin
    v_res := ops.kapok_txn_projection_run(false, false);
  exception when others then
    v_err := pg_catalog.left(sqlerrm, 300);
  end;

  if v_err is null and v_res->>'status' = 'SKIP' then
    return;   -- 另一轮在跑，不记心跳
  end if;

  perform ops.record_pipeline_heartbeat(
    'kapok_txn_projector',
    case when v_err is null then 'SUCCESS' else 'FAILED' end,
    case when v_err is null then 0 else 1 end,
    case when v_err is null then null
         else pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object('job_name', 'kapok_txn_projection_run', 'error', v_err)) end,
    pg_catalog.ceil(extract(epoch from pg_catalog.clock_timestamp() - v_t0))::int,
    'pg_cron',
    case when v_err is null
         then pg_catalog.format('ins=%s upd=%s del=%s unknown=%s unpaired_rev=%s enq=%s',
                                v_res->>'inserted', v_res->>'updated', v_res->>'deleted',
                                v_res->>'skipped_unknown', v_res->>'unpaired_reversals', v_res->>'backfill_enqueued')
         else v_err end,
    null);
end
$function$;

revoke all on function ops.kapok_txn_projector_cron() from public, anon, authenticated, service_role, fm_rps_app;
comment on function ops.kapok_txn_projector_cron() is
  '2026-12-10 KAPOK D2：pg_cron kapok-txn-projector 的入口。调用 ops.kapok_txn_projection_run 并写心跳 kapok_txn_projector（出错记 FAILED，不抛错）。';

-- ---------------------------------------------------------------------
-- 4) 断言 P147：投影一致性
-- ---------------------------------------------------------------------
create function ops.assert_kapok_projection_parity(p_run_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_n int; v_s text;
begin
  -- ① 结构：id 区间 / 前缀 / merchant 三者必须一致
  select count(*), pg_catalog.left(pg_catalog.string_agg(t.txn_no || '(id=' || t.id || ')', '，'), 300)
    into v_n, v_s
  from raw.raw_onecard_transactions t
  where (t.id >= 9000000000000) is distinct from (t.merchant_id is not distinct from 'KAPOK:PROD')
     or (t.id >= 9000000000000) is distinct from (t.txn_no like 'KAPOK:%')
     or (t.id >= 9000000000000 and t.txn_no !~ '^KAPOK:[ACR]:.+');
  insert into ops.assertion_result (run_id, assertion, obj, status, detail, metric)
  values (p_run_id, 'P147_kapok_projection', 'structure',
          case when v_n = 0 then 'PASS' else 'FAIL' end,
          case when v_n = 0 then 'KAPOK 投影行 id≥9e12、txn_no 前缀 KAPOK:A|C|R:、merchant_id=KAPOK:PROD 三者一致；万卡行没有混进来。'
               else pg_catalog.format('%s 行的 id 区间 / txn_no 前缀 / merchant_id 不一致 —— 万卡行和 KAPOK 投影行混了，排除条件和投影器都会算错。样本：%s', v_n, v_s) end,
          v_n);

  -- ② 源类型：KAPOK 出现了投影规则不认识的类型（尤其真正的清算类型）
  select count(*), pg_catalog.left(pg_catalog.string_agg(distinct c.transaction_type || '/' || c.status, '，'), 300)
    into v_n, v_s
  from raw.raw_kapok_card_txn c
  where c.transaction_time > pg_catalog.now() - interval '30 days'
    and c.transaction_type not in ('AUTHORIZATION','REVERSAL','LOAD','UNLOAD');
  insert into ops.assertion_result (run_id, assertion, obj, status, detail, metric)
  values (p_run_id, 'P147_kapok_projection', 'unknown_txn_type',
          case when v_n = 0 then 'PASS' else 'FAIL' end,
          case when v_n = 0 then '近 30 天 KAPOK 卡交易只有 AUTHORIZATION / REVERSAL / LOAD / UNLOAD 四类。'
               else pg_catalog.format('近 30 天 KAPOK 出现 %s 笔新类型交易（%s）—— 投影器会跳过它们。若是清算/退款类，'
                                      '「APPROVED 授权即最终扣款」的前提可能变了，必须让开发者改投影规则。', v_n, v_s) end,
          v_n);

  -- ③ 源状态 / 币种 / 负金额 / 版本异常（投影器会跳过或忽略）
  select count(*), pg_catalog.left(pg_catalog.string_agg(distinct c.transaction_type || '/' || c.status || '/' || coalesce(c.billing_currency, '?')
                                                       || case when c.version <> 0 then '/v' || c.version else '' end, '，'), 300)
    into v_n, v_s
  from raw.raw_kapok_card_txn c
  where c.transaction_time > pg_catalog.now() - interval '30 days'
    and c.transaction_type in ('AUTHORIZATION','REVERSAL')
    and (c.billing_currency is distinct from 'USD' or c.billing_amount_cents < 0 or c.version <> 0
         or (c.transaction_type = 'AUTHORIZATION' and c.status not in ('APPROVED','DECLINED'))
         or (c.transaction_type = 'REVERSAL' and c.status <> 'APPROVED'));
  insert into ops.assertion_result (run_id, assertion, obj, status, detail, metric)
  values (p_run_id, 'P147_kapok_projection', 'unexpected_status',
          case when v_n = 0 then 'PASS' else 'WARN' end,
          case when v_n = 0 then '近 30 天 KAPOK 授权/冲正的状态、记账币种、金额符号、版本号都在预期内。'
               else pg_catalog.format('近 30 天 %s 笔 KAPOK 授权/冲正的状态或币种不在预期内（%s），投影器已跳过/忽略版本号。请让开发者确认含义。', v_n, v_s) end,
          v_n);

  -- ④ 对数：源行超过 2 小时仍没投影 / 投影行金额与源不符 / 投影行没有源
  with s as (
    select c.transaction_id, c.transaction_type, c.status, c.billing_amount_cents
    from raw.raw_kapok_card_txn c
    where c.transaction_time > pg_catalog.now() - interval '30 days'
      and c.first_seen_at < pg_catalog.now() - interval '2 hours'
      and c.billing_currency = 'USD' and c.billing_amount_cents > 0
      and ((c.transaction_type = 'AUTHORIZATION' and c.status in ('APPROVED','DECLINED'))
           or (c.transaction_type = 'REVERSAL' and c.status = 'APPROVED'))
  ), need as (
    select 'KAPOK:' || case when s.transaction_type = 'REVERSAL' then 'R' else 'A' end || ':' || s.transaction_id as txn_no,
           s.billing_amount_cents
    from s
  ), p as (
    select t.txn_no, t.txn_amount, pg_catalog.substr(t.txn_no, 9) as kapok_id
    from raw.raw_onecard_transactions t
    where t.id >= 9000000000000
  ), bad as (
    select 'missing ' || n.txn_no as what from need n where not exists (select 1 from p where p.txn_no = n.txn_no)
    union all
    select 'amount ' || p.txn_no from p join raw.raw_kapok_card_txn c on c.transaction_id = p.kapok_id
     where p.txn_amount is distinct from c.billing_amount_cents / 100.0
    union all
    select 'orphan ' || p.txn_no from p where not exists (select 1 from raw.raw_kapok_card_txn c where c.transaction_id = p.kapok_id)
    union all
    select 'clearing_without_approved_auth ' || p.txn_no from p
     where p.txn_no like 'KAPOK:C:%'
       and not exists (select 1 from raw.raw_kapok_card_txn c where c.transaction_id = p.kapok_id
                         and c.transaction_type = 'AUTHORIZATION' and c.status = 'APPROVED')
  )
  select count(*), pg_catalog.left(pg_catalog.string_agg(b.what, '，'), 300) into v_n, v_s from bad b;
  insert into ops.assertion_result (run_id, assertion, obj, status, detail, metric)
  values (p_run_id, 'P147_kapok_projection', 'parity',
          case when v_n = 0 then 'PASS' else 'FAIL' end,
          case when v_n = 0 then 'KAPOK 授权/冲正（近 30 天、入库超 2 小时）都已投影，金额一致，没有无源投影行。'
               else pg_catalog.format('%s 处 KAPOK 投影与源不一致（缺行 / 金额不符 / 无源 / 清算没有对应的已批准授权）。'
                                      '看心跳 kapok_txn_projector 是否 FAILED，或手动跑 select ops.kapok_txn_projection_run(true, true) 看差异。样本：%s', v_n, v_s) end,
          v_n);

  -- ⑤ 冲正配不上授权（不会少算扣款，但说明出现了部分冲正 / 跨商户冲正等新形态）
  select count(*), pg_catalog.left(pg_catalog.string_agg(r.transaction_id || '($' || (r.billing_amount_cents / 100.0) || ')', '，'), 300)
    into v_n, v_s
  from raw.raw_kapok_card_txn r
  where r.transaction_time > pg_catalog.now() - interval '30 days'
    and r.transaction_type = 'REVERSAL' and r.status = 'APPROVED' and r.billing_amount_cents > 0
    and not exists (select 1 from raw.raw_kapok_card_txn a
                    where a.card_id = r.card_id and a.transaction_type = 'AUTHORIZATION' and a.status = 'APPROVED'
                      and a.billing_amount_cents = r.billing_amount_cents
                      and a.merchant_description is not distinct from r.merchant_description
                      and a.transaction_time <= r.transaction_time
                      and a.transaction_time >  r.transaction_time - interval '24 hours');
  insert into ops.assertion_result (run_id, assertion, obj, status, detail, metric)
  values (p_run_id, 'P147_kapok_projection', 'unpaired_reversal',
          case when v_n = 0 then 'PASS' else 'WARN' end,
          case when v_n = 0 then '近 30 天 KAPOK 冲正都配上了 24 小时内同卡同额同商户的授权。'
               else pg_catalog.format('%s 笔 KAPOK 冲正找不到同卡同额同商户的授权（可能是部分冲正或跨天冲正），'
                                      '对应授权仍按扣款记 CLEARING，card_payment_net 可能多算。请让开发者看规则。样本：%s', v_n, v_s) end,
          v_n);
end
$function$;

revoke all on function ops.assert_kapok_projection_parity(uuid) from public, anon, authenticated, service_role, fm_rps_app;

insert into ops.assertion_registry (fn, sort_order, enabled, note, added_by)
select 'ops.assert_kapok_projection_parity', max(sort_order) + 1, false,
       'P147 KAPOK 交易投影一致性：结构(id/前缀/merchant)FAIL / 新交易类型 FAIL / 状态币种版本异常 WARN / 对数(缺行·金额·无源·清算无授权) FAIL / 冲正配不上 WARN。'
       '2026-12-10 KAPOK D2 安装（停用），D3 激活。',
       'claude:kapok_d2_20261210'
from ops.assertion_registry;

-- ---------------------------------------------------------------------
-- 5) pg_cron 任务（建好立即停用）
-- ---------------------------------------------------------------------
select cron.schedule('kapok-txn-projector', '23,29 * * * *', $cmd$
set statement_timeout = '5min';
do $b$ begin
  -- 【2026-12-10 KAPOK D2】:23 主跑，:29 备用（pg_cron 单轮询，:23 没起来时补一次）；claim 保证一小时只真跑一次。
  -- 避开 :20/:25/:26/:28 的 MV 刷新与 billing-feed-gap-refresh，避开 :30 起的 ops-assertions。
  if not ops.claim_hourly_slot('kapok-txn-projector') then return; end if;
  perform ops.kapok_txn_projector_cron();
end $b$;
$cmd$);

select cron.alter_job(job_id := (select jobid from cron.job where jobname = 'kapok-txn-projector'), active := false);

-- ---------------------------------------------------------------------
-- 6) 登记
-- ---------------------------------------------------------------------
insert into ops.job_registry (system, job_name, native_expr, native_tz, runs, reads, writes, enabled, note)
values ('pg_cron', 'kapok-txn-projector', '23,29 * * * *', 'UTC',
        'select ops.kapok_txn_projector_cron()  -- claim_hourly_slot(''kapok-txn-projector'') 闸',
        array['raw.raw_kapok_card_txn','raw.kapok_card_note_history','public.card_account_mapping','raw.raw_meta_billing_events'],
        array['raw.raw_onecard_transactions','public.recon_backfill_queue','public.recon_backfill_enqueue_log','ops.pipeline_heartbeat'],
        false,
        '2026-12-10 KAPOK D2：KAPOK 卡交易投影进万卡交易表。D2 安装时停用，D3 拍快照、首次投影、重算对账后激活。')
on conflict (system, job_name) do update
  set native_expr = excluded.native_expr, native_tz = excluded.native_tz, runs = excluded.runs,
      reads = excluded.reads, writes = excluded.writes, enabled = excluded.enabled, note = excluded.note;

insert into ops.pipeline_registry (pipeline_name, expected_every, owner, enabled, note, witness_table, witness_col, witness_note)
values ('kapok_txn_projector', interval '3 hours', 'Owner', false,
        'pg_cron kapok-txn-projector（每小时 :23，备用 :29）→ ops.kapok_txn_projector_cron()：把 KAPOK 卡交易投影进 raw.raw_onecard_transactions。'
        || '出错记 FAILED 心跳（不抛错）。3 小时 = 1 小时周期 + 2 轮容差。不设证人：没有新交易时本来就不写行。'
        || '2026-12-10 KAPOK D2 安装（停用），D3 激活。',
        null, null, null);

commit;

-- 执行后核对（只读，很快）—— 期望 10 行 ok 全是 true
select obj, ok from (values
  ('1 sequence starts at 9e12',      (select start_value = 9000000000000 from pg_sequences where schemaname='ops' and sequencename='kapok_txn_projection_id_seq')),
  ('2 projector fn',                 to_regprocedure('ops.kapok_txn_projection_run(boolean,boolean)') is not null),
  ('3 cron entry fn',                to_regprocedure('ops.kapok_txn_projector_cron()') is not null),
  ('4 P147 fn',                      to_regprocedure('ops.assert_kapok_projection_parity(uuid)') is not null),
  ('5 fns postgres-only',            not exists (select 1 from pg_proc p, aclexplode(p.proacl) a
                                                 where p.oid in ('ops.kapok_txn_projection_run(boolean,boolean)'::regprocedure,
                                                                 'ops.kapok_txn_projector_cron()'::regprocedure,
                                                                 'ops.assert_kapok_projection_parity(uuid)'::regprocedure)
                                                   and a.grantee <> 'postgres'::regrole)),
  ('6 cron job inactive',            (select not active from cron.job where jobname='kapok-txn-projector')),
  ('7 P147 registered, disabled',    (select not enabled from ops.assertion_registry where fn='ops.assert_kapok_projection_parity')),
  ('8 heartbeat registered, disabled', (select not enabled from ops.pipeline_registry where pipeline_name='kapok_txn_projector')),
  ('9 job_registry row',             exists (select 1 from ops.job_registry where system='pg_cron' and job_name='kapok-txn-projector')),
  ('10 still no KAPOK rows',         not exists (select 1 from raw.raw_onecard_transactions where id >= 9000000000000))
) v(obj, ok);
