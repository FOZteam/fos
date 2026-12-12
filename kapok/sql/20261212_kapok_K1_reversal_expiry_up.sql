-- =====================================================================
-- KAPOK 接入 · RPS 迁移 批次 K（K1）· 冲正配对补「约 96 小时授权到期释放」规则
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 整份粘贴执行。只执行一次。
-- 时间：避开 UTC 01:00–01:45、05:00–05:50（自动对账），以及每小时 :20–:35（投影定时任务 :23/:29、断言 :30）。脚本会自己检查前两段。
--
-- 背景（2026-12-12 只读核对）：
--   P147「冲正配不上授权」报 15 笔 WARN。15 笔全是 $1.00 冲正：Meta 绑卡验证的 $1 授权没有被请款，
--   KAPOK 在 96 小时（误差 ≤ 51 秒）后自动释放，发一笔 REVERSAL。早于 4 天的 $1 已批准授权 14/14 都这样。
--   原配对规则（24 小时内、同卡同额同商户描述）配不上它们：时间差 96 小时，商户描述也常不同
--   （授权 FACEBK *xxxx / METAPAY*xxxx，冲正 FACEBOOK.COM*ADS / FACEBOOK.COM）。
--   金额影响：这 15 笔授权都没有生成 CLEARING（≤ $1 且无 Meta 同额扣款），card_payment_net 没有多算。
--   但以后若某笔已被当作扣款（有 CLEARING）的授权在 96 小时后被释放，原规则不会撤掉那笔 CLEARING。
--
-- 改动（一个事务）：
--   1) 新函数 ops.kapok_reversal_pairs()：冲正配对的唯一出处，投影器和 P147 都调它。
--        规则 1（原规则，逐字不变）：同卡、同额、同商户描述、24 小时内最近一笔 APPROVED 授权；一笔授权只配最早那笔冲正。
--        规则 2（新）：规则 1 没配上的冲正，配同卡、同额、时间在冲正前 95.5~96.5 小时的 APPROVED 授权，
--                     取最接近 96 小时的一笔；商户描述不要求一致；已被规则 1 配走的授权不再配；一笔授权只配一笔冲正。
--        注意：不能用「找最近一笔同额授权」——卡 a1688e 有两笔 $1 授权，冲正属于 96 小时前那笔（没有 CLEARING），
--              最近那笔有 CLEARING，配错会删掉一笔真扣款。规则 2 只认 96 小时窗口。
--   2) 投影器 ops.kapok_txn_projection_run：kp_rev 改为读 1)（只替换这一段，其余每个字节不变）。
--   3) 断言 P147 ops.assert_kapok_projection_parity：
--        ⑤ unpaired_reversal 改为读 1)（与投影器同一出处，不会再各算各的）；
--        新增 ⑥ reversed_auth_cleared（FAIL）：已配上冲正的授权仍有 CLEARING 行 —— 唯一会多算扣款的情形。
--           只看入库超 2 小时的冲正（给投影器一轮时间去撤 CLEARING）。
--   4) 立刻跑一轮投影（按 2026-12-12 核对，预期不改动任何已投影行，unpaired_reversals 由 15 变 0）。
--
-- 长期闭环：KAPOK 若改了释放时长，规则 2 配不上 → P147 ⑤ 重新 WARN → 人工看；配上了但 CLEARING 没撤 → ⑥ FAIL。
--   被撤掉的 CLEARING 若在 ≤ 上海今天-7 的日期，投影器照旧写回填队列；更近的日期由每天的对账重跑覆盖。
-- 回滚：20261212_kapok_K1_reversal_expiry_down.sql。
-- =====================================================================
begin;

do $chk$
declare v_hm int := extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC');
begin
  if v_hm between 100 and 145 or v_hm between 500 and 550 then
    raise exception 'K1 中止：现在是 UTC %，在自动对账时段，请过了再执行', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
  if to_regprocedure('ops.kapok_reversal_pairs()') is not null then
    raise exception 'K1 中止：ops.kapok_reversal_pairs() 已存在（K1 执行过？），请让开发者核对';
  end if;
end
$chk$;

-- ---------------------------------------------------------------------
-- 1) 冲正配对的唯一出处
-- ---------------------------------------------------------------------
create function ops.kapok_reversal_pairs()
returns table(rev_id text, auth_id text, pair_rule text)
language sql
stable
security definer
set search_path = ''
as $function$
  with rev as (
    select r.transaction_id, r.card_id, r.billing_amount_cents, r.merchant_description, r.transaction_time
    from raw.raw_kapok_card_txn r
    where r.transaction_type = 'REVERSAL' and r.status = 'APPROVED' and r.billing_amount_cents > 0
  ), auth as (
    select a.transaction_id, a.card_id, a.billing_amount_cents, a.merchant_description, a.transaction_time
    from raw.raw_kapok_card_txn a
    where a.transaction_type = 'AUTHORIZATION' and a.status = 'APPROVED'
  ), p1 as (
    -- 规则 1：24 小时内同卡同额同商户描述的最近一笔授权；一笔授权只配最早那笔冲正
    select distinct on (x.auth_id) x.rev_id, x.auth_id
    from (
      select r.transaction_id as rev_id, a.transaction_id as auth_id, r.transaction_time as rt
      from rev r
      cross join lateral (
        select a.transaction_id
        from auth a
        where a.card_id = r.card_id
          and a.billing_amount_cents = r.billing_amount_cents
          and a.merchant_description is not distinct from r.merchant_description
          and a.transaction_time <= r.transaction_time
          and a.transaction_time >  r.transaction_time - interval '24 hours'
        order by a.transaction_time desc, a.transaction_id
        limit 1) a
    ) x
    order by x.auth_id, x.rt, x.rev_id
  ), p2 as (
    -- 规则 2：约 96 小时后的授权到期释放；商户描述不要求一致；只认 95.5~96.5 小时窗口
    select distinct on (x.auth_id) x.rev_id, x.auth_id
    from (
      select r.transaction_id as rev_id, a.transaction_id as auth_id, r.transaction_time as rt
      from rev r
      cross join lateral (
        select a.transaction_id
        from auth a
        where a.card_id = r.card_id
          and a.billing_amount_cents = r.billing_amount_cents
          and a.transaction_time between r.transaction_time - interval '96 hours 30 minutes'
                                     and r.transaction_time - interval '95 hours 30 minutes'
          and not exists (select 1 from p1 where p1.auth_id = a.transaction_id)
        order by pg_catalog.abs(extract(epoch from (r.transaction_time - a.transaction_time)) - 345600), a.transaction_id
        limit 1) a
      where not exists (select 1 from p1 where p1.rev_id = r.transaction_id)
    ) x
    order by x.auth_id, x.rt, x.rev_id
  )
  select p1.rev_id, p1.auth_id, '24H_SAME_MERCHANT'::text from p1
  union all
  select p2.rev_id, p2.auth_id, '96H_AUTH_EXPIRY'::text from p2
$function$;

revoke all on function ops.kapok_reversal_pairs() from public, anon, authenticated, service_role, fm_rps_app;
comment on function ops.kapok_reversal_pairs() is
  '2026-12-12 KAPOK K1：KAPOK 冲正↔授权配对的唯一出处（投影器 kp_rev 与 P147 ⑤⑥ 共用）。'
  '规则 1：24 小时内同卡同额同商户描述；规则 2：约 96 小时后授权到期释放（95.5~96.5 小时，商户描述不限）。'
  '详见 kapok/sql/20261212_kapok_K1_reversal_expiry_up.sql 头部。';

-- ---------------------------------------------------------------------
-- 2) 投影器：kp_rev 改读 1)
--    生产定义是 CRLF 换行：锚点与新文本按现行定义的换行方式转换，其余字节不变。
-- ---------------------------------------------------------------------
do $fix$
declare
  c_sig text := 'ops.kapok_txn_projection_run(boolean,boolean)';
  c_md5 text := '9ed09d11d708093aee79e94de8bcc3dc';
  c_old text := $o$  -- 冲正配对：同卡、同金额、同商户、24 小时内最近一笔 APPROVED 授权；一笔授权只配一笔冲正（最早的那笔）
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
  order by p.auth_id, p.rt, p.rev_id;$o$;
  c_new text := $n$  -- 冲正配对：唯一出处 ops.kapok_reversal_pairs()（2026-12-12 K1：24 小时同商户，或约 96 小时后授权到期释放）
  create temp table kp_rev on commit drop as
  select p.rev_id, p.auth_id
  from ops.kapok_reversal_pairs() p;$n$;
  v text; h int;
begin
  v := pg_get_functiondef(c_sig::regprocedure);
  if md5(v) <> c_md5 then
    raise exception 'K1 中止：投影器现行指纹 % 与核对时的 % 不同，请让开发者重新核对', md5(v), c_md5;
  end if;
  c_old := replace(c_old, E'\r\n', E'\n');   -- 脚本粘贴时可能带 CRLF（Windows 编辑器），先统一成 LF
  c_new := replace(c_new, E'\r\n', E'\n');
  if position(E'\r\n' in v) > 0 then
    c_old := replace(c_old, E'\n', E'\r\n');
    c_new := replace(c_new, E'\n', E'\r\n');
  end if;
  h := (length(v) - length(replace(v, c_old, ''))) / length(c_old);
  if h <> 1 then
    raise exception 'K1 中止：投影器锚点出现 % 次（应为 1）', h;
  end if;
  execute replace(v, c_old, c_new);
end
$fix$;

comment on function ops.kapok_txn_projection_run(boolean, boolean) is
  '2026-12-10 KAPOK D2：把 raw.raw_kapok_card_txn 投影进 raw.raw_onecard_transactions（merchant_id=KAPOK:PROD，txn_no KAPOK:A|C|R:<id>，id≥9e12）。'
  '规则见 kapok/sql/20261210_kapok_D2_txn_projector_up.sql 头部。p_dry_run=true 只算不写。'
  '｜2026-12-10 D3 修复：CLEARING 只投 UTC 日期已过去的交易（当天只有 AUTH），让对账「就近让位」能看到清算日的自家账单。'
  '｜2026-12-12 K1：冲正配对改读 ops.kapok_reversal_pairs()（补约 96 小时授权到期释放）。';

-- ---------------------------------------------------------------------
-- 3) P147：⑤ 改读 1)，新增 ⑥
-- ---------------------------------------------------------------------
do $fix$
declare
  c_sig  text := 'ops.assert_kapok_projection_parity(uuid)';
  c_md5  text := 'f64f061769f97268d320748dab356ee7';
  c_old1 text := $o$    and not exists (select 1 from raw.raw_kapok_card_txn a
                    where a.card_id = r.card_id and a.transaction_type = 'AUTHORIZATION' and a.status = 'APPROVED'
                      and a.billing_amount_cents = r.billing_amount_cents
                      and a.merchant_description is not distinct from r.merchant_description
                      and a.transaction_time <= r.transaction_time
                      and a.transaction_time >  r.transaction_time - interval '24 hours');$o$;
  c_new1 text := $n$    and not exists (select 1 from ops.kapok_reversal_pairs() k where k.rev_id = r.transaction_id);$n$;
  c_old2 text := $o$'近 30 天 KAPOK 冲正都配上了 24 小时内同卡同额同商户的授权。'$o$;
  c_new2 text := $n$'近 30 天 KAPOK 冲正都配上了授权（24 小时内同卡同额同商户，或约 96 小时后授权到期释放）。'$n$;
  c_old3 text := $o$'%s 笔 KAPOK 冲正找不到同卡同额同商户的授权（可能是部分冲正或跨天冲正），'$o$;
  c_new3 text := $n$'%s 笔 KAPOK 冲正配不上授权（规则：24 小时内同卡同额同商户，或约 96 小时后授权到期释放；可能是部分冲正、跨天冲正，或 KAPOK 改了释放时长），'$n$;
  c_old4 text := $o$
end
$function$$o$;
  c_new4 text := $n$

  -- ⑥ 已配上冲正的授权仍有 CLEARING（会多算扣款）；只看入库超 2 小时的冲正，给投影器一轮时间撤掉
  select count(*), pg_catalog.left(pg_catalog.string_agg(t.txn_no, '，'), 300)
    into v_n, v_s
  from ops.kapok_reversal_pairs() k
  join raw.raw_kapok_card_txn r on r.transaction_id = k.rev_id
  join raw.raw_onecard_transactions t on t.id >= 9000000000000 and t.txn_no = 'KAPOK:C:' || k.auth_id
  where r.first_seen_at < pg_catalog.now() - interval '2 hours';
  insert into ops.assertion_result (run_id, assertion, obj, status, detail, metric)
  values (p_run_id, 'P147_kapok_projection', 'reversed_auth_cleared',
          case when v_n = 0 then 'PASS' else 'FAIL' end,
          case when v_n = 0 then '已被冲正（含约 96 小时授权到期释放）的 KAPOK 授权都没有 CLEARING 行。'
               else pg_catalog.format('%s 笔已被冲正的 KAPOK 授权仍有 CLEARING 行，card_payment_net 多算。'
                                      '看心跳 kapok_txn_projector 是否 FAILED，或手动跑 select ops.kapok_txn_projection_run(true, true) 看差异。样本：%s', v_n, v_s) end,
          v_n);
end
$function$$n$;
  v text; h int; i int;
  a_old text[]; a_new text[];
begin
  v := pg_get_functiondef(c_sig::regprocedure);
  if md5(v) <> c_md5 then
    raise exception 'K1 中止：P147 现行指纹 % 与核对时的 % 不同，请让开发者重新核对', md5(v), c_md5;
  end if;
  a_old := array[c_old1, c_old2, c_old3, c_old4];
  a_new := array[c_new1, c_new2, c_new3, c_new4];
  for i in 1..4 loop
    a_old[i] := replace(a_old[i], E'\r\n', E'\n');   -- 脚本粘贴时可能带 CRLF（Windows 编辑器），先统一成 LF
    a_new[i] := replace(a_new[i], E'\r\n', E'\n');
    if position(E'\r\n' in v) > 0 then
      a_old[i] := replace(a_old[i], E'\n', E'\r\n');
      a_new[i] := replace(a_new[i], E'\n', E'\r\n');
    end if;
    h := (length(v) - length(replace(v, a_old[i], ''))) / length(a_old[i]);
    if h <> 1 then
      raise exception 'K1 中止：P147 第 % 处锚点出现 % 次（应为 1）', i, h;
    end if;
    v := replace(v, a_old[i], a_new[i]);
  end loop;
  execute v;
end
$fix$;

-- ---------------------------------------------------------------------
-- 4) 跑一轮投影
-- ---------------------------------------------------------------------
select ops.kapok_txn_projection_run(false, false) as projection_result;

commit;

-- 执行后核对（只读）—— 期望 6 行 ok 全是 true
select obj, ok, detail from (values
  ('1 pairs function',
     to_regprocedure('ops.kapok_reversal_pairs()') is not null, null),
  ('2 projector reads pairs',
     position('ops.kapok_reversal_pairs()' in pg_get_functiondef('ops.kapok_txn_projection_run(boolean,boolean)'::regprocedure)) > 0
     and position('a.merchant_description is not distinct from r.merchant_description' in pg_get_functiondef('ops.kapok_txn_projection_run(boolean,boolean)'::regprocedure)) = 0, null),
  ('3 P147 reads pairs and has check 6',
     position('ops.kapok_reversal_pairs()' in pg_get_functiondef('ops.assert_kapok_projection_parity(uuid)'::regprocedure)) > 0
     and position('reversed_auth_cleared' in pg_get_functiondef('ops.assert_kapok_projection_parity(uuid)'::regprocedure)) > 0, null),
  ('4 no unpaired reversal',
     not exists (select 1 from raw.raw_kapok_card_txn r
                 where r.transaction_type = 'REVERSAL' and r.status = 'APPROVED' and r.billing_amount_cents > 0
                   and not exists (select 1 from ops.kapok_reversal_pairs() k where k.rev_id = r.transaction_id)),
     (select count(*)::text || ' 笔冲正已配对' from ops.kapok_reversal_pairs())),
  ('5 no cleared auth among paired',
     not exists (select 1 from ops.kapok_reversal_pairs() k
                 join raw.raw_onecard_transactions t on t.id >= 9000000000000 and t.txn_no = 'KAPOK:C:' || k.auth_id), null),
  ('6 projector dry run clean',
     (ops.kapok_txn_projection_run(false, true) ->> 'unpaired_reversals')::int = 0,
     ops.kapok_txn_projection_run(false, true)::text)
) v(obj, ok, detail);
