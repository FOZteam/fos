-- =====================================================================
-- KAPOK 接入 · RPS 迁移 批次 K（K6）回滚 · 事实表 card_payment_net 恢复为扣 KAPOK 撤销
-- 执行位置：Supabase 控制台 → SQL Editor（项目 emeajpxhvbodhbolgete），Owner 整份粘贴执行。
-- 时间：避开 UTC 01:00–01:45、05:00–05:50（自动对账），以及每小时 :18–:37。脚本会自己检查。
-- 只改 public.etl_refresh_fact_onecard_financial_daily(date,date)，回到 K6 之前的指纹 7427abbb，
-- 然后重算 2026-12-05 ～ UTC 今天+5 的事实表。
-- =====================================================================
begin;

do $chk$
declare v_hm int := extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC');
begin
  if v_hm between 100 and 145 or v_hm between 500 and 550 then
    raise exception 'K6 回滚中止：现在是 UTC %，在自动对账时段，请过了再执行', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
  if extract(minute from now() at time zone 'UTC') between 18 and 37 then
    raise exception 'K6 回滚中止：现在是 UTC %，请在每小时 :38 ～ 次小时 :17 之间执行', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
end
$chk$;

do $fix$
declare
  c_sig  text := 'public.etl_refresh_fact_onecard_financial_daily(date,date)';
  c_md5  text := 'ca7a018b597a43e89d292613853023f5';
  c_old1 text := $o$txn_type='AUTH_CANCEL' and not is_kapok then txn_amount else 0 end) as auth_cancel_amount,  -- [KAPOK K6] KAPOK 撤销不计：撤销对应的授权没有清算行，与正式对账 run_recon_day_staged 一致$o$;
  c_new1 text := $n$txn_type='AUTH_CANCEL' then txn_amount else 0 end) as auth_cancel_amount,$n$;
  c_old2 text := $o$is_kapok and txn_type = 'REFUND' then -txn_amount   -- [KAPOK K6] KAPOK 撤销已不进 auth_cancel_amount，这里不再抵$o$;
  c_new2 text := $n$is_kapok and txn_type in ('REFUND','AUTH_CANCEL') then -txn_amount$n$;
  v text; h int; i int;
  a_old text[]; a_new text[];
begin
  v := pg_get_functiondef(c_sig::regprocedure);
  if md5(v) <> c_md5 then
    raise exception 'K6 回滚中止：事实表函数现行指纹 % 与 K6 之后的 % 不同，请让开发者重新核对', md5(v), c_md5;
  end if;
  a_old := array[c_old1, c_old2];
  a_new := array[c_new1, c_new2];
  for i in 1..2 loop
    h := (length(v) - length(replace(v, a_old[i], ''))) / length(a_old[i]);
    if h <> 1 then
      raise exception 'K6 回滚中止：第 % 处锚点出现 % 次（应为 1），什么都没改', i, h;
    end if;
    v := replace(v, a_old[i], a_new[i]);
  end loop;
  execute v;
  perform public.etl_refresh_fact_onecard_financial_daily(date '2026-12-05', (now() at time zone 'UTC')::date + 5);
end
$fix$;

-- 自检（全部应为 true）
select * from (values
  ('1 回到 K6 之前的指纹 7427abbb',
     md5(pg_get_functiondef('public.etl_refresh_fact_onecard_financial_daily(date,date)'::regprocedure)) = '7427abbb6cc2fe896acd18f6c8e5f259')
) t(check_item, ok);
commit;
