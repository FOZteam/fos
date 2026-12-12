-- =====================================================================
-- KAPOK 接入 · RPS 迁移 批次 K（K2）· 回滚
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 整份粘贴执行。
-- 时间：避开 UTC 01:00–01:45、05:00–05:50，以及每小时 :20–:35。
-- 做什么（一个事务）：
--   1) dtl.v_account_ledger_daily 恢复为 K2 之前的定义（恢复后指纹必须等于 2c360148…，否则全部撤销）；
--   2) P146 反向替换去掉 ④（替换后的指纹必须等于 K2 之前的 86cba61c…）；
--   3) 删除 dtl.v_kapok_cardflow_attributed。
-- =====================================================================
begin;

do $chk$
declare v_hm int := extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC');
begin
  if v_hm between 100 and 145 or v_hm between 500 and 550 then
    raise exception 'K2 回滚中止：现在是 UTC %，在自动对账时段，请过了再执行', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
  if to_regclass('dtl.v_kapok_cardflow_attributed') is null then
    raise exception 'K2 回滚中止：dtl.v_kapok_cardflow_attributed 不存在（K2 没执行过？）';
  end if;
  if md5(pg_get_viewdef('dtl.v_account_ledger_daily'::regclass)) <> '2f2aad6378a7d88998ec78ec8452a197' then
    raise exception 'K2 回滚中止：dtl.v_account_ledger_daily 现行指纹 % 与 K2 之后的不同，请让开发者重新核对',
      md5(pg_get_viewdef('dtl.v_account_ledger_daily'::regclass));
  end if;
end
$chk$;

-- 1) 台账恢复为 K2 之前的定义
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
        )
 SELECT COALESCE(c.ads_id_norm, s.ads_id_norm, fe.ads_id_norm, cf.ads_id_norm) AS ads_id_norm,
    COALESCE(c.ledger_date, s.ledger_date, fe.ledger_date, cf.ledger_date) AS ledger_date,
    COALESCE(c.recharge_amount, (0)::numeric) AS recharge_amount,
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
    (((COALESCE(c.recharge_amount, (0)::numeric) + COALESCE(cf.card_create_in, (0)::numeric)) - COALESCE(cf.card_return_out, (0)::numeric)) - COALESCE(cf.card_cancel_out, (0)::numeric)) AS deposits_net,
    COALESCE(cf.card_create_in, (0)::numeric) AS card_create_in,
    COALESCE(cf.card_return_out, (0)::numeric) AS card_return_out,
    COALESCE(cf.card_cancel_out, (0)::numeric) AS card_cancel_out
   FROM ((((card c
     FULL JOIN spend s ON (((s.ads_id_norm = c.ads_id_norm) AND (s.ledger_date = c.ledger_date))))
     FULL JOIN fees fe ON (((fe.ads_id_norm = COALESCE(c.ads_id_norm, s.ads_id_norm)) AND (fe.ledger_date = COALESCE(c.ledger_date, s.ledger_date)))))
     FULL JOIN cardflow cf ON (((cf.ads_id_norm = COALESCE(c.ads_id_norm, s.ads_id_norm, fe.ads_id_norm)) AND (cf.ledger_date = COALESCE(c.ledger_date, s.ledger_date, fe.ledger_date)))))
     LEFT JOIN dim_non_usd_ad_accounts n ON ((n.ad_account_id_raw = COALESCE(c.ads_id_norm, s.ads_id_norm, fe.ads_id_norm, cf.ads_id_norm))));

do $chk$
begin
  if md5(pg_get_viewdef('dtl.v_account_ledger_daily'::regclass)) <> '2c360148b2d3bf41e48b29a8b6b88a1f' then
    raise exception 'K2 回滚中止：台账恢复后的指纹 % 不等于 K2 之前的 2c360148…', md5(pg_get_viewdef('dtl.v_account_ledger_daily'::regclass));
  end if;
end
$chk$;

-- 2) P146 去掉 ④
do $fix$
declare
  c_sig  text := 'ops.assert_kapok_mapping(uuid)';
  c_md5  text := '7a34cc803883a1e5f371be4411655e30';   -- K2 之后的指纹
  c_orig text := '86cba61c9fd5380f0991516fbca6de15';   -- K2 之前的指纹
  c_old  text := $o$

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
$function$$o$;
  c_new  text := $n$
end
$function$$n$;
  v text; h int;
begin
  v := pg_get_functiondef(c_sig::regprocedure);
  if md5(v) <> c_md5 then
    raise exception 'K2 回滚中止：P146 现行指纹 % 与 K2 之后的 % 不同，请让开发者重新核对', md5(v), c_md5;
  end if;
  c_old := replace(c_old, E'\r\n', E'\n');   -- 脚本粘贴时可能带 CRLF（Windows 编辑器），先统一成 LF
  c_new := replace(c_new, E'\r\n', E'\n');
  if position(E'\r\n' in v) > 0 then
    c_old := replace(c_old, E'\n', E'\r\n');
    c_new := replace(c_new, E'\n', E'\r\n');
  end if;
  h := (length(v) - length(replace(v, c_old, ''))) / length(c_old);
  if h <> 1 then
    raise exception 'K2 回滚中止：P146 锚点出现 % 次（应为 1）', h;
  end if;
  v := replace(v, c_old, c_new);
  if md5(v) <> c_orig then
    raise exception 'K2 回滚中止：P146 反向替换后的指纹 % 不等于 K2 之前的 %', md5(v), c_orig;
  end if;
  execute v;
end
$fix$;

-- 3) 删除归户视图（此时已没有对象引用它）
drop view dtl.v_kapok_cardflow_attributed;

commit;

-- 执行后核对（只读）—— 期望 3 行 ok 全是 true
select obj, ok from (values
  ('1 ledger restored',      md5(pg_get_viewdef('dtl.v_account_ledger_daily'::regclass)) = '2c360148b2d3bf41e48b29a8b6b88a1f'),
  ('2 P146 restored',        md5(pg_get_functiondef('ops.assert_kapok_mapping(uuid)'::regprocedure)) = '86cba61c9fd5380f0991516fbca6de15'),
  ('3 attribution view gone', to_regclass('dtl.v_kapok_cardflow_attributed') is null)
) v(obj, ok);
