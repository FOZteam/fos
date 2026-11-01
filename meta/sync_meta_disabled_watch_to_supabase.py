#!/usr/bin/env python3
# -*- coding: utf-8 -*-
# ============================================================
# 瘦同步（每小时）：盯活账户(status∈{1,3,9}) → 抓 节点字段/activities/spend
#   → 写 raw_meta_billing_events / raw_meta_spend_daily / ad_account_status_snapshot_hourly
#   → 检测 {1,3,9}→2 跳变 → 写 alert_account_disabled_state（不发 Slack）
#   → 末尾可选自动调用 disabled_alert.py（脚本 B）
#
# 执行环境：宝塔 Linux  /www/fm_recon/onecard/meta
# env 文件：/www/fm_recon/onecard/.env
# crontab 建议：  0 * * * *  cd /www/fm_recon/onecard/meta && python3 sync_meta_disabled_watch_to_supabase.py >> /www/fm_recon/onecard/meta/logs/watch.log 2>&1
#
# 复用现有脚本的转换逻辑（去重键完全一致），需同目录存在：
#   - sync_meta_billing_activities_to_supabase.py
#   - sync_meta_spend_insights_to_supabase.py
# ============================================================

import os
import sys
import uuid
import threading
import subprocess
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

from dotenv import load_dotenv
from supabase import Client, create_client

from user_token_router import load_user_tokens, load_router_tokens, UserTokenRouter
from router_visibility import build_extra_visibility

# ── v2（2026-09-10）user token 模式改为按户路由 ──────────────────────────
#   v1 的 user token 模式只用 META_USER_TOKEN 一个 token 盯全库；只对 token2..N
#   可见的户每小时都是 #200 → [账户处理失败] → continue，于是：
#     · 它们的 status 跳变永远检测不到（首见即 2 不告警）
#     · 封号那一小时的"终局抢拉"与 GRAB_RETRY_DAYS 自愈窗口对它们完全不生效
#   2026-09-10 实测三个尾账丢失户（act_1400167568698671 / act_1030511798592892 /
#   act_844950925329901）都只对 token2/3 可见。
#   改法与 sync_meta_billing_activities v3 同款：UserTokenRouter 按户选 token，
#   没有任何健康 token 可见的户直接跳过。单 token 时行为与 v1 一致。
# ──────────────────────────────────────────────────────────────────────

# ── v4（2026-11-01）逐户请求改为有界并发 ─────────────────────────────────
#   现象：cron 是 30 */1（每小时），外层宝塔 flock -xn。单轮实测 43~59 分钟
#   （11-01 有一轮 112 分钟），踩着 60 分钟边界 → 下一个 :30 常被 flock 跳过，
#   实际每天只跑 12~15 轮（库内 ad_account_status_snapshot_hourly 实测）。
#   根因：约 3,420 户 × (1 次节点 GET + 活户再加 activities/spend) ≈ 4,400 次
#   请求全部串行，耗时 = 请求次数 × 单次网络延迟。
#   改法：只把「逐户 process_account」放进线程池（WATCH_CONCURRENCY，默认 4）。
#     · 每户发出的请求、参数、回看窗口完全不变 —— Meta 的账户级（BUC）限流按户计，
#       单户每轮调用次数不变；变的只是同一时刻在飞的请求数。
#     · token 路由 index_for() 仍在主线程按原顺序计算，不进线程。
#     · 每个线程用自己的一组 Meta client（同一 token 清单、同一下标），不共享 Session。
#     · job_run_id / snapshot_time / snapshot_hour 仍在开跑时一次定死；
#       写库仍在全部抓完后统一去重 upsert —— 唯一键与去重口径不变。
#   回退：.env 设 WATCH_CONCURRENCY=1 → 走原串行路径，行为与 v3 逐行一致。
# ──────────────────────────────────────────────────────────────────────

# ---- 复用现有脚本的逻辑（保证 billing/spend 去重键一致）----
try:
    from sync_meta_billing_activities_to_supabase import (
        MetaActivitiesClient,
        transform_event,
        billing_event_to_record,
        parse_target_event_types_from_env,
        build_full_day_utc_window,
    )
    from sync_meta_spend_insights_to_supabase import (
        MetaInsightsClient,
        transform_spend,
        spend_daily_to_record,
    )
except Exception as exc:  # noqa
    print(f"[致命] 无法 import 现有同步脚本，请确认 A 与两个原脚本在同一目录：{exc}")
    sys.exit(1)

env_path = Path(__file__).resolve().parent.parent / ".env"
load_dotenv(env_path)

# ── raw 层迁移（2026-08-04）：以下 10 张表已移入 raw schema ──
_RAW_TABLES = {
    "raw_meta_activity_events", "raw_meta_billing_events", "raw_meta_spend_daily",
    "raw_onecard_transactions", "raw_onecard_funds_ledger",
    "ad_review_status_snapshot", "ad_account_status_snapshot_hourly",
    "ad_account_status_snapshot_daily", "onecard_card_profile_history",
    "onecard_card_name_observations",
}


_RAW_CLIENTS = {}


def _t(client, name: str):
    """表路由 v2：raw 层表走独立的 raw 专用客户端（postgrest 0.16.x 的
    client.schema() 会污染共享客户端的 schema 状态，故为 raw 单独建 client），
    其余表照旧走原客户端的 public。"""
    if name not in _RAW_TABLES:
        return client.table(name)
    rc = _RAW_CLIENTS.get(id(client))
    if rc is None:
        from supabase import create_client as _cc
        try:
            from supabase import ClientOptions as _CO
        except ImportError:
            from supabase.lib.client_options import ClientOptions as _CO
        rc = _cc(client.supabase_url, client.supabase_key, options=_CO(schema="raw"))
        _RAW_CLIENTS[id(client)] = rc
    return rc.table(name)


ALIVE_STATUSES = {1, 3, 9}          # 还活着、要继续盯的状态
NODE_FIELDS = "account_status,disable_reason,amount_spent,spend_cap,balance,currency"

CONFIG = {
    "SUPABASE_URL": os.getenv("SUPABASE_URL", "").strip(),
    "SUPABASE_KEY": (
        os.getenv("SUPABASE_SERVICE_ROLE_KEY", "").strip()
        or os.getenv("SUPABASE_SERVICE_KEY", "").strip()
        or os.getenv("SUPABASE_SECRET_KEY", "").strip()
        or os.getenv("SUPABASE_KEY", "").strip()
    ),
    # user token 路（读写分离架构·读侧）：有值 → 用这一个 token 盯全部户
    #   （跨所有 BM，含 BM 已死的户）；无值 → 完全走原 per-BM system user 逻辑。
    "META_USER_TOKEN": os.getenv("META_USER_TOKEN", "").strip(),
    "GRAPH_API_VERSION": os.getenv("META_GRAPH_API_VERSION", "v25.0").strip(),
    "REQUEST_TIMEOUT": int(os.getenv("META_REQUEST_TIMEOUT", "60")),
    "AD_ACCOUNT_DIM_TABLE": os.getenv("META_AD_ACCOUNT_DIM_TABLE", "dim_meta_ad_accounts").strip(),
    "AD_ACCOUNT_DIM_ID_COLUMN": os.getenv("META_AD_ACCOUNT_DIM_ID_COLUMN", "ad_account_id").strip(),
    "AD_ACCOUNT_DIM_BM_COLUMN": os.getenv("META_AD_ACCOUNT_DIM_BM_COLUMN", "business_id").strip(),
    # 瘦脚本每小时只回看很短窗口（去重交给唯一键），别用日批的45天
    "THIN_LOOKBACK_DAYS": int(os.getenv("META_THIN_LOOKBACK_DAYS", "2")),
    "PAGE_LIMIT": int(os.getenv("META_BILLING_PAGE_LIMIT", "200")),
    "SPEND_PAGE_LIMIT": int(os.getenv("META_SPEND_PAGE_LIMIT", "500")),
    "WRITE_BATCH_SIZE": int(os.getenv("META_BILLING_WRITE_BATCH_SIZE", "200")),
    # A 跑完是否自动调用 B（False 则用 .sh 串）
    "AUTO_RUN_ALERT": os.getenv("WATCH_AUTO_RUN_ALERT", "true").lower() == "true",
    "ALERT_SCRIPT_NAME": os.getenv("WATCH_ALERT_SCRIPT_NAME", "disabled_alert.py").strip(),
    # status 轮询是否覆盖全量(true=禁用账户也每小时查 status,2→1 一小时内恢复抓;
    #   false=只盯活账户+新号,禁用账户靠~3天心跳复查)。重的 activities/spend 始终只抓活账户。
    "POLL_ALL_STATUS": os.getenv("WATCH_POLL_ALL_STATUS", "true").lower() == "true",
    # 已彻底关闭(101 CLOSED)不会复活,排除以省调用
    "EXCLUDE_CLOSED": os.getenv("WATCH_EXCLUDE_CLOSED", "true").lower() == "true",
    # 终局抢拉自愈窗口：封号(跳变)后 N 天内每小时持续重抓 activities/spend
    #   （upsert 幂等，重抓不重复；覆盖抢拉当次失败的情况）。0=只在跳变那一小时抢拉一次。
    "GRAB_RETRY_DAYS": int(os.getenv("WATCH_GRAB_RETRY_DAYS", "3")),
    # [v4] 逐户并发数。1 = 原串行（回退开关）。
    "CONCURRENCY": max(1, int(os.getenv("WATCH_CONCURRENCY", "4"))),
}


def load_meta_configs() -> List[Dict[str, str]]:
    configs: List[Dict[str, str]] = []
    i = 1
    while True:
        token = os.getenv(f"META_ACCESS_TOKEN_{i}", "").strip()
        business_id = os.getenv(f"META_BUSINESS_ID_{i}", "").strip()
        if not token or not business_id:
            break
        configs.append({"META_ACCESS_TOKEN": token, "META_BUSINESS_ID": business_id})
        i += 1
    if not configs:
        token = os.getenv("META_ACCESS_TOKEN", "").strip()
        business_id = os.getenv("META_BUSINESS_ID", "").strip()
        if token and business_id:
            configs.append({"META_ACCESS_TOKEN": token, "META_BUSINESS_ID": business_id})
    return configs


def normalize_ad_account_id(value: Any) -> Optional[str]:
    if value is None:
        return None
    text = str(value).strip()
    if not text:
        return None
    return text if text.startswith("act_") else f"act_{text}"


def to_int(v: Any) -> Optional[int]:
    try:
        return int(v)
    except Exception:
        return None


def to_num(v: Any) -> Optional[float]:
    try:
        if v is None or v == "":
            return None
        return float(v)
    except Exception:
        return None


class Repo:
    """Supabase 读写封装。"""

    def __init__(self, url: str, key: str) -> None:
        self.c: Client = create_client(url, key)

    # 取某 BM 下全部账号（不做 is_enabled 过滤——必须持续盯禁用前的活账户）
    def fetch_business_account_ids(self, dim_table: str, id_col: str, bm_col: str, business_id: str) -> List[str]:
        out: List[str] = []
        seen = set()
        page = 1000
        start = 0
        while True:
            resp = (
                self.c.table(dim_table).select(id_col)
                .eq(bm_col, business_id)
                # .order() 必须保留：PostgREST 的 range 就是 LIMIT/OFFSET，无 ORDER BY 时
                # 行序未定义，页边界会随机漏号 —— 漏掉的号本轮不盯 status，
                # 可能错过 {1,3,9}->2 跳变那一小时的终局抢拉。
                .order(id_col)
                .range(start, start + page - 1)
                .execute()
            )
            batch = resp.data or []
            for r in batch:
                aid = normalize_ad_account_id(r.get(id_col))
                if aid and aid not in seen:
                    seen.add(aid)
                    out.append(aid)
            if len(batch) < page:
                break
            start += page
        return out

    # user token 路专用：取 dim 表全部账号（不按 BM 过滤；user token 天生跨 BM）
    def fetch_all_account_ids(self, dim_table: str, id_col: str) -> List[str]:
        out: List[str] = []
        seen = set()
        page = 1000
        start = 0
        while True:
            resp = (
                self.c.table(dim_table).select(id_col)
                # .order() 必须保留，理由同 fetch_business_account_ids。
                .order(id_col)
                .range(start, start + page - 1)
                .execute()
            )
            batch = resp.data or []
            for r in batch:
                aid = normalize_ad_account_id(r.get(id_col))
                if aid and aid not in seen:
                    seen.add(aid)
                    out.append(aid)
            if len(batch) < page:
                break
            start += page
        return out

    # 每账户最近一次 status（取近 N 天 hourly 行，Python 内归约“最新”）
    def latest_status_map(self, lookback_days: int = 3) -> Dict[str, int]:
        cutoff = (datetime.now(timezone.utc) - timedelta(days=lookback_days)).isoformat()
        m: Dict[str, Tuple[str, int]] = {}
        page = 1000
        start = 0
        while True:
            resp = (
                _t(self.c, "ad_account_status_snapshot_hourly")
                .select("ad_account_id,account_status,snapshot_time")
                .gte("snapshot_time", cutoff)
                # 排序必须是【全序】，只按 snapshot_time 不够 —— 2026-08-28 实测：
                # 近 3 天 14,577 行 = 15 页，但只有 13 个不同的 snapshot_time，
                # 平均每个值 1,121 行，单个并列组就超过一整页，等于每个页边界都落在
                # 并列组内部；组内行序未定义，翻页会随机漏号/重号。
                # 漏掉的号 prev_status=None -> 跳变判据 (status==2 and prev in {1,3,9})
                # 恒假 -> 漏报封号 -> 漏掉封号前的终局抢拉。补 ad_account_id 成全序，
                # (snapshot_time, ad_account_id) 在单次运行内唯一。
                .order("snapshot_time", desc=False)
                .order("ad_account_id")
                .range(start, start + page - 1)
                .execute()
            )
            batch = resp.data or []
            for r in batch:
                aid = r.get("ad_account_id")
                st = to_int(r.get("account_status"))
                ts = r.get("snapshot_time")
                if aid is None or st is None:
                    continue
                prev = m.get(aid)
                if prev is None or ts >= prev[0]:
                    m[aid] = (ts, st)
            if len(batch) < page:
                break
            start += page
        return {k: v[1] for k, v in m.items()}

    def upsert_hourly(self, rows: List[Dict[str, Any]], batch_size: int = 200) -> int:
        if not rows:
            return 0
        total = 0
        for s in range(0, len(rows), batch_size):
            chunk = rows[s:s + batch_size]
            _t(self.c, "ad_account_status_snapshot_hourly").upsert(
                chunk, on_conflict="ad_account_id,snapshot_hour"
            ).execute()
            total += len(chunk)
        return total

    def upsert_billing(self, rows: List[Dict[str, Any]], batch_size: int = 200) -> int:
        if not rows:
            return 0
        total = 0
        for s in range(0, len(rows), batch_size):
            chunk = rows[s:s + batch_size]
            _t(self.c, "raw_meta_billing_events").upsert(
                chunk, on_conflict="billing_event_key"
            ).execute()
            total += len(chunk)
        return total

    def upsert_spend(self, rows: List[Dict[str, Any]], batch_size: int = 500) -> int:
        if not rows:
            return 0
        total = 0
        for s in range(0, len(rows), batch_size):
            chunk = rows[s:s + batch_size]
            _t(self.c, "raw_meta_spend_daily").upsert(
                chunk, on_conflict="ad_account_id,spend_date"
            ).execute()
            total += len(chunk)
        return total

    # 跳变时算交接信息：最后 charge txn id / 最后抓取时间 / 已抓 billing 合计
    def account_billing_summary(self, ad_account_id: str) -> Tuple[Optional[str], Optional[str], float]:
        last_txn_id: Optional[str] = None
        last_txn_time: Optional[str] = None
        last_capture_time: Optional[str] = None
        captured = 0.0
        page = 1000
        start = 0
        while True:
            resp = (
                _t(self.c, "raw_meta_billing_events")
                .select("transaction_id,charge_amount,event_time_utc,created_at,billing_data_type")
                .eq("ad_account_id", ad_account_id)
                .eq("event_type", "ad_account_billing_charge")
                # .order() 必须保留：本函数对 charge_amount 求和算 captured_billing，
                # 无 ORDER BY 时翻页会重复计入/漏计同一行，直接污染告警里的 estimated_gap。
                # 2026-08-28 实测单账号最多 397 条、尚未翻页，属潜伏项；先封掉这一类。
                .order("id")
                .range(start, start + page - 1)
                .execute()
            )
            batch = resp.data or []
            for r in batch:
                if (r.get("billing_data_type") or "") == "payment_amount":
                    amt = to_num(r.get("charge_amount")) or 0.0
                    captured += amt
                etu = r.get("event_time_utc")
                txn = r.get("transaction_id")
                if txn and etu and (last_txn_time is None or etu > last_txn_time):
                    last_txn_time = etu
                    last_txn_id = txn
                cre = r.get("created_at")
                if cre and (last_capture_time is None or cre > last_capture_time):
                    last_capture_time = cre
            if len(batch) < page:
                break
            start += page
        return last_txn_id, last_capture_time, round(captured, 2)

    def insert_disabled_alert(self, row: Dict[str, Any]) -> None:
        # 同一次禁用只一条；已存在则不覆盖（保住 last_notified_at 等）
        self.c.table("alert_account_disabled_state").upsert(
            row, on_conflict="issue_fingerprint", ignore_duplicates=True
        ).execute()

    # 终局抢拉自愈窗口名单：近 N 天封号且未闭环的户（跳变当次抢拉失败 → 后续小时补抓）
    def recent_disabled_ids(self, days: int) -> set:
        ids: set = set()
        if days <= 0:
            return ids
        cutoff = (datetime.now(timezone.utc) - timedelta(days=days)).date().isoformat()
        page = 1000
        start = 0
        while True:
            resp = (
                self.c.table("alert_account_disabled_state")
                .select("ad_account_id,disabled_date")
                .is_("resolved_at", "null")
                .gte("disabled_date", cutoff)
                # .order() 必须保留，理由同上。2026-08-28 实测该表全表 522 行、
                # 命中条件 69 行，尚未翻页，属潜伏项。
                # 排序列取 issue_fingerprint 而非 ad_account_id：实测 522 行里
                # ad_account_id 只有 520 个不同值（有账号被封过两次），并列值在翻页时
                # 仍可能乱序；issue_fingerprint 是该表的冲突键、522 个全不同，才真的定序。
                .order("issue_fingerprint")
                .range(start, start + page - 1)
                .execute()
            )
            batch = resp.data or []
            for r in batch:
                aid = normalize_ad_account_id(r.get("ad_account_id"))
                if aid:
                    ids.add(aid)
            if len(batch) < page:
                break
            start += page
        return ids


def fetch_node_fields(insights_client: "MetaInsightsClient", ad_account_id: str) -> Dict[str, Any]:
    url = f"{insights_client.base_url}/{ad_account_id}"
    params = {"fields": NODE_FIELDS, "access_token": insights_client.access_token}
    return insights_client._request(url, params=params)


def process_account(
    ad_account_id: str,
    prev_status: Optional[int],
    act_client: "MetaActivitiesClient",
    ins_client: "MetaInsightsClient",
    repo: "Repo",
    target_event_types,
    job_run_id: str,
    now_utc: datetime,
    snap_hour_iso: str,
    lookback_days: int,
    page_limit: int,
    spend_page_limit: int,
    force_grab: bool = False,
) -> Tuple[Optional[Dict[str, Any]], List[Dict[str, Any]], List[Dict[str, Any]], Optional[Dict[str, Any]]]:
    """返回 (hourly_row, billing_records, spend_records, alert_row|None)"""
    # 1) 节点字段（禁用账户也读得到）
    node = fetch_node_fields(ins_client, ad_account_id)
    status = to_int(node.get("account_status"))
    disable_reason = to_int(node.get("disable_reason"))
    amount_spent_cents = to_num(node.get("amount_spent"))   # 分(raw)，与 daily 表一致
    spend_cap_cents = to_num(node.get("spend_cap"))
    balance = to_num(node.get("balance"))
    currency = (node.get("currency") or None)

    hourly_row = {
        "ad_account_id": ad_account_id,
        "snapshot_time": now_utc.isoformat(),
        "snapshot_hour": snap_hour_iso,
        "account_status": status,
        "disable_reason": disable_reason,
        "amount_spent": amount_spent_cents,
        "spend_cap": spend_cap_cents,
        "balance": balance,
        "currency": currency,
        "job_run_id": job_run_id,
    }

    alert_row: Optional[Dict[str, Any]] = None
    billing_records: List[Dict[str, Any]] = []
    spend_records: List[Dict[str, Any]] = []

    # 2) 跳变检测：prev∈{1,3,9} 且 now=2 → 写告警（首见即2不告警，避免存量刷屏）
    if status == 2 and prev_status in ALIVE_STATUSES:
        last_txn_id, last_capture_time, captured_billing = repo.account_billing_summary(ad_account_id)
        amount_spent_dollars = round(amount_spent_cents / 100.0, 2) if amount_spent_cents is not None else None
        est_gap = round((amount_spent_dollars or 0.0) - (captured_billing or 0.0), 2)
        disabled_date = now_utc.date().isoformat()
        alert_row = {
            "issue_fingerprint": f"disabled:{ad_account_id}:{disabled_date}",
            "ad_account_id": ad_account_id,
            "disabled_date": disabled_date,
            "disabled_at": now_utc.isoformat(),
            "prev_status": prev_status,
            "last_txn_id": last_txn_id,
            "last_capture_time": last_capture_time,
            "amount_spent_at_disable": amount_spent_dollars,
            "captured_billing": captured_billing,
            "estimated_gap": est_gap,
            "currency": currency,
            "first_seen_date": disabled_date,
            "last_seen_date": disabled_date,
        }

    # 3) 抓 activities + spend：
    #    - 活户照旧；
    #    - 跳变那一刻(alert_row 非空)立即终局抢拉——实测已证明禁用户的
    #      insights/activities(含 billing charge)在封号后仍可读；
    #    - force_grab=自愈窗口：封号后 N 天内每小时持续重抓(upsert 幂等)，
    #      覆盖抢拉当次请求失败的情况。
    if status in ALIVE_STATUSES or alert_row is not None or force_grab:
        today = now_utc.date()
        since_dt = today - timedelta(days=lookback_days)
        until_dt = today

        # activities（沿用日批的 UTC unix 窗口逻辑）
        try:
            since_p, until_p, wm_start, wm_end = build_full_day_utc_window(since_dt, until_dt)
            items = act_client.fetch_activities(ad_account_id, since=since_p, until=until_p, limit=page_limit)
            for it in items:
                ev = transform_event(
                    ad_account_id=ad_account_id, item=it, target_event_types=target_event_types,
                    job_run_id=job_run_id, source_watermark_start=wm_start, source_watermark_end=wm_end,
                )
                if ev is not None:
                    billing_records.append(billing_event_to_record(ev))
        except Exception as exc:
            print(f"[activities失败] {ad_account_id}: {exc}")

        # spend（insights）
        try:
            sp_items = ins_client.fetch_daily_spend(
                ad_account_id, since=since_dt.strftime("%Y-%m-%d"),
                until=until_dt.strftime("%Y-%m-%d"), limit=spend_page_limit,
            )
            for it in sp_items:
                row = transform_spend(ad_account_id, it)
                if row:
                    spend_records.append(spend_daily_to_record(row))
        except Exception as exc:
            print(f"[spend失败] {ad_account_id}: {exc}")

    return hourly_row, billing_records, spend_records, alert_row


def run() -> int:
    if not CONFIG["SUPABASE_URL"] or not CONFIG["SUPABASE_KEY"]:
        print("[配置错误] 缺 SUPABASE_URL / SUPABASE_KEY")
        return 1

    meta_configs = load_meta_configs()
    if not meta_configs and not CONFIG["META_USER_TOKEN"]:
        print("[配置错误] 没有任何 META 配置（META_ACCESS_TOKEN_N 或 META_USER_TOKEN 至少一种）")
        return 1

    repo = Repo(CONFIG["SUPABASE_URL"], CONFIG["SUPABASE_KEY"])
    target_event_types = set(parse_target_event_types_from_env())

    now_utc = datetime.now(timezone.utc)
    snap_hour_iso = now_utc.replace(minute=0, second=0, microsecond=0).isoformat()
    job_run_id = str(uuid.uuid4())

    # 一次性取“每账户最近 status”，用于 watch 名单 + 跳变 prev 对照
    status_map = repo.latest_status_map(lookback_days=3)
    print(f"[watch] 已知最近状态账户数={len(status_map)}")

    # 终局抢拉自愈窗口名单（近 N 天封号且未闭环）
    grab_retry_ids = repo.recent_disabled_ids(CONFIG["GRAB_RETRY_DAYS"])
    if grab_retry_ids:
        print(f"[抢拉窗口] 近{CONFIG['GRAB_RETRY_DAYS']}天封号未闭环、持续重抓的户数={len(grab_retry_ids)}")

    all_hourly: List[Dict[str, Any]] = []
    all_billing: List[Dict[str, Any]] = []
    all_spend: List[Dict[str, Any]] = []
    alerts: List[Dict[str, Any]] = []
    total_watch = 0
    total_transitions = 0

    # ---- 工作单元：user token 路 = 一个工作单元盯全库、token 按户路由；否则原 per-BM 逐个 ----
    user_tokens = load_user_tokens()
    if user_tokens:
        work_units = [{"label": "USER_TOKEN(全库)", "token": user_tokens[0], "mode": "all", "bm": None}]
    else:
        work_units = [{"label": f'BM {mc["META_BUSINESS_ID"]}', "token": mc["META_ACCESS_TOKEN"],
                       "mode": "bm", "bm": mc["META_BUSINESS_ID"]} for mc in meta_configs]

    # [v3 2026-09-29] 路由池 = user token + .env 里的 BM system user token。
    # /me 看不到、只有 BM 边看得到的共享号会被路由到持有那个 BM 的 token，
    # 不再兜底扔给 tokens[0] 硬吃 (#200)。user token 仍在池子最前面，
    # 所以原本可见的户 index_for() 返回值与 v2 一致，token_clients[0] 仍是基准 client。
    # 刻意不覆盖 user_tokens：它还要决定走不走 USER_TOKEN 路、并提供 [0] 作基准 token。
    router_tokens = load_router_tokens()

    total_ok_accounts = 0   # user token 模式全军覆没检测用

    for wu in work_units:
        bm = wu["label"]
        print(f"\n===== {bm} =====")
        try:
            act_client = MetaActivitiesClient(wu["token"], CONFIG["GRAPH_API_VERSION"], CONFIG["REQUEST_TIMEOUT"])
            ins_client = MetaInsightsClient(wu["token"], CONFIG["GRAPH_API_VERSION"], CONFIG["REQUEST_TIMEOUT"])

            # [v2] 多 user token 按户路由；单 token 时 router 为 None，行为与 v1 一致
            token_router: Optional[UserTokenRouter] = None
            act_clients: List[MetaActivitiesClient] = [act_client]
            ins_clients: List[MetaInsightsClient] = [ins_client]
            if wu["mode"] == "all" and len(router_tokens) > 1:
                token_router = UserTokenRouter(router_tokens, CONFIG["GRAPH_API_VERSION"], CONFIG["REQUEST_TIMEOUT"],
                                               extra_visibility=build_extra_visibility())
                act_clients = [MetaActivitiesClient(t, CONFIG["GRAPH_API_VERSION"], CONFIG["REQUEST_TIMEOUT"]) for t in router_tokens]
                ins_clients = [MetaInsightsClient(t, CONFIG["GRAPH_API_VERSION"], CONFIG["REQUEST_TIMEOUT"]) for t in router_tokens]
                if token_router.all_tokens_dead:
                    print("[BM失败] 所有 user token 均无可见账号，本轮跳过 user token 路")
                    continue

            if wu["mode"] == "all":
                universe = repo.fetch_all_account_ids(
                    CONFIG["AD_ACCOUNT_DIM_TABLE"], CONFIG["AD_ACCOUNT_DIM_ID_COLUMN"],
                )
                if token_router is not None:
                    universe, _skipped = token_router.filter_visible(universe)
                    print(f"[路由] 可见 {len(universe)} 户 / 无健康 token 可见 {len(_skipped)} 户（跳过）；"
                          f"健康汇总：{token_router.health_summary()}")
            else:
                universe = repo.fetch_business_account_ids(
                    CONFIG["AD_ACCOUNT_DIM_TABLE"], CONFIG["AD_ACCOUNT_DIM_ID_COLUMN"],
                    CONFIG["AD_ACCOUNT_DIM_BM_COLUMN"], wu["bm"],
                )
# POLL_ALL_STATUS=true：全量都查 status（禁用→重启可1小时内恢复抓）；
            #   重的 activities/spend 仍由 process_account 内 status∈{1,3,9} 把关。
            if CONFIG["POLL_ALL_STATUS"]:
                watch = [a for a in universe
                         if not (CONFIG["EXCLUDE_CLOSED"] and status_map.get(a) == 101)]
            else:
                watch = [a for a in universe
                         if status_map.get(a) in ALIVE_STATUSES or a not in status_map
                         or a in grab_retry_ids]
            print(f"[watch] BM={bm} universe={len(universe)} watch={len(watch)} 并发={CONFIG['CONCURRENCY']}")
            total_watch += len(watch)

            # [v4] 与上面 act_clients / ins_clients 下标一一对应的 token 清单
            client_tokens = list(router_tokens) if token_router is not None else [wu["token"]]
            _tls = threading.local()

            def _clients_for(ti: int):
                # 串行：沿用主线程那组 client（与 v3 完全一致）
                if CONFIG["CONCURRENCY"] <= 1:
                    return act_clients[ti], ins_clients[ti]
                # 并发：每个线程懒建自己的一组 client，不共享 HTTP Session
                if not hasattr(_tls, "act"):
                    _tls.act = [MetaActivitiesClient(t, CONFIG["GRAPH_API_VERSION"], CONFIG["REQUEST_TIMEOUT"])
                                for t in client_tokens]
                    _tls.ins = [MetaInsightsClient(t, CONFIG["GRAPH_API_VERSION"], CONFIG["REQUEST_TIMEOUT"])
                                for t in client_tokens]
                return _tls.act[ti], _tls.ins[ti]

            def _work(aid: str, prev: Optional[int], ti: int):
                a_cli, i_cli = _clients_for(ti)
                try:
                    res = process_account(
                        ad_account_id=aid, prev_status=prev,
                        act_client=a_cli, ins_client=i_cli, repo=repo,
                        target_event_types=target_event_types, job_run_id=job_run_id,
                        now_utc=now_utc, snap_hour_iso=snap_hour_iso,
                        lookback_days=CONFIG["THIN_LOOKBACK_DAYS"],
                        page_limit=CONFIG["PAGE_LIMIT"], spend_page_limit=CONFIG["SPEND_PAGE_LIMIT"],
                        force_grab=(aid in grab_retry_ids),
                    )
                    return aid, prev, res, None
                except Exception as exc:
                    return aid, prev, None, exc

            # token 下标仍在主线程、按 watch 原顺序计算（index_for 不进线程）。
            # 串行路径用生成器逐户惰性计算，与 v3 的调用时序一致；
            # 并发路径由 Executor.map 在主线程一次性取完。
            def _tasks():
                for aid in watch:
                    yield aid, status_map.get(aid), (token_router.index_for(aid) if token_router else 0)

            def _consume(results) -> None:
                nonlocal total_ok_accounts, total_transitions
                for aid, prev, res, err in results:
                    if err is not None:
                        print(f"[账户处理失败] {aid}: {err}")
                        continue
                    h, brs, srs, alert = res
                    all_hourly.append(h)
                    all_billing.extend(brs)
                    all_spend.extend(srs)
                    total_ok_accounts += 1
                    if alert is not None:
                        alerts.append(alert)
                        total_transitions += 1
                        print(f"[跳变] {aid} {prev}->2  gap≈{alert['estimated_gap']} {alert['currency'] or ''}")

            if CONFIG["CONCURRENCY"] <= 1:
                _consume(_work(*t) for t in _tasks())
            else:
                # raw 专用 client 在 _t() 里是懒建的；先在主线程建好，避免线程里并发初始化
                _t(repo.c, "raw_meta_billing_events")
                with ThreadPoolExecutor(max_workers=CONFIG["CONCURRENCY"]) as pool:
                    _consume(pool.map(lambda t: _work(*t), _tasks()))
        except Exception as exc:
            print(f"[BM失败] {bm}: {exc}")
            continue

    # 统一去重后写库（billing 按 billing_event_key；spend 按 acct+date）
    bdedup = {r["billing_event_key"]: r for r in all_billing if r.get("billing_event_key")}
    sdedup = {f'{r["ad_account_id"]}|{r["spend_date"]}': r for r in all_spend}

    n_h = repo.upsert_hourly(all_hourly, CONFIG["WRITE_BATCH_SIZE"])
    n_b = repo.upsert_billing(list(bdedup.values()), CONFIG["WRITE_BATCH_SIZE"])
    n_s = repo.upsert_spend(list(sdedup.values()), 500)
    for a in alerts:
        try:
            repo.insert_disabled_alert(a)
        except Exception as exc:
            print(f"[告警写入失败] {a['ad_account_id']}: {exc}")

    print(f"\n[完成] watch={total_watch} hourly={n_h} billing={n_b} spend={n_s} 跳变告警={total_transitions}")

    # ===== 加固（user token 路）：全军覆没检测 =====
    # META_USER_TOKEN 模式下账户非空但成功数为 0 → 极可能 user token 过期/失效（60 天需重授权）。
    # 非零退出，避免 crontab 静默假成功。per-BM 模式不改变原行为。
    if CONFIG["META_USER_TOKEN"] and total_watch > 0 and total_ok_accounts == 0:
        print(f"[严重错误] user token 模式下 {total_watch} 个账户全部取数失败。"
              f"极可能 META_USER_TOKEN 已过期（60 天需重授权），请重新授权并更新 .env。")
        return 1

    # 末尾自动调用 B（可关；关了就用 .sh 串 A && B）
    if CONFIG["AUTO_RUN_ALERT"]:
        alert_path = Path(__file__).resolve().parent / CONFIG["ALERT_SCRIPT_NAME"]
        if alert_path.exists():
            print(f"[B] 调用 {alert_path}")
            try:
                subprocess.run([sys.executable, str(alert_path)], check=False)
            except Exception as exc:
                print(f"[B调用失败] {exc}")
        else:
            print(f"[B] 未找到 {alert_path}，跳过")
    return 0


if __name__ == "__main__":
    sys.exit(run())