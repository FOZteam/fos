-- =====================================================================
-- KAPOK 接入 · RPS 迁移 批次 K（K1）· 回滚
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 整份粘贴执行。
-- 时间：避开 UTC 01:00–01:45、05:00–05:50，以及每小时 :20–:35。
-- 做什么（一个事务）：
--   1) 投影器、P147 逐处反向替换；替换后的指纹必须等于 K1 之前的指纹（9ed09d11… / f64f0617…），否则什么都不改；
--   2) 删除 ops.kapok_reversal_pairs()；
--   3) 跑一轮投影：约 96 小时释放的冲正重新算作配不上（P147 ⑤ 回到 WARN）；
--      被 K1 撤掉的 CLEARING（有 Meta 同额扣款佐证的 ≤ $1 授权）会按旧规则重新生成。
-- =====================================================================
begin;

do $chk$
declare v_hm int := extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC');
begin
  if v_hm between 100 and 145 or v_hm between 500 and 550 then
    raise exception 'K1 回滚中止：现在是 UTC %，在自动对账时段，请过了再执行', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
  if to_regprocedure('ops.kapok_reversal_pairs()') is null then
    raise exception 'K1 回滚中止：ops.kapok_reversal_pairs() 不存在（K1 没执行过？）';
  end if;
end
$chk$;

-- 1a) 投影器
do $fix$
declare
  c_sig  text := 'ops.kapok_txn_projection_run(boolean,boolean)';
  c_md5  text := '9f4d0c6b14eac69ee0d79ee378468bd9';   -- K1 之后的指纹
  c_orig text := '9ed09d11d708093aee79e94de8bcc3dc';   -- K1 之前的指纹，回滚结果必须等于它
  c_old1 text := $o$  -- 冲正配对：唯一出处 ops.kapok_reversal_pairs()（2026-12-12 K1：24 小时同商户，或约 96 小时后授权到期释放）
  create temp table kp_rev on commit drop as
  select p.rev_id, p.auth_id
  from ops.kapok_reversal_pairs() p;$o$;
  c_new1 text := $n$  -- 冲正配对：同卡、同金额、同商户、24 小时内最近一笔 APPROVED 授权；一笔授权只配一笔冲正（最早的那笔）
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
  order by p.auth_id, p.rt, p.rev_id;$n$;
  v text; h int; i int;
  a_old text[] := array[c_old1];
  a_new text[] := array[c_new1];
begin
  v := pg_get_functiondef(c_sig::regprocedure);
  if md5(v) <> c_md5 then
    raise exception 'K1 回滚中止：% 现行指纹 % 与 K1 之后的 % 不同，请让开发者重新核对', c_sig, md5(v), c_md5;
  end if;
  for i in 1..array_length(a_old, 1) loop
    a_old[i] := replace(a_old[i], E'\r\n', E'\n');   -- 脚本粘贴时可能带 CRLF（Windows 编辑器），先统一成 LF
    a_new[i] := replace(a_new[i], E'\r\n', E'\n');
    if position(E'\r\n' in v) > 0 then
      a_old[i] := replace(a_old[i], E'\n', E'\r\n');
      a_new[i] := replace(a_new[i], E'\n', E'\r\n');
    end if;
    h := (length(v) - length(replace(v, a_old[i], ''))) / length(a_old[i]);
    if h <> 1 then
      raise exception 'K1 回滚中止：% 第 % 处锚点出现 % 次（应为 1）', c_sig, i, h;
    end if;
    v := replace(v, a_old[i], a_new[i]);
  end loop;
  if md5(v) <> c_orig then
    raise exception 'K1 回滚中止：% 反向替换后的指纹 % 不等于 K1 之前的 %', c_sig, md5(v), c_orig;
  end if;
  execute v;
end
$fix$;

-- 1b) P147
do $fix$
declare
  c_sig  text := 'ops.assert_kapok_projection_parity(uuid)';
  c_md5  text := '467dfe7529a74eba2c5c7142f0d1535c';   -- K1 之后的指纹
  c_orig text := 'f64f061769f97268d320748dab356ee7';   -- K1 之前的指纹，回滚结果必须等于它
  c_old1 text := $o$    and not exists (select 1 from ops.kapok_reversal_pairs() k where k.rev_id = r.transaction_id);$o$;
  c_new1 text := $n$    and not exists (select 1 from raw.raw_kapok_card_txn a
                    where a.card_id = r.card_id and a.transaction_type = 'AUTHORIZATION' and a.status = 'APPROVED'
                      and a.billing_amount_cents = r.billing_amount_cents
                      and a.merchant_description is not distinct from r.merchant_description
                      and a.transaction_time <= r.transaction_time
                      and a.transaction_time >  r.transaction_time - interval '24 hours');$n$;
  c_old2 text := $o$'近 30 天 KAPOK 冲正都配上了授权（24 小时内同卡同额同商户，或约 96 小时后授权到期释放）。'$o$;
  c_new2 text := $n$'近 30 天 KAPOK 冲正都配上了 24 小时内同卡同额同商户的授权。'$n$;
  c_old3 text := $o$'%s 笔 KAPOK 冲正配不上授权（规则：24 小时内同卡同额同商户，或约 96 小时后授权到期释放；可能是部分冲正、跨天冲正，或 KAPOK 改了释放时长），'$o$;
  c_new3 text := $n$'%s 笔 KAPOK 冲正找不到同卡同额同商户的授权（可能是部分冲正或跨天冲正），'$n$;
  c_old4 text := $o$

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
$function$$o$;
  c_new4 text := $n$
end
$function$$n$;
  v text; h int; i int;
  a_old text[] := array[c_old1, c_old2, c_old3, c_old4];
  a_new text[] := array[c_new1, c_new2, c_new3, c_new4];
begin
  v := pg_get_functiondef(c_sig::regprocedure);
  if md5(v) <> c_md5 then
    raise exception 'K1 回滚中止：% 现行指纹 % 与 K1 之后的 % 不同，请让开发者重新核对', c_sig, md5(v), c_md5;
  end if;
  for i in 1..array_length(a_old, 1) loop
    a_old[i] := replace(a_old[i], E'\r\n', E'\n');   -- 脚本粘贴时可能带 CRLF（Windows 编辑器），先统一成 LF
    a_new[i] := replace(a_new[i], E'\r\n', E'\n');
    if position(E'\r\n' in v) > 0 then
      a_old[i] := replace(a_old[i], E'\n', E'\r\n');
      a_new[i] := replace(a_new[i], E'\n', E'\r\n');
    end if;
    h := (length(v) - length(replace(v, a_old[i], ''))) / length(a_old[i]);
    if h <> 1 then
      raise exception 'K1 回滚中止：% 第 % 处锚点出现 % 次（应为 1）', c_sig, i, h;
    end if;
    v := replace(v, a_old[i], a_new[i]);
  end loop;
  if md5(v) <> c_orig then
    raise exception 'K1 回滚中止：% 反向替换后的指纹 % 不等于 K1 之前的 %', c_sig, md5(v), c_orig;
  end if;
  execute v;
end
$fix$;

comment on function ops.kapok_txn_projection_run(boolean, boolean) is
  '2026-12-10 KAPOK D2：把 raw.raw_kapok_card_txn 投影进 raw.raw_onecard_transactions（merchant_id=KAPOK:PROD，txn_no KAPOK:A|C|R:<id>，id≥9e12）。'
  '规则见 kapok/sql/20261210_kapok_D2_txn_projector_up.sql 头部。p_dry_run=true 只算不写。'
  '｜2026-12-10 D3 修复：CLEARING 只投 UTC 日期已过去的交易（当天只有 AUTH），让对账「就近让位」能看到清算日的自家账单。';

-- 2) 删除配对函数（此时已没有对象引用它）
drop function ops.kapok_reversal_pairs();

-- 3) 跑一轮投影
select ops.kapok_txn_projection_run(false, false) as projection_result;

commit;

-- 执行后核对（只读）—— 期望 3 行 ok 全是 true
select obj, ok from (values
  ('1 projector restored',  md5(pg_get_functiondef('ops.kapok_txn_projection_run(boolean,boolean)'::regprocedure)) = '9ed09d11d708093aee79e94de8bcc3dc'),
  ('2 P147 restored',       md5(pg_get_functiondef('ops.assert_kapok_projection_parity(uuid)'::regprocedure)) = 'f64f061769f97268d320748dab356ee7'),
  ('3 pairs function gone', to_regprocedure('ops.kapok_reversal_pairs()') is null)
) v(obj, ok);
