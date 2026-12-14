-- =====================================================================
-- 2026-12-14 KAPOK K9 · KAPOK 原始表纳入数据契约 + 收回 dtl 函数对 anon/authenticated 的执行权
-- 执行位置：Supabase SQL Editor（RPS 项目 emeajpxhvbodhbolgete），整份粘贴，点一次 Run
-- 回滚文件：20261214_kapok_K9_kapok_contract_dtl_acl_down.sql
-- ---------------------------------------------------------------------
-- 背景（2026-12-14 D1 复查结论）
--   ① raw 层 19 张表里有 7 张没登记 ops.data_contract，正好是 KAPOK 的 7 张表
--      （B3 一直 WARN）。没登记 = A1 新鲜度看不见它们：采集作业「跑成功但没写进数据」
--      时，只有心跳（A14）在看，查不出来。
--   ② dtl 有 11 个函数一直带着 PostgreSQL 默认的 PUBLIC 执行权，anon/authenticated 因此也能执行，
--      其中包括会写数据的 dtl.replace_account_customer_history(jsonb)。目前 anon/authenticated 没有
--      dtl 的 schema 使用权，从 API 调不到；但一旦有人给它们加了使用权，这些函数会立刻暴露。
--      dtl 其余 47 个函数早已收回 PUBLIC，这 11 个是漏网的。
--   （复查时提的「给 3 条 KAPOK 管道补证人」不做：kapok_txn_projector 没新交易时本来就不写行；
--     kapok_loader 只在有充值请求时写队列；kapok_sync_wide 和 kapok_sync 写同一批表，
--     没有能把两者分开的列。加证人只会在没业务时误报，原登记说明里已写明这一点。）
--
-- 做什么
--   1. ops.data_contract 登记 7 张 KAPOK 原始表（A1 新鲜度、A9 截断风险开始覆盖它们，B3 应转 PASS）：
--        raw.raw_kapok_card_txn         money      first_seen_at  12 小时  （近 6 天新交易最大到达间隔 2 小时）
--        raw.raw_kapok_account_txn      money      first_seen_at  48 小时  （近 6 天最大到达间隔 12 小时）
--        raw.kapok_card_note_history    money      last_seen_at    3 小时  （每小时采集都刷新；同 A14 kapok_sync）
--        raw.kapok_card_balance_latest  dashboard  observed_at    30 分钟  （每 5 分钟刷新；同 A14 kapok_balance）
--        raw.kapok_wallet_latest        dashboard  observed_at    30 分钟  （同上）
--        raw.kapok_card_balance_snapshot  diagnostic  EMPTY_IS_OK （余额不变不写行，没新行不算停更）
--        raw.kapok_wallet_snapshot        diagnostic  EMPTY_IS_OK （同上）
--      读取方式都声明为 not_client_read（只有 postgres/service_role/fm_rps_app/fm_service 能读，前端不直读）。
--   2. 3 张 money 表补全列注释（共 47 列）：money 层规则要求每列都有注释（C8），不补的话 C8 会变差。
--   3. 11 个 dtl 函数：收回 PUBLIC 执行权；原来靠 PUBLIC 执行的 8 个角色改为显式授权，
--      除 anon/authenticated 外，所有有 dtl 使用权的角色执行权保持不变：
--        fm_looker, fm_plan_ro, fm_rps_app, fm_service, retool_reader, service_role,
--        supabase_etl_admin, supabase_read_only_user
--      其余没有 dtl 使用权的角色本来也调不到这些函数，不补授权。
--
-- 不改什么：断言函数、管道登记、任何表数据、任何视图和函数的定义都不动。
--
-- 安全设计
--   - 时间闸：UTC 01:00–01:45、05:00–05:50（自动对账），每小时 :15–:37（看门狗 :17、断言 :30、
--     KAPOK 投影 :23/:29），以及 UTC 00/06/12/18 点的 :38–:55（断言跑批还没跑完）拒绝执行。
--     ops.run_all 正在跑也拒绝执行。
--   - 先核对：7 张表都在、契约表里还没有这 7 行、3 张表的列注释都还是空、11 个函数的权限和核对时完全一样、
--     anon 能执行的 dtl 函数正好是这 11 个、有 dtl 使用权的角色和核对时一样。全部通过才动手。
--   - 全部改动 + 试跑在同一个 DO 块里，要么全成功，要么全不改。
--   - 试跑 A1、A9、A9b（写入的断言记录全部回滚）：7 张表的 A1、A9 都要 PASS，A9b 里 KAPOK 表不能有非 PASS。
--     B3、C8 直接按它们的规则核对，不跑函数（B3 要全表数审计日志，C8 会建临时表）。
--   - 拿锁最多等 30 秒；本脚本不用临时表；整块几秒钟。
--
-- 执行后预期
--   - 消息里有一条 NOTICE「K9 完成：…」。
--   - 最后一条 SELECT 输出 1 行，6 列全部为 true。
-- =====================================================================

set statement_timeout = '5min';
set lock_timeout = '30s';

do $k9$
declare
  c_objs text[] := array['raw.raw_kapok_card_txn', 'raw.raw_kapok_account_txn', 'raw.kapok_card_note_history',
                         'raw.kapok_card_balance_latest', 'raw.kapok_wallet_latest',
                         'raw.kapok_card_balance_snapshot', 'raw.kapok_wallet_snapshot'];
  c_money text[] := array['raw.raw_kapok_card_txn', 'raw.raw_kapok_account_txn', 'raw.kapok_card_note_history'];
  c_keep text[] := array['fm_looker', 'fm_plan_ro', 'fm_rps_app', 'fm_service', 'retool_reader', 'service_role',
                         'supabase_etl_admin', 'supabase_read_only_user'];
  c_usage text[] := array['fm_looker', 'fm_plan_ro', 'fm_rps_app', 'fm_service', 'pg_read_all_data', 'pg_write_all_data',
                          'postgres', 'retool_reader', 'service_role', 'supabase_etl_admin', 'supabase_read_only_user'];
  c_fns text[] := array[
    'dtl.effective_ads_rate(text,date,text)',
    'dtl.effective_ads_rate_scoped(text,date,text)',
    'dtl.handover_negative_tolerance()',
    'dtl.norm_entity_name(text)',
    'dtl.replace_account_customer_history(jsonb)',
    'dtl.report_default_month(text)',
    'dtl.report_months(text)',
    'dtl.resolve_ads_entity(text,date,integer)',
    'dtl.resolve_customer(text,text,date,integer)',
    'dtl.spend_from_date(date,boolean,date,boolean,boolean)',
    'dtl.trg_revenue_entry_month_closed()'];
  -- 核对时（2026-12-14）每个函数的授权对象；PUBLIC 即默认执行权
  c_pre text[] := array[
    'PUBLIC,fm_rps_app,postgres,service_role',
    'PUBLIC,fm_rps_app,postgres,service_role',
    'PUBLIC,fm_plan_ro,fm_rps_app,postgres,service_role',
    'PUBLIC,fm_plan_ro,fm_rps_app,postgres,service_role',
    'PUBLIC,fm_rps_app,postgres,service_role',
    'PUBLIC,fm_rps_app,postgres,retool_reader,service_role',
    'PUBLIC,fm_rps_app,postgres,retool_reader,service_role',
    'PUBLIC,fm_rps_app,postgres,retool_reader,service_role',
    'PUBLIC,fm_rps_app,postgres,retool_reader,service_role',
    'PUBLIC,fm_plan_ro,fm_rps_app,postgres,service_role',
    'PUBLIC,fm_rps_app,postgres,service_role'];
  c_post text := 'fm_looker,fm_plan_ro,fm_rps_app,fm_service,postgres,retool_reader,service_role,supabase_etl_admin,supabase_read_only_user';
  i int; v_fn regprocedure; v_got text; v_bad text; v_n int; v_m int; v_s text;
  v_rid uuid := gen_random_uuid();
begin
  -- ── 时间闸、角色 ──────────────────────────────────────────────────
  if extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC') between 100 and 145
     or extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC') between 500 and 550 then
    raise exception 'K9 中止：现在是 UTC %，在自动对账时段，请过了再执行，什么都没改', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
  if extract(minute from now() at time zone 'UTC') between 15 and 37 then
    raise exception 'K9 中止：现在是 UTC %，看门狗（:17）、断言跑批（:30）、KAPOK 投影可能在跑，请在每小时 :38 ～ 次小时 :14 之间执行，什么都没改', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
  if extract(hour from now() at time zone 'UTC')::int in (0, 6, 12, 18) and extract(minute from now() at time zone 'UTC') between 38 and 55 then
    raise exception 'K9 中止：现在是 UTC %，断言跑批（00/06/12/18 点 :30 开始，约 20 分钟）可能还没跑完，请过了 :55 再执行，什么都没改', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
  if exists (select 1 from pg_stat_activity where query like '%ops.run_all%' and pid <> pg_backend_pid() and state <> 'idle') then
    raise exception 'K9 中止：断言跑批 ops.run_all 正在跑，请等它跑完再执行，什么都没改';
  end if;
  if current_user <> 'postgres' then
    raise exception 'K9 中止：当前角色是 %，必须用 postgres 执行（SQL Editor 默认就是），什么都没改', current_user;
  end if;
  perform set_config('search_path', '"$user", public, extensions', true);

  -- ── 核对现状 ──────────────────────────────────────────────────────
  select string_agg(x, ', ') into v_bad from unnest(c_objs) x where to_regclass(x) is null;
  if v_bad is not null then
    raise exception 'K9 中止：表不存在（%），什么都没改，请让开发者核对', v_bad;
  end if;
  select string_agg(obj, ', ') into v_bad from ops.data_contract where obj = any (c_objs);
  if v_bad is not null then
    raise exception 'K9 中止：ops.data_contract 里已有这些行（%），K9 已执行过？什么都没改', v_bad;
  end if;
  select count(*) into v_n
    from unnest(c_money) x
    join pg_attribute a on a.attrelid = x::regclass and a.attnum > 0 and not a.attisdropped
   where col_description(a.attrelid, a.attnum) is not null;
  if v_n <> 0 then
    raise exception 'K9 中止：3 张 money 表已有 % 列带注释（核对时都没有），什么都没改，请让开发者重新核对', v_n;
  end if;
  select count(*) into v_n
    from unnest(c_money) x
    join pg_attribute a on a.attrelid = x::regclass and a.attnum > 0 and not a.attisdropped;
  if v_n <> 47 then
    raise exception 'K9 中止：3 张 money 表共 % 列（核对时 47 列），表结构变了，什么都没改，请让开发者重新核对', v_n;
  end if;

  select string_agg(p.oid::regprocedure::text, ', ' order by p.oid::regprocedure::text) into v_got
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'dtl' and has_function_privilege('anon', p.oid, 'execute');
  if v_got is distinct from (select string_agg(x, ', ' order by x) from unnest(c_fns) x) then
    raise exception 'K9 中止：anon 能执行的 dtl 函数和核对时不一样（现在：%），什么都没改，请让开发者重新核对', v_got;
  end if;
  select string_agg(rolname, ',' order by rolname) into v_got
    from pg_roles where has_schema_privilege(oid, 'dtl', 'usage') and not rolsuper;
  if v_got is distinct from (select string_agg(x, ',' order by x) from unnest(c_usage) x) then
    raise exception 'K9 中止：有 dtl 使用权的角色和核对时不一样（现在：%），什么都没改，请让开发者重新核对', v_got;
  end if;
  for i in 1 .. array_length(c_fns, 1) loop
    v_fn := c_fns[i]::regprocedure;
    if (select pg_get_userbyid(proowner) from pg_proc where oid = v_fn) <> 'postgres' then
      raise exception 'K9 中止：% 的属主不是 postgres，什么都没改', c_fns[i];
    end if;
    select string_agg(case when a.grantee = 0 then 'PUBLIC' else a.grantee::regrole::text end, ',' order by case when a.grantee = 0 then 'PUBLIC' else a.grantee::regrole::text end),
           count(*) filter (where a.privilege_type <> 'EXECUTE' or a.is_grantable or pg_get_userbyid(a.grantor) <> 'postgres')
      into v_got, v_n
      from pg_proc p, aclexplode(p.proacl) a where p.oid = v_fn;
    if v_got is distinct from (select string_agg(x, ',' order by x) from unnest(string_to_array(c_pre[i], ',')) x) or v_n <> 0 then
      raise exception 'K9 中止：% 的权限和核对时不一样（现在：%），什么都没改，请让开发者重新核对', c_fns[i], v_got;
    end if;
  end loop;

  -- ── ① 数据契约登记 7 张 KAPOK 原始表 ─────────────────────────────
  insert into ops.data_contract
    (obj, ts_column, max_lag, writer_job, tier, owner, intent, enabled, client_read_pattern,
     landed_column, disposition, disposition_note, daily_continuity_expected, peer_obj, peer_column)
  values
    ('raw.raw_kapok_card_txn', 'first_seen_at', interval '12 hours', 'baota:rps_kapok_sync', 'money', 'Owner',
     'KAPOK 卡交易原始层，money 层入口（投影进 raw.raw_onecard_transactions、K8 卡成本、P146/P147 都读它）。max_lag 依据：2026-12-09 起近 6 天，新交易最大到达间隔 2 小时；采集每小时一次（rps_kapok_sync，回看 48 小时），另有每天一次 7 天宽窗口回补（rps_kapok_sync_wide）。',
     true, 'not_client_read', null, 'ACTIVE',
     '12 小时没有任何新卡交易落库 = 采集写不进来，或 KAPOK 业务停了，两种都要有人看（若 KAPOK 停用，把本行 disposition 改为 DEPRECATED）。采集作业是否在跑由 A14 kapok_sync 心跳（3 小时）管，本行管「数据真的进来了」。前端不直读：只有 postgres/service_role/fm_rps_app/fm_service 有读权限，RLS 不放行 anon/authenticated。2026-12-14 K9 登记。',
     true, null, null),
    ('raw.raw_kapok_account_txn', 'first_seen_at', interval '48 hours', 'baota:rps_kapok_sync', 'money', 'Owner',
     'KAPOK 账户流水原始层（入金、入金费、LOAD/UNLOAD、开卡费、小额费），money 层入口（fm.v_onecard_recharge_txn、K8 入金费成本、P147/P150 都读它）。max_lag 依据：2026-12-09 起近 6 天最大到达间隔 12 小时，有业务的日子每天都有 LOAD。',
     true, 'not_client_read', null, 'ACTIVE',
     '账户流水只在充值、开卡、收费时才有，比卡交易稀疏，所以给 48 小时；连续 2 天一笔都没有，按停更处理（若 KAPOK 停用，把本行 disposition 改为 DEPRECATED）。前端不直读，权限同 raw.raw_kapok_card_txn。2026-12-14 K9 登记。',
     true, null, null),
    ('raw.kapok_card_note_history', 'last_seen_at', interval '3 hours', 'baota:rps_kapok_sync', 'money', 'Owner',
     'KAPOK 卡备注/状态版本史，KAPOK 卡认号（卡 → 广告户）的唯一来源，money 层。采集每小时调 card/list，每张卡都刷新当前段的 last_seen_at（备注没变也刷）。max_lag 3 小时 = 1 小时周期 + 2 轮容差，与 A14 kapok_sync 一致。',
     true, 'not_client_read', null, 'ACTIVE',
     '与 A14 kapok_sync 证人是同一列：心跳证明脚本上报过，本行证明卡快照真的写进来了。前端不直读。2026-12-14 K9 登记。',
     true, null, null),
    ('raw.kapok_card_balance_latest', 'observed_at', interval '30 minutes', 'baota:rps_kapok_balance', 'dashboard', 'Owner',
     'KAPOK 卡可用余额最新值（每卡一行），ARS 经 fm.v_kapok_card_balance 读。采集每 5 分钟一轮，每张卡都刷新 observed_at（余额没变也刷）。max_lag 30 分钟，与 A14 kapok_balance 一致。',
     true, 'not_client_read', null, 'ACTIVE',
     '前端不直读（经 fm 视图）。2026-12-14 K9 登记。',
     true, null, null),
    ('raw.kapok_wallet_latest', 'observed_at', interval '30 minutes', 'baota:rps_kapok_balance', 'dashboard', 'Owner',
     'KAPOK 钱包可用余额最新值，ARS 经 fm.v_kapok_wallet_balance 读。采集每 5 分钟一轮刷新 observed_at。max_lag 30 分钟，与 A14 kapok_balance 一致。',
     true, 'not_client_read', null, 'ACTIVE',
     '前端不直读（经 fm 视图）。2026-12-14 K9 登记。',
     true, null, null),
    ('raw.kapok_card_balance_snapshot', 'observed_at', interval '7 days', 'baota:rps_kapok_balance', 'diagnostic', 'Owner',
     'KAPOK 卡可用余额历史，供回查。只追加：第一次出现或余额/币种变化时写一行，不变不写。',
     true, 'not_client_read', null, 'EMPTY_IS_OK',
     '余额不变就不写行：没有新行 = 余额没变，不是停更。采集是否活着看同批写入的 raw.kapok_card_balance_latest（30 分钟）和 A14 kapok_balance。2026-12-14 K9 登记。',
     true, null, null),
    ('raw.kapok_wallet_snapshot', 'observed_at', interval '7 days', 'baota:rps_kapok_balance', 'diagnostic', 'Owner',
     'KAPOK 钱包可用余额历史，供回查。只追加：第一次出现或余额/币种/状态变化时写一行，不变不写。',
     true, 'not_client_read', null, 'EMPTY_IS_OK',
     '余额不变就不写行：没有新行 = 余额没变，不是停更。采集是否活着看同批写入的 raw.kapok_wallet_latest（30 分钟）和 A14 kapok_balance。2026-12-14 K9 登记。',
     true, null, null);

  -- ── ② money 表列注释 ─────────────────────────────────────────────
  comment on column raw.raw_kapok_card_txn.transaction_id is 'KAPOK 卡交易号（接口 transactionId），主键。同一笔交易状态变化时按 version 覆盖本行。';
  comment on column raw.raw_kapok_card_txn.card_id is 'KAPOK 卡 ID（接口 cardId），不是卡号。认号经 raw.kapok_card_note_history。';
  comment on column raw.raw_kapok_card_txn.transaction_type is '交易类型（接口 transactionType，转大写）：LOAD / UNLOAD / AUTHORIZATION / REVERSAL / REFUND。';
  comment on column raw.raw_kapok_card_txn.status is '交易状态（接口 transactionStatus.status，转大写）：APPROVED / DECLINED。下游只算 APPROVED。';
  comment on column raw.raw_kapok_card_txn.status_reason is '状态原因（接口 transactionStatus.reason），多为拒绝原因，可为空。';
  comment on column raw.raw_kapok_card_txn.transaction_amount_cents is '交易金额，单位：分，按交易币种 transaction_currency 计（接口 transactionAmount，兼容拼写 transationAmount）。可能是 MXN 等非美元，下游金额不取这一列。';
  comment on column raw.raw_kapok_card_txn.transaction_currency is '交易币种（接口 transactionCurrency）。';
  comment on column raw.raw_kapok_card_txn.billing_amount_cents is '记账金额，单位：分，按记账币种 billing_currency 计（接口 billingAmount）。下游（投影进万卡交易表、K8 卡成本、P146/P147）金额口径都取这一列 / 100。';
  comment on column raw.raw_kapok_card_txn.billing_currency is '记账币种（接口 billingCurrency），2026-12 实测全部为 USD。';
  comment on column raw.raw_kapok_card_txn.transaction_time is '交易时间（接口 transactionTime），timestamptz。';
  comment on column raw.raw_kapok_card_txn.merchant_description is '商户描述（接口 merchant.description）。';
  comment on column raw.raw_kapok_card_txn.merchant_mcc is '商户类别码 MCC（接口 merchant.mcc）。';
  comment on column raw.raw_kapok_card_txn.merchant_country is '商户国家（接口 merchant.location.country）。';
  comment on column raw.raw_kapok_card_txn.version is 'KAPOK 记录版本号（接口 version，缺省 0）。只接受 version 不小于现值且内容有变化的更新：按 version 只进不退。';
  comment on column raw.raw_kapok_card_txn.raw_json is '接口返回的原始记录。库级约束禁止含 verificationCode。';
  comment on column raw.raw_kapok_card_txn.source_host is '采集来源主机。库级约束只允许 api.kapokmumian.com，防止沙箱数据混入。';
  comment on column raw.raw_kapok_card_txn.first_seen_at is '本库第一次收到这笔交易的时间（落库时间）。A1 新鲜度按此列判断（ops.data_contract）。';
  comment on column raw.raw_kapok_card_txn.updated_at is '本行最后一次被覆盖的时间（version 不小于现值且内容变化时刷新）。';

  comment on column raw.raw_kapok_account_txn.transaction_id is 'KAPOK 账户流水号（接口 transactionId），主键。同一笔流水状态变化时按 version 覆盖本行。';
  comment on column raw.raw_kapok_account_txn.card_id is '关联的 KAPOK 卡 ID（接口 cardId）。接口返回 0 或空时存 NULL：入金、入金费、部分手续费等不挂在卡上。';
  comment on column raw.raw_kapok_account_txn.transaction_type is '流水类型（接口 transactionType，转大写），2026-12 实测：DEPOSIT / DEPOSIT_FEE / LOAD / UNLOAD / CARD_ISSUANCE_FEE / SMALL_TICKET_FEE。出现新类型时 P150 报 WARN。';
  comment on column raw.raw_kapok_account_txn.status_code is '流水状态（接口 transactionStatus.code，转大写）：SUCCESS / FAILED。下游只算 SUCCESS。';
  comment on column raw.raw_kapok_account_txn.status_reason is '状态原因（接口 transactionStatus.reason），可为空。';
  comment on column raw.raw_kapok_account_txn.amount_cents is '金额，单位：分（接口 transactionAmount，兼容拼写 transationAmount），按 currency 计；下游金额 = 本列 / 100。';
  comment on column raw.raw_kapok_account_txn.currency is '币种（接口 transactionCurrency），2026-12 实测全部为 USD。';
  comment on column raw.raw_kapok_account_txn.transaction_time is '流水时间（接口 transactionTime），timestamptz。';
  comment on column raw.raw_kapok_account_txn.version is 'KAPOK 记录版本号（接口 version，缺省 0）。只接受 version 不小于现值且内容有变化的更新：按 version 只进不退。';
  comment on column raw.raw_kapok_account_txn.raw_json is '接口返回的原始记录。库级约束禁止含 verificationCode。';
  comment on column raw.raw_kapok_account_txn.source_host is '采集来源主机。库级约束只允许 api.kapokmumian.com，防止沙箱数据混入。';
  comment on column raw.raw_kapok_account_txn.first_seen_at is '本库第一次收到这笔流水的时间（落库时间）。A1 新鲜度按此列判断（ops.data_contract）。';
  comment on column raw.raw_kapok_account_txn.updated_at is '本行最后一次被覆盖的时间（version 不小于现值且内容变化时刷新）。';

  comment on column raw.kapok_card_note_history.id is '自增主键。';
  comment on column raw.kapok_card_note_history.card_id is 'KAPOK 卡 ID（接口 cardId），不是卡号。';
  comment on column raw.kapok_card_note_history.mask_card_number is '掩码卡号（前 6 位 + ****** + 后 4 位），由接口 bin/last4 拼成；库级约束限定格式。拿不到 bin/last4 时为 NULL。';
  comment on column raw.kapok_card_note_history.card_note is '卡备注（去首尾空格，空串存 NULL）。认号函数按备注段把卡归到广告户。';
  comment on column raw.kapok_card_note_history.card_status_raw is '接口返回的卡状态（转大写），2026-12 实测：ACTIVE / CLOSED / PENDING。';
  comment on column raw.kapok_card_note_history.card_create_time_utc is 'KAPOK 开卡时间（UTC）。不参与 profile_hash；本段缺值时由后续观测补上。';
  comment on column raw.kapok_card_note_history.profile_hash is 'md5(卡 ID | 掩码卡号 | 备注 | 状态)。与当前段不同就结束当前段、开新段。';
  comment on column raw.kapok_card_note_history.valid_from is '本段生效时间（开段那次的观测时间）。';
  comment on column raw.kapok_card_note_history.valid_to is '本段失效时间（被新段取代那次的观测时间）；当前段为 NULL。';
  comment on column raw.kapok_card_note_history.is_current is '是否当前段。每张卡只能有一个当前段（唯一索引 kapok_note_one_current_uidx）。';
  comment on column raw.kapok_card_note_history.first_seen_at is '本段第一次被观测到的时间。';
  comment on column raw.kapok_card_note_history.last_seen_at is '本段最后一次被观测到的时间。采集每轮都刷新当前段（备注没变也刷）；A1 新鲜度和 A14 kapok_sync 证人都按此列判断。';
  comment on column raw.kapok_card_note_history.observed_source is '观测来源，默认 CARD_LIST_API（KAPOK card/list 接口）。';
  comment on column raw.kapok_card_note_history.source_host is '采集来源主机。库级约束只允许 api.kapokmumian.com，防止沙箱数据混入。';
  comment on column raw.kapok_card_note_history.created_at is '本行写入时间。';
  comment on column raw.kapok_card_note_history.updated_at is '本行最后一次更新时间（刷新 last_seen_at、补开卡时间、关段时更新）。';

  select count(*) into v_n
    from unnest(c_money) x
    join pg_attribute a on a.attrelid = x::regclass and a.attnum > 0 and not a.attisdropped
   where col_description(a.attrelid, a.attnum) is null;
  if v_n <> 0 then
    raise exception 'K9 中止：补完注释后仍有 % 列没有注释，全部回滚，什么都没改', v_n;
  end if;

  -- ── ③ 11 个 dtl 函数：收回 PUBLIC，原靠 PUBLIC 的合法角色改显式授权 ─────
  for i in 1 .. array_length(c_fns, 1) loop
    v_fn := c_fns[i]::regprocedure;
    execute format('grant execute on function %s to %s', v_fn,
                   (select string_agg(quote_ident(x), ', ') from unnest(c_keep) x));
    execute format('revoke execute on function %s from public', v_fn);

    select string_agg(case when a.grantee = 0 then 'PUBLIC' else a.grantee::regrole::text end, ',' order by case when a.grantee = 0 then 'PUBLIC' else a.grantee::regrole::text end)
      into v_got
      from pg_proc p, aclexplode(p.proacl) a where p.oid = v_fn;
    if v_got is distinct from (select string_agg(x, ',' order by x) from unnest(string_to_array(c_post, ',')) x) then
      raise exception 'K9 中止：% 改权限后是 %，不是预期，全部回滚，什么都没改', c_fns[i], v_got;
    end if;
    if has_function_privilege('anon', v_fn, 'execute') or has_function_privilege('authenticated', v_fn, 'execute') then
      raise exception 'K9 中止：% 改权限后 anon/authenticated 仍能执行，全部回滚，什么都没改', c_fns[i];
    end if;
    select string_agg(x, ',') into v_bad
      from unnest(c_usage) x
     where x not like 'pg\_%' and not has_function_privilege(x, v_fn, 'execute');
    if v_bad is not null then
      raise exception 'K9 中止：% 改权限后这些有 dtl 使用权的角色不能执行了（%），全部回滚，什么都没改', c_fns[i], v_bad;
    end if;
  end loop;

  -- ── 试跑 A1、A9、A9b（写入的断言记录全部回滚）───────────────────
  begin
    perform ops.assert_freshness(v_rid);
    perform ops.assert_truncation_risk(v_rid);
    perform ops.assert_fulltable_truncation(v_rid);
    select count(*) filter (where assertion = 'A1_freshness' and status = 'PASS'),
           count(*) filter (where assertion = 'A9_truncation_risk' and status = 'PASS'),
           string_agg(assertion || ':' || obj || '=' || status, ' ')
             filter (where status <> 'PASS' and assertion in ('A1_freshness', 'A9_truncation_risk', 'A9b_fulltable_truncation'))
      into v_n, v_m, v_s
      from ops.assertion_result where run_id = v_rid and obj = any (c_objs);
    raise exception 'K9_PROBE_ROLLBACK';
  exception when others then
    if sqlerrm <> 'K9_PROBE_ROLLBACK' then
      raise exception 'K9 中止：试跑断言出错（%），全部回滚，什么都没改', sqlerrm;
    end if;
  end;
  if v_n <> 7 or v_m <> 7 or v_s is not null then
    raise exception 'K9 中止：试跑结果不对（A1 PASS % 行应 7、A9 PASS % 行应 7，非 PASS：%），全部回滚，什么都没改', v_n, v_m, coalesce(v_s, '无');
  end if;

  -- B3（raw 层登记）、C8（money 层列注释）按它们的规则直接核对
  select string_agg(c.relname, ', ') into v_bad
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'raw' and c.relkind = 'r' and c.relname like '%kapok%'
     and not exists (select 1 from ops.data_contract d where d.obj = n.nspname || '.' || c.relname);
  if v_bad is not null then
    raise exception 'K9 中止：仍有 KAPOK 原始表没登记（%），全部回滚，什么都没改', v_bad;
  end if;
  if exists (select 1 from unnest(c_money) x where obj_description(x::regclass, 'pg_class') is null) then
    raise exception 'K9 中止：money 表缺表注释，全部回滚，什么都没改';
  end if;

  raise notice 'K9 完成：7 张 KAPOK 原始表已登记数据契约（试跑 A1/A9 全部 PASS），3 张 money 表 47 列注释已补，11 个 dtl 函数已收回 PUBLIC 执行权';
end
$k9$;

-- 自检（只读）：1 行，6 列应全部为 true
-- 若上面的 DO 块报错中止，这里会有 false，属正常，把 DO 块的报错发给开发者即可
select
  (select count(*) from ops.data_contract
    where obj in ('raw.raw_kapok_card_txn', 'raw.raw_kapok_account_txn', 'raw.kapok_card_note_history',
                  'raw.kapok_card_balance_latest', 'raw.kapok_wallet_latest',
                  'raw.kapok_card_balance_snapshot', 'raw.kapok_wallet_snapshot')
      and enabled and disposition_note like '%K9 登记%') = 7                                as "7张KAPOK表已登记契约",
  not exists (select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace
               where n.nspname = 'raw' and c.relkind = 'r'
                 and not exists (select 1 from ops.data_contract d where d.obj = n.nspname || '.' || c.relname)) as "raw层已全部登记",
  (select count(*) from pg_attribute a
    where a.attrelid in ('raw.raw_kapok_card_txn'::regclass, 'raw.raw_kapok_account_txn'::regclass, 'raw.kapok_card_note_history'::regclass)
      and a.attnum > 0 and not a.attisdropped and col_description(a.attrelid, a.attnum) is not null) = 47 as "47列注释已补",
  not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
               where n.nspname = 'dtl'
                 and (has_function_privilege('anon', p.oid, 'execute') or has_function_privilege('authenticated', p.oid, 'execute'))) as "anon和authenticated不能执行任何dtl函数",
  has_function_privilege('retool_reader', 'dtl.resolve_customer(text,text,date,integer)', 'execute')
  and has_function_privilege('fm_plan_ro', 'dtl.spend_from_date(date,boolean,date,boolean,boolean)', 'execute')
  and has_function_privilege('fm_service', 'dtl.spend_from_date(date,boolean,date,boolean,boolean)', 'execute')
  and has_function_privilege('fm_looker', 'dtl.spend_from_date(date,boolean,date,boolean,boolean)', 'execute')
  and has_function_privilege('fm_rps_app', 'dtl.replace_account_customer_history(jsonb)', 'execute')
  and has_function_privilege('service_role', 'dtl.norm_entity_name(text)', 'execute')                  as "合法角色执行权不变",
  not has_function_privilege('anon', 'dtl.replace_account_customer_history(jsonb)', 'execute')        as "写入函数已不对anon开放";
