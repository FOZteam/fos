-- =====================================================================
-- 2026-12-18 KAPOK K11 · 万卡休眠开关不再被「失败的授权」唤醒
-- 执行位置：Supabase SQL Editor（RPS 项目 emeajpxhvbodhbolgete），整份粘贴，点一次 Run
-- 回滚文件：20261218_kapok_K11_wanka_dormant_ignore_failed_down.sql
-- ---------------------------------------------------------------------
-- 背景
--   K7（12-14）登记「万卡自 2026-12-12 01:00 UTC 起休眠」，并约定：此后只要有一笔新的万卡交易入库，
--   开关自动判为「已恢复」。
--   12-15 入库了 3 笔万卡交易，全部是 AUTH / FAILED / 金额 0（有人刷已停用的万卡被拒），
--   开关因此被判为「已恢复」，ops.wanka_dormant() 从 12-15 10:00 UTC 起返回 false。
--   后果：
--     - DQ「万卡当天 0 笔」重新判 ERROR → run_recon_day 把当天全部户标成 DATA_GAP
--       （12-13、12-14、12-17 三天，每天约 1595 户）；
--     - CCS 闸① 不认识 DATA_GAP → 12-18 判定轮 32 张卡转 MANUAL/G1_UNKNOWN_STATUS；
--     - K7 降级过的其他 6 处万卡断供监控也一起恢复报警。
--   12-12 01:00 UTC 之后入库的非 KAPOK 交易只有这 3 笔 FAILED，没有任何 SUCCESS / PROCESS，
--   万卡业务并没有恢复。
--
-- 做什么
--   只改 ops.wanka_dormant() 一处：判断「休眠后有没有新的万卡交易」时，不算 status = 'FAILED' 的交易。
--   SUCCESS、PROCESS（处理中）照样算，所以万卡真有业务进来时，开关照旧自动恢复。
--   ops.wanka_dormant_label()、ops.wanka_dormancy_resumed() 都是调用它的，不用改，跟着生效。
--
-- 不改什么：开关表、其他函数、对账逻辑、CCS、权限都不动。函数签名、属主、security definer、
--   search_path、stable 与原来一样；create or replace 保留原有执行权限。
--
-- 安全设计
--   - 时间闸：UTC 01:00–01:45、05:00–05:50（自动对账），以及每小时 :15–:37（看门狗 :17、断言 :30、
--     KAPOK 投影 :23/:27）拒绝执行。请在每小时 :38 ～ 次小时 :14 之间执行。
--   - 先核对：执行角色是 postgres、函数现行指纹与 12-18 核对时一致、权限一致、
--     开关表里万卡行的 dormant_since 还是 2026-12-12 01:00 UTC、
--     这之后入库的非 KAPOK 非 FAILED 交易仍是 0 笔（万卡真恢复了就不该改，直接中止）。全部通过才动手。
--   - 改完在同一个 DO 块里立即核对：wanka_dormant() = true、label 有内容、resumed() = false、权限没变。
--     任何一项不符 → 整块回滚，什么都不改。
--   - 不用临时表；拿锁最多等 30 秒；整块不到 1 秒。
--
-- 执行后预期
--   - 消息里有一条 NOTICE「K11 完成：…」。
--   - 最后一条 SELECT 输出 1 行，5 列全部为 true。
--   - 下一次自动对账（北京 13:00–13:50，即 UTC 05:00–05:50）重跑最近几天时，DATA_GAP 应消失；
--     之后 CCS 判定轮自动重判那 32 张 MANUAL 卡。由开发者只读核对。
--   - 下一次看门狗 / 体检会恢复「万卡休眠中」的说明，万卡断供类告警回到 INFO / PASS。
-- =====================================================================

set statement_timeout = '1min';
set lock_timeout = '30s';

do $k11$
declare
  c_fp_old text := '85793c02fd9b9edbc143ea9cefef7e14';
  c_acl    text := '{postgres=X/postgres,service_role=X/postgres,fm_rps_app=X/postgres}';
  v_hm int := extract(hour from now() at time zone 'UTC') * 100 + extract(minute from now() at time zone 'UTC');
  v_n int;
begin
  if current_user <> 'postgres' then
    raise exception 'K11 中止：当前角色是 %，必须用 postgres 执行（SQL Editor 默认就是），什么都没改', current_user;
  end if;

  -- ① 时间闸
  if v_hm between 100 and 145 or v_hm between 500 and 550 then
    raise exception 'K11 中止：现在是 UTC %，在自动对账时段，请过了再执行，什么都没改', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;
  if extract(minute from now() at time zone 'UTC') between 15 and 37 then
    raise exception 'K11 中止：现在是 UTC %，看门狗（:17）、断言跑批（:30）、KAPOK 投影可能在跑，请在每小时 :38 ～ 次小时 :14 之间执行，什么都没改', to_char(now() at time zone 'UTC', 'HH24:MI');
  end if;

  -- ② 核对，全部通过才动手
  if md5(pg_get_functiondef('ops.wanka_dormant()'::regprocedure)) is distinct from c_fp_old then
    raise exception 'K11 中止：ops.wanka_dormant() 现行指纹 % 与核对时的 % 不同（K11 已执行过？或被改过），什么都没改，请让开发者重新核对',
      md5(pg_get_functiondef('ops.wanka_dormant()'::regprocedure)), c_fp_old;
  end if;
  if (select proacl::text from pg_proc where oid = 'ops.wanka_dormant()'::regprocedure) is distinct from c_acl then
    raise exception 'K11 中止：ops.wanka_dormant() 的权限与核对时不同，什么都没改，请让开发者重新核对';
  end if;

  lock table ops.source_dormancy in share mode;

  if not exists (select 1 from ops.source_dormancy
                  where source = 'wanka' and dormant_since = timestamptz '2026-12-12 01:00:00+00') then
    raise exception 'K11 中止：开关表里没有「万卡 2026-12-12 01:00 UTC 起休眠」这一行（被清过或改过？），什么都没改，请让开发者重新核对';
  end if;

  select count(*) into v_n
    from raw.raw_onecard_transactions t
   where t.created_at > timestamptz '2026-12-12 01:00:00+00'
     and t.merchant_id is distinct from 'KAPOK:PROD'
     and t.status <> 'FAILED';
  if v_n <> 0 then
    raise exception 'K11 中止：休眠登记后已有 % 笔非失败的万卡交易入库，万卡可能真的恢复了，不该改开关。什么都没改，请让开发者核对', v_n;
  end if;

  -- ③ 只改这一个函数：多一个条件 t.status <> 'FAILED'，其余一字不动
  create or replace function ops.wanka_dormant() returns boolean
    language sql stable security definer set search_path = ''
  as $f$
    select exists (
      select 1 from ops.source_dormancy d
      where d.source = 'wanka'
        and not exists (select 1 from raw.raw_onecard_transactions t
                        where t.created_at > d.dormant_since
                          and t.merchant_id is distinct from 'KAPOK:PROD'
                          and t.status <> 'FAILED'))  -- [KAPOK K11] 失败的授权（刷已停用卡被拒）不算万卡恢复
  $f$;
  comment on function ops.wanka_dormant() is
    '2026-12-14 KAPOK K7：万卡是否处于休眠（ops.source_dormancy 有万卡行，且之后没有新的万卡交易入库）。KAPOK 投影行不算。'
    '2026-12-18 K11：status = FAILED 的交易也不算（12-15 三笔被拒的 0 元授权曾误唤醒开关）。';

  -- ④ 立即核对，不符就整块回滚
  if not ops.wanka_dormant() then
    raise exception 'K11 中止：改完后 wanka_dormant() 仍为 false，已全部回滚，什么都没改，请把这行报错发给开发者';
  end if;
  if ops.wanka_dormant_label() is null or ops.wanka_dormancy_resumed() then
    raise exception 'K11 中止：改完后休眠说明为空或仍判为恢复，已全部回滚，什么都没改，请把这行报错发给开发者';
  end if;
  if (select proacl::text from pg_proc where oid = 'ops.wanka_dormant()'::regprocedure) is distinct from c_acl then
    raise exception 'K11 中止：改完后权限变了，已全部回滚，什么都没改，请把这行报错发给开发者';
  end if;

  raise notice 'K11 完成：ops.wanka_dormant() 已不算 FAILED 交易，万卡重新判为休眠（%）', ops.wanka_dormant_label();
end
$k11$;

-- 自检（只读）：1 行，5 列应全部为 true
select
  ops.wanka_dormant()                                                                  as "万卡判为休眠",
  ops.wanka_dormant_label() like '万卡休眠中（2026-12-12 01:00 UTC 起%'                    as "休眠说明正确",
  not ops.wanka_dormancy_resumed()                                                     as "未误报恢复",
  (select prosrc like '%t.status <> ''FAILED''%' from pg_proc where oid = 'ops.wanka_dormant()'::regprocedure) as "新条件已生效",
  (select proacl::text = '{postgres=X/postgres,service_role=X/postgres,fm_rps_app=X/postgres}'
     and prosecdef and provolatile = 's'
     from pg_proc where oid = 'ops.wanka_dormant()'::regprocedure)                      as "权限与属性不变";
