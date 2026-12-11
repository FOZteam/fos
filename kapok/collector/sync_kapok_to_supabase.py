#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
KAPOK → RPS（Supabase）采集器（宝塔 /www/fm_recon/kapok/）

三个任务（--job）：
  cards        GET /issuing/v1/card/list               → RPC public.upsert_kapok_card_note_history（每卡一次）
  card-txn     GET /issuing/v1/card/transaction/list   → RPC public.upsert_kapok_card_txn（分批）
  account-txn  GET /issuing/v1/account/transaction/list→ RPC public.upsert_kapok_account_txn（分批）
  all          依次跑上面三个（任何一个失败，其余照跑，最后退出码非 0）
  balances     GET /issuing/v1/card/list（只取 balance.available / balance.currency）
               + GET /issuing/v1/account/list?accountCategory=PREPAID
                                                        → RPC public.upsert_kapok_balance_snapshot（分批）
               不属于 all；单独由宝塔 rps_kapok_balance 每 5 分钟跑（批次 E1/E2）

只读 KAPOK（只有 GET，外加取 token 的 POST），不调任何花钱接口；不需要 KAPOK 私钥。

红线：
  · 只连生产 https://api.kapokmumian.com（别的 base 直接拒绝；库里 CHECK 也只收这个 host）。
  · 不打印 client_secret / accessToken / service key / verificationCode / 原始响应体；日志只有计数。
  · card/list 的 balance.verificationCode 一律不碰：只挑需要的字段传给 RPC。
  · KAPOK 出错只记「码」（error.status 或 HTTP_xxx），不记 message 原文。

环境变量（放在同目录 .env，权限 600；由 Owner 用 nano 写，不贴给 AI）：
  SUPABASE_URL
  SUPABASE_SERVICE_ROLE_KEY    （兼容 SUPABASE_SERVICE_KEY / SUPABASE_SECRET_KEY / SUPABASE_KEY，与 onecard 一致）
  KAPOK_CLIENT_ID
  KAPOK_CLIENT_SECRET
  KAPOK_BASE                   可不写；写了必须等于 https://api.kapokmumian.com
  KAPOK_PIPELINE_NAME          可不写；心跳用的流水线名。不写时：回看 >48 小时记 kapok_sync_wide，否则 kapok_sync

共享 token（kapok-loader 迁移 0004，ADD O-4）：KAPOK 同一 client_id 谁取新 token 旧的就失效。
  非 --dry-run 且 KAPOK_TOKEN_SHARED 不是 0（默认 1）时，先用 RPS 里共享的 token（public.kapok_token_get），
  被 401 / 没有时按租约（public.kapok_token_lease / put）同一时刻只让一个系统去取；库出错或等不到 10 秒
  就退回自己取（= 老做法）。⛔ token 不进日志、不进心跳。心跳备注追加 tok= tok401= tokdb= toklocal= 计数。

心跳：--job all 或 --job balances 且非 --dry-run 时，跑完写一条 ops.pipeline_heartbeat
  （PostgREST RPC public.record_pipeline_heartbeat，与 onecard 的 pipeline_heartbeat.py 同一入口）。
  SUCCESS / FAILED + 失败任务名与错误码；心跳写失败只记日志，不改变退出码。
  balances 的流水线名：KAPOK_BALANCE_PIPELINE_NAME，不写时 kapok_balance。

用法（宝塔终端）：
  python3 sync_kapok_to_supabase.py --job all --dry-run          只拉不写，打印计数
  python3 sync_kapok_to_supabase.py --job all                    常规（交易回看 48 小时）
  python3 sync_kapok_to_supabase.py --job all --lookback-hours 720   宽窗口补数（30 天）
  python3 sync_kapok_to_supabase.py --job balances --dry-run     只拉余额不写，打印计数
  不带参数时：--job 取 KAPOK_JOB（默认 all），--lookback-hours 取 KAPOK_LOOKBACK_HOURS（默认 48）
  —— 供宝塔 run_job.sh（只传脚本路径）调用。
"""
import argparse
import base64
import datetime as dt
import fcntl
import json
import os
import re
import socket
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

PROD_BASE = "https://api.kapokmumian.com"
PROD_HOST = "api.kapokmumian.com"
CARD_LIST_PATH = "/issuing/v1/card/list"
CARD_TXN_PATH = "/issuing/v1/card/transaction/list"      # KAPOK 2026-12-07 答复：以 /issuing 前缀为准
ACCOUNT_TXN_PATH = "/issuing/v1/account/transaction/list"
ACCOUNT_LIST_PATH = "/issuing/v1/account/list"
TOKEN_PATH = "/issuing/v1/oauth/token"

PAGE_LIMIT = 100
RPC_CHUNK = 200
HTTP_TIMEOUT = 30
MAX_PAGES = 5000                      # 防死循环：游标不前进时也会提前停
RATE_LIMIT_RETRIES = 5
SUPABASE_RETRIES = 3

HERE = os.path.dirname(os.path.abspath(__file__))
LOCK_PATH = os.path.join(HERE, "run", "sync_kapok_to_supabase.lock")


# ───────────────────────── 基础 ─────────────────────────

class KapokError(Exception):
    """只带码，不带响应体。"""


class KapokRateLimited(KapokError):
    pass


def log(msg):
    ts = dt.datetime.now(dt.timezone(dt.timedelta(hours=8))).strftime("%Y-%m-%d %H:%M:%S")
    print("[%s] %s" % (ts, msg), flush=True)


def rfc3339(t):
    return t.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def load_env_file(path):
    """读同目录 .env（KEY=VALUE；忽略注释/空行；不覆盖已存在的环境变量）。不打印任何值。"""
    if not os.path.isfile(path):
        return
    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            k = k.strip()
            if k.startswith("export "):
                k = k[len("export "):].strip()
            v = v.strip().strip('"').strip("'")
            if k and k not in os.environ:
                os.environ[k] = v


def error_code(status, body):
    if isinstance(body, dict):
        e = body.get("error")
        if isinstance(e, dict) and isinstance(e.get("status"), str) and e["status"].replace("_", "").isalnum() \
                and e["status"].isupper() and len(e["status"]) <= 40:
            return e["status"]
        if isinstance(e, str) and e.replace("_", "").isalnum() and len(e) <= 40:
            return "OAUTH_" + e.upper()
    return "HTTP_%s" % status


# ───────────────────────── KAPOK 只读客户端 ─────────────────────────

TOKEN_WHO = "collector"
TOKEN_WAIT_S = 10.0
TOKEN_POLL_S = 1.0
_TS_RE = re.compile(r"^(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2}:\d{2})(?:\.\d+)?(Z|[+-]\d{2}:?\d{2})?$")


def _seconds_left(expires_at):
    """PostgREST 回的 timestamptz 字符串 → 距现在还有几秒（解析不了 ⇒ 0，当作不能用）。"""
    m = _TS_RE.match(str(expires_at or "").strip())
    if not m:
        return 0
    tz = m.group(3) or "+00:00"
    if tz == "Z":
        tz = "+00:00"
    if len(tz) == 5:
        tz = tz[:3] + ":" + tz[3:]
    sign = 1 if tz[0] == "+" else -1
    off = dt.timedelta(hours=int(tz[1:3]), minutes=int(tz[4:6])) * sign
    t = dt.datetime.strptime(m.group(1) + " " + m.group(2), "%Y-%m-%d %H:%M:%S") - off
    return int((t.replace(tzinfo=dt.timezone.utc) - dt.datetime.now(dt.timezone.utc)).total_seconds())


class SupaTokenStore(object):
    """共享 token 的库端（service_role 经 Supabase REST 调 public.kapok_token_*）。每次只调一次、不重试：出错就退回自取。"""

    def __init__(self, sb):
        self.sb = sb

    def _rows(self, name, params):
        data = self.sb.rpc(name, params).execute().data
        if isinstance(data, dict):
            data = [data]
        return data if isinstance(data, list) else []

    def get(self):
        rows = self._rows("kapok_token_get", {"p_who": TOKEN_WHO})
        if not rows:
            return None
        r = rows[0]
        return ("USE", int(r["generation"]), r.get("access_token"), _seconds_left(r.get("expires_at")))

    def lease(self, bad_generation):
        r = self._rows("kapok_token_lease", {"p_who": TOKEN_WHO, "p_bad_generation": int(bad_generation)})[0]
        return (str(r["action"]), int(r["generation"]), r.get("access_token"),
                _seconds_left(r.get("expires_at")) if r.get("expires_at") else None)

    def put(self, token, ttl):
        data = self.sb.rpc("kapok_token_put", {"p_who": TOKEN_WHO, "p_token": token,
                                               "p_ttl_seconds": int(ttl)}).execute().data
        if isinstance(data, list):
            data = data[0] if data else None
        if isinstance(data, dict):
            data = list(data.values())[0]
        return int(data)


class KapokReader(object):
    def __init__(self, base, client_id, client_secret, store=None):
        self.base = base.rstrip("/")
        self.cid = client_id
        self.secret = client_secret
        self.tok = None
        self.tok_exp = 0.0
        self.store = store              # SupaTokenStore 或 None（--dry-run / KAPOK_TOKEN_SHARED=0）
        self.gen = 0                    # 手上 token 的代次；自取的记「见过的库里最新代次」
        self.local = False
        self.n_tok = self.n_401 = self.n_db = self.n_local = 0
        # 直连，不走环境里的代理（宝塔固定出口 IP 在 KAPOK 白名单里）
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

    def _read(self, method, url, headers, data=None):
        req = urllib.request.Request(url, data=data, method=method, headers=headers)
        try:
            resp = self.opener.open(req, timeout=HTTP_TIMEOUT)
            status, raw = getattr(resp, "status", 200), resp.read()
        except urllib.error.HTTPError as ex:
            status = ex.code
            try:
                raw = ex.read()
            except Exception:
                raw = b""
        except Exception as ex:
            raise KapokError("TRANSPORT(%s)" % type(ex).__name__)
        try:
            body = json.loads(raw.decode("utf-8")) if raw else None
        except Exception:
            body = None
            if 200 <= status < 300:
                raise KapokError("BODY_NOT_JSON")
        return status, body

    def _fetch_kapok(self):
        """去 KAPOK oauth/token 取新的 → (token, ttl 秒)。"""
        basic = base64.b64encode(("%s:%s" % (self.cid, self.secret)).encode("utf-8")).decode("ascii")
        st, body = self._read("POST", self.base + TOKEN_PATH, {
            "Authorization": "Basic " + basic,
            "Content-Type": "application/x-www-form-urlencoded",
            "X-Request-Id": "rps-" + uuid.uuid4().hex,
            "X-Timestamp": rfc3339(dt.datetime.now(dt.timezone.utc)),
        }, data=b"grant_type=client_credentials")
        data = body.get("data") if isinstance(body, dict) and "data" in body and "error" not in body else body
        tok = data.get("accessToken") if isinstance(data, dict) else None
        if st != 200 or not isinstance(tok, str) or not tok:
            raise KapokError("NO_ACCESS_TOKEN(%s)" % error_code(st, body))
        ttl = data.get("expiresIn")
        ttl = ttl if isinstance(ttl, int) and not isinstance(ttl, bool) and ttl > 0 else 300
        self.n_tok += 1
        return tok, ttl

    def _hold(self, tok, ttl, gen, local=False):
        self.tok, self.tok_exp, self.gen, self.local = tok, time.monotonic() + max(30, ttl - 60), gen, local
        return tok

    def _local(self):
        tok, ttl = self._fetch_kapok()
        if self.store is not None:
            self.n_local += 1
        return self._hold(tok, ttl, self.gen, local=True)

    def _use(self, row):
        self.n_db += 1
        return self._hold(row[2], int(row[3] or 0), int(row[1]))

    def _renew(self, bad):
        if self.store is None:
            return self._local()
        try:
            row = self.store.lease(bad)
        except Exception:
            return self._local()
        if row[0] == "USE" and row[2]:
            return self._use(row)
        if row[0] == "FETCH":
            tok, ttl = self._fetch_kapok()
            try:
                gen = self.store.put(tok, ttl)
            except Exception:
                self.n_local += 1
                self.gen = max(self.gen, int(row[1]))
                return self._hold(tok, ttl, self.gen, local=True)
            return self._hold(tok, ttl, gen)
        deadline = time.monotonic() + TOKEN_WAIT_S          # WAIT：别人正在取
        while time.monotonic() < deadline:
            time.sleep(TOKEN_POLL_S)
            try:
                got = self.store.get()
            except Exception:
                return self._local()
            if got is not None and got[2] and int(got[1]) > int(bad):
                return self._use(got)
        self.gen = max(self.gen, int(row[1]))
        return self._local()

    def _token(self):
        if self.tok and self.tok_exp > time.monotonic():
            return self.tok
        if self.store is None:
            return self._local()
        try:
            got = self.store.get()
        except Exception:
            return self._local()
        stale = self.local and got is not None and int(got[1]) <= self.gen
        if got is not None and got[2] and int(got[1]) > 0 and not stale:
            return self._use(got)
        return self._renew(self.gen)

    def _on_401(self):
        self.n_401 += 1
        bad = self.gen
        self.tok, self.tok_exp = None, 0.0
        self._renew(bad)

    def token_note(self):
        if not (self.n_tok or self.n_401 or self.n_db or self.n_local):
            return ""
        return " tok=%d tok401=%d tokdb=%d toklocal=%d" % (self.n_tok, self.n_401, self.n_db, self.n_local)

    def get_page(self, path, params):
        """一页 GET → (data_list, next_cursor_or_None)。401 换 token 重试一次；429 退避重试。"""
        url = self.base + path + "?" + urllib.parse.urlencode(params, quote_via=urllib.parse.quote)
        auth_retry = True
        rl = 0
        while True:
            st, body = self._read("GET", url, {
                "Authorization": "Bearer " + self._token(),
                "X-Request-Id": "rps-" + uuid.uuid4().hex,
                "X-Timestamp": rfc3339(dt.datetime.now(dt.timezone.utc)),
            })
            if st == 401 and auth_retry:
                auth_retry = False
                self._on_401()
                continue
            if st == 429:
                rl += 1
                if rl > RATE_LIMIT_RETRIES:
                    raise KapokRateLimited("HTTP_429")
                time.sleep(min(60, 2 ** rl))
                continue
            if not (200 <= st < 300) or (isinstance(body, dict) and "error" in body):
                raise KapokError(error_code(st, body))
            if not isinstance(body, dict) or not isinstance(body.get("data"), list):
                raise KapokError("NO_DATA_LIST")
            pg = (body.get("meta") or {}).get("pagination") or {}
            nxt = pg.get("nextCursor") if pg.get("hasMore") else None
            return [r for r in body["data"] if isinstance(r, dict)], (nxt or None)

    def iter_all(self, path, base_params):
        cursor = None
        seen = set()
        for _ in range(MAX_PAGES):
            params = list(base_params) + [("limit", PAGE_LIMIT)]
            if cursor:
                params.append(("cursor", cursor))
            rows, nxt = self.get_page(path, params)
            for r in rows:
                yield r
            if not nxt or nxt in seen:
                return
            seen.add(nxt)
            cursor = nxt
        raise KapokError("TOO_MANY_PAGES")


# ───────────────────────── Supabase ─────────────────────────

def make_supabase():
    from supabase import create_client
    url = os.getenv("SUPABASE_URL", "").strip()
    key = (os.getenv("SUPABASE_SERVICE_ROLE_KEY", "").strip()
           or os.getenv("SUPABASE_SERVICE_KEY", "").strip()
           or os.getenv("SUPABASE_SECRET_KEY", "").strip()
           or os.getenv("SUPABASE_KEY", "").strip())
    if not url or not key:
        raise SystemExit("缺 SUPABASE_URL 或 SUPABASE_SERVICE_ROLE_KEY（看 .env）")
    return create_client(url, key)


def rpc(sb, name, params):
    last = None
    for i in range(SUPABASE_RETRIES):
        try:
            return sb.rpc(name, params).execute().data
        except Exception as ex:
            last = ex
            time.sleep(2 * (i + 1))
    raise RuntimeError("RPC %s 失败：%s" % (name, type(last).__name__))


def send_heartbeat(sb, pipeline, status, failed_jobs, jobs, duration, note):
    """写 ops.pipeline_heartbeat；失败只记日志，不抛出（不影响退出码）。"""
    payload = {
        "p_pipeline_name": pipeline,
        "p_status": status,
        "p_failed_job_count": len(failed_jobs),
        "p_failed_jobs": failed_jobs or None,
        "p_duration_seconds": int(round(duration)),
        "p_host": socket.gethostname(),
        "p_note": note,
        "p_jobs": jobs,
    }
    try:
        hid = rpc(sb, "record_pipeline_heartbeat", payload)
        log("心跳已写 pipeline=%s status=%s id=%s" % (pipeline, status, hid))
    except Exception as ex:
        log("心跳写入失败 pipeline=%s: %s" % (pipeline, type(ex).__name__))


# ───────────────────────── 字段挑选（不碰 verificationCode） ─────────────────────────

def pick_card(r):
    st = r.get("cardStatus")
    code = st.get("code") if isinstance(st, dict) else st
    note = r.get("cardNote")
    return {
        "p_card_id": str(r.get("cardId") or "").strip(),
        "p_bin": str(r.get("bin") or "").strip(),
        "p_last4": str(r.get("last4") or "").strip(),
        "p_card_note": note if isinstance(note, str) else None,
        "p_card_status_raw": str(code or "").strip() or None,
        "p_card_issue_time_utc": (r.get("issueTime") or None),
    }


def _cents(v):
    """KAPOK 金额（分）必须是整数；bool / 小数 / 字符串一律不认（返回 None）。"""
    if isinstance(v, bool) or not isinstance(v, int):
        return None
    return v


def pick_card_balance(r):
    """card/list 一行 → 只挑 cardId / available / currency。⛔ balance.verificationCode 不取。"""
    bal = r.get("balance") if isinstance(r.get("balance"), dict) else {}
    cur = bal.get("currency") if isinstance(bal.get("currency"), str) else r.get("currency")
    return {
        "cardId": str(r.get("cardId") or "").strip(),
        "available": _cents(bal.get("available")),
        "currency": (cur.strip().upper() if isinstance(cur, str) and cur.strip() else "USD"),
    }


def pick_wallet(r):
    """account/list 一行 → 只挑账户号 / 类别 / 币种 / 可用余额 / 状态码。"""
    bal = r.get("balance") if isinstance(r.get("balance"), dict) else {}
    st = r.get("accountStatus")
    code = st.get("code") if isinstance(st, dict) else st
    cur = r.get("currency")
    return {
        "accountId": str(r.get("accountId") or "").strip(),
        "accountCategory": str(r.get("accountCategory") or "").strip().upper(),
        "currency": (cur.strip().upper() if isinstance(cur, str) and cur.strip() else "USD"),
        "available": _cents(bal.get("available")),
        "accountStatus": (str(code).strip().upper() or None) if code is not None else None,
    }


def strip_secrets(obj):
    """交易行理论上没有敏感字段；保险起见递归去掉任何 verificationCode 键（库里也有 CHECK 兜底）。"""
    if isinstance(obj, dict):
        return {k: strip_secrets(v) for k, v in obj.items() if k.lower() != "verificationcode"}
    if isinstance(obj, list):
        return [strip_secrets(v) for v in obj]
    return obj


# ───────────────────────── 三个任务 ─────────────────────────

def job_cards(kp, sb, observed_at, dry_run):
    counts = {"fetched": 0, "NEW": 0, "UNCHANGED": 0, "CHANGED": 0, "STALE": 0, "SKIPPED": 0}
    obs = rfc3339(observed_at)
    for r in kp.iter_all(CARD_LIST_PATH, []):
        counts["fetched"] += 1
        p = pick_card(r)
        if not p["p_card_id"]:
            counts["SKIPPED"] += 1
            continue
        if dry_run:
            continue
        p.update({"p_source_host": PROD_HOST, "p_observed_at": obs, "p_observed_source": "CARD_LIST_API"})
        res = rpc(sb, "upsert_kapok_card_note_history", p)
        res = res if isinstance(res, str) else str(res)
        counts[res] = counts.get(res, 0) + 1
    return counts


def job_txn(kp, sb, path, rpc_name, start, end, dry_run):
    counts = {"fetched": 0, "written": 0}
    buf = []

    def flush():
        if not buf:
            return
        if not dry_run:
            out = rpc(sb, rpc_name, {"p_rows": buf, "p_source_host": PROD_HOST})
            if isinstance(out, dict):
                counts["written"] += int(out.get("written") or 0)
        del buf[:]

    params = [("startTime", rfc3339(start)), ("endTime", rfc3339(end))]
    for r in kp.iter_all(path, params):
        counts["fetched"] += 1
        buf.append(strip_secrets(r))
        if len(buf) >= RPC_CHUNK:
            flush()
    flush()
    return counts


def job_balances(kp, sb, observed_at, dry_run):
    """卡余额 + 钱包余额。没有可用的 PREPAID 钱包 → 卡余额照写，最后抛 WALLET_NONE（心跳记 FAILED）。"""
    counts = {"cards_fetched": 0, "cards_no_balance": 0, "wallets": 0,
              "NEW": 0, "CHANGED": 0, "UNCHANGED": 0, "STALE": 0, "SKIPPED": 0,
              "W_NEW": 0, "W_CHANGED": 0, "W_UNCHANGED": 0, "W_STALE": 0, "W_SKIPPED": 0}
    cards = []
    for r in kp.iter_all(CARD_LIST_PATH, []):
        counts["cards_fetched"] += 1
        c = pick_card_balance(r)
        if not c["cardId"] or c["available"] is None:
            counts["cards_no_balance"] += 1
            continue
        cards.append(c)

    wallets = []
    for r in kp.iter_all(ACCOUNT_LIST_PATH, [("accountCategory", "PREPAID")]):
        w = pick_wallet(r)
        if w["accountCategory"] != "PREPAID" or not w["accountId"] or w["available"] is None:
            continue
        wallets.append(w)
    counts["wallets"] = len(wallets)

    if not dry_run:
        obs = rfc3339(observed_at)
        chunks = [cards[i:i + RPC_CHUNK] for i in range(0, len(cards), RPC_CHUNK)] or [[]]
        for i, chunk in enumerate(chunks):
            out = rpc(sb, "upsert_kapok_balance_snapshot", {
                "p_cards": chunk,
                "p_wallets": wallets if i == 0 else [],
                "p_observed_at": obs,
                "p_source_host": PROD_HOST,
            })
            if isinstance(out, dict):
                for k, v in (out.get("cards") or {}).items():
                    if k in counts:
                        counts[k] += int(v or 0)
                for k, v in (out.get("wallets") or {}).items():
                    if "W_" + k in counts:
                        counts["W_" + k] += int(v or 0)

    if not wallets:
        raise KapokError("WALLET_NONE")
    return counts


# ───────────────────────── main ─────────────────────────

def main():
    ap = argparse.ArgumentParser()
    # 宝塔 run_job.sh 只传脚本路径、不传参数 → 默认值可由环境变量给（KAPOK_JOB / KAPOK_LOOKBACK_HOURS）
    ap.add_argument("--job", choices=["cards", "card-txn", "account-txn", "all", "balances"],
                    default=(os.getenv("KAPOK_JOB") or "all").strip())
    ap.add_argument("--lookback-hours", type=int,
                    default=int((os.getenv("KAPOK_LOOKBACK_HOURS") or "48").strip()))
    ap.add_argument("--dry-run", action="store_true", help="只拉 KAPOK、不写库，打印计数")
    args = ap.parse_args()

    if args.job not in ("cards", "card-txn", "account-txn", "all", "balances"):
        raise SystemExit("KAPOK_JOB 只收 cards / card-txn / account-txn / all / balances")
    if not (1 <= args.lookback_hours <= 24 * 90):
        raise SystemExit("--lookback-hours 只收 1~2160")

    load_env_file(os.path.join(HERE, ".env"))

    base = (os.getenv("KAPOK_BASE") or PROD_BASE).strip().rstrip("/")
    if base != PROD_BASE:
        raise SystemExit("KAPOK_BASE 只允许 %s（防沙箱数据进生产库）" % PROD_BASE)
    cid = os.getenv("KAPOK_CLIENT_ID", "").strip()
    secret = os.getenv("KAPOK_CLIENT_SECRET", "").strip()
    if not cid or not secret:
        raise SystemExit("缺 KAPOK_CLIENT_ID / KAPOK_CLIENT_SECRET（看 .env）")

    os.makedirs(os.path.dirname(LOCK_PATH), exist_ok=True)
    lock_f = open(LOCK_PATH, "w")
    try:
        fcntl.flock(lock_f, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        log("上一轮还没跑完，本轮跳过")
        return 0

    run_t0 = time.time()
    now = dt.datetime.now(dt.timezone.utc)
    start = now - dt.timedelta(hours=args.lookback_hours)
    sb = None if args.dry_run else make_supabase()
    shared = sb is not None and (os.getenv("KAPOK_TOKEN_SHARED") or "1").strip().lower() not in ("0", "false", "off")
    kp = KapokReader(base, cid, secret, SupaTokenStore(sb) if shared else None)

    jobs = ["cards", "card-txn", "account-txn"] if args.job == "all" else [args.job]
    failed = []
    job_rows = []
    failed_rows = []
    log("开始 job=%s dry_run=%s lookback_hours=%d token共享=%s" % (args.job, args.dry_run, args.lookback_hours,
                                                                 "开" if shared else "关"))
    for j in jobs:
        t0 = time.time()
        try:
            if j == "cards":
                c = job_cards(kp, sb, now, args.dry_run)
            elif j == "balances":
                c = job_balances(kp, sb, now, args.dry_run)
            elif j == "card-txn":
                c = job_txn(kp, sb, CARD_TXN_PATH, "upsert_kapok_card_txn", start, now, args.dry_run)
            else:
                c = job_txn(kp, sb, ACCOUNT_TXN_PATH, "upsert_kapok_account_txn", start, now, args.dry_run)
            log("%s 完成 %s 用时%.1fs" % (j, json.dumps(c, ensure_ascii=False, sort_keys=True), time.time() - t0))
            job_rows.append({"name": j, "status": "SUCCESS", "attempts": 1,
                             "duration_seconds": int(round(time.time() - t0))})
        except (KapokError, RuntimeError) as ex:
            failed.append(j)
            log("%s 失败 %s: %s" % (j, type(ex).__name__, ex))
            job_rows.append({"name": j, "status": "FAILED", "attempts": 1,
                             "duration_seconds": int(round(time.time() - t0))})
            failed_rows.append({"job_name": j, "error": ("%s: %s" % (type(ex).__name__, ex))[:200]})
        except Exception as ex:
            failed.append(j)
            log("%s 失败 %s" % (j, type(ex).__name__))
            job_rows.append({"name": j, "status": "FAILED", "attempts": 1,
                             "duration_seconds": int(round(time.time() - t0))})
            failed_rows.append({"job_name": j, "error": type(ex).__name__})

    if not args.dry_run and args.job == "all":
        pipeline = (os.getenv("KAPOK_PIPELINE_NAME") or "").strip() or \
            ("kapok_sync_wide" if args.lookback_hours > 48 else "kapok_sync")
        send_heartbeat(sb, pipeline, "FAILED" if failed else "SUCCESS", failed_rows, job_rows,
                       time.time() - run_t0, "lookback_hours=%d%s" % (args.lookback_hours, kp.token_note()))
    elif not args.dry_run and args.job == "balances":
        pipeline = (os.getenv("KAPOK_BALANCE_PIPELINE_NAME") or "").strip() or "kapok_balance"
        send_heartbeat(sb, pipeline, "FAILED" if failed else "SUCCESS", failed_rows, job_rows,
                       time.time() - run_t0, "job=balances%s" % kp.token_note())

    if failed:
        log("结束：失败 %s" % ",".join(failed))
        return 2
    log("结束：全部成功")
    return 0


if __name__ == "__main__":
    sys.exit(main())
