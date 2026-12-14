-- =====================================================================
-- KAPOK 接入 · RPS 迁移 批次 K（K5）回滚 · 收入视图恢复为全部按万卡价差计发卡成本；P147 去掉 ⑦
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 整份粘贴执行。
-- 时间：避开 UTC 01:00–01:45、05:00–05:50（自动对账），以及每小时 :20–:35。脚本会自己检查前两段。
-- 视图恢复为 K5 之前的原文（指纹 d2fd780d）；P147 回到 K5 之前的指纹 467dfe75。
-- =====================================================================
begin;

do $chk$
declare v_hm int := extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC');
begin
  if v_hm between 100 and 145 or v_hm between 500 and 550 then
    raise exception 'K5 回滚中止：现在是 UTC %，在自动对账时段，请过了再执行', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
  if position('kapok_fee' in pg_get_viewdef('dtl.v_revenue_monthly'::regclass)) = 0
     or position('wanka_share' in pg_get_viewdef('dtl.v_revenue_monthly'::regclass)) = 0 then
    raise exception 'K5 回滚中止：收入视图里没有 K5 的改动（kapok_fee / wanka_share），请让开发者重新核对';
  end if;
end
$chk$;

-- 收入视图：恢复 K5 之前的原文
create or replace view dtl.v_revenue_monthly as
WITH adstax AS (
         SELECT v_ads_tax_entity_monthly.month,
            sum(v_ads_tax_entity_monthly.spend) AS total_spend,
            sum(v_ads_tax_entity_monthly.ads_tax_revenue) AS ads_tax_revenue,
            sum(v_ads_tax_entity_monthly.spend) FILTER (WHERE v_ads_tax_entity_monthly.missing_rate) AS spend_missing_rate
           FROM dtl.v_ads_tax_entity_monthly
          GROUP BY v_ads_tax_entity_monthly.month
        ), onecard AS (
         SELECT (date_trunc('month'::text, (v_account_ledger_daily.ledger_date)::timestamp with time zone))::date AS month,
            sum(v_account_ledger_daily.card_payment_net) AS onecard_paid
           FROM dtl.v_account_ledger_daily
          GROUP BY ((date_trunc('month'::text, (v_account_ledger_daily.ledger_date)::timestamp with time zone))::date)
        ), entries AS (
         SELECT revenue_entry.revenue_month AS month,
            sum(revenue_entry.amount) FILTER (WHERE (revenue_entry.revenue_type = 'RETURN'::text)) AS return_revenue,
            sum(revenue_entry.amount) FILTER (WHERE (revenue_entry.revenue_type = 'ACCOUNT_FEE'::text)) AS account_fees,
            sum(revenue_entry.amount) FILTER (WHERE (revenue_entry.revenue_type = 'PRODUCT_SALE'::text)) AS product_sales,
            sum(revenue_entry.amount) FILTER (WHERE (revenue_entry.revenue_type = 'ONECARD_REFUND'::text)) AS onecard_refunds
           FROM dtl.revenue_entry
          WHERE (revenue_entry.status = 'confirmed'::text)
          GROUP BY revenue_entry.revenue_month
        ), months AS (
         SELECT adstax.month
           FROM adstax
        UNION
         SELECT onecard.month
           FROM onecard
        UNION
         SELECT v_rebate_monthly.month
           FROM dtl.v_rebate_monthly
        UNION
         SELECT entries.month
           FROM entries
        UNION
         SELECT account_cost_monthly.cost_month
           FROM dtl.account_cost_monthly
        ), calc AS (
         SELECT m.month,
            COALESCE(a.total_spend, (0)::numeric) AS total_spend,
            COALESCE(a.ads_tax_revenue, (0)::numeric) AS ads_tax_revenue,
            COALESCE(o.onecard_paid, (0)::numeric) AS onecard_paid,
            (GREATEST((((COALESCE(a.total_spend, (0)::numeric) - COALESCE(rb.total_used, (0)::numeric)) - COALESCE(e.return_revenue, (0)::numeric)) - COALESCE(e.onecard_refunds, (0)::numeric)), (0)::numeric) * ((dtl.get_revenue_param('onecard_buy'::text, m.month) / dtl.get_revenue_param('onecard_sell'::text, m.month)) - (1)::numeric)) AS onecard_tax_raw,
            COALESCE(rb.total_rebate, (0)::numeric) AS rebate_revenue,
            COALESCE(e.return_revenue, (0)::numeric) AS return_revenue,
            COALESCE(e.account_fees, (0)::numeric) AS account_fees,
            COALESCE(e.product_sales, (0)::numeric) AS product_sales,
            COALESCE(e.onecard_refunds, (0)::numeric) AS onecard_refunds,
            COALESCE(a.spend_missing_rate, (0)::numeric) AS spend_missing_rate,
            COALESCE(c.amount, (0)::numeric) AS account_cost
           FROM (((((months m
             LEFT JOIN adstax a ON ((a.month = m.month)))
             LEFT JOIN onecard o ON ((o.month = m.month)))
             LEFT JOIN dtl.v_rebate_monthly rb ON ((rb.month = m.month)))
             LEFT JOIN entries e ON ((e.month = m.month)))
             LEFT JOIN dtl.account_cost_monthly c ON ((c.cost_month = m.month)))
        )
 SELECT month,
    round(total_spend, 2) AS total_spend,
    round(ads_tax_revenue, 2) AS ads_tax_revenue,
    round(onecard_paid, 2) AS onecard_paid,
    round(onecard_tax_raw, 2) AS onecard_tax_cost,
    round(rebate_revenue, 2) AS rebate_revenue,
    round(return_revenue, 2) AS return_revenue,
    round(account_fees, 2) AS account_fees,
    round(product_sales, 2) AS product_sales,
    round(onecard_refunds, 2) AS onecard_refunds,
    round(((((((ads_tax_revenue - onecard_tax_raw) + rebate_revenue) + return_revenue) + account_fees) + product_sales) + onecard_refunds), 2) AS net_revenue,
    round(spend_missing_rate, 2) AS spend_missing_rate,
    round(account_cost, 2) AS account_cost,
    round((((((((ads_tax_revenue - onecard_tax_raw) + rebate_revenue) + return_revenue) + account_fees) + product_sales) + onecard_refunds) - account_cost), 2) AS gross_profit
   FROM calc;

-- P147：去掉 ⑦
do $fix$
declare
  c_sig  text := 'ops.assert_kapok_projection_parity(uuid)';
  c_md5  text := '90460482bf5f6b25488334e5873b59cf';
  v text; p int; e int;
begin
  v := pg_get_functiondef(c_sig::regprocedure);
  if md5(v) <> c_md5 then
    raise exception 'K5 回滚中止：P147 现行指纹 % 与 K5 之后的 % 不同，请让开发者重新核对', md5(v), c_md5;
  end if;
  -- 删掉 ⑦ 整段：从 ⑥ 结尾「v_n);」之后的换行和空行，到 ⑦ 的最后一个「v_n);」
  p := position('  -- ⑦ 账户流水类型' in v);
  e := position('''account_txn_type''' in v);
  if p = 0 or e = 0 then
    raise exception 'K5 回滚中止：P147 里找不到 ⑦，什么都没改';
  end if;
  e := e + position('v_n);' in substr(v, e)) - 1 + length('v_n);');
  -- ⑦ 前面是「v_n);<换行><空行>」：保留到 v_n); 为止，⑦ 结尾的「v_n);」之后的<换行>end 原样接上
  if substr(v, p - 4, 4) = E'\r\n\r\n' then p := p - 4; else p := p - 2; end if;
  v := substr(v, 1, p - 1) || substr(v, e);
  execute v;
end
$fix$;

-- 自检（全部应为 true）
select * from (values
  ('1 收入视图回到 K5 之前的原文',
     md5(pg_get_viewdef('dtl.v_revenue_monthly'::regclass)) = 'd2fd780db2ebf74deea02620196f4fce'),
  ('2 只读角色仍可查询',
     has_table_privilege('retool_reader', 'dtl.v_revenue_monthly', 'SELECT')
       and has_table_privilege('fm_rps_app', 'dtl.v_revenue_monthly', 'SELECT')),
  ('3 P147 回到 K5 之前的指纹 467dfe75',
     md5(pg_get_functiondef('ops.assert_kapok_projection_parity(uuid)'::regprocedure)) = '467dfe7529a74eba2c5c7142f0d1535c')
) t(check_item, ok);
commit;
