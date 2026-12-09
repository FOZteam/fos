-- =====================================================================
-- KAPOK 接入 · RPS 迁移 批次 A（A1）· 自测（整段在事务里，最后 ROLLBACK，不留任何数据）
-- 执行位置：Supabase 控制台 → SQL Editor。A1_up 成功后可选执行。
-- 用的是假卡号 900000000000000001 / 900000000000000002（KAPOK 不存在的号段），
-- 假备注里的账户号也是假的。结果在最后一个 SELECT 输出，期望值写在列名里。
-- =====================================================================
begin;

create temp table _t(step text, got text, expect text) on commit drop;

-- 沙箱域名应被拒绝
do $$
begin
  perform public.upsert_kapok_card_note_history('900000000000000001','411111','0001','x+12345678','ACTIVE',
          '2026-12-01T00:00:00Z','sandbox-open.kapokmumian.com','2026-12-09T01:00:00Z');
  insert into _t values ('sandbox_host_blocked','NOT BLOCKED','BLOCKED');
exception when check_violation then
  insert into _t values ('sandbox_host_blocked','BLOCKED','BLOCKED');
end $$;

insert into _t select 'note_new',
  public.upsert_kapok_card_note_history('900000000000000001','411111','0001','acc+12345678','ACTIVE',
    '2026-12-01T00:00:00Z','api.kapokmumian.com','2026-12-09T01:00:00Z'), 'NEW';
insert into _t select 'note_same',
  public.upsert_kapok_card_note_history('900000000000000001','411111','0001','acc+12345678','ACTIVE',
    '2026-12-01T00:00:00Z','api.kapokmumian.com','2026-12-09T02:00:00Z'), 'UNCHANGED';
insert into _t select 'status_change',
  public.upsert_kapok_card_note_history('900000000000000001','411111','0001','acc+12345678','FROZEN',
    '2026-12-01T00:00:00Z','api.kapokmumian.com','2026-12-09T03:00:00Z'), 'CHANGED';
insert into _t select 'note_change',
  public.upsert_kapok_card_note_history('900000000000000001','411111','0001','disabled+12345678','FROZEN',
    '2026-12-01T00:00:00Z','api.kapokmumian.com','2026-12-09T04:00:00Z'), 'CHANGED';
insert into _t select 'stale_obs',
  public.upsert_kapok_card_note_history('900000000000000001','411111','0001','acc+99999999','ACTIVE',
    '2026-12-01T00:00:00Z','api.kapokmumian.com','2026-12-09T00:30:00Z'), 'STALE';

-- 目录：当前状态 FROZEN→SUSPENDED，备注为最新
insert into _t select 'dir_row', card_nickname||'|'||card_status||'|'||merchant_id||'|'||mask_card_number,
  'disabled+12345678|SUSPENDED|KAPOK:PROD|411111******0001'
from fm.v_card_directory where card_no='900000000000000001';

-- 认号源：3 个版本里只有 2 个备注段；第一段起点 = 开卡时间
insert into _t select 'mapsrc_segments',
  string_agg(owner_full_name||'@'||to_char(create_time_utc at time zone 'UTC','YYYY-MM-DD"T"HH24:MI'), ',' order by create_time_utc),
  'acc+12345678@2026-12-01T00:00,disabled+12345678@2026-12-09T04:00'
from raw.v_card_mapping_source where card_no='900000000000000001';

-- 账户流水：LOAD 进充值视图，PENDING→PROCESS；version 回退不覆盖；cardId=0 视为非卡
insert into _t select 'atxn_first', public.upsert_kapok_account_txn(jsonb_build_array(
  jsonb_build_object('transactionId','ZZTEST-L1','cardId','900000000000000001','transactionType','LOAD',
    'transactionStatus',jsonb_build_object('code','PENDING','reason',''),'transactionAmount',2500,
    'transactionCurrency','USD','transactionTime','2026-12-09T05:00:00Z','version',1),
  jsonb_build_object('transactionId','ZZTEST-D1','cardId',0,'transactionType','DEPOSIT',
    'transactionStatus',jsonb_build_object('code','SUCCESS'),'transationAmount',100000,
    'transactionCurrency','USD','transactionTime','2026-12-09T05:00:00Z','version',0)
), 'api.kapokmumian.com')::text, '{"written": 2, "received": 2}';

insert into _t select 'atxn_older_version_ignored', public.upsert_kapok_account_txn(jsonb_build_array(
  jsonb_build_object('transactionId','ZZTEST-L1','cardId','900000000000000001','transactionType','LOAD',
    'transactionStatus',jsonb_build_object('code','FAILED'),'transactionAmount',2500,
    'transactionCurrency','USD','transactionTime','2026-12-09T05:00:00Z','version',0)
), 'api.kapokmumian.com')::text, '{"written": 0, "received": 1}';

insert into _t select 'recharge_view', txn_amount::text||'|'||status||'|'||card_no, '25.000000|PROCESS|900000000000000001'
from fm.v_onecard_recharge_txn where txn_no='ZZTEST-L1';

insert into _t select 'deposit_card_null', coalesce(card_id,'NULL'), 'NULL'
from raw.raw_kapok_account_txn where transaction_id='ZZTEST-D1';

-- 卡交易：拼写兼容 + 含 verificationCode 被拒
insert into _t select 'ctxn_write', public.upsert_kapok_card_txn(jsonb_build_array(
  jsonb_build_object('transactionId','ZZTEST-A1','cardId','900000000000000001','transactionType','AUTHORIZATION',
    'transactionStatus',jsonb_build_object('status','APPROVED','reason',null),'transationAmount',731,
    'transactionCurrency','USD','billingAmount',731,'billingCurrency','USD',
    'transactionTime','2026-12-09T06:00:00Z','version',0,
    'merchant',jsonb_build_object('mcc','5734','location',jsonb_build_object('country','IE'),'description','TEST'))
), 'api.kapokmumian.com')::text, '{"written": 1, "received": 1}';

do $$
begin
  perform public.upsert_kapok_card_txn(jsonb_build_array(jsonb_build_object(
    'transactionId','ZZTEST-A2','cardId','900000000000000001','transactionType','LOAD',
    'transactionTime','2026-12-09T06:00:00Z','verificationCode','x')), 'api.kapokmumian.com');
  insert into _t values ('secret_blocked','NOT BLOCKED','BLOCKED');
exception when check_violation then
  insert into _t values ('secret_blocked','BLOCKED','BLOCKED');
end $$;

select step, got, expect, (got = expect) as ok from _t order by ctid;

rollback;
