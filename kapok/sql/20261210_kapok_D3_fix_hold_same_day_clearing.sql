-- =====================================================================
-- KAPOK 接入 · 批次 D3 修复：当天（UTC）的 KAPOK 清算先不投影，UTC 日期过了再投
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 粘贴执行。只执行一次。
-- 时间：避开 UTC 01:00–01:45、05:00–05:50（= 北京 09:00–09:45、13:00–13:50）。脚本会自己检查。
--
-- 根因（D3 第 3 步后只读核对发现）：
--   对账分配函数 refresh_recon_payment_allocation 的「就近让位」规则，靠 fact_meta_billing_daily 判断
--   「这笔清算当天，该账户有没有自家账单」；有就让给清算日自己，没有就允许别的日期（D-2~D+2、D+3~D+5）认领。
--   fact_meta_billing_daily 只在对账跑到那一天时才生成 —— 今天的那行要明天 01:05 才有。
--   万卡的清算是次日 21:08 UTC 批量到，对账跑时「今天的清算」几乎不存在，所以没事；
--   KAPOK 授权即清算、实时到达，每次重算过去的日期都会把「今天」的 KAPOK 清算抢走
--   （实测：12-07 抢了 15 笔今天的清算 $1,604.56，12-08 抢了 7 笔 $315.00；明天 12-10 自己对账时它们已被占用 → 12-10 被饿死）。
--   这不是一次性问题：每天 05:40 的 catchup 都会重演。
--
-- 修复（只改投影器 1 处，对账引擎不动）：
--   ops.kapok_txn_projection_run 生成 CLEARING 行时加条件：交易的 UTC 日期 < 当前 UTC 日期。
--   当天的 KAPOK 只有 AUTH（与万卡当天只有授权一致），UTC 00:23 的那一轮把前一天的清算投进来，
--   01:05 的 daily-recon-main 对 D-1 对账时，D-1 的账单与清算都已就位；授权匹配（只看 AUTH）不受影响。
--
-- 本脚本（一个事务）：
--   1) 核对投影器现行指纹 → 锚点必须恰好 1 处 → 替换 → 重建（属主/权限/SECURITY DEFINER 不变）
--   2) 立刻跑一轮投影：删除已投影的「今天」清算行
--   3) 清掉第 3 步的完成标记（kapok_d3_20261210_done），让 12-07~12-09 用修复后的数据重新逐日重算
--      （快照 kapok_d3_20261210 保留不动，仍是 KAPOK 进来之前的原值）
-- 执行完：不用再跑第 2 步（授权匹配只看授权，不受影响）；直接反复执行第 3 步直到 remaining = 0，再执行第 4 步。
-- =====================================================================
begin;

do $chk$
declare v_hm int := extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC');
begin
  if v_hm between 100 and 145 or v_hm between 500 and 550 then
    raise exception 'D3 修复中止：现在是 UTC %，在自动对账时段，请过了再执行', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
  if (select active from cron.job where jobname = 'kapok-txn-projector') then
    raise exception 'D3 修复中止：kapok-txn-projector 已启用（第 4 步已执行），请让开发者重新核对';
  end if;
  if exists (select 1 from public.recon_backfill_queue where status in ('PENDING','RUNNING')) then
    raise exception 'D3 修复中止：回填队列有 PENDING/RUNNING 任务，请 15 分钟后再试';
  end if;
end
$chk$;

do $fix$
declare
  c_sig text := 'ops.kapok_txn_projection_run(boolean,boolean)';
  c_md5 text := '3ae8b00a60bedf0403c3150fa3fcb2fa';
  c_old text := $o$and not b.reversed and (b.billing_amount_cents > 100 or b.small_meta_match)$o$;
  c_new text := $n$and not b.reversed and (b.billing_amount_cents > 100 or b.small_meta_match) and (b.transaction_time at time zone 'UTC')::date < (pg_catalog.now() at time zone 'UTC')::date$n$;
  v text; h int;
begin
  v := pg_get_functiondef(c_sig::regprocedure);
  if md5(v) <> c_md5 then
    raise exception 'D3 修复中止：投影器现行指纹 % 与核对时的 % 不同，请让开发者重新核对', md5(v), c_md5;
  end if;
  h := (length(v) - length(replace(v, c_old, ''))) / length(c_old);
  if h <> 1 then
    raise exception 'D3 修复中止：锚点出现 % 次（应为 1）', h;
  end if;
  execute replace(v, c_old, c_new);
end
$fix$;

comment on function ops.kapok_txn_projection_run(boolean, boolean) is
  '2026-12-10 KAPOK D2：把 raw.raw_kapok_card_txn 投影进 raw.raw_onecard_transactions（merchant_id=KAPOK:PROD，txn_no KAPOK:A|C|R:<id>，id≥9e12）。'
  '规则见 kapok/sql/20261210_kapok_D2_txn_projector_up.sql 头部。p_dry_run=true 只算不写。'
  '｜2026-12-10 D3 修复：CLEARING 只投 UTC 日期已过去的交易（当天只有 AUTH），让对账「就近让位」能看到清算日的自家账单。';

select ops.kapok_txn_projection_run(false, false) as projection_result;

delete from public.recon_backfill_shadow_snapshot where snapshot_tag = 'kapok_d3_20261210_done';

commit;

-- 执行后核对（只读）—— 期望 4 行 ok 全是 true
select obj, ok, detail from (values
  ('1 fix in projector',
     position($a$< (pg_catalog.now() at time zone 'UTC')::date$a$ in pg_get_functiondef('ops.kapok_txn_projection_run(boolean,boolean)'::regprocedure)) > 0, null),
  ('2 no same-day clearing',
     not exists (select 1 from raw.raw_onecard_transactions
                 where id >= 9000000000000 and txn_type = 'CLEARING'
                   and (create_time_utc at time zone 'UTC')::date >= (now() at time zone 'UTC')::date), null),
  ('3 earlier clearings kept',
     exists (select 1 from raw.raw_onecard_transactions where id >= 9000000000000 and txn_type = 'CLEARING'),
     (select count(*)::text || ' 行清算' from raw.raw_onecard_transactions where id >= 9000000000000 and txn_type = 'CLEARING')),
  ('4 step-3 markers cleared, snapshot kept',
     not exists (select 1 from public.recon_backfill_shadow_snapshot where snapshot_tag = 'kapok_d3_20261210_done')
     and exists (select 1 from public.recon_backfill_shadow_snapshot where snapshot_tag = 'kapok_d3_20261210'), null)
) v(obj, ok, detail);
