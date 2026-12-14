-- =====================================================================
-- 2026-12-14 KAPOK K8 · KAPOK 卡成本口径（与万卡一致）+ P150 + A13
-- 执行位置：Supabase SQL Editor（RPS 项目 emeajpxhvbodhbolgete），整份粘贴，点一次 Run
-- 回滚文件：20261214_kapok_K8_kapok_fee_cost_down.sql
-- ---------------------------------------------------------------------
-- 背景
--   万卡的卡成本有两种：买卖价差（公司成本，cvm 按客户实付分摊，只做分析）和卡手续费
--   （开卡/授权等，只进内部卡台账 dtl.onecard_fees_attributed_daily，不进客户账单、不进 cvm）。
--   KAPOK 上线后：cvm 仍按万卡价差（约 2.55%）算 KAPOK 实付的成本，高估；收入视图把开卡费、
--   小额费也算成本；KAPOK 开卡费没进内部卡台账。Owner 决定：入金费进 cvm，开卡费只进内部
--   卡台账，与万卡一致；A47 低毛利阈值维持万卡口径；小额费先不算。
--
-- 做什么
--   1. dtl.revenue_params 加参数 kapok_deposit_fee_rate = 0.005（valid_from 2026-12-01）。
--   2. 新建 2 个只读视图（只有 postgres 能读）：
--        dtl.v_kapok_payment_daily            每个广告户每天的 KAPOK 实付
--        dtl.v_kapok_issuance_fee_attributed  KAPOK 开卡费逐笔归卡、归广告户
--   3. party.v_party_profit_daily：KAPOK 部分的 onecard_tax 改按入金费率，万卡部分仍按价差；末尾加 kapok_paid 列。
--   4. cvm.mv_customer_month：cost_onecard_tax_accrued / _actual 按「KAPOK 占比 × 入金费率 + 其余 × 价差」算。
--      物化视图改定义只能删了重建：连同下游 10 个视图一起删、按原定义重建，权限、注释、索引原样恢复。
--   5. dtl.v_revenue_monthly：KAPOK 卡成本只算 DEPOSIT_FEE（入金费），不再算开卡费、小额费。
--   6. dtl.refresh_onecard_fees_attributed()：内部卡台账加进已归户的 KAPOK 开卡费。
--   7. P147 ⑦ 的说明文字跟着改口径（判定不变）。
--   8. 新断言 P150 ops.assert_kapok_fee_attribution（每 6 小时随断言跑批）：
--        ① 入金费率与参数不符 ② 新收费类型 ③ 开卡费配不上卡 ④ 已归户开卡费没进内部卡台账，均为 WARN。
--   9. A13：卡费表改为事件驱动（无费日本来就没有行），不再报「缺口」。
--  10. 立即重建内部卡台账、刷新 cvm（与 02:20、05:20 定时任务做的一样）。
--   改动前的定义、权限、注释存进 ops.kapok_k8_backup（只有 postgres 能读写），回滚脚本靠它恢复。
--
-- 影响（2026-12-14 只读核算，以执行时数据为准）
--   cvm 12 月实际卡成本约 3,462 → 2,672，计提约 3,026 → 2,297；12 月以前不变；非成本列不变。
--   收入视图 12 月卡成本少约 $105（开卡费 + 小额费不再计入）。客户账单不受影响。
--
-- 安全设计
--   - 时间闸：UTC 01:00–01:45、05:00–05:50（自动对账），以及每小时 :15–:37（看门狗 :17、断言 :30、
--     KAPOK 投影 :23/:27）拒绝执行。请在每小时 :38 ～ 次小时 :14 之间执行。
--   - 先核对 5 个现行定义的指纹、每个锚点恰好出现 1 次、cvm 级联链封闭（没有链外依赖），全部通过才动手。
--   - 全部改动 + 试跑在同一个 DO 块里，要么全成功，要么全不改。
--   - 试跑 P150、P147、A13，写入的断言记录全部回滚；cvm 重建后行数与重建前差 10% 以上就整块回滚。
--   - 拿锁最多等 30 秒，拿不到（有长查询在读 cvm）就整块中止，不排队堵别人；本脚本不用临时表。整块大约 1 分钟。
--
-- 执行后预期
--   - 消息里有「K8 试跑 P150：…」「K8 完成：…」两条 NOTICE。
--   - 最后一条 SELECT 输出 1 行，前 10 列全部为 true；后 3 列是数字，发给开发者核对。
-- =====================================================================

set statement_timeout = '15min';
set lock_timeout = '30s';  -- 拿不到锁（有长查询在读 cvm）就整块中止，不排队堵别人

do $k8$
declare
  c_chain text[] := array['cvm.mv_customer_month', 'cvm.v_full_set', 'cvm.v_eligible_set', 'cvm.v_customer_monthly', 'cvm.v_revenue_movement', 'cvm.v_scored_set', 'cvm.v_active_set', 'cvm.v_customer_scorecard', 'cvm.v_revenue_concentration', 'cvm.v_revenue_waterfall', 'cvm.v_customer_grade'];
  v text; o text; n text; h int; i int; j int;
  a_name text; a_old text[]; a_new text[];
  r record; g record;
  v_obj text; v_acl aclitem[]; v_tc text; v_cc jsonb; v_kind text;
  v_bad text; v_n int; v_m int; v_s text; v_st text;
  v_rows_before bigint; v_rows_after bigint;
  v_rid uuid := gen_random_uuid();
  v_ppd text := $k8ppd$ WITH card AS (
         SELECT q.party_id,
            q.finance_date,
            sum(q.card_payment_net) AS onecard_paid,
            sum(q.kapok_part) AS kapok_paid
           FROM ( SELECT DISTINCT ON (f.finance_date, f.ad_account_id) f.finance_date,
                    f.ad_account_id,
                    f.card_payment_net,
                    ap.party_id,
                    LEAST(GREATEST(COALESCE(kp.kapok_payment_net, (0)::numeric), (0)::numeric), GREATEST(f.card_payment_net, (0)::numeric)) AS kapok_part
                   FROM ((fact_onecard_financial_daily f
                     JOIN party.v_ads_to_party ap ON (((ap.ads_id = regexp_replace(f.ad_account_id, '^act_'::text, ''::text)) AND (f.finance_date >= ap.eff_start) AND (f.finance_date < ap.eff_end))))
                     LEFT JOIN dtl.v_kapok_payment_daily kp ON (((kp.finance_date = f.finance_date) AND (kp.ad_account_id = f.ad_account_id))))
                  WHERE (f.card_payment_net <> (0)::numeric)
                  ORDER BY f.finance_date, f.ad_account_id, ap.eff_start DESC) q
          GROUP BY q.party_id, q.finance_date
        ), reb AS (
         SELECT i.party_id,
            r.txn_date AS finance_date,
            sum(r.amount) AS rebate_paid
           FROM (dtl.rebate_card_record r
             JOIN party.party_identity i ON (((i.source_system = 'entity'::text) AND (i.grain = 'PARTY'::text) AND (i.source_key_norm = lower(btrim(r.client_name))))))
          WHERE ((r.txn_type = ANY (ARRAY['Prepaid'::text, 'Paid'::text])) AND (NOT r.disabled))
          GROUP BY i.party_id, r.txn_date
        ), base AS (
         SELECT COALESCE(c.party_id, rb.party_id) AS party_id,
            COALESCE(c.finance_date, rb.finance_date) AS finance_date,
            COALESCE(c.onecard_paid, (0)::numeric) AS onecard_paid,
            COALESCE(rb.rebate_paid, (0)::numeric) AS rebate_paid,
            COALESCE(c.kapok_paid, (0)::numeric) AS kapok_paid
           FROM (card c
             FULL JOIN reb rb ON (((rb.party_id = c.party_id) AND (rb.finance_date = c.finance_date))))
        )
 SELECT b.party_id,
    b.finance_date,
    round(b.onecard_paid, 2) AS onecard_paid,
    round(b.rebate_paid, 2) AS rebate_paid,
    t.value_num AS ads_tax_rate,
    round(((b.onecard_paid + b.rebate_paid) * t.value_num), 2) AS customer_ads_tax,
    round((((GREATEST(b.onecard_paid, (0)::numeric) - LEAST(b.kapok_paid, GREATEST(b.onecard_paid, (0)::numeric))) * ((dtl.get_revenue_param('onecard_buy'::text, b.finance_date) / dtl.get_revenue_param('onecard_sell'::text, b.finance_date)) - (1)::numeric)) + (LEAST(b.kapok_paid, GREATEST(b.onecard_paid, (0)::numeric)) * COALESCE(dtl.get_revenue_param('kapok_deposit_fee_rate'::text, b.finance_date), (0)::numeric))), 2) AS onecard_tax,
    round((((b.onecard_paid + b.rebate_paid) * t.value_num) - (((GREATEST(b.onecard_paid, (0)::numeric) - LEAST(b.kapok_paid, GREATEST(b.onecard_paid, (0)::numeric))) * ((dtl.get_revenue_param('onecard_buy'::text, b.finance_date) / dtl.get_revenue_param('onecard_sell'::text, b.finance_date)) - (1)::numeric)) + (LEAST(b.kapok_paid, GREATEST(b.onecard_paid, (0)::numeric)) * COALESCE(dtl.get_revenue_param('kapok_deposit_fee_rate'::text, b.finance_date), (0)::numeric)))), 2) AS fm_ads_tax_profit,
    t.matched_scope AS rate_scope,
    round(LEAST(b.kapok_paid, GREATEST(b.onecard_paid, (0)::numeric)), 2) AS kapok_paid
   FROM (base b
     LEFT JOIN LATERAL party.effective_term(b.party_id, 'ads_tax_rate'::text, b.finance_date, NULL::text) t(value_num, value_text, matched_scope) ON (true))$k8ppd$;
  v_mv text := $k8mv$ WITH spend_d AS (
         SELECT s_1.party_id,
            s_1.spend_date,
            s_1.ads_id,
            s_1.spend,
            t.value_num AS rate
           FROM (party.mv_spend_attributed s_1
             LEFT JOIN LATERAL party.effective_term(s_1.party_id, 'ads_tax_rate'::text, s_1.spend_date, NULL::text) t(value_num, value_text, matched_scope) ON (true))
        ), spend_m AS (
         SELECT spend_d.party_id,
            (date_trunc('month'::text, (spend_d.spend_date)::timestamp with time zone))::date AS month,
            round(sum(spend_d.spend), 2) AS spend,
            count(DISTINCT spend_d.ads_id) AS n_accounts,
            count(DISTINCT spend_d.spend_date) AS spend_days,
            round(sum((spend_d.spend * COALESCE(spend_d.rate, (0)::numeric))), 2) AS rev_ads_tax,
            round(COALESCE(sum(spend_d.spend) FILTER (WHERE (spend_d.rate IS NULL)), (0)::numeric), 2) AS spend_missing_rate
           FROM spend_d
          GROUP BY spend_d.party_id, ((date_trunc('month'::text, (spend_d.spend_date)::timestamp with time zone))::date)
        ), active_m AS (
         SELECT v_billing_spend_day.party_id,
            (date_trunc('month'::text, (v_billing_spend_day.spend_date)::timestamp with time zone))::date AS month,
            count(*) FILTER (WHERE (v_billing_spend_day.spend >= (5)::numeric)) AS active_days
           FROM party.v_billing_spend_day
          GROUP BY v_billing_spend_day.party_id, ((date_trunc('month'::text, (v_billing_spend_day.spend_date)::timestamp with time zone))::date)
        ), paid_m AS (
         SELECT v_party_profit_daily.party_id,
            (date_trunc('month'::text, (v_party_profit_daily.finance_date)::timestamp with time zone))::date AS month,
            round(sum(v_party_profit_daily.onecard_paid), 2) AS onecard_paid,
            round(sum(v_party_profit_daily.kapok_paid), 2) AS kapok_paid
           FROM party.v_party_profit_daily
          GROUP BY v_party_profit_daily.party_id, ((date_trunc('month'::text, (v_party_profit_daily.finance_date)::timestamp with time zone))::date)
        ), rebate_m AS (
         SELECT r.party_id,
            (date_trunc('month'::text, (r.txn_date)::timestamp with time zone))::date AS month,
            round(sum(r.amount), 2) AS rebate_card_paid,
            round(sum((r.amount * dtl.get_revenue_param('rebate_rate'::text, r.txn_date))), 2) AS rev_rebate,
            round(COALESCE(sum(r.amount) FILTER (WHERE (r.party_match_kind ~ 'nearest_(2[0-9]|[3-9][0-9])d$'::text)), (0)::numeric), 2) AS rebate_fuzzy_amt
           FROM dtl.rebate_card_record r
          WHERE ((r.txn_type = ANY (ARRAY['Prepaid'::text, 'Paid'::text])) AND (r.party_id IS NOT NULL))
          GROUP BY r.party_id, ((date_trunc('month'::text, (r.txn_date)::timestamp with time zone))::date)
        ), entry_r AS (
         SELECT COALESCE(p.party_id, i.party_id) AS party_id,
            r.revenue_month AS month,
            r.revenue_type,
            r.amount
           FROM ((dtl.revenue_entry r
             LEFT JOIN party.party p ON (((lower(btrim(p.display_name)) = lower(btrim(r.customer_entity))) AND (p.merged_into IS NULL))))
             LEFT JOIN party.party_identity i ON (((i.source_system = 'revenue_entity'::text) AND (i.source_key_norm = lower(btrim(r.customer_entity))))))
          WHERE (r.status = 'confirmed'::text)
        ), entry_m AS (
         SELECT entry_r.party_id,
            entry_r.month,
            round(COALESCE(sum(entry_r.amount) FILTER (WHERE (entry_r.revenue_type = 'RETURN'::text)), (0)::numeric), 2) AS rev_return,
            round(COALESCE(sum(entry_r.amount) FILTER (WHERE (entry_r.revenue_type = 'ACCOUNT_FEE'::text)), (0)::numeric), 2) AS rev_account_fee,
            round(COALESCE(sum(entry_r.amount) FILTER (WHERE (entry_r.revenue_type = 'PRODUCT_SALE'::text)), (0)::numeric), 2) AS rev_product_sale,
            round(COALESCE(sum(entry_r.amount) FILTER (WHERE (entry_r.revenue_type = 'ONECARD_REFUND'::text)), (0)::numeric), 2) AS rev_onecard_refund
           FROM entry_r
          WHERE (entry_r.party_id IS NOT NULL)
          GROUP BY entry_r.party_id, entry_r.month
        ), share_m AS (
         SELECT m.month,
                CASE
                    WHEN ((COALESCE(p.oc, (0)::numeric) + COALESCE(r.rb, (0)::numeric)) > (0)::numeric) THEN (COALESCE(p.oc, (0)::numeric) / (COALESCE(p.oc, (0)::numeric) + COALESCE(r.rb, (0)::numeric)))
                    ELSE NULL::numeric
                END AS onecard_share
           FROM ((( SELECT DISTINCT paid_m.month
                   FROM paid_m
                UNION
                 SELECT DISTINCT rebate_m.month
                   FROM rebate_m) m
             LEFT JOIN ( SELECT paid_m.month,
                    sum(paid_m.onecard_paid) AS oc
                   FROM paid_m
                  GROUP BY paid_m.month) p ON ((p.month = m.month)))
             LEFT JOIN ( SELECT rebate_m.month,
                    sum(rebate_m.rebate_card_paid) AS rb
                   FROM rebate_m
                  GROUP BY rebate_m.month) r ON ((r.month = m.month)))
        ), share_fallback AS (
         SELECT round(avg(share_m.onecard_share), 6) AS v
           FROM share_m
          WHERE (share_m.onecard_share IS NOT NULL)
        ), kshare_m AS (
         SELECT paid_m.month,
                CASE
                    WHEN (sum(GREATEST(paid_m.onecard_paid, (0)::numeric)) > (0)::numeric) THEN LEAST((sum(paid_m.kapok_paid) / sum(GREATEST(paid_m.onecard_paid, (0)::numeric))), (1)::numeric)
                    ELSE NULL::numeric
                END AS kapok_ratio
           FROM paid_m
          GROUP BY paid_m.month
        ), grid AS (
         SELECT spend_m.party_id,
            spend_m.month
           FROM spend_m
        UNION
         SELECT paid_m.party_id,
            paid_m.month
           FROM paid_m
        UNION
         SELECT rebate_m.party_id,
            rebate_m.month
           FROM rebate_m
        UNION
         SELECT entry_m.party_id,
            entry_m.month
           FROM entry_m
        )
 SELECT g.party_id,
    pp.display_name,
    g.month,
    COALESCE(s.spend, (0)::numeric) AS spend,
    COALESCE(s.n_accounts, (0)::bigint) AS n_accounts,
    COALESCE(s.spend_days, (0)::bigint) AS spend_days,
    COALESCE(a.active_days, (0)::bigint) AS active_days,
        CASE
            WHEN (COALESCE(a.active_days, (0)::bigint) > 0) THEN round((COALESCE(s.spend, (0)::numeric) / (a.active_days)::numeric), 2)
            ELSE NULL::numeric
        END AS avg_daily_spend,
    COALESCE(s.rev_ads_tax, (0)::numeric) AS rev_ads_tax,
    COALESCE(rb.rev_rebate, (0)::numeric) AS rev_rebate,
    COALESCE(e.rev_return, (0)::numeric) AS rev_return,
    COALESCE(e.rev_account_fee, (0)::numeric) AS rev_account_fee,
    COALESCE(e.rev_product_sale, (0)::numeric) AS rev_product_sale,
    COALESCE(e.rev_onecard_refund, (0)::numeric) AS rev_onecard_refund,
    round((((((COALESCE(s.rev_ads_tax, (0)::numeric) + COALESCE(rb.rev_rebate, (0)::numeric)) + COALESCE(e.rev_return, (0)::numeric)) + COALESCE(e.rev_account_fee, (0)::numeric)) + COALESCE(e.rev_product_sale, (0)::numeric)) + COALESCE(e.rev_onecard_refund, (0)::numeric)), 2) AS revenue_total,
    round(((COALESCE(s.spend, (0)::numeric) * COALESCE(sh.onecard_share, ( SELECT share_fallback.v
           FROM share_fallback))) * ((((1)::numeric - kr.r) * ((dtl.get_revenue_param('onecard_buy'::text, g.month) / dtl.get_revenue_param('onecard_sell'::text, g.month)) - (1)::numeric)) + (kr.r * COALESCE(dtl.get_revenue_param('kapok_deposit_fee_rate'::text, g.month), (0)::numeric)))), 2) AS cost_onecard_tax_accrued,
    round((GREATEST(COALESCE(pd.onecard_paid, (0)::numeric), (0)::numeric) * ((((1)::numeric - kr.r) * ((dtl.get_revenue_param('onecard_buy'::text, g.month) / dtl.get_revenue_param('onecard_sell'::text, g.month)) - (1)::numeric)) + (kr.r * COALESCE(dtl.get_revenue_param('kapok_deposit_fee_rate'::text, g.month), (0)::numeric)))), 2) AS cost_onecard_tax_actual,
    COALESCE(pd.onecard_paid, (0)::numeric) AS onecard_paid,
    COALESCE(rb.rebate_card_paid, (0)::numeric) AS rebate_card_paid,
    round(COALESCE(sh.onecard_share, ( SELECT share_fallback.v
           FROM share_fallback)), 4) AS onecard_share_used,
    COALESCE(s.spend_missing_rate, (0)::numeric) AS spend_missing_rate,
    COALESCE(rb.rebate_fuzzy_amt, (0)::numeric) AS rebate_fuzzy_amt,
    (COALESCE(s.spend, (0)::numeric) > (0)::numeric) AS has_spend,
    ((((((COALESCE(s.rev_ads_tax, (0)::numeric) + COALESCE(rb.rev_rebate, (0)::numeric)) + COALESCE(e.rev_return, (0)::numeric)) + COALESCE(e.rev_account_fee, (0)::numeric)) + COALESCE(e.rev_product_sale, (0)::numeric)) + COALESCE(e.rev_onecard_refund, (0)::numeric)) <> (0)::numeric) AS has_revenue,
    (pp.party_id IS NOT NULL) AS party_known,
    (COALESCE(pp.status, ''::text) = 'active'::text) AS party_active
   FROM (((((((((grid g
     LEFT JOIN spend_m s ON (((s.party_id = g.party_id) AND (s.month = g.month))))
     LEFT JOIN active_m a ON (((a.party_id = g.party_id) AND (a.month = g.month))))
     LEFT JOIN paid_m pd ON (((pd.party_id = g.party_id) AND (pd.month = g.month))))
     LEFT JOIN rebate_m rb ON (((rb.party_id = g.party_id) AND (rb.month = g.month))))
     LEFT JOIN entry_m e ON (((e.party_id = g.party_id) AND (e.month = g.month))))
     LEFT JOIN share_m sh ON ((sh.month = g.month)))
     LEFT JOIN party.party pp ON (((pp.party_id = g.party_id) AND (pp.merged_into IS NULL))))
     LEFT JOIN kshare_m ks ON ((ks.month = g.month)))
     CROSS JOIN LATERAL ( SELECT COALESCE(
                CASE
                    WHEN (COALESCE(pd.onecard_paid, (0)::numeric) > (0)::numeric) THEN LEAST((COALESCE(pd.kapok_paid, (0)::numeric) / pd.onecard_paid), (1)::numeric)
                    ELSE NULL::numeric
                END, ks.kapok_ratio, (0)::numeric) AS r) kr)$k8mv$;
  v_pay text := $k8pay$ SELECT ((t.create_time_utc AT TIME ZONE 'UTC'::text))::date AS finance_date,
    m.ad_account_id,
    sum(CASE WHEN upper(COALESCE(t.txn_type, ''::text)) = 'CLEARING'::text THEN COALESCE(t.txn_amount, (0)::numeric)
             WHEN upper(COALESCE(t.txn_type, ''::text)) = 'REFUND'::text THEN - COALESCE(t.txn_amount, (0)::numeric)
             ELSE (0)::numeric END) AS kapok_payment_net
   FROM raw.raw_onecard_transactions t
     JOIN public.card_account_mapping m
       ON t.card_no = m.card_no
      AND ((t.create_time_utc AT TIME ZONE 'UTC'::text))::date >= m.effective_from
      AND (m.effective_to IS NULL OR ((t.create_time_utc AT TIME ZONE 'UTC'::text))::date <= m.effective_to)
  WHERE t.merchant_id = 'KAPOK:PROD'::text
    AND t.create_time_utc IS NOT NULL
    AND m.ad_account_id IS NOT NULL
    AND upper(COALESCE(t.txn_currency, 'USD'::text)) = 'USD'::text
    AND upper(COALESCE(t.status, ''::text)) = 'SUCCESS'::text
  GROUP BY (((t.create_time_utc AT TIME ZONE 'UTC'::text))::date), m.ad_account_id$k8pay$;
  v_iss text := $k8iss$ WITH f AS (
         SELECT a.transaction_id,
            a.transaction_time,
            round(((a.amount_cents)::numeric / 100.0), 2) AS fee_amount,
            row_number() OVER (ORDER BY a.transaction_time, a.transaction_id) AS rn
           FROM raw.raw_kapok_account_txn a
          WHERE a.transaction_type = 'CARD_ISSUANCE_FEE'::text AND a.status_code = 'SUCCESS'::text AND a.currency = 'USD'::text
        ), c AS (
         SELECT h.card_id,
            min(h.card_create_time_utc) AS card_create_time,
            row_number() OVER (ORDER BY (min(h.card_create_time_utc)), h.card_id) AS rn
           FROM raw.kapok_card_note_history h
          WHERE h.card_create_time_utc IS NOT NULL
          GROUP BY h.card_id
         HAVING min(h.card_create_time_utc) >= '2026-12-07 00:00:00+00'::timestamp with time zone
        ), p AS (
         SELECT f.transaction_id,
            f.transaction_time,
            f.fee_amount,
            c.card_id,
            c.card_create_time,
            EXTRACT(epoch FROM (f.transaction_time - c.card_create_time)) AS gap_s
           FROM f
             LEFT JOIN c ON c.rn = f.rn
        )
 SELECT p.transaction_id,
    p.transaction_time,
    ((p.transaction_time AT TIME ZONE 'UTC'::text))::date AS ledger_date,
    p.fee_amount,
    CASE WHEN p.gap_s >= (-120)::numeric AND p.gap_s <= (900)::numeric THEN p.card_id ELSE NULL::text END AS card_id,
    round(p.gap_s) AS match_gap_s,
    m.ad_account_id,
    CASE WHEN p.gap_s IS NULL OR p.gap_s < (-120)::numeric OR p.gap_s > (900)::numeric THEN 'UNMATCHED'::text
         WHEN m.ad_account_id IS NULL THEN 'CARD_UNMAPPED'::text
         ELSE m.attribution_rule END AS attribution_rule
   FROM p
     LEFT JOIN LATERAL ( SELECT mm.ad_account_id,
                CASE WHEN ((p.transaction_time AT TIME ZONE 'UTC'::text))::date >= mm.effective_from THEN 'EFFECTIVE'::text
                     ELSE 'BEFORE_FIRST_MAPPING'::text END AS attribution_rule
           FROM public.card_account_mapping mm
          WHERE p.gap_s >= (-120)::numeric AND p.gap_s <= (900)::numeric
            AND mm.card_no = p.card_id AND mm.ad_account_id IS NOT NULL
            AND (mm.effective_to IS NULL OR ((p.transaction_time AT TIME ZONE 'UTC'::text))::date <= mm.effective_to)
            AND (((p.transaction_time AT TIME ZONE 'UTC'::text))::date >= mm.effective_from
                 OR mm.effective_from = ( SELECT min(m2.effective_from) FROM public.card_account_mapping m2
                                           WHERE m2.card_no = p.card_id AND m2.ad_account_id IS NOT NULL))
          ORDER BY (((p.transaction_time AT TIME ZONE 'UTC'::text))::date >= mm.effective_from) DESC, mm.effective_from DESC, mm.id
         LIMIT 1) m ON true$k8iss$;
  v_p150 text := $k8p150$create function ops.assert_kapok_fee_attribution(p_run_id uuid)
 returns void
 language plpgsql
 security definer
 set search_path to ''
as $p150$
declare
  v_n int; v_c int; v_s text; v_r numeric; v_a numeric; v_u int; v_ua numeric; v_x numeric; v_t timestamptz;
begin
  -- 2026-12-14 KAPOK K8。KAPOK 卡成本的口径（与万卡一致）：
  --   入金费 DEPOSIT_FEE → 公司成本，cvm 按 KAPOK 实付 × dtl.revenue_params.kapok_deposit_fee_rate 分摊到客户（只做分析，不进客户账单）；
  --   开卡费 CARD_ISSUANCE_FEE → 只进内部卡台账 dtl.onecard_fees_attributed_daily（经 dtl.v_kapok_issuance_fee_attributed 归户）；
  --   小额费 SMALL_TICKET_FEE → 暂不计（Owner 决定）。

  -- ① 入金费率：近 30 天每笔成功入金都应有同一时刻的 DEPOSIT_FEE，金额 = 入金 × 参数费率（容差 1 美分）
  v_r := dtl.get_revenue_param('kapok_deposit_fee_rate', (pg_catalog.now() at time zone 'UTC')::date);
  select count(*), pg_catalog.left(pg_catalog.string_agg(pg_catalog.to_char(d.transaction_time at time zone 'UTC', 'MM-DD HH24:MI')
                                   || ' 入金$' || round(d.amount_cents / 100.0, 2) || ' 费$' || coalesce(round(x.c / 100.0, 2)::text, '无'), '，'), 300)
    into v_n, v_s
  from raw.raw_kapok_account_txn d
  left join lateral (select sum(f.amount_cents) as c
                       from raw.raw_kapok_account_txn f
                      where f.transaction_type = 'DEPOSIT_FEE' and f.status_code = 'SUCCESS' and f.currency = 'USD'
                        and f.transaction_time = d.transaction_time) x on true
  where d.transaction_type = 'DEPOSIT' and d.status_code = 'SUCCESS' and d.currency = 'USD'
    and d.transaction_time > pg_catalog.now() - interval '30 days'
    and (v_r is null or x.c is null or abs(x.c - d.amount_cents * v_r) > 1);
  insert into ops.assertion_result (run_id, assertion, obj, status, detail, metric)
  values (p_run_id, 'P150_kapok_fee_attribution', 'deposit_fee_rate',
          case when v_n = 0 then 'PASS' else 'WARN' end,
          case when v_r is null then '参数 dtl.revenue_params.kapok_deposit_fee_rate 缺失 —— cvm 的 KAPOK 入金费成本按 0 算了，请让开发者补参数。'
               when v_n = 0 then pg_catalog.format('近 30 天 KAPOK 每笔成功入金都有同一时刻的入金费，费率都等于参数 %s（cvm 按这个费率分摊 KAPOK 卡成本）。', v_r)
               else pg_catalog.format('近 30 天 %s 笔 KAPOK 入金的入金费缺失或费率不等于参数 %s（样本：%s）。KAPOK 可能调了费率：'
                                      '请让开发者在 dtl.revenue_params 加一行新的 kapok_deposit_fee_rate（valid_from 取当月 1 日），cvm 下次刷新自动按新费率算。', v_n, v_r, v_s) end,
          v_n);

  -- ② 收费类型：出现 DEPOSIT_FEE / CARD_ISSUANCE_FEE / SMALL_TICKET_FEE 以外的收费项（不会计入任何成本）
  select count(*), pg_catalog.left(pg_catalog.string_agg(distinct a.transaction_type || '/' || coalesce(a.status_code, '?'), '，'), 300)
    into v_n, v_s
  from raw.raw_kapok_account_txn a
  where a.transaction_time > pg_catalog.now() - interval '30 days'
    and a.transaction_type ~ 'FEE'
    and a.transaction_type not in ('DEPOSIT_FEE', 'CARD_ISSUANCE_FEE', 'SMALL_TICKET_FEE');
  select round(coalesce(sum(a.amount_cents), 0) / 100.0, 2) into v_x
  from raw.raw_kapok_account_txn a
  where a.transaction_time > pg_catalog.now() - interval '30 days'
    and a.transaction_type = 'SMALL_TICKET_FEE' and a.status_code = 'SUCCESS';
  insert into ops.assertion_result (run_id, assertion, obj, status, detail, metric)
  values (p_run_id, 'P150_kapok_fee_attribution', 'unknown_fee_type',
          case when v_n = 0 then 'PASS' else 'WARN' end,
          case when v_n = 0 then pg_catalog.format('近 30 天 KAPOK 收费只有入金费 / 开卡费 / 小额费三类。小额费暂不计成本（Owner 决定），近 30 天合计 $%s。', v_x)
               else pg_catalog.format('近 30 天 KAPOK 出现 %s 笔新的收费类型（%s），目前不计入任何成本（收入视图、cvm、内部卡台账都不算）。请让开发者判断归属。', v_n, v_s) end,
          v_n);

  -- ③ 开卡费配卡：按时间顺序把开卡费和卡配对；入库超 3 小时仍配不上 / 一张卡配到两笔 → WARN；配上了但卡还没映射广告户的只计数
  select count(*) filter (where k.attribution_rule = 'UNMATCHED' and k.transaction_time < pg_catalog.now() - interval '3 hours'),
         count(*) filter (where k.attribution_rule = 'CARD_UNMAPPED'),
         coalesce(sum(k.fee_amount) filter (where k.attribution_rule = 'CARD_UNMAPPED'), 0),
         count(*), coalesce(sum(k.fee_amount), 0)
    into v_n, v_u, v_ua, v_c, v_a
  from dtl.v_kapok_issuance_fee_attributed k;
  select v_n + count(*) into v_n
  from (select k.card_id from dtl.v_kapok_issuance_fee_attributed k
         where k.card_id is not null group by k.card_id having count(*) > 1) d;
  insert into ops.assertion_result (run_id, assertion, obj, status, detail, metric)
  values (p_run_id, 'P150_kapok_fee_attribution', 'issuance_fee_match',
          case when v_n = 0 then 'PASS' else 'WARN' end,
          case when v_n = 0 then pg_catalog.format('KAPOK 开卡费 %s 笔 / $%s 都配上了卡（入库不足 3 小时的不看）。其中 %s 笔 / $%s 的卡还没映射广告户，暂不进内部卡台账，映射补上后次日 02:20 自动补进。', v_c, v_a, v_u, v_ua)
               else pg_catalog.format('%s 笔 KAPOK 开卡费入库超 3 小时仍配不上卡，或一张卡配到了两笔。按时间顺序配对的前提（一张卡一笔 $1 开卡费、几分钟内先后入库）可能不成立了，'
                                      '比如卡资料历史缺卡或 KAPOK 改了收费方式。开卡费只影响内部卡台账，不影响客户账单。请让开发者查 dtl.v_kapok_issuance_fee_attributed。', v_n) end,
          v_n);

  -- ④ 闭环：已归户的开卡费（在最近一次 02:20 整表重建之前、且超过 26 小时的）都应在内部卡台账里
  select pg_catalog.max(t.refreshed_at) into v_t from dtl.onecard_fees_attributed_daily t;
  with k as (
    select pg_catalog.regexp_replace(k.ad_account_id, '^act_', '') as a, k.ledger_date as d, sum(k.fee_amount) as s
    from dtl.v_kapok_issuance_fee_attributed k
    where k.ad_account_id is not null
      and k.transaction_time < v_t
      and k.transaction_time < pg_catalog.now() - interval '26 hours'
    group by 1, 2
  )
  select count(*), pg_catalog.left(pg_catalog.string_agg(k.d::text || ' $' || k.s, '，'), 300)
    into v_n, v_s
  from k
  left join dtl.onecard_fees_attributed_daily t on t.ads_id_norm = k.a and t.ledger_date = k.d
  where t.fee_amount is null or t.fee_amount < k.s - 0.005;
  insert into ops.assertion_result (run_id, assertion, obj, status, detail, metric)
  values (p_run_id, 'P150_kapok_fee_attribution', 'ledger_closure',
          case when v_n = 0 then 'PASS' else 'WARN' end,
          case when v_n = 0 then '已归户的 KAPOK 开卡费都已进内部卡台账 dtl.onecard_fees_attributed_daily（最近一次重建之后、或不足 26 小时的不看）。'
               else pg_catalog.format('%s 个（广告户, 日期）的 KAPOK 开卡费没进或没足额进内部卡台账（样本：%s）。若刚补了卡映射，下次 02:20 重建后自愈；'
                                      '否则看 pg_cron p5-fees-attr-refresh 是否失败。', v_n, v_s) end,
          v_n);
end
$p150$;$k8p150$;
  v_rev text; v_fee text; v_p147 text;
begin
  -- ⓪ 时间闸（放在主 DO 块里：不管 SQL Editor 怎么分句，时间不对就整块不执行）
  if extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC') between 100 and 145
     or extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC') between 500 and 550 then
    raise exception 'K8 中止：现在是 UTC %，在自动对账时段，请过了再执行，什么都没改', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
  if extract(minute from now() at time zone 'UTC') between 15 and 37 then
    raise exception 'K8 中止：现在是 UTC %，看门狗（:17）、断言跑批（:30）、KAPOK 投影可能在跑，请在每小时 :38 ～ 次小时 :14 之间执行，什么都没改', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
  if current_user <> 'postgres' then
    raise exception 'K8 中止：当前角色是 %，必须用 postgres 执行（SQL Editor 默认就是），什么都没改', current_user;
  end if;
  perform set_config('search_path', '"$user", public, extensions', true);

  if to_regclass('ops.kapok_k8_backup') is not null or to_regclass('dtl.v_kapok_payment_daily') is not null
     or to_regclass('dtl.v_kapok_issuance_fee_attributed') is not null
     or to_regprocedure('ops.assert_kapok_fee_attribution(uuid)') is not null
     or exists (select 1 from dtl.revenue_params where param_key = 'kapok_deposit_fee_rate')
     or exists (select 1 from ops.assertion_registry where fn = 'ops.assert_kapok_fee_attribution' or sort_order = 1347 or note like 'P150%') then
    raise exception 'K8 中止：K8 的对象或参数已存在（K8 已执行过？），什么都没改';
  end if;
  if not exists (select 1 from ops.data_contract where obj = 'dtl.onecard_fees_attributed_daily' and daily_continuity_expected) then
    raise exception 'K8 中止：ops.data_contract 里卡费表那一行不是预期状态，什么都没改';
  end if;

  -- ① 先核对全部指纹、锚点、级联链，再动任何东西
  if md5(pg_get_viewdef('party.v_party_profit_daily'::regclass)) <> '6208361340c0dcccb5e069fd164420da' then
    raise exception 'K8 中止：party.v_party_profit_daily 现行指纹 % 与核对时的 6208361340c0dcccb5e069fd164420da 不同，什么都没改，请让开发者重新核对', md5(pg_get_viewdef('party.v_party_profit_daily'::regclass));
  end if;
  if md5(pg_get_viewdef('cvm.mv_customer_month'::regclass)) <> '4a63b410986773ddc288505a2b0172ad' then
    raise exception 'K8 中止：cvm.mv_customer_month 现行指纹 % 与核对时的 4a63b410986773ddc288505a2b0172ad 不同，什么都没改，请让开发者重新核对', md5(pg_get_viewdef('cvm.mv_customer_month'::regclass));
  end if;
  select string_agg(distinct rw.ev_class::regclass::text, '，') into v_bad
    from pg_depend pd join pg_rewrite rw on rw.oid = pd.objid
   where pd.classid = 'pg_rewrite'::regclass and pd.refclassid = 'pg_class'::regclass
     and pd.refobjid = 'party.v_party_profit_daily'::regclass
     and rw.ev_class not in ('party.v_party_profit_daily'::regclass, 'cvm.mv_customer_month'::regclass);
  if v_bad is not null then
    raise exception 'K8 中止：除 cvm.mv_customer_month 外还有视图依赖 party.v_party_profit_daily（%），什么都没改，请让开发者核对', v_bad;
  end if;
  -- 级联链必须是封闭的：11 个对象都在、都归 postgres、没有链外的视图/函数/触发器/策略依赖它们
  if (select count(*) from unnest(c_chain) x where to_regclass(x) is not null) <> 11 then
    raise exception 'K8 中止：cvm 级联链 11 个对象不全，什么都没改';
  end if;
  select string_agg(distinct rw.ev_class::regclass::text, '，') into v_bad
    from pg_depend pd join pg_rewrite rw on rw.oid = pd.objid
   where pd.classid = 'pg_rewrite'::regclass and pd.refclassid = 'pg_class'::regclass
     and pd.refobjid in (select to_regclass(x)::oid from unnest(c_chain) x)
     and rw.ev_class not in (select to_regclass(x)::oid from unnest(c_chain) x);
  if v_bad is not null then
    raise exception 'K8 中止：有链外视图依赖 cvm 级联链（%），重建会把它们删掉。什么都没改，请让开发者把它们加进脚本', v_bad;
  end if;
  if exists (select 1 from pg_depend pd
              where pd.refclassid = 'pg_class'::regclass
                and pd.refobjid in (select to_regclass(x)::oid from unnest(c_chain) x)
                and pd.classid not in ('pg_rewrite'::regclass, 'pg_class'::regclass, 'pg_type'::regclass))
     or exists (select 1 from pg_depend pd join pg_class c on c.reltype = pd.refobjid
                 where pd.refclassid = 'pg_type'::regclass
                   and c.oid in (select to_regclass(x)::oid from unnest(c_chain) x)
                   and not (pd.classid in ('pg_type'::regclass, 'pg_class'::regclass) and pd.deptype = 'i'))
     or exists (select 1 from pg_trigger where tgrelid in (select to_regclass(x)::oid from unnest(c_chain) x))
     or exists (select 1 from pg_policy where polrelid in (select to_regclass(x)::oid from unnest(c_chain) x))
     or exists (select 1 from pg_class where oid in (select to_regclass(x)::oid from unnest(c_chain) x)
                  and (reloptions is not null or relowner <> 'postgres'::regrole))
     or exists (select 1 from pg_attribute where attrelid in (select to_regclass(x)::oid from unnest(c_chain) x) and attacl is not null)
  then
    raise exception 'K8 中止：cvm 级联链上有脚本没覆盖的依赖（函数/触发器/策略/选项/列权限/属主），什么都没改，请让开发者核对';
  end if;
  if (select count(*) from pg_index where indrelid = 'cvm.mv_customer_month'::regclass) <> 2
     or not exists (select 1 from pg_index where indrelid = 'cvm.mv_customer_month'::regclass and indisunique) then
    raise exception 'K8 中止：cvm.mv_customer_month 的索引不是预期的 2 个（含 1 个唯一索引），什么都没改';
  end if;
  a_name := 'dtl.v_revenue_monthly';
  v := pg_get_viewdef('dtl.v_revenue_monthly'::regclass);
  if md5(v) <> 'cfa058658876c6572f1e5c3780c08de6' then
    raise exception 'K8 中止：% 现行指纹 % 与核对时的 cfa058658876c6572f1e5c3780c08de6 不同，什么都没改，请让开发者重新核对', a_name, md5(v);
  end if;
  a_old := array[
    $aov_rev0$(k.transaction_type ~~ '%\_FEE'::text)$aov_rev0$];
  a_new := array[
    $anv_rev0$(k.transaction_type = 'DEPOSIT_FEE'::text)$anv_rev0$];
    for j in 1 .. coalesce(array_length(a_old, 1), 0) loop
      o := replace(a_old[j], E'\r\n', E'\n');
      n := replace(a_new[j], E'\r\n', E'\n');
      h := (length(v) - length(replace(v, o, ''))) / length(o);
      if h = 0 and position(E'\n' in o) > 0 and position(E'\r\n' in v) > 0 then
        o := replace(o, E'\n', E'\r\n');
        n := replace(n, E'\n', E'\r\n');
        h := (length(v) - length(replace(v, o, ''))) / length(o);
      end if;
      if h <> 1 then
        raise exception 'K8 中止：% 的第 % 个锚点出现 % 次（应为 1），什么都没改', a_name, j, h;
      end if;
      v := replace(v, o, n);
    end loop;
  v_rev := v;
  a_name := 'dtl.refresh_onecard_fees_attributed()';
  v := pg_get_functiondef('dtl.refresh_onecard_fees_attributed()'::regprocedure);
  if md5(v) <> '940f82e69b850df34ec15d34460a9037' then
    raise exception 'K8 中止：% 现行指纹 % 与核对时的 940f82e69b850df34ec15d34460a9037 不同，什么都没改，请让开发者重新核对', a_name, md5(v);
  end if;
  a_old := array[
    $aov_fee0$      and a.attributed_ad_account_id is not null
    group by 1, 2;$aov_fee0$,
    $aov_fee1$    insert into dtl.onecard_fees_attributed_daily (ads_id_norm, ledger_date, fee_amount)
    select regexp_replace(a.attributed_ad_account_id, '^act_', '') as ads_id_norm,$aov_fee1$,
    $aov_fee2$           f.create_time_local::date,
           sum(f.amount)
$aov_fee2$];
  a_new := array[
    $anv_fee0$      and a.attributed_ad_account_id is not null
    group by 1, 2
    union all
    select regexp_replace(k.ad_account_id, '^act_', ''),
           k.ledger_date,
           k.fee_amount
    from dtl.v_kapok_issuance_fee_attributed k
    where k.ad_account_id is not null
    ) x
    group by 1, 2;$anv_fee0$,
    $anv_fee1$    insert into dtl.onecard_fees_attributed_daily (ads_id_norm, ledger_date, fee_amount)
    select x.ads_id_norm, x.ledger_date, sum(x.fee_amount)
    from (
    select regexp_replace(a.attributed_ad_account_id, '^act_', '') as ads_id_norm,$anv_fee1$,
    $anv_fee2$           f.create_time_local::date as ledger_date,
           sum(f.amount) as fee_amount
$anv_fee2$];
    for j in 1 .. coalesce(array_length(a_old, 1), 0) loop
      o := replace(a_old[j], E'\r\n', E'\n');
      n := replace(a_new[j], E'\r\n', E'\n');
      h := (length(v) - length(replace(v, o, ''))) / length(o);
      if h = 0 and position(E'\n' in o) > 0 and position(E'\r\n' in v) > 0 then
        o := replace(o, E'\n', E'\r\n');
        n := replace(n, E'\n', E'\r\n');
        h := (length(v) - length(replace(v, o, ''))) / length(o);
      end if;
      if h <> 1 then
        raise exception 'K8 中止：% 的第 % 个锚点出现 % 次（应为 1），什么都没改', a_name, j, h;
      end if;
      v := replace(v, o, n);
    end loop;
  v_fee := v;
  a_name := 'ops.assert_kapok_projection_parity(uuid)';
  v := pg_get_functiondef('ops.assert_kapok_projection_parity(uuid)'::regprocedure);
  if md5(v) <> '90460482bf5f6b25488334e5873b59cf' then
    raise exception 'K8 中止：% 现行指纹 % 与核对时的 90460482bf5f6b25488334e5873b59cf 不同，什么都没改，请让开发者重新核对', a_name, md5(v);
  end if;
  a_old := array[
    $aov_p1470$  -- ⑦ 账户流水类型（2026-12-14 K5）：dtl.v_revenue_monthly 把 SUCCESS、USD、*_FEE 的账户流水计为 KAPOK 发卡成本。$aov_p1470$,
    $aov_p1471$  --    出现已知 6 类以外的类型或非 USD → WARN：新 *_FEE 已自动计入，需确认；不是 _FEE 结尾的新收费项不会计入，要改视图。$aov_p1471$,
    $aov_p1472$'以 _FEE 结尾的流水计为 KAPOK 发卡成本：新的 _FEE 已自动计入，请确认是否该算；其他新收费项或非 USD 不会计入，请让开发者改视图。'$aov_p1472$];
  a_new := array[
    $anv_p1470$  -- ⑦ 账户流水类型（2026-12-14 K5；K8 改口径）：dtl.v_revenue_monthly 只把 SUCCESS、USD 的 DEPOSIT_FEE（入金费）计为 KAPOK 卡成本，开卡费只进内部卡台账。$anv_p1470$,
    $anv_p1471$  --    出现已知 6 类以外的类型或非 USD → WARN：新收费项不会计入任何成本，需开发者判断归属（P150 ② 也会报）。$anv_p1471$,
    $anv_p1472$'DEPOSIT_FEE（入金费）计为 KAPOK 卡成本，开卡费只进内部卡台账（2026-12-14 K8 起）：新收费项或非 USD 不会计入任何成本，请让开发者判断归属。'$anv_p1472$];
    for j in 1 .. coalesce(array_length(a_old, 1), 0) loop
      o := replace(a_old[j], E'\r\n', E'\n');
      n := replace(a_new[j], E'\r\n', E'\n');
      h := (length(v) - length(replace(v, o, ''))) / length(o);
      if h = 0 and position(E'\n' in o) > 0 and position(E'\r\n' in v) > 0 then
        o := replace(o, E'\n', E'\r\n');
        n := replace(n, E'\n', E'\r\n');
        h := (length(v) - length(replace(v, o, ''))) / length(o);
      end if;
      if h <> 1 then
        raise exception 'K8 中止：% 的第 % 个锚点出现 % 次（应为 1），什么都没改', a_name, j, h;
      end if;
      v := replace(v, o, n);
    end loop;
  v_p147 := v;

  -- ② 备份表：改动前的定义、权限、注释（回滚脚本靠它恢复）
  create table ops.kapok_k8_backup (
    seq int primary key,
    obj text not null unique,
    kind text not null,
    def text,
    acl aclitem[],
    tcomment text,
    ccomments jsonb,
    idx text[],
    extra jsonb,
    saved_at timestamptz not null default now()
  );
  v_obj := 'ops.kapok_k8_backup';
    for g in select distinct a.grantee from pg_class c, aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a
              where c.oid = v_obj::regclass and a.grantee <> c.relowner loop
      execute format('revoke all on table %s from %s', v_obj, case when g.grantee = 0 then 'public' else quote_ident(pg_get_userbyid(g.grantee)) end);
    end loop;
  comment on table ops.kapok_k8_backup is '2026-12-14 KAPOK K8 改动前的定义/权限/注释备份，回滚脚本 20261214_kapok_K8_kapok_fee_cost_down.sql 用它恢复，回滚后自动删除。只有 postgres 能读写。';
  for i in 1 .. 11 loop
    insert into ops.kapok_k8_backup (seq, obj, kind, def, acl, tcomment, ccomments, idx)
    select i, c_chain[i], c.relkind::text, pg_get_viewdef(c.oid), c.relacl, obj_description(c.oid, 'pg_class'),
           (select jsonb_object_agg(a.attname, col_description(c.oid, a.attnum)) from pg_attribute a
             where a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped and col_description(c.oid, a.attnum) is not null),
           (select array_agg(pg_get_indexdef(x.indexrelid) order by x.indexrelid) from pg_index x where x.indrelid = c.oid)
      from pg_class c where c.oid = c_chain[i]::regclass;
  end loop;
  insert into ops.kapok_k8_backup (seq, obj, kind, def, acl, tcomment, ccomments)
  select 20, 'party.v_party_profit_daily', 'v', pg_get_viewdef(c.oid), c.relacl, obj_description(c.oid, 'pg_class'),
         (select jsonb_object_agg(a.attname, col_description(c.oid, a.attnum)) from pg_attribute a
           where a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped and col_description(c.oid, a.attnum) is not null)
    from pg_class c where c.oid = 'party.v_party_profit_daily'::regclass;
  insert into ops.kapok_k8_backup (seq, obj, kind, def) values
    (21, 'dtl.v_revenue_monthly', 'v', pg_get_viewdef('dtl.v_revenue_monthly'::regclass)),
    (22, 'dtl.refresh_onecard_fees_attributed()', 'f', pg_get_functiondef('dtl.refresh_onecard_fees_attributed()'::regprocedure)),
    (23, 'ops.assert_kapok_projection_parity(uuid)', 'f', pg_get_functiondef('ops.assert_kapok_projection_parity(uuid)'::regprocedure));
  insert into ops.kapok_k8_backup (seq, obj, kind, tcomment, extra)
  select 24, 'ops.data_contract:dtl.onecard_fees_attributed_daily', 'row', null,
         jsonb_build_object('daily_continuity_expected', dc.daily_continuity_expected, 'disposition_note', dc.disposition_note)
    from ops.data_contract dc where dc.obj = 'dtl.onecard_fees_attributed_daily';
  insert into ops.kapok_k8_backup (seq, obj, kind, tcomment)
  values (25, 'dtl.onecard_fees_attributed_daily', 't', obj_description('dtl.onecard_fees_attributed_daily'::regclass, 'pg_class'));
  v_rows_before := (select count(*) from cvm.mv_customer_month);

  -- ③ 参数：KAPOK 入金费率 0.5%
  insert into dtl.revenue_params (param_key, valid_from, value, note, updated_by, updated_at)
  values ('kapok_deposit_fee_rate', '2026-12-01', 0.005,
          'KAPOK 入金费率（2026-12-07 起 16 笔入金实测全部 0.5%）。cvm 按 KAPOK 实付 × 本费率计 KAPOK 卡成本；KAPOK 调价时加一行新的，valid_from 取当月 1 日。2026-12-14 K8',
          'claude:kapok_k8', now());

  -- ④ 两个新视图（只有 postgres 能读；party 视图和卡费刷新函数都以 postgres 身份读它们）
  execute 'create view dtl.v_kapok_payment_daily as ' || v_pay;
  v_obj := 'dtl.v_kapok_payment_daily';
    for g in select distinct a.grantee from pg_class c, aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a
              where c.oid = v_obj::regclass and a.grantee <> c.relowner loop
      execute format('revoke all on table %s from %s', v_obj, case when g.grantee = 0 then 'public' else quote_ident(pg_get_userbyid(g.grantee)) end);
    end loop;
  comment on view dtl.v_kapok_payment_daily is '2026-12-14 KAPOK K8：每个广告户每天的 KAPOK 实付（CLEARING − REFUND，USD，SUCCESS）。取数、归户、日切与 fact_onecard_financial_daily 的 ETL 一致（按 card_account_mapping 生效段归户，UTC 日切），只取 merchant_id = KAPOK:PROD。party.v_party_profit_daily 用它把 KAPOK 部分的卡成本改按入金费率算。';
  execute 'create view dtl.v_kapok_issuance_fee_attributed as ' || v_iss;
  v_obj := 'dtl.v_kapok_issuance_fee_attributed';
    for g in select distinct a.grantee from pg_class c, aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a
              where c.oid = v_obj::regclass and a.grantee <> c.relowner loop
      execute format('revoke all on table %s from %s', v_obj, case when g.grantee = 0 then 'public' else quote_ident(pg_get_userbyid(g.grantee)) end);
    end loop;
  comment on view dtl.v_kapok_issuance_fee_attributed is '2026-12-14 KAPOK K8：KAPOK 开卡费（CARD_ISSUANCE_FEE，账户流水不带卡号）逐笔归卡、归广告户。按时间顺序与 2026-12-07 起新建的卡一一配对，配对间隔须在 −120～900 秒内，否则 UNMATCHED；卡按 card_account_mapping 生效段归户，第一段映射之前的算给第一段的户（同 K2）；CARD_UNMAPPED = 卡还没映射。开卡费只进内部卡台账 dtl.onecard_fees_attributed_daily，不进客户账单、不进 cvm。P150 ③④ 监控。';

  -- ⑤ party.v_party_profit_daily：KAPOK 部分的卡成本改按入金费率（万卡部分仍按买卖价差），末尾加 kapok_paid 列
  execute 'create or replace view party.v_party_profit_daily as ' || v_ppd;
  comment on column party.v_party_profit_daily.kapok_paid is '2026-12-14 K8：当天 onecard_paid 里属于 KAPOK 的部分（≥0，不超过 onecard_paid）。onecard_tax = (onecard_paid − kapok_paid) × 万卡价差 + kapok_paid × kapok_deposit_fee_rate。';

  -- ⑥ cvm.mv_customer_month 及其下游 10 个视图：删掉后按新定义重建，权限、注释、索引原样恢复
  drop materialized view cvm.mv_customer_month cascade;
  for r in select * from ops.kapok_k8_backup where seq between 1 and 11 order by seq loop
    if r.kind = 'm' then
      execute 'create materialized view ' || r.obj || ' as ' || case when r.obj = 'cvm.mv_customer_month' then v_mv else rtrim(btrim(r.def), ';') end || ' with data';
      foreach v in array r.idx loop
        execute v;
      end loop;
    else
      execute 'create view ' || r.obj || ' as ' || r.def;
    end if;
  end loop;
  for r in select * from ops.kapok_k8_backup where seq between 1 and 11 order by seq loop
    v_obj := r.obj; v_acl := r.acl; v_tc := r.tcomment; v_cc := r.ccomments; v_kind := r.kind;
    for g in select distinct a.grantee from pg_class c, aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a
              where c.oid = v_obj::regclass and a.grantee <> c.relowner loop
      execute format('revoke all on table %s from %s', v_obj, case when g.grantee = 0 then 'public' else quote_ident(pg_get_userbyid(g.grantee)) end);
    end loop;
    for g in select a.grantee, a.privilege_type, a.is_grantable from pg_class c, aclexplode(v_acl) a
              where c.oid = v_obj::regclass and a.grantee <> c.relowner loop
      execute format('grant %s on table %s to %s%s', g.privilege_type, v_obj,
                     case when g.grantee = 0 then 'public' else quote_ident(pg_get_userbyid(g.grantee)) end,
                     case when g.is_grantable then ' with grant option' else '' end);
    end loop;
    if v_tc is not null then
      execute format('comment on %s %s is %L', case when v_kind = 'm' then 'materialized view' else 'view' end, v_obj, v_tc);
    end if;
    for g in select key, value from jsonb_each_text(coalesce(v_cc, '{}'::jsonb)) loop
      execute format('comment on column %s.%I is %L', v_obj, g.key, g.value);
    end loop;
    if coalesce((select array_agg(x::text order by x::text) from pg_class c, unnest(c.relacl) x where c.oid = v_obj::regclass), '{}')
       is distinct from coalesce((select array_agg(x::text order by x::text) from unnest(v_acl) x), '{}') then
      raise exception 'K8 中止：% 的权限没能恢复成原样（现在 %，原来 %），全部回滚，什么都没改',
        v_obj, (select relacl::text from pg_class where oid = v_obj::regclass), v_acl::text;
    end if;
  end loop;

  -- ⑦ 收入视图：KAPOK 卡成本只算入金费（开卡费、小额费不算）
  execute 'create or replace view dtl.v_revenue_monthly as ' || v_rev;

  -- ⑧ 卡费刷新函数：内部卡台账加进 KAPOK 开卡费
  execute v_fee;
  comment on table dtl.onecard_fees_attributed_daily is '按账号按日归属的卡手续费（万卡：开卡/授权/授权撤销/VCC退款手续费/透支卡补扣；2026-12-14 K8 起加 KAPOK 开卡费，经 dtl.v_kapok_issuance_fee_attributed 归户）。粒度 = (ads_id_norm, ledger_date)。money 层，由 pg_cron:p5-fees-attr-refresh（02:20 UTC）整表重建。只进内部卡台账，不进客户账单、不进 cvm。';

  -- ⑨ P147 ⑦ 说明文字跟着改口径
  execute v_p147;

  -- ⑩ 新断言 P150（只有 postgres 能执行）
  execute v_p150;
  for g in select distinct a.grantee from pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
            where p.oid = 'ops.assert_kapok_fee_attribution(uuid)'::regprocedure and a.grantee <> p.proowner loop
    execute format('revoke all on function ops.assert_kapok_fee_attribution(uuid) from %s',
                   case when g.grantee = 0 then 'public' else quote_ident(pg_get_userbyid(g.grantee)) end);
  end loop;
  insert into ops.assertion_registry (fn, sort_order, enabled, note)
  values ('ops.assert_kapok_fee_attribution', 1347, true,
          'P150 KAPOK 卡费归属：入金费率与参数不符 WARN / 新收费类型 WARN / 开卡费配不上卡或重复 WARN / 已归户开卡费没进内部卡台账 WARN。2026-12-14 K8 安装。');

  -- ⑪ A13：卡费表是事件驱动的（有开卡/授权费的日子才有行），不做每日连续性检查
  update ops.data_contract
     set daily_continuity_expected = false,
         disposition_note = '事件驱动：万卡/KAPOK 卡费只在有开卡、授权等收费的日子才有行，无费日本来就没有行；万卡 2026-12-12 起休眠后更稀疏。2026-12-14 K8 改为不做每日连续性检查（原 A13 报的 11-15/11-20/12-01/12-06 等缺口都是无费日）。'
   where obj = 'dtl.onecard_fees_attributed_daily';

  -- ⑫ 立即生效：重建内部卡台账（同 02:20 定时任务）、刷新 cvm（同 05:20 定时任务，顺带给 A41b 写新基线）
  perform dtl.refresh_onecard_fees_attributed();
  perform cvm.refresh_customer_month();

  -- ⑫ 试跑（写入的断言记录全部回滚）：P150、P147、A13
  begin
    perform ops.assert_kapok_fee_attribution(v_rid);
    perform ops.assert_kapok_projection_parity(v_rid);
    perform ops.assert_daily_continuity(v_rid);
    select count(*) filter (where assertion = 'P150_kapok_fee_attribution'),
           string_agg(obj || '=' || status, ' ') filter (where assertion = 'P150_kapok_fee_attribution'),
           count(*) filter (where assertion = 'P147_kapok_projection'),
           max(status) filter (where assertion = 'A13_daily_continuity' and obj = 'dtl.onecard_fees_attributed_daily')
      into v_n, v_s, v_m, v_st
      from ops.assertion_result where run_id = v_rid;
    raise exception 'K8_PROBE_ROLLBACK';
  exception when others then
    if sqlerrm <> 'K8_PROBE_ROLLBACK' then
      raise exception 'K8 中止：试跑断言出错（%），全部回滚，什么都没改', sqlerrm;
    end if;
  end;
  if v_n <> 4 or v_m <> 7 or v_st is distinct from 'PASS' then
    raise exception 'K8 中止：试跑结果不对（P150 % 行应 4、P147 % 行应 7、A13 卡费表 % 应 PASS），全部回滚，什么都没改', v_n, v_m, v_st;
  end if;
  raise notice 'K8 试跑 P150：%', v_s;

  v_rows_after := (select count(*) from cvm.mv_customer_month);
  if v_rows_after = 0 or v_rows_after < v_rows_before * 0.9 or v_rows_after > v_rows_before * 1.1 then
    raise exception 'K8 中止：cvm.mv_customer_month 重建后 % 行，重建前 % 行，差太多，全部回滚，什么都没改', v_rows_after, v_rows_before;
  end if;
  raise notice 'K8 完成：cvm.mv_customer_month 重建前 % 行、重建后 % 行', v_rows_before, v_rows_after;
end
$k8$;

-- 自检（只读）：1 行，前 10 列应全部为 true，后 3 列是数字
-- 若上面的 DO 块报错中止，这里可能报「relation dtl.v_kapok_payment_daily does not exist」，属正常，把 DO 块的报错发给开发者即可
select
  (select value from dtl.revenue_params where param_key = 'kapok_deposit_fee_rate' and valid_from = '2026-12-01') = 0.005 as "入金费率参数已加",
  to_regclass('dtl.v_kapok_payment_daily') is not null
  and to_regclass('dtl.v_kapok_issuance_fee_attributed') is not null                  as "两个新视图已建",
  not has_table_privilege('anon', 'dtl.v_kapok_payment_daily', 'select')
  and not has_table_privilege('authenticated', 'dtl.v_kapok_payment_daily', 'select')
  and not has_table_privilege('fm_rps_app', 'dtl.v_kapok_payment_daily', 'select')
  and not has_table_privilege('anon', 'dtl.v_kapok_issuance_fee_attributed', 'select')
  and not has_table_privilege('fm_rps_app', 'dtl.v_kapok_issuance_fee_attributed', 'select')
  and not has_table_privilege('anon', 'ops.kapok_k8_backup', 'select')
  and not has_table_privilege('fm_rps_app', 'ops.kapok_k8_backup', 'select')
  and not has_function_privilege('anon', 'ops.assert_kapok_fee_attribution(uuid)', 'execute')
  and not has_function_privilege('fm_rps_app', 'ops.assert_kapok_fee_attribution(uuid)', 'execute') as "新对象不外露",
  exists (select 1 from pg_attribute where attrelid = 'party.v_party_profit_daily'::regclass and attname = 'kapok_paid')
  and position('kshare_m' in pg_get_viewdef('cvm.mv_customer_month'::regclass)) > 0  as "party视图与cvm已改",
  (select count(*) from unnest(array['cvm.mv_customer_month', 'cvm.v_full_set', 'cvm.v_eligible_set', 'cvm.v_customer_monthly',
     'cvm.v_revenue_movement', 'cvm.v_scored_set', 'cvm.v_active_set', 'cvm.v_customer_scorecard',
     'cvm.v_revenue_concentration', 'cvm.v_revenue_waterfall', 'cvm.v_customer_grade']) x
    where to_regclass(x) is not null) = 11
  and (select count(*) from pg_index where indrelid = 'cvm.mv_customer_month'::regclass) = 2     as "cvm级联链11个对象和索引齐全",
  position('''DEPOSIT_FEE''::text)' in pg_get_viewdef('dtl.v_revenue_monthly'::regclass)) > 0  as "收入视图只算入金费",
  position('v_kapok_issuance_fee_attributed' in pg_get_functiondef('dtl.refresh_onecard_fees_attributed()'::regprocedure)) > 0
  and position('K8 改口径' in pg_get_functiondef('ops.assert_kapok_projection_parity(uuid)'::regprocedure)) > 0 as "卡费函数与P147已改",
  exists (select 1 from ops.assertion_registry where fn = 'ops.assert_kapok_fee_attribution' and sort_order = 1347 and enabled) as "P150已登记",
  (select not daily_continuity_expected from ops.data_contract where obj = 'dtl.onecard_fees_attributed_daily') as "A13卡费表改为事件驱动",
  not exists (
    select 1
    from (select regexp_replace(k.ad_account_id, '^act_', '') a, k.ledger_date d, sum(k.fee_amount) s
            from dtl.v_kapok_issuance_fee_attributed k where k.ad_account_id is not null group by 1, 2) k
    left join dtl.onecard_fees_attributed_daily t on t.ads_id_norm = k.a and t.ledger_date = k.d
    where t.fee_amount is null or t.fee_amount < k.s - 0.005)                       as "KAPOK开卡费已进内部卡台账",
  (select sum(cost_onecard_tax_actual) from cvm.mv_customer_month where month = '2026-12-01')   as "12月cvm实际卡成本",
  (select sum(cost_onecard_tax_accrued) from cvm.mv_customer_month where month = '2026-12-01')  as "12月cvm计提卡成本",
  (select sum(onecard_tax_cost) from dtl.v_revenue_monthly where month = '2026-12-01')           as "12月收入视图卡成本";
