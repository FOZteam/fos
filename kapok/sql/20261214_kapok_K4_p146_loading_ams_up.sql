-- =====================================================================
-- KAPOK 接入 · RPS 迁移 批次 K（K4）· P146 第④项 loading_unmapped 改为和 AMS 登记交叉比对
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 整份粘贴执行。只执行一次。
-- 时间：避开 UTC 01:00–01:45、05:00–05:50（自动对账），以及每小时 :20–:35（投影定时任务、断言跑批）。脚本会自己检查前两段。
--
-- 背景（2026-12-14 只读核对）：
--   P146 ④ 现在对「近 7 天有充值、归不了户」的 KAPOK 卡一律报 WARN。今天是 16 张卡、$1,795，
--   全部是备注没写账户号、AMS 也没登记的卡 —— 按 Owner 规则（备注没有「名称+账户号」的卡不算客户卡）不用理会，
--   但 WARN 天天亮，真正要处理的情况（7029/4853/4560：AMS 已分配给客户、备注没跟上）会被淹掉。
--
-- 改动（一个事务，只改 ops.assert_kapok_mapping(uuid) 的第④段，①②③ 每个字节不变）：
--   ④ loading_unmapped 只对「AMS 已把这张卡分配给客户」的卡报 WARN：
--     AMS 登记 = dtl.account_customer_history_synced（AMS 每小时整点同步过来的副本），条件全部满足：
--       deepsea = Kapok；payment_card（可能是「a, b」多个尾号）含这张卡的尾号；分配期 [assign_date, end_date] 覆盖充值日。
--     不比 BIN：AMS 的 card_type 是手填的，现网 4560、4853 实为 524964 卡却登记成 22346703，比 BIN 会漏掉真问题。
--     代价：KAPOK 现有 2 组同尾号卡，且都在 AMS 有登记；其中非客户卡若有归不了户的充值会误报 WARN（只会多报，不会漏报）。
--     现网回放：7029/4853/4560 当时归不了户的 6 笔充值全部能命中；今天 16 张、$1,795 的卡 0 张命中（④ 变 PASS）。
--   其他归不了户的卡不报，只在说明里写「另有 N 张 AMS 没登记、$X」（备注已写账户号却没绑上的，归 ① note_sync_backlog 报）。
--   AMS 副本超过 3 小时没同步（与 ops.assert_ams_sync_health 同一阈值）→ 本项 WARN，不给假 PASS。
--   新增一个局部变量 v_ign text（放「另有…」那句话）。
--   assertion / obj 名称、metric 含义（要处理的卡数）不变；属主/权限/SECURITY DEFINER/search_path 不变。
--
-- 回滚：20261214_kapok_K4_p146_loading_ams_down.sql。
-- =====================================================================
begin;

do $chk$
declare v_hm int := extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC');
begin
  if v_hm between 100 and 145 or v_hm between 500 and 550 then
    raise exception 'K4 中止：现在是 UTC %，在自动对账时段，请过了再执行', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
end
$chk$;

do $fix$
declare
  c_sig  text := 'ops.assert_kapok_mapping(uuid)';
  c_md5  text := '7a34cc803883a1e5f371be4411655e30';
  c_old1 text := $o$  v_s    text;
begin$o$;
  c_new1 text := $n$  v_s    text;
  v_ign  text;
begin$n$;
  c_old2 text := $o$  -- ④ 近 7 天有充值、但归不了户的 KAPOK 卡（读 dtl.v_kapok_cardflow_attributed，与卡台账同一出处）
  with u as (
    select a.card_id, sum(a.amount) as amt
    from dtl.v_kapok_cardflow_attributed a
    where a.transaction_type = 'LOAD' and a.ad_account_id is null
      and a.ledger_date > (now() at time zone 'UTC')::date - 7
    group by a.card_id
  )
  select count(*),
         left(string_agg('尾号' || right(coalesce(h.mask_card_number, ''), 4) || '（7天充值 $' || u.amt || '）', '，' order by u.amt desc), 300)
    into v_n, v_s
  from u
  left join raw.kapok_card_note_history h on h.card_id = u.card_id and h.is_current;

  insert into ops.assertion_result (run_id, assertion, obj, status, detail, metric)
  values (p_run_id, 'P146_kapok_mapping', 'loading_unmapped',
          case when v_n = 0 then 'PASS' else 'WARN' end,
          case when v_n = 0 then '近 7 天有充值的 KAPOK 卡都能归到广告户。'
               else format('%s 张 KAPOK 卡近 7 天有充值，但没有任何绑定 —— 这些钱进不了卡台账（dtl.v_account_ledger_daily）。'
                           '处理：在 KAPOK 后台把卡备注改成「名称+账户号」格式，绑定生成后会自动补算（第一段绑定之前的充值算给第一段的户）。样本：%s', v_n, v_s) end,
          v_n);$o$;
  c_new2 text := $n$  -- ④ 近 7 天有充值、归不了户，且 AMS 已把这张卡分配给客户（读 dtl.v_kapok_cardflow_attributed，与卡台账同一出处）
  --    2026-12-14 K4：只报 AMS 有登记的卡。备注没写账户号、AMS 也没登记的卡按 Owner 规则不算客户卡，只在说明里计数。
  --    AMS 登记 = dtl.account_customer_history_synced（每小时整点同步）：deepsea=Kapok、payment_card 含尾号、
  --    分配期覆盖充值日（不比 BIN：AMS card_type 手填不可靠）。副本超过 3 小时没同步 → WARN（与 ops.assert_ams_sync_health 同阈值）。
  with a as (
    select 'act_' || s.ads_id as acct,
           string_to_array(regexp_replace(coalesce(s.payment_card, ''), '\s', '', 'g'), ',') as l4s,
           s.assign_date::date as d0,
           s.end_date::date as d1
    from dtl.account_customer_history_synced s
    where s.deepsea ilike 'kapok'
  ), u as (
    select f.card_id, f.ledger_date, f.amount
    from dtl.v_kapok_cardflow_attributed f
    where f.transaction_type = 'LOAD' and f.ad_account_id is null
      and f.ledger_date > (now() at time zone 'UTC')::date - 7
  ), j as (
    select u.card_id,
           sum(u.amount) as amt,
           max(right(coalesce(h.mask_card_number, ''), 4)) as l4,
           string_agg(distinct x.acct, '/') as ams_acct
    from u
    left join raw.kapok_card_note_history h on h.card_id = u.card_id and h.is_current
    left join lateral (
      select string_agg(distinct a.acct, '/') as acct
      from a
      where right(coalesce(h.mask_card_number, ''), 4) = any(a.l4s)
        and a.d0 <= u.ledger_date
        and (a.d1 is null or a.d1 >= u.ledger_date)
    ) x on true
    group by u.card_id
  )
  select count(*) filter (where j.ams_acct is not null),
         left(string_agg('尾号' || j.l4 || '→AMS ' || j.ams_acct || '（7天充值 $' || j.amt || '）', '，' order by j.amt desc)
                filter (where j.ams_acct is not null), 300),
         case when count(*) filter (where j.ams_acct is null) > 0
              then format('（另有 %s 张卡 AMS 没有登记，近 7 天充值 $%s，按规则不算客户卡，不报；其中备注已写账户号的由本断言 note_sync_backlog 那项负责。）',
                          count(*) filter (where j.ams_acct is null), sum(j.amt) filter (where j.ams_acct is null))
              else '' end
    into v_n, v_s, v_ign
  from j;

  insert into ops.assertion_result (run_id, assertion, obj, status, detail, metric)
  values (p_run_id, 'P146_kapok_mapping', 'loading_unmapped',
          case when coalesce((select max(s.synced_at) from dtl.account_customer_history_synced s), '-infinity') < now() - interval '3 hours' then 'WARN'
               when v_n = 0 then 'PASS' else 'WARN' end,
          case when coalesce((select max(s.synced_at) from dtl.account_customer_history_synced s), '-infinity') < now() - interval '3 hours'
                 then 'AMS 登记副本（dtl.account_customer_history_synced）超过 3 小时没同步，没法和 AMS 交叉比对，本项不给 PASS。'
                      '先看 ops.assert_ams_sync_health。' || v_ign
               when v_n = 0 then '近 7 天有充值、归不了户的 KAPOK 卡里，没有 AMS 已分配给客户的卡。' || v_ign
               else format('%s 张 KAPOK 卡 AMS 已分配给客户、近 7 天有充值，但没有绑定 —— 这些钱进不了卡台账（dtl.v_account_ledger_daily）。'
                           '处理：在 KAPOK 后台把卡备注改成「名称+AMS 登记的账户号」，绑定生成后会自动补算（第一段绑定之前的充值算给第一段的户）。'
                           '按尾号比对，同尾号的非客户卡可能误报。样本：%s', v_n, v_s) || v_ign end,
          v_n);$n$;
  v text; h int; i int;
  a_old text[]; a_new text[];
begin
  v := pg_get_functiondef(c_sig::regprocedure);
  if md5(v) <> c_md5 then
    raise exception 'K4 中止：P146 现行指纹 % 与核对时的 % 不同，请让开发者重新核对', md5(v), c_md5;
  end if;
  a_old := array[c_old1, c_old2];
  a_new := array[c_new1, c_new2];
  for i in 1..2 loop
    a_old[i] := replace(a_old[i], E'\r\n', E'\n');   -- 脚本粘贴时可能带 CRLF（Windows 编辑器），先统一成 LF
    a_new[i] := replace(a_new[i], E'\r\n', E'\n');
    if position(E'\r\n' in v) > 0 then
      a_old[i] := replace(a_old[i], E'\n', E'\r\n');
      a_new[i] := replace(a_new[i], E'\n', E'\r\n');
    end if;
    h := (length(v) - length(replace(v, a_old[i], ''))) / length(a_old[i]);
    if h <> 1 then
      raise exception 'K4 中止：P146 第 % 处锚点出现 % 次（应为 1），什么都没改', i, h;
    end if;
    v := replace(v, a_old[i], a_new[i]);
  end loop;
  execute v;
end
$fix$;

-- 自检（全部应为 true）
select * from (values
  ('1 P146 ④ 已读 AMS 登记',
     position('dtl.account_customer_history_synced' in pg_get_functiondef('ops.assert_kapok_mapping(uuid)'::regprocedure)) > 0
     and position('v_ign' in pg_get_functiondef('ops.assert_kapok_mapping(uuid)'::regprocedure)) > 0),
  ('2 ①②③ 未动',
     position('note_sync_backlog' in pg_get_functiondef('ops.assert_kapok_mapping(uuid)'::regprocedure)) > 0
     and position('spending_unmapped' in pg_get_functiondef('ops.assert_kapok_mapping(uuid)'::regprocedure)) > 0
     and position('same_last4_dual' in pg_get_functiondef('ops.assert_kapok_mapping(uuid)'::regprocedure)) > 0),
  ('3 SECURITY DEFINER 不变',
     (select p.prosecdef from pg_proc p where p.oid = 'ops.assert_kapok_mapping(uuid)'::regprocedure)),
  ('4 新指纹 dd55c59b',
     md5(pg_get_functiondef('ops.assert_kapok_mapping(uuid)'::regprocedure)) = 'dd55c59b6fb8a7cad1949de2a06c886d')
) t(check_item, ok);

commit;
