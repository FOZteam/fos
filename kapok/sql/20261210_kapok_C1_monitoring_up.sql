-- =====================================================================
-- KAPOK 接入 · RPS 迁移 批次 C（C1）· 监控闭环：新鲜度 + KAPOK 绑定断言
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 粘贴执行。
--
-- 内容：
--   1) health.collect_freshness() 追加两行 KAPOK 新鲜度（每日 health-daily 01:00 UTC 发 Slack）：
--        · raw.kapok_card_note_history.last_seen_at   9 小时  CRIT  KAPOK 采集断供（每小时一轮）
--        · raw.raw_kapok_card_txn.transaction_time   30 小时  WARN  KAPOK 最近一笔卡交易的业务时间
--      做法同 B1：读现行定义 → 核对指纹 83d9d37406a4243f12d9895eacf14c70 → 只在
--      「万卡资金流水」那一行后面插入两行 → 重建。其余字节不变。
--   2) 新断言 ops.assert_kapok_mapping（P146，每 6 小时随 ops-assertions 跑，告警走现有 send_assertion_alert）：
--        · note_sync_backlog   KAPOK 当前备注能解析出账户号、超过 3 小时仍没有对应绑定，
--                              且不在最近一轮实写的 UNMATCHED 里（UNMATCHED 已有 CARD_NICKNAME_NO_META_ACCOUNT 告警）
--        · spending_unmapped   KAPOK 卡近 7 天成功消费 ≥ 5 美元，但卡上没有生效中的绑定（备注空/格式不对）
--        · same_last4_dual     同一广告账户同时挂着「在线的万卡绑定」和「KAPOK 绑定」，两卡尾号相同
--                              （下线规则 R3/E1/E2/KEEP 都按尾号判，尾号相同会判错）
--      三项都是 WARN（不是 FAIL）：需要人去改备注/核对，不代表数据断供。
--   3) 断言登记 ops.assertion_registry（sort_order = 现有最大值 + 1）。
-- 不含 drop。
-- =====================================================================
begin;

-- ---------------------------------------------------------------------
-- 1) health.collect_freshness 追加 KAPOK 两行
-- ---------------------------------------------------------------------
do $mig$
declare
  v_def    text;
  v_anchor constant text := '''万卡资金流水（宝塔 04:10 MYT）''';
  v_add    constant text :=
    E'\n    union all select ''raw.kapok_card_note_history'',''last_seen_at'',(select max(last_seen_at) from raw.kapok_card_note_history), interval ''9 hours'',''CRIT'',''KAPOK 卡快照采集断供（宝塔 rps_kapok_sync 每小时一轮）'''
    || E'\n    union all select ''raw.raw_kapok_card_txn'',''transaction_time'',(select max(transaction_time) from raw.raw_kapok_card_txn), interval ''30 hours'',''WARN'',''KAPOK 最近一笔卡交易的业务时间''';
  v_hits int;
begin
  v_def := pg_get_functiondef('health.collect_freshness()'::regprocedure);
  if md5(v_def) <> '83d9d37406a4243f12d9895eacf14c70' then
    raise exception 'C1 中止：health.collect_freshness 现行指纹 % 与导出时不同（已被改过），请先让开发者重新核对', md5(v_def);
  end if;
  v_hits := (length(v_def) - length(replace(v_def, v_anchor, ''))) / length(v_anchor);
  if v_hits <> 1 then
    raise exception 'C1 中止：锚点出现 % 次（应为 1 次）', v_hits;
  end if;
  execute replace(v_def, v_anchor, v_anchor || v_add);
end
$mig$;

-- ---------------------------------------------------------------------
-- 2) 断言 P146
-- ---------------------------------------------------------------------
create or replace function ops.assert_kapok_mapping(p_run_id uuid)
returns void
language plpgsql
security definer
set search_path to 'ops', 'public', 'pg_catalog'
as $function$
declare
  v_live uuid;
  v_n    int;
  v_s    text;
begin
  -- ① 备注已写好、超过 3 小时仍没绑上（认号函数每小时跑两轮，3 小时没绑上就是卡住了）
  select run_id into v_live
  from map.mapping_sync_run
  where not dry_run and finished_at is not null
  order by started_at desc limit 1;

  with k as (
    select h.card_id,
           right(coalesce(h.mask_card_number, ''), 4) as l4,
           'act_' || substring(btrim(h.card_note) from '\+([0-9]{8,20})$') as acct,
           h.valid_from
    from raw.kapok_card_note_history h
    where h.is_current
      and btrim(coalesce(h.card_note, '')) ~ '\+[0-9]{8,20}$'
  )
  select count(*), left(string_agg('尾号' || k.l4 || '→' || k.acct, '，' order by k.valid_from), 300)
    into v_n, v_s
  from k
  where k.valid_from < now() - interval '3 hours'
    and not exists (select 1 from public.card_account_mapping m
                    where m.merchant_id = 'KAPOK:PROD' and m.card_no = k.card_id and m.ad_account_id = k.acct)
    and not exists (select 1 from map.mapping_sync_diff d
                    where d.run_id = v_live and d.kind = 'UNMATCHED'
                      and d.card_no = k.card_id and d.ad_account_id = k.acct);

  insert into ops.assertion_result (run_id, assertion, obj, status, detail, metric)
  values (p_run_id, 'P146_kapok_mapping', 'note_sync_backlog',
          case when v_n = 0 then 'PASS' else 'WARN' end,
          case when v_n = 0 then 'KAPOK 卡备注里能解析出账户号的，3 小时内都已生成绑定。'
               else format('%s 张 KAPOK 卡备注已写账户号超过 3 小时仍没有绑定（且不属于「Meta 侧找不到此号」）。'
                           '看 map.mapping_sync_run 最近几轮是否报错/拒跑。样本：%s', v_n, v_s) end,
          v_n);

  -- ② 在消费但没有生效绑定（≥5 美元，过滤掉绑卡验证的小额授权）
  with s as (
    select c.card_id, sum(abs(coalesce(c.transaction_amount_cents, 0))) as cents
    from raw.raw_kapok_card_txn c
    where c.transaction_type = 'AUTHORIZATION' and c.status = 'APPROVED'
      and c.transaction_time > now() - interval '7 days'
    group by c.card_id
    having sum(abs(coalesce(c.transaction_amount_cents, 0))) >= 500
  )
  select count(*),
         left(string_agg('尾号' || right(coalesce(h.mask_card_number, ''), 4) || '（'
                         || case when h.card_note is null then '备注空'
                                 when btrim(h.card_note) ~ '\+[0-9]{8,20}$' then '备注有号但未绑'
                                 else '备注格式不对' end
                         || '，7天 $' || round(s.cents / 100.0, 2) || '）', '，' order by s.cents desc), 300)
    into v_n, v_s
  from s
  left join raw.kapok_card_note_history h on h.card_id = s.card_id and h.is_current
  where not exists (select 1 from public.card_account_mapping m
                    where m.card_no = s.card_id and m.status = 'ACTIVE' and m.effective_to is null);

  insert into ops.assertion_result (run_id, assertion, obj, status, detail, metric)
  values (p_run_id, 'P146_kapok_mapping', 'spending_unmapped',
          case when v_n = 0 then 'PASS' else 'WARN' end,
          case when v_n = 0 then '近 7 天有消费（≥5 美元）的 KAPOK 卡都有生效绑定。'
               else format('%s 张 KAPOK 卡近 7 天在消费（≥5 美元）但没有生效绑定 —— 消费记不到任何账户上。'
                           '处理：在 KAPOK 后台把卡备注改成「名称+账户号」格式，认号函数会在 1 小时内自动绑定。样本：%s', v_n, v_s) end,
          v_n);

  -- ③ 同账户「在线万卡绑定」与「KAPOK 绑定」尾号相同
  select count(*),
         left(string_agg(km.ad_account_id || '（尾号' || right(km.mask_card_number, 4) || '）', '，'), 300)
    into v_n, v_s
  from public.card_account_mapping km
  join public.card_account_mapping om
    on om.ad_account_id = km.ad_account_id
   and om.merchant_id is distinct from 'KAPOK:PROD'
   and right(coalesce(om.mask_card_number, ''), 4) = right(coalesce(km.mask_card_number, ''), 4)
  where km.merchant_id = 'KAPOK:PROD'
    and km.status = 'ACTIVE' and km.effective_to is null
    and om.status = 'ACTIVE' and om.effective_to is null
    and not exists (select 1 from map.mapping_offline_state s
                    where s.card_no = om.card_no and s.ad_account_id = om.ad_account_id and s.is_offline);

  insert into ops.assertion_result (run_id, assertion, obj, status, detail, metric)
  values (p_run_id, 'P146_kapok_mapping', 'same_last4_dual',
          case when v_n = 0 then 'PASS' else 'WARN' end,
          case when v_n = 0 then '没有账户同时挂着尾号相同的在线万卡卡与 KAPOK 卡。'
               else format('%s 个账户同时挂着尾号相同的在线万卡卡与 KAPOK 卡 —— 下线规则按尾号判，'
                           '会分不清 Meta 在扣哪张卡（R3/E1/E2/KEEP 可能判错）。请人工确认后在 AMS/卡备注上区分。样本：%s', v_n, v_s) end,
          v_n);
end
$function$;

revoke all on function ops.assert_kapok_mapping(uuid) from public;

-- ---------------------------------------------------------------------
-- 3) 登记到断言清单
-- ---------------------------------------------------------------------
insert into ops.assertion_registry (fn, sort_order, enabled, note, added_by)
select 'ops.assert_kapok_mapping', max(sort_order) + 1, true,
       'P146 KAPOK 绑定健康：备注已写超 3h 未绑 / 在消费(≥$5/7天)无生效绑定 / 同账户万卡与KAPOK尾号相同。三项均 WARN。2026-12-10 KAPOK 接入批次 C1',
       'claude:kapok_c1_20261210'
from ops.assertion_registry;

commit;

-- 执行后核对（只读）—— 期望：fresh_has_kapok=true、collect_rows 能出结果不报错、
--   assert_registered=true、kapok_fresh_alerts=0（KAPOK 采集正常时不该出现在新鲜度告警里）
select position('raw.kapok_card_note_history' in pg_get_functiondef('health.collect_freshness()'::regprocedure)) > 0 as fresh_has_kapok,
       (select count(*) from health.collect_freshness())                                                           as collect_rows,
       (select count(*) from health.collect_freshness() f where f.fkey ~ 'kapok')                                  as kapok_fresh_alerts,
       exists (select 1 from ops.assertion_registry where fn = 'ops.assert_kapok_mapping' and enabled)             as assert_registered;
