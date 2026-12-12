-- =====================================================================
-- KAPOK 接入 · RPS 迁移 批次 K（K2）· KAPOK 卡的充值 / 退回进内部卡台账 dtl.v_account_ledger_daily
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 整份粘贴执行。只执行一次。
-- 时间：避开 UTC 01:00–01:45、05:00–05:50，以及每小时 :20–:35。脚本会自己检查前两段。
--
-- 背景（2026-12-12 只读核对）：
--   dtl.v_account_ledger_daily 是按广告户的「卡平台内部台账」（不是客户对账单：客户对账单只看客户钱包流水与 Meta 消费，
--   69 个依赖对象都不读卡平台数据，KAPOK 户的消费已经完整在客户对账单里）。
--   台账的充值读 fact_onecard_financial_daily.recharge_amount；KAPOK 的 LOAD / UNLOAD 不投影进万卡交易表（D2 设计，
--   否则 fm.v_onecard_recharge_txn 会重复计、对账的卡余额口径会乱），所以 KAPOK 户在台账里「扣款有、充值为 0」，
--   dtl.v_account_funding_gap 的 card_funded / card_left 对这些户不对。
--
-- 改动（一个事务；对账、事实表、投影器一行不动）：
--   1) 新视图 dtl.v_kapok_cardflow_attributed：每笔 KAPOK 充值（LOAD）/ 退回（UNLOAD）归到哪个广告户 —— 唯一出处。
--        来源 raw.raw_kapok_card_txn（APPROVED、USD 记账、金额 > 0、2026-12-07 起，UTC 日切，金额 = billing_amount_cents/100）。
--        归户：public.card_account_mapping 中按日期生效的那段（与 fact 的归户方式一致）；
--              卡在第一段映射生效之前的充值/退回，算给第一段映射的户（那时卡还没有别的主人）；
--              同一天有多段映射重叠时只取一段（effective_from 最晚、id 最小），不重复计。
--        归不了户（卡至今没有映射）的行 ad_account_id 为空，留给 P146 ④ 报警。
--   2) dtl.v_account_ledger_daily：加一段读 1) 的 KAPOK 充值 / 退回：
--        recharge_amount += KAPOK 充值；card_return_out += KAPOK 退回；deposits_net 随之变化。
--        列名、列序、列类型都不变（CREATE OR REPLACE VIEW 会强制检查），属主 / 权限 / 下游视图不变。
--        开卡费、入金费、小额费不进（Owner 2026-12-12 定）；客户成本口径不变。
--   3) P146 ops.assert_kapok_mapping 新增 ④ loading_unmapped（WARN）：近 7 天有充值、但归不了户的 KAPOK 卡（读 1)）。
--
-- 下游（只读核对过）：v_account_funding_gap 的 card_funded / card_left / source 会变（这是要的）；
--   v_return_basis、v_return_gap_review、v_revenue_monthly 只用 clearing / card_payment_net，数字不变。
-- 回滚：20261212_kapok_K2_ledger_cardflow_down.sql。
-- =====================================================================
begin;

do $chk$
declare v_hm int := extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC');
begin
  if v_hm between 100 and 145 or v_hm between 500 and 550 then
    raise exception 'K2 中止：现在是 UTC %，在自动对账时段，请过了再执行', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
  if to_regclass('dtl.v_kapok_cardflow_attributed') is not null then
    raise exception 'K2 中止：dtl.v_kapok_cardflow_attributed 已存在（K2 执行过？），请让开发者核对';
  end if;
  if md5(pg_get_viewdef('dtl.v_account_ledger_daily'::regclass)) <> '2c360148b2d3bf41e48b29a8b6b88a1f' then
    raise exception 'K2 中止：dtl.v_account_ledger_daily 现行指纹 % 与核对时不同，请让开发者重新核对',
      md5(pg_get_viewdef('dtl.v_account_ledger_daily'::regclass));
  end if;
end
$chk$;

-- ---------------------------------------------------------------------
-- 1) KAPOK 充值 / 退回归户（唯一出处）
-- ---------------------------------------------------------------------
create view dtl.v_kapok_cardflow_attributed as
select t.transaction_id,
       t.card_id,
       t.transaction_type,
       d.ledger_date,
       round(t.billing_amount_cents / 100.0, 2) as amount,
       m.ad_account_id,
       m.attribution_rule
from raw.raw_kapok_card_txn t
cross join lateral (select (t.transaction_time at time zone 'UTC')::date as ledger_date) d
left join lateral (
  select mm.ad_account_id,
         case when d.ledger_date >= mm.effective_from then 'EFFECTIVE' else 'BEFORE_FIRST_MAPPING' end as attribution_rule
  from public.card_account_mapping mm
  where mm.card_no = t.card_id
    and mm.ad_account_id is not null
    and (mm.effective_to is null or d.ledger_date <= mm.effective_to)
    and (d.ledger_date >= mm.effective_from
         or mm.effective_from = (select min(m2.effective_from) from public.card_account_mapping m2
                                 where m2.card_no = t.card_id and m2.ad_account_id is not null))
  order by (d.ledger_date >= mm.effective_from) desc, mm.effective_from desc, mm.id
  limit 1) m on true
where t.transaction_type in ('LOAD', 'UNLOAD')
  and t.status = 'APPROVED'
  and t.billing_currency = 'USD'
  and t.billing_amount_cents > 0
  and t.transaction_time >= timestamptz '2026-12-07 00:00:00+00';

revoke all on dtl.v_kapok_cardflow_attributed from public, anon, authenticated, service_role, fm_rps_app;
comment on view dtl.v_kapok_cardflow_attributed is
  '2026-12-12 KAPOK K2：每笔 KAPOK 充值(LOAD)/退回(UNLOAD)归到哪个广告户的唯一出处（台账 v_account_ledger_daily 与 P146 ④ 共用）。'
  '2026-12-07 起、UTC 日切、USD 记账金额；按 card_account_mapping 生效段归户，第一段映射之前的算给第一段的户；ad_account_id 为空 = 归不了户。';

-- ---------------------------------------------------------------------
-- 2) 台账：加 KAPOK 充值 / 退回（其余与现行定义逐字一致）
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW dtl.v_account_ledger_daily AS
 WITH card AS (
         SELECT regexp_replace(fact_onecard_financial_daily.ad_account_id, '^act_'::text, ''::text) AS ads_id_norm,
            fact_onecard_financial_daily.finance_date AS ledger_date,
            fact_onecard_financial_daily.recharge_amount,
            fact_onecard_financial_daily.clearing_amount,
            fact_onecard_financial_daily.refund_amount,
            fact_onecard_financial_daily.auth_cancel_amount,
            fact_onecard_financial_daily.card_payment_net,
            fact_onecard_financial_daily.card_balance_net,
            fact_onecard_financial_daily.card_cancel_amount
           FROM fact_onecard_financial_daily
        ), spend AS (
         SELECT regexp_replace(fact_meta_spend_daily.ad_account_id, '^act_'::text, ''::text) AS ads_id_norm,
            fact_meta_spend_daily.spend_date AS ledger_date,
            fact_meta_spend_daily.currency,
            fact_meta_spend_daily.spend
           FROM fact_meta_spend_daily
        ), fees AS (
         SELECT onecard_fees_attributed_daily.ads_id_norm,
            onecard_fees_attributed_daily.ledger_date,
            onecard_fees_attributed_daily.fee_amount
           FROM dtl.onecard_fees_attributed_daily
        ), cardflow AS (
         SELECT onecard_cardflow_daily.ads_id_norm,
            onecard_cardflow_daily.ledger_date,
            onecard_cardflow_daily.card_create_in,
            onecard_cardflow_daily.card_return_out,
            onecard_cardflow_daily.card_cancel_out
           FROM dtl.onecard_cardflow_daily
        ), kapok AS (
         SELECT regexp_replace(k_1.ad_account_id, '^act_'::text, ''::text) AS ads_id_norm,
            k_1.ledger_date,
            sum(k_1.amount) FILTER (WHERE (k_1.transaction_type = 'LOAD'::text)) AS kapok_load,
            sum(k_1.amount) FILTER (WHERE (k_1.transaction_type = 'UNLOAD'::text)) AS kapok_unload
           FROM dtl.v_kapok_cardflow_attributed k_1
          WHERE (k_1.ad_account_id IS NOT NULL)
          GROUP BY (regexp_replace(k_1.ad_account_id, '^act_'::text, ''::text)), k_1.ledger_date
        )
 SELECT COALESCE(c.ads_id_norm, s.ads_id_norm, fe.ads_id_norm, cf.ads_id_norm, k.ads_id_norm) AS ads_id_norm,
    COALESCE(c.ledger_date, s.ledger_date, fe.ledger_date, cf.ledger_date, k.ledger_date) AS ledger_date,
    (COALESCE(c.recharge_amount, (0)::numeric) + COALESCE(k.kapok_load, (0)::numeric)) AS recharge_amount,
    COALESCE(fe.fee_amount, (0)::numeric) AS fee_amount,
    COALESCE(s.spend, (0)::numeric) AS spend,
    s.currency AS spend_currency,
    (n.ad_account_id_raw IS NOT NULL) AS is_non_usd_account,
    c.card_balance_net,
    COALESCE(c.clearing_amount, (0)::numeric) AS clearing_amount,
    COALESCE(c.refund_amount, (0)::numeric) AS refund_amount,
    COALESCE(c.auth_cancel_amount, (0)::numeric) AS auth_cancel_amount,
    COALESCE(c.card_payment_net, (0)::numeric) AS card_payment_net,
    COALESCE(c.card_cancel_amount, (0)::numeric) AS card_cancel_amount,
    ((((COALESCE(c.recharge_amount, (0)::numeric) + COALESCE(k.kapok_load, (0)::numeric)) + COALESCE(cf.card_create_in, (0)::numeric)) - (COALESCE(cf.card_return_out, (0)::numeric) + COALESCE(k.kapok_unload, (0)::numeric))) - COALESCE(cf.card_cancel_out, (0)::numeric)) AS deposits_net,
    COALESCE(cf.card_create_in, (0)::numeric) AS card_create_in,
    (COALESCE(cf.card_return_out, (0)::numeric) + COALESCE(k.kapok_unload, (0)::numeric)) AS card_return_out,
    COALESCE(cf.card_cancel_out, (0)::numeric) AS card_cancel_out
   FROM (((((card c
     FULL JOIN spend s ON (((s.ads_id_norm = c.ads_id_norm) AND (s.ledger_date = c.ledger_date))))
     FULL JOIN fees fe ON (((fe.ads_id_norm = COALESCE(c.ads_id_norm, s.ads_id_norm)) AND (fe.ledger_date = COALESCE(c.ledger_date, s.ledger_date)))))
     FULL JOIN cardflow cf ON (((cf.ads_id_norm = COALESCE(c.ads_id_norm, s.ads_id_norm, fe.ads_id_norm)) AND (cf.ledger_date = COALESCE(c.ledger_date, s.ledger_date, fe.ledger_date)))))
     FULL JOIN kapok k ON (((k.ads_id_norm = COALESCE(c.ads_id_norm, s.ads_id_norm, fe.ads_id_norm, cf.ads_id_norm)) AND (k.ledger_date = COALESCE(c.ledger_date, s.ledger_date, fe.ledger_date, cf.ledger_date)))))
     LEFT JOIN dim_non_usd_ad_accounts n ON ((n.ad_account_id_raw = COALESCE(c.ads_id_norm, s.ads_id_norm, fe.ads_id_norm, cf.ads_id_norm, k.ads_id_norm))));

-- ---------------------------------------------------------------------
-- 3) P146 新增 ④（读 1)）
--    生产定义是 CRLF 换行：锚点与新文本按现行定义的换行方式转换，其余字节不变。
-- ---------------------------------------------------------------------
do $fix$
declare
  c_sig text := 'ops.assert_kapok_mapping(uuid)';
  c_md5 text := '86cba61c9fd5380f0991516fbca6de15';
  c_old text := $o$
end
$function$$o$;
  c_new text := $n$

  -- ④ 近 7 天有充值、但归不了户的 KAPOK 卡（读 dtl.v_kapok_cardflow_attributed，与卡台账同一出处）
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
          v_n);
end
$function$$n$;
  v text; h int;
begin
  v := pg_get_functiondef(c_sig::regprocedure);
  if md5(v) <> c_md5 then
    raise exception 'K2 中止：P146 现行指纹 % 与核对时的 % 不同，请让开发者重新核对', md5(v), c_md5;
  end if;
  c_old := replace(c_old, E'\r\n', E'\n');   -- 脚本粘贴时可能带 CRLF（Windows 编辑器），先统一成 LF
  c_new := replace(c_new, E'\r\n', E'\n');
  if position(E'\r\n' in v) > 0 then
    c_old := replace(c_old, E'\n', E'\r\n');
    c_new := replace(c_new, E'\n', E'\r\n');
  end if;
  h := (length(v) - length(replace(v, c_old, ''))) / length(c_old);
  if h <> 1 then
    raise exception 'K2 中止：P146 锚点出现 % 次（应为 1）', h;
  end if;
  execute replace(v, c_old, c_new);
end
$fix$;

commit;

-- 执行后核对（只读）—— 期望 6 行 ok 全是 true
with k as (
  select coalesce(sum(amount) filter (where transaction_type = 'LOAD'   and ad_account_id is not null), 0) as load_attr,
         coalesce(sum(amount) filter (where transaction_type = 'UNLOAD' and ad_account_id is not null), 0) as unload_attr,
         coalesce(sum(amount) filter (where ad_account_id is null), 0)                                     as unattributed
  from dtl.v_kapok_cardflow_attributed
), l as (
  select coalesce(sum(recharge_amount), 0) as led_recharge, coalesce(sum(card_return_out), 0) as led_return
  from dtl.v_account_ledger_daily
), f as (
  select (select coalesce(sum(recharge_amount), 0) from public.fact_onecard_financial_daily) as fact_recharge,
         (select coalesce(sum(card_return_out), 0) from dtl.onecard_cardflow_daily)          as cf_return
)
select obj, ok, detail from k, l, f, lateral (values
  ('1 attribution view',          to_regclass('dtl.v_kapok_cardflow_attributed') is not null,
                                  '已归户 充值 $' || k.load_attr || ' / 退回 $' || k.unload_attr || '；归不了户 $' || k.unattributed),
  ('2 ledger reads it',           position('v_kapok_cardflow_attributed' in pg_get_viewdef('dtl.v_account_ledger_daily'::regclass)) > 0, null),
  ('3 ledger recharge = fact + KAPOK (no duplication)', l.led_recharge = f.fact_recharge + k.load_attr,
                                  '台账 ' || l.led_recharge || ' = 事实表 ' || f.fact_recharge || ' + KAPOK ' || k.load_attr),
  ('4 ledger return = cardflow + KAPOK (no duplication)', l.led_return = f.cf_return + k.unload_attr,
                                  '台账 ' || l.led_return || ' = 万卡 ' || f.cf_return || ' + KAPOK ' || k.unload_attr),
  ('5 ledger columns unchanged',
     (select string_agg(attname || ':' || format_type(atttypid, atttypmod), ',' order by attnum)
        from pg_attribute where attrelid = 'dtl.v_account_ledger_daily'::regclass and attnum > 0)
     = 'ads_id_norm:text,ledger_date:date,recharge_amount:numeric,fee_amount:numeric,spend:numeric,spend_currency:text,'
       'is_non_usd_account:boolean,card_balance_net:numeric(18,6),clearing_amount:numeric,refund_amount:numeric,'
       'auth_cancel_amount:numeric,card_payment_net:numeric,card_cancel_amount:numeric,deposits_net:numeric,'
       'card_create_in:numeric,card_return_out:numeric,card_cancel_out:numeric', null),
  ('6 P146 has check 4',          position('loading_unmapped' in pg_get_functiondef('ops.assert_kapok_mapping(uuid)'::regprocedure)) > 0, null)
) v(obj, ok, detail);
