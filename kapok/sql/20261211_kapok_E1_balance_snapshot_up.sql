-- =====================================================================
-- KAPOK 接入 · RPS 迁移 批次 E（E1）· 卡余额 / 钱包余额快照（正向脚本）
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），
--           由 Owner 整份粘贴执行。整份在一个事务里，任何一步失败全部回滚。
-- 对应：kapok-loader 仓库 B1 方案里的「C1：采集器存卡余额、钱包余额」
--       （fos 仓库里 C1 这个编号已被 20261210_kapok_C1_monitoring 占用，故文件名用 E1）。
-- 性质：纯新增（4 张表 + 1 个写入函数 + 2 个 fm 只读视图），不改任何现有对象。
--
-- 数据来源：宝塔采集器 sync_kapok_to_supabase.py --job balances（每 5 分钟）
--   卡余额   GET /issuing/v1/card/list                         → balance.available（分）、balance.currency
--            ⛔ 同一对象里的 balance.verificationCode 采集器一律不取，本库也没有能放它的列
--   钱包余额 GET /issuing/v1/account/list?accountCategory=PREPAID → balance.available（分）
--
-- 表结构：
--   *_latest    每张卡 / 每个账户一行。observed_at = 采集器最后一次看到它的时间（每轮都刷新）；
--               changed_at = 余额最后一次变化时间。ARS 用 observed_at 判断数据是否过期。
--   *_snapshot  只追加：余额第一次出现或变化时才写一行（不变不写），供回查。
-- 防沙箱：source_host 列 CHECK 只允许 api.kapokmumian.com（与 A1 三张表一致）。
-- 读：ARS 用 fm_service 连库，只能读 fm 模式 → 提供 fm.v_kapok_card_balance / fm.v_kapok_wallet_balance。
-- 写：只有 service_role 能调 public.upsert_kapok_balance_snapshot。
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 0) 前置检查：同名对象不应存在
-- ---------------------------------------------------------------------
do $chk$
begin
  if to_regclass('raw.kapok_card_balance_latest')   is not null
     or to_regclass('raw.kapok_card_balance_snapshot') is not null
     or to_regclass('raw.kapok_wallet_latest')        is not null
     or to_regclass('raw.kapok_wallet_snapshot')      is not null
     or to_regclass('fm.v_kapok_card_balance')        is not null
     or to_regclass('fm.v_kapok_wallet_balance')      is not null then
    raise exception 'E1 中止：余额快照对象已存在（已经执行过？先看 E1 核对结果）';
  end if;
end
$chk$;

-- ---------------------------------------------------------------------
-- 1) 卡余额
-- ---------------------------------------------------------------------
create table raw.kapok_card_balance_latest (
  card_id          text        primary key,
  currency         text        not null,
  available_cents  bigint      not null,
  observed_at      timestamptz not null,
  changed_at       timestamptz not null,
  source_host      text        not null,
  updated_at       timestamptz not null default now(),
  constraint kapok_cbal_l_card_id_chk  check (card_id ~ '^[0-9]{6,32}$'),
  constraint kapok_cbal_l_currency_chk check (currency ~ '^[A-Z]{3,5}$'),
  constraint kapok_cbal_l_host_chk     check (source_host = 'api.kapokmumian.com'),
  constraint kapok_cbal_l_time_chk     check (changed_at <= observed_at)
);

comment on table raw.kapok_card_balance_latest is
  'KAPOK 卡可用余额（分）最新值，每卡一行。observed_at = 采集器最后看到的时间（每轮刷新），changed_at = 余额最后变化时间。写入只走 public.upsert_kapok_balance_snapshot';

create table raw.kapok_card_balance_snapshot (
  id               bigint generated always as identity primary key,
  card_id          text        not null,
  currency         text        not null,
  available_cents  bigint      not null,
  observed_at      timestamptz not null,
  source_host      text        not null,
  created_at       timestamptz not null default now(),
  constraint kapok_cbal_s_card_id_chk  check (card_id ~ '^[0-9]{6,32}$'),
  constraint kapok_cbal_s_currency_chk check (currency ~ '^[A-Z]{3,5}$'),
  constraint kapok_cbal_s_host_chk     check (source_host = 'api.kapokmumian.com')
);

create index kapok_cbal_s_card_time_idx on raw.kapok_card_balance_snapshot (card_id, observed_at);

comment on table raw.kapok_card_balance_snapshot is
  'KAPOK 卡可用余额历史（分）。只追加：第一次出现或余额/币种变化时写一行，不变不写';

-- ---------------------------------------------------------------------
-- 2) 钱包（储值账户）余额
-- ---------------------------------------------------------------------
create table raw.kapok_wallet_latest (
  account_id        text        primary key,
  account_category  text        not null,
  currency          text        not null,
  available_cents   bigint      not null,
  account_status    text,
  observed_at       timestamptz not null,
  changed_at        timestamptz not null,
  source_host       text        not null,
  updated_at        timestamptz not null default now(),
  constraint kapok_wal_l_account_chk  check (account_id ~ '^[A-Za-z0-9_-]{1,64}$'),
  constraint kapok_wal_l_category_chk check (account_category ~ '^[A-Z_]{1,20}$'),
  constraint kapok_wal_l_currency_chk check (currency ~ '^[A-Z]{3,5}$'),
  constraint kapok_wal_l_status_chk   check (account_status is null or account_status ~ '^[A-Z_]{1,20}$'),
  constraint kapok_wal_l_host_chk     check (source_host = 'api.kapokmumian.com'),
  constraint kapok_wal_l_time_chk     check (changed_at <= observed_at)
);

comment on table raw.kapok_wallet_latest is
  'KAPOK 钱包（account/list，PREPAID）可用余额（分）最新值，每账户一行。字段含义同 raw.kapok_card_balance_latest';

create table raw.kapok_wallet_snapshot (
  id                bigint generated always as identity primary key,
  account_id        text        not null,
  account_category  text        not null,
  currency          text        not null,
  available_cents   bigint      not null,
  account_status    text,
  observed_at       timestamptz not null,
  source_host       text        not null,
  created_at        timestamptz not null default now(),
  constraint kapok_wal_s_account_chk  check (account_id ~ '^[A-Za-z0-9_-]{1,64}$'),
  constraint kapok_wal_s_category_chk check (account_category ~ '^[A-Z_]{1,20}$'),
  constraint kapok_wal_s_currency_chk check (currency ~ '^[A-Z]{3,5}$'),
  constraint kapok_wal_s_status_chk   check (account_status is null or account_status ~ '^[A-Z_]{1,20}$'),
  constraint kapok_wal_s_host_chk     check (source_host = 'api.kapokmumian.com')
);

create index kapok_wal_s_account_time_idx on raw.kapok_wallet_snapshot (account_id, observed_at);

comment on table raw.kapok_wallet_snapshot is
  'KAPOK 钱包可用余额历史（分）。只追加：第一次出现或余额/币种/状态变化时写一行，不变不写';

-- ---------------------------------------------------------------------
-- 3) RLS / 授权（与 A1 的 KAPOK 表一致）
-- ---------------------------------------------------------------------
alter table raw.kapok_card_balance_latest   enable row level security;
alter table raw.kapok_card_balance_snapshot enable row level security;
alter table raw.kapok_wallet_latest         enable row level security;
alter table raw.kapok_wallet_snapshot       enable row level security;

create policy p_fm_rps_app_select on raw.kapok_card_balance_latest   for select to fm_rps_app using (true);
create policy p_fm_rps_app_select on raw.kapok_card_balance_snapshot for select to fm_rps_app using (true);
create policy p_fm_rps_app_select on raw.kapok_wallet_latest         for select to fm_rps_app using (true);
create policy p_fm_rps_app_select on raw.kapok_wallet_snapshot       for select to fm_rps_app using (true);

create policy deny_all_kapok_card_balance_latest on raw.kapok_card_balance_latest
  for all to anon, authenticated using (false) with check (false);
create policy deny_all_kapok_card_balance_snapshot on raw.kapok_card_balance_snapshot
  for all to anon, authenticated using (false) with check (false);
create policy deny_all_kapok_wallet_latest on raw.kapok_wallet_latest
  for all to anon, authenticated using (false) with check (false);
create policy deny_all_kapok_wallet_snapshot on raw.kapok_wallet_snapshot
  for all to anon, authenticated using (false) with check (false);

revoke all on raw.kapok_card_balance_latest, raw.kapok_card_balance_snapshot,
              raw.kapok_wallet_latest, raw.kapok_wallet_snapshot
  from public, anon, authenticated;
grant all    on raw.kapok_card_balance_latest, raw.kapok_card_balance_snapshot,
                raw.kapok_wallet_latest, raw.kapok_wallet_snapshot to service_role;
grant select on raw.kapok_card_balance_latest, raw.kapok_card_balance_snapshot,
                raw.kapok_wallet_latest, raw.kapok_wallet_snapshot to fm_rps_app, fm_service;

-- ---------------------------------------------------------------------
-- 4) 写入函数（采集器每轮调用；卡多于一批时分批调，钱包只随第一批传）
--    p_cards   = [{"cardId": "...", "available": 123, "currency": "USD"}, ...]
--    p_wallets = [{"accountId": "...", "accountCategory": "PREPAID", "currency": "USD",
--                  "available": 123, "accountStatus": "ACTIVE"}, ...]
--    每一行的结果：NEW（第一次见）/ CHANGED（余额变了）/ UNCHANGED（只刷新 observed_at）
--                 / STALE（观测时间早于库里已有的，忽略）/ SKIPPED（字段不合格，忽略）
--    返回 {"cards": {...计数}, "wallets": {...计数}}
-- ---------------------------------------------------------------------
create or replace function public.upsert_kapok_balance_snapshot(
  p_cards        jsonb,
  p_wallets      jsonb,
  p_observed_at  timestamptz,
  p_source_host  text
)
returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  r        jsonb;
  v_id     text;
  v_cat    text;
  v_cur    text;
  v_amt    bigint;
  v_st     text;
  v_res    text;
  c_cnt    jsonb := '{"NEW":0,"CHANGED":0,"UNCHANGED":0,"STALE":0,"SKIPPED":0}'::jsonb;
  w_cnt    jsonb := '{"NEW":0,"CHANGED":0,"UNCHANGED":0,"STALE":0,"SKIPPED":0}'::jsonb;
  lc       raw.kapok_card_balance_latest%rowtype;
  lw       raw.kapok_wallet_latest%rowtype;
begin
  if p_observed_at is null then
    raise exception 'p_observed_at 不能为空';
  end if;
  if p_observed_at > now() + interval '5 minutes' then
    raise exception 'p_observed_at 在未来';
  end if;
  if jsonb_typeof(coalesce(p_cards, '[]'::jsonb)) is distinct from 'array'
     or jsonb_typeof(coalesce(p_wallets, '[]'::jsonb)) is distinct from 'array' then
    raise exception 'p_cards / p_wallets 必须是 json 数组';
  end if;

  -- 卡余额
  for r in select * from jsonb_array_elements(coalesce(p_cards, '[]'::jsonb)) loop
    v_id  := nullif(trim(r->>'cardId'), '');
    v_cur := upper(coalesce(nullif(trim(r->>'currency'), ''), 'USD'));
    v_amt := case when jsonb_typeof(r->'available') = 'number' and (r->>'available') ~ '^-?[0-9]{1,15}$'
                  then (r->>'available')::bigint end;
    if v_id is null or v_id !~ '^[0-9]{6,32}$' or v_amt is null or v_cur !~ '^[A-Z]{3,5}$' then
      v_res := 'SKIPPED';
    else
      perform pg_advisory_xact_lock(hashtextextended('kapok_cbal:' || v_id, 0));
      select * into lc from raw.kapok_card_balance_latest l where l.card_id = v_id;
      if not found then
        insert into raw.kapok_card_balance_latest
          (card_id, currency, available_cents, observed_at, changed_at, source_host)
        values (v_id, v_cur, v_amt, p_observed_at, p_observed_at, p_source_host);
        insert into raw.kapok_card_balance_snapshot
          (card_id, currency, available_cents, observed_at, source_host)
        values (v_id, v_cur, v_amt, p_observed_at, p_source_host);
        v_res := 'NEW';
      elsif p_observed_at <= lc.observed_at then
        v_res := 'STALE';
      elsif lc.available_cents = v_amt and lc.currency = v_cur then
        update raw.kapok_card_balance_latest l
           set observed_at = p_observed_at, source_host = p_source_host, updated_at = now()
         where l.card_id = v_id;
        v_res := 'UNCHANGED';
      else
        update raw.kapok_card_balance_latest l
           set currency = v_cur, available_cents = v_amt,
               observed_at = p_observed_at, changed_at = p_observed_at,
               source_host = p_source_host, updated_at = now()
         where l.card_id = v_id;
        insert into raw.kapok_card_balance_snapshot
          (card_id, currency, available_cents, observed_at, source_host)
        values (v_id, v_cur, v_amt, p_observed_at, p_source_host);
        v_res := 'CHANGED';
      end if;
    end if;
    c_cnt := jsonb_set(c_cnt, array[v_res], to_jsonb((c_cnt->>v_res)::int + 1));
  end loop;

  -- 钱包余额
  for r in select * from jsonb_array_elements(coalesce(p_wallets, '[]'::jsonb)) loop
    v_id  := nullif(trim(r->>'accountId'), '');
    v_cat := upper(coalesce(nullif(trim(r->>'accountCategory'), ''), 'PREPAID'));
    v_cur := upper(coalesce(nullif(trim(r->>'currency'), ''), 'USD'));
    v_st  := upper(nullif(trim(r->>'accountStatus'), ''));
    v_amt := case when jsonb_typeof(r->'available') = 'number' and (r->>'available') ~ '^-?[0-9]{1,15}$'
                  then (r->>'available')::bigint end;
    if v_id is null or v_id !~ '^[A-Za-z0-9_-]{1,64}$' or v_amt is null
       or v_cat !~ '^[A-Z_]{1,20}$' or v_cur !~ '^[A-Z]{3,5}$'
       or (v_st is not null and v_st !~ '^[A-Z_]{1,20}$') then
      v_res := 'SKIPPED';
    else
      perform pg_advisory_xact_lock(hashtextextended('kapok_wal:' || v_id, 0));
      select * into lw from raw.kapok_wallet_latest l where l.account_id = v_id;
      if not found then
        insert into raw.kapok_wallet_latest
          (account_id, account_category, currency, available_cents, account_status,
           observed_at, changed_at, source_host)
        values (v_id, v_cat, v_cur, v_amt, v_st, p_observed_at, p_observed_at, p_source_host);
        insert into raw.kapok_wallet_snapshot
          (account_id, account_category, currency, available_cents, account_status, observed_at, source_host)
        values (v_id, v_cat, v_cur, v_amt, v_st, p_observed_at, p_source_host);
        v_res := 'NEW';
      elsif p_observed_at <= lw.observed_at then
        v_res := 'STALE';
      elsif lw.available_cents = v_amt and lw.currency = v_cur and lw.account_category = v_cat
            and lw.account_status is not distinct from v_st then
        update raw.kapok_wallet_latest l
           set observed_at = p_observed_at, source_host = p_source_host, updated_at = now()
         where l.account_id = v_id;
        v_res := 'UNCHANGED';
      else
        update raw.kapok_wallet_latest l
           set account_category = v_cat, currency = v_cur, available_cents = v_amt,
               account_status = v_st, observed_at = p_observed_at, changed_at = p_observed_at,
               source_host = p_source_host, updated_at = now()
         where l.account_id = v_id;
        insert into raw.kapok_wallet_snapshot
          (account_id, account_category, currency, available_cents, account_status, observed_at, source_host)
        values (v_id, v_cat, v_cur, v_amt, v_st, p_observed_at, p_source_host);
        v_res := 'CHANGED';
      end if;
    end if;
    w_cnt := jsonb_set(w_cnt, array[v_res], to_jsonb((w_cnt->>v_res)::int + 1));
  end loop;

  return jsonb_build_object('cards', c_cnt, 'wallets', w_cnt);
end;
$$;

-- public 模式的默认权限会自动给 fm_rps_app 执行权（A1b 的教训），一并收回
revoke all on function public.upsert_kapok_balance_snapshot(jsonb, jsonb, timestamptz, text)
  from public, anon, authenticated, fm_rps_app, fm_service;
grant execute on function public.upsert_kapok_balance_snapshot(jsonb, jsonb, timestamptz, text) to service_role;

-- ---------------------------------------------------------------------
-- 5) fm 只读视图（ARS 用 fm_service 读这里；视图属主 postgres，与 fm.v_card_directory 同）
-- ---------------------------------------------------------------------
create view fm.v_kapok_card_balance as
select l.card_id        as card_no,
       l.currency,
       l.available_cents,
       l.observed_at,
       l.changed_at
from raw.kapok_card_balance_latest l;

comment on view fm.v_kapok_card_balance is
  'KAPOK 卡可用余额（分），每卡一行。card_no = KAPOK cardId（与 fm.v_active_mapping 同口径）。observed_at = 采集器观察时间，判断陈旧用它';

create view fm.v_kapok_wallet_balance as
select w.account_id,
       w.account_category,
       w.currency,
       w.available_cents,
       w.account_status,
       w.observed_at,
       w.changed_at
from raw.kapok_wallet_latest w;

comment on view fm.v_kapok_wallet_balance is
  'KAPOK 钱包（PREPAID）可用余额（分），每账户一行。observed_at = 采集器观察时间';

revoke all on fm.v_kapok_card_balance, fm.v_kapok_wallet_balance from public, anon, authenticated;
grant select on fm.v_kapok_card_balance, fm.v_kapok_wallet_balance to fm_service, fm_rps_app, service_role;

commit;

-- =====================================================================
-- 执行后核对（只读，很快）—— 期望 8 行，ok 全部 true
-- =====================================================================
select * from (values
  (1, '4 张表都在',
      to_regclass('raw.kapok_card_balance_latest') is not null and to_regclass('raw.kapok_card_balance_snapshot') is not null
      and to_regclass('raw.kapok_wallet_latest') is not null and to_regclass('raw.kapok_wallet_snapshot') is not null),
  (2, '4 张表 RLS 已开',
      (select bool_and(c.relrowsecurity) from pg_class c
        where c.oid in ('raw.kapok_card_balance_latest'::regclass, 'raw.kapok_card_balance_snapshot'::regclass,
                        'raw.kapok_wallet_latest'::regclass, 'raw.kapok_wallet_snapshot'::regclass))),
  (3, '写入函数：service_role 能调',
      has_function_privilege('service_role', 'public.upsert_kapok_balance_snapshot(jsonb,jsonb,timestamptz,text)', 'execute')),
  (4, '写入函数：fm_rps_app / fm_service / anon 不能调',
      not has_function_privilege('fm_rps_app', 'public.upsert_kapok_balance_snapshot(jsonb,jsonb,timestamptz,text)', 'execute')
      and not has_function_privilege('fm_service', 'public.upsert_kapok_balance_snapshot(jsonb,jsonb,timestamptz,text)', 'execute')
      and not has_function_privilege('anon', 'public.upsert_kapok_balance_snapshot(jsonb,jsonb,timestamptz,text)', 'execute')),
  (5, 'fm_service 能读两个 fm 视图',
      has_table_privilege('fm_service', 'fm.v_kapok_card_balance', 'select')
      and has_table_privilege('fm_service', 'fm.v_kapok_wallet_balance', 'select')),
  (6, 'anon / authenticated 读不了两个 fm 视图',
      not has_table_privilege('anon', 'fm.v_kapok_card_balance', 'select')
      and not has_table_privilege('authenticated', 'fm.v_kapok_wallet_balance', 'select')),
  (7, 'anon 对 4 张表无权限',
      not has_table_privilege('anon', 'raw.kapok_card_balance_latest', 'select')
      and not has_table_privilege('anon', 'raw.kapok_wallet_latest', 'select')),
  (8, '表是空的（采集器还没跑）',
      not exists (select 1 from raw.kapok_card_balance_latest) and not exists (select 1 from raw.kapok_wallet_latest))
) t(no, check_item, ok)
order by no;
