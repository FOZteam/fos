-- =====================================================================
-- KAPOK 接入 · RPS 迁移 批次 A（A1）· 正向脚本
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），
--           由 Owner 整份粘贴执行。整份在一个事务里，任何一步失败全部回滚。
-- 性质：纯新增 + 两处“只追加 KAPOK 分支”的替换。
--       新表为空时，所有现有视图/函数输出与执行前完全一致（见 A1_verify.sql）。
-- 不动：map.sync_card_account_mapping（认号函数，批次 B 再改）、
--       pg_cron、pipeline_registry、health.*（批次 C 再加）。
-- 商户键：固定 'KAPOK:PROD'，只由 raw.kapok_merchant_id() 给出，采集器不写。
-- 防沙箱：三张表都有 source_host 列，库级 CHECK 只允许 api.kapokmumian.com。
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 0) 常量与状态归一
-- ---------------------------------------------------------------------
create or replace function raw.kapok_merchant_id()
returns text
language sql
immutable
set search_path = ''
as $$ select 'KAPOK:PROD'::text $$;

comment on function raw.kapok_merchant_id() is
  'KAPOK 商户键唯一来源（KAPOK 接口不返回 merchantId，Owner 决定固定为 KAPOK:PROD）';

-- KAPOK 卡状态 → 万卡词表（ACTIVE / SUSPENDED / CANCELED / INIT / EXPIRED / FAILED）
create or replace function raw.kapok_norm_card_status(p_status text)
returns text
language sql
immutable
set search_path = ''
as $$
  select case upper(coalesce(p_status, ''))
           when 'ACTIVE'   then 'ACTIVE'
           when 'FROZEN'   then 'SUSPENDED'
           when 'BLOCKED'  then 'SUSPENDED'
           when 'CLOSED'   then 'CANCELED'
           when 'PENDING'  then 'INIT'
           when 'UNACTIVE' then 'INIT'
           when 'EXPIRED'  then 'EXPIRED'
           when 'FAILED'   then 'FAILED'
           when ''         then null
           else 'UNKNOWN:' || upper(p_status)
         end
$$;

comment on function raw.kapok_norm_card_status(text) is
  'KAPOK cardStatus.code 归一为万卡词表；未知值输出 UNKNOWN:<原值>，不会被当成 ACTIVE';

-- ---------------------------------------------------------------------
-- 1) 卡备注历史（SCD2，仿 raw.onecard_card_profile_history）
--    注意：不存余额、不存 verificationCode、不存原始 JSON。
-- ---------------------------------------------------------------------
create table raw.kapok_card_note_history (
  id                    bigint generated always as identity primary key,
  card_id               text        not null,
  mask_card_number      text,
  card_note             text,
  card_status_raw       text,
  card_create_time_utc  timestamptz,
  profile_hash          text        not null,
  valid_from            timestamptz not null,
  valid_to              timestamptz,
  is_current            boolean     not null default true,
  first_seen_at         timestamptz not null,
  last_seen_at          timestamptz not null,
  observed_source       text        not null default 'CARD_LIST_API',
  source_host           text        not null,
  created_at            timestamptz not null default now(),
  updated_at            timestamptz not null default now(),
  constraint kapok_note_card_id_chk   check (card_id ~ '^[0-9]{6,32}$'),
  constraint kapok_note_mask_chk      check (mask_card_number is null
                                            or mask_card_number ~ '^[0-9]{6}\*{6}[0-9]{4}$'),
  constraint kapok_note_host_chk      check (source_host = 'api.kapokmumian.com'),
  constraint kapok_note_current_chk   check ((is_current and valid_to is null)
                                            or (not is_current and valid_to is not null)),
  constraint kapok_note_window_chk    check (valid_to is null or valid_to >= valid_from)
);

create unique index kapok_note_one_current_uidx
  on raw.kapok_card_note_history (card_id) where is_current;
create index kapok_note_card_from_idx
  on raw.kapok_card_note_history (card_id, valid_from);

comment on table raw.kapok_card_note_history is
  'KAPOK 卡备注/状态版本史。只追加、不清理（认号函数靠它回溯备注段）。写入只走 public.upsert_kapok_card_note_history';

-- ---------------------------------------------------------------------
-- 2) 卡交易（/issuing/v1/card/transaction/list）
-- ---------------------------------------------------------------------
create table raw.raw_kapok_card_txn (
  transaction_id        text        primary key,
  card_id               text        not null,
  transaction_type      text        not null,
  status                text,
  status_reason         text,
  transaction_amount_cents bigint,
  transaction_currency  text,
  billing_amount_cents  bigint,
  billing_currency      text,
  transaction_time      timestamptz not null,
  merchant_description  text,
  merchant_mcc          text,
  merchant_country      text,
  version               bigint      not null default 0,
  raw_json              jsonb       not null,
  source_host           text        not null,
  first_seen_at         timestamptz not null default now(),
  updated_at            timestamptz not null default now(),
  constraint kapok_ctxn_card_id_chk check (card_id ~ '^[0-9]{6,32}$'),
  constraint kapok_ctxn_host_chk    check (source_host = 'api.kapokmumian.com'),
  constraint kapok_ctxn_nosecret_chk check (raw_json::text !~* 'verificationcode')
);

create index kapok_ctxn_card_time_idx on raw.raw_kapok_card_txn (card_id, transaction_time);
create index kapok_ctxn_time_idx      on raw.raw_kapok_card_txn (transaction_time);

comment on table raw.raw_kapok_card_txn is
  'KAPOK 卡交易（LOAD/UNLOAD/AUTHORIZATION/REVERSAL/REFUND，状态 APPROVED/DECLINED）。按 version 只进不退';

-- ---------------------------------------------------------------------
-- 3) 账户流水（/issuing/v1/account/transaction/list）
-- ---------------------------------------------------------------------
create table raw.raw_kapok_account_txn (
  transaction_id        text        primary key,
  card_id               text,
  transaction_type      text        not null,
  status_code           text,
  status_reason         text,
  amount_cents          bigint,
  currency              text,
  transaction_time      timestamptz not null,
  version               bigint      not null default 0,
  raw_json              jsonb       not null,
  source_host           text        not null,
  first_seen_at         timestamptz not null default now(),
  updated_at            timestamptz not null default now(),
  constraint kapok_atxn_card_id_chk check (card_id is null or card_id ~ '^[0-9]{6,32}$'),
  constraint kapok_atxn_host_chk    check (source_host = 'api.kapokmumian.com'),
  constraint kapok_atxn_nosecret_chk check (raw_json::text !~* 'verificationcode')
);

create index kapok_atxn_type_time_idx on raw.raw_kapok_account_txn (transaction_type, transaction_time);
create index kapok_atxn_card_time_idx on raw.raw_kapok_account_txn (card_id, transaction_time)
  where card_id is not null;

comment on table raw.raw_kapok_account_txn is
  'KAPOK 账户流水（含 LOAD/UNLOAD/各类手续费）。LOAD 行并入 fm.v_onecard_recharge_txn。按 version 只进不退';

-- ---------------------------------------------------------------------
-- 4) RLS / 授权（与 raw.raw_onecard_transactions 现状一致）
-- ---------------------------------------------------------------------
alter table raw.kapok_card_note_history enable row level security;
alter table raw.raw_kapok_card_txn      enable row level security;
alter table raw.raw_kapok_account_txn   enable row level security;

create policy p_fm_rps_app_select on raw.kapok_card_note_history for select to fm_rps_app using (true);
create policy p_fm_rps_app_select on raw.raw_kapok_card_txn      for select to fm_rps_app using (true);
create policy p_fm_rps_app_select on raw.raw_kapok_account_txn   for select to fm_rps_app using (true);

create policy deny_all_kapok_card_note_history on raw.kapok_card_note_history
  for all to anon, authenticated using (false) with check (false);
create policy deny_all_raw_kapok_card_txn on raw.raw_kapok_card_txn
  for all to anon, authenticated using (false) with check (false);
create policy deny_all_raw_kapok_account_txn on raw.raw_kapok_account_txn
  for all to anon, authenticated using (false) with check (false);

revoke all on raw.kapok_card_note_history, raw.raw_kapok_card_txn, raw.raw_kapok_account_txn
  from public, anon, authenticated;
grant all    on raw.kapok_card_note_history, raw.raw_kapok_card_txn, raw.raw_kapok_account_txn to service_role;
grant select on raw.kapok_card_note_history, raw.raw_kapok_card_txn, raw.raw_kapok_account_txn to fm_rps_app, fm_service;

-- ---------------------------------------------------------------------
-- 5) 写入 RPC（采集器只调这三个；只授权 service_role）
-- ---------------------------------------------------------------------

-- 5.1 卡备注快照：每次 card/list 每张卡调一次
--     返回 UNCHANGED / NEW / CHANGED / STALE（观测时间早于当前段起点，忽略）/ SKIPPED
create or replace function public.upsert_kapok_card_note_history(
  p_card_id             text,
  p_bin                 text,
  p_last4               text,
  p_card_note           text,
  p_card_status_raw     text,
  p_card_issue_time_utc timestamptz,
  p_source_host         text,
  p_observed_at         timestamptz default now(),
  p_observed_source     text        default 'CARD_LIST_API'
)
returns text
language plpgsql
set search_path = ''
as $$
declare
  v_card   text := nullif(trim(p_card_id), '');
  v_note   text := nullif(trim(p_card_note), '');
  v_status text := nullif(upper(trim(p_card_status_raw)), '');
  v_mask   text;
  v_hash   text;
  v_cur    raw.kapok_card_note_history%rowtype;
begin
  if v_card is null then
    return 'SKIPPED';
  end if;

  if p_bin ~ '^[0-9]{6,}$' and p_last4 ~ '^[0-9]{4}$' then
    v_mask := left(p_bin, 6) || '******' || p_last4;
  end if;

  -- 只追踪 备注/卡号掩码/状态 的变化（与万卡 upsert 同思路，开卡时间不进 hash）
  v_hash := md5(v_card || '|' || coalesce(v_mask, '') || '|' ||
                coalesce(v_note, '') || '|' || coalesce(v_status, ''));

  -- 同一张卡串行，避免并发时两个 current
  perform pg_advisory_xact_lock(hashtextextended('kapok_note:' || v_card, 0));

  select * into v_cur
  from raw.kapok_card_note_history h
  where h.card_id = v_card and h.is_current;

  if found then
    if p_observed_at < v_cur.valid_from then
      return 'STALE';
    end if;

    if v_cur.profile_hash = v_hash then
      update raw.kapok_card_note_history h
         set last_seen_at         = greatest(h.last_seen_at, p_observed_at),
             card_create_time_utc = coalesce(h.card_create_time_utc, p_card_issue_time_utc),
             observed_source      = p_observed_source,
             updated_at           = now()
       where h.id = v_cur.id;
      return 'UNCHANGED';
    end if;

    update raw.kapok_card_note_history h
       set valid_to     = p_observed_at,
           is_current   = false,
           last_seen_at = greatest(h.last_seen_at, p_observed_at),
           updated_at   = now()
     where h.id = v_cur.id;
  end if;

  insert into raw.kapok_card_note_history (
    card_id, mask_card_number, card_note, card_status_raw, card_create_time_utc,
    profile_hash, valid_from, valid_to, is_current,
    first_seen_at, last_seen_at, observed_source, source_host
  ) values (
    v_card, v_mask, v_note, v_status, p_card_issue_time_utc,
    v_hash, p_observed_at, null, true,
    p_observed_at, p_observed_at, p_observed_source, p_source_host
  );

  return case when v_cur.id is null then 'NEW' else 'CHANGED' end;
end;
$$;

-- 5.2 卡交易批量写入：p_rows = 接口 data[] 原样数组
--     兼容文档示例里的拼写 transationAmount
create or replace function public.upsert_kapok_card_txn(p_rows jsonb, p_source_host text)
returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  v_n_in  int := 0;
  v_n_up  int := 0;
begin
  if jsonb_typeof(p_rows) is distinct from 'array' then
    raise exception 'p_rows must be a json array';
  end if;
  v_n_in := jsonb_array_length(p_rows);

  with src as (
    select
      nullif(trim(r->>'transactionId'), '')                         as transaction_id,
      nullif(trim(r->>'cardId'), '')                                as card_id,
      upper(nullif(trim(r->>'transactionType'), ''))                as transaction_type,
      upper(nullif(trim(r->'transactionStatus'->>'status'), ''))    as status,
      nullif(r->'transactionStatus'->>'reason', '')                 as status_reason,
      coalesce(r->>'transactionAmount', r->>'transationAmount')::bigint as transaction_amount_cents,
      nullif(r->>'transactionCurrency', '')                         as transaction_currency,
      (r->>'billingAmount')::bigint                                 as billing_amount_cents,
      nullif(r->>'billingCurrency', '')                             as billing_currency,
      (r->>'transactionTime')::timestamptz                          as transaction_time,
      nullif(r->'merchant'->>'description', '')                     as merchant_description,
      nullif(r->'merchant'->>'mcc', '')                             as merchant_mcc,
      nullif(r->'merchant'->'location'->>'country', '')             as merchant_country,
      coalesce((r->>'version')::bigint, 0)                          as version,
      r                                                             as raw_json
    from jsonb_array_elements(p_rows) r
  ), dedup as (
    select distinct on (transaction_id) *
    from src
    where transaction_id is not null
    order by transaction_id, version desc
  ), up as (
    insert into raw.raw_kapok_card_txn as t (
      transaction_id, card_id, transaction_type, status, status_reason,
      transaction_amount_cents, transaction_currency, billing_amount_cents, billing_currency,
      transaction_time, merchant_description, merchant_mcc, merchant_country,
      version, raw_json, source_host
    )
    select transaction_id, card_id, transaction_type, status, status_reason,
           transaction_amount_cents, transaction_currency, billing_amount_cents, billing_currency,
           transaction_time, merchant_description, merchant_mcc, merchant_country,
           version, raw_json, p_source_host
    from dedup
    on conflict (transaction_id) do update
      set card_id                  = excluded.card_id,
          transaction_type         = excluded.transaction_type,
          status                   = excluded.status,
          status_reason            = excluded.status_reason,
          transaction_amount_cents = excluded.transaction_amount_cents,
          transaction_currency     = excluded.transaction_currency,
          billing_amount_cents     = excluded.billing_amount_cents,
          billing_currency         = excluded.billing_currency,
          transaction_time         = excluded.transaction_time,
          merchant_description     = excluded.merchant_description,
          merchant_mcc             = excluded.merchant_mcc,
          merchant_country         = excluded.merchant_country,
          version                  = excluded.version,
          raw_json                 = excluded.raw_json,
          source_host              = excluded.source_host,
          updated_at               = now()
      where excluded.version >= t.version
        and excluded.raw_json is distinct from t.raw_json
    returning 1
  )
  select count(*) into v_n_up from up;

  return jsonb_build_object('received', v_n_in, 'written', v_n_up);
end;
$$;

-- 5.3 账户流水批量写入：p_rows = 接口 data[] 原样数组
--     cardId 为 0 / 空 视为非卡交易（充值、提现、手续费等）
create or replace function public.upsert_kapok_account_txn(p_rows jsonb, p_source_host text)
returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  v_n_in  int := 0;
  v_n_up  int := 0;
begin
  if jsonb_typeof(p_rows) is distinct from 'array' then
    raise exception 'p_rows must be a json array';
  end if;
  v_n_in := jsonb_array_length(p_rows);

  with src as (
    select
      nullif(trim(r->>'transactionId'), '')                          as transaction_id,
      nullif(nullif(trim(r->>'cardId'), ''), '0')                    as card_id,
      upper(nullif(trim(r->>'transactionType'), ''))                 as transaction_type,
      upper(nullif(trim(r->'transactionStatus'->>'code'), ''))       as status_code,
      nullif(r->'transactionStatus'->>'reason', '')                  as status_reason,
      coalesce(r->>'transactionAmount', r->>'transationAmount')::bigint as amount_cents,
      nullif(r->>'transactionCurrency', '')                          as currency,
      (r->>'transactionTime')::timestamptz                           as transaction_time,
      coalesce((r->>'version')::bigint, 0)                           as version,
      r                                                              as raw_json
    from jsonb_array_elements(p_rows) r
  ), dedup as (
    select distinct on (transaction_id) *
    from src
    where transaction_id is not null
    order by transaction_id, version desc
  ), up as (
    insert into raw.raw_kapok_account_txn as t (
      transaction_id, card_id, transaction_type, status_code, status_reason,
      amount_cents, currency, transaction_time, version, raw_json, source_host
    )
    select transaction_id, card_id, transaction_type, status_code, status_reason,
           amount_cents, currency, transaction_time, version, raw_json, p_source_host
    from dedup
    on conflict (transaction_id) do update
      set card_id          = excluded.card_id,
          transaction_type = excluded.transaction_type,
          status_code      = excluded.status_code,
          status_reason    = excluded.status_reason,
          amount_cents     = excluded.amount_cents,
          currency         = excluded.currency,
          transaction_time = excluded.transaction_time,
          version          = excluded.version,
          raw_json         = excluded.raw_json,
          source_host      = excluded.source_host,
          updated_at       = now()
      where excluded.version >= t.version
        and excluded.raw_json is distinct from t.raw_json
    returning 1
  )
  select count(*) into v_n_up from up;

  return jsonb_build_object('received', v_n_in, 'written', v_n_up);
end;
$$;

-- public 模式的默认权限会自动给 fm_rps_app 执行权，这里一并收回
revoke all on function public.upsert_kapok_card_note_history(text, text, text, text, text, timestamptz, text, timestamptz, text)
  from public, anon, authenticated, fm_rps_app;
revoke all on function public.upsert_kapok_card_txn(jsonb, text)    from public, anon, authenticated, fm_rps_app;
revoke all on function public.upsert_kapok_account_txn(jsonb, text) from public, anon, authenticated, fm_rps_app;
grant execute on function public.upsert_kapok_card_note_history(text, text, text, text, text, timestamptz, text, timestamptz, text)
  to service_role;
grant execute on function public.upsert_kapok_card_txn(jsonb, text)    to service_role;
grant execute on function public.upsert_kapok_account_txn(jsonb, text) to service_role;

-- ---------------------------------------------------------------------
-- 6) 认号数据源视图（批次 B 才会被 map.sync_card_account_mapping 读取；本批无人读）
--    列与 raw.raw_onecard_transactions 中认号函数用到的列同名同类型。
--    KAPOK：同一张卡连续相同备注合并成一段，一段出一行；
--           第一段生效时间用开卡时间（没有则用首次观测），之后各段用观测到变化的时间。
-- ---------------------------------------------------------------------
create view raw.v_card_mapping_source as
select t.id,
       t.merchant_id,
       t.card_no,
       t.mask_card_number,
       t.owner_full_name,
       t.created_at,
       t.card_create_time_local,
       t.create_time_local,
       t.create_time_utc
from raw.raw_onecard_transactions t
union all
select -s.id                                             as id,
       raw.kapok_merchant_id()                           as merchant_id,
       s.card_id                                         as card_no,
       s.mask_card_number                                as mask_card_number,
       s.card_note                                       as owner_full_name,
       s.seg_start                                       as created_at,
       null::timestamp                                   as card_create_time_local,
       (s.seg_start at time zone 'Asia/Shanghai')        as create_time_local,
       s.seg_start                                       as create_time_utc
from (
  select h.id, h.card_id, h.mask_card_number, h.card_note,
         case when h.rn = 1 then least(h.valid_from, coalesce(h.card_create_time_utc, h.valid_from))
              else h.valid_from end as seg_start
  from (
    select x.*,
           row_number() over (partition by x.card_id order by x.valid_from, x.id) as rn,
           lag(x.card_note) over (partition by x.card_id order by x.valid_from, x.id) as prev_note
    from raw.kapok_card_note_history x
  ) h
  where h.rn = 1 or h.card_note is distinct from h.prev_note
) s;

revoke all on raw.v_card_mapping_source from public, anon, authenticated, service_role, fm_rps_app, fm_service, fm_readonly;
comment on view raw.v_card_mapping_source is
  '认号数据源：万卡交易行 + KAPOK 备注段（merchant_id=KAPOK:PROD，id 取负避免与万卡 id 冲突）。仅 postgres 可读';

-- ---------------------------------------------------------------------
-- 7) fm.card_directory()：追加 KAPOK 当前卡（签名/列/权限不变）
--    同卡号冲突时万卡优先（src_rank=1），万卡内部排序与原来一致。
-- ---------------------------------------------------------------------
create or replace function fm.card_directory()
 returns table(card_no text, mask_card_number text, card_nickname text, card_status text, merchant_id text)
 language sql
 security definer
 set search_path to ''
as $function$
  select distinct on (x.card_no) x.card_no, x.mask_card_number, x.card_nickname,
         x.card_status, x.merchant_id
  from (
    select h.card_no, h.mask_card_number, h.card_nickname, h.card_status, h.merchant_id,
           h.updated_at, 1 as src_rank
    from raw.onecard_card_profile_history h
    where h.is_current
    union all
    select k.card_id, k.mask_card_number, k.card_note,
           raw.kapok_norm_card_status(k.card_status_raw), raw.kapok_merchant_id(),
           k.updated_at, 2 as src_rank
    from raw.kapok_card_note_history k
    where k.is_current
  ) x
  order by x.card_no, x.src_rank, x.updated_at desc
$function$;

-- ---------------------------------------------------------------------
-- 8) fm.v_onecard_recharge_txn：追加 KAPOK 账户流水 LOAD（列名/类型不变）
--    状态归一：SUCCESS→SUCCESS，FAILED→FAILED，PENDING→PROCESS（万卡词表）
-- ---------------------------------------------------------------------
create or replace view fm.v_onecard_recharge_txn as
select raw_onecard_transactions.txn_no,
       raw_onecard_transactions.card_no,
       raw_onecard_transactions.txn_amount,
       raw_onecard_transactions.txn_currency,
       raw_onecard_transactions.status,
       raw_onecard_transactions.create_time_utc
from raw.raw_onecard_transactions
where raw_onecard_transactions.txn_type = 'RECHARGE'::text
union all
select a.transaction_id                                   as txn_no,
       a.card_id                                          as card_no,
       (a.amount_cents::numeric / 100)::numeric(18,6)     as txn_amount,
       a.currency                                         as txn_currency,
       case a.status_code
         when 'SUCCESS' then 'SUCCESS'
         when 'FAILED'  then 'FAILED'
         when 'PENDING' then 'PROCESS'
         else a.status_code
       end                                                as status,
       a.transaction_time                                 as create_time_utc
from raw.raw_kapok_account_txn a
where a.transaction_type = 'LOAD'
  and a.card_id is not null;

commit;
