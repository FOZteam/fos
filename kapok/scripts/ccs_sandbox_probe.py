"""CCS 接 KAPOK：沙箱注销流程实测（只许沙箱，不碰数据库）。

用途：在接 KAPOK 注销前，用一张沙箱卡把「转出 → 注销」整条走一遍，回答文档没写清的几件事：
  ① API 直接注销有余额的卡，回什么（后台会拒，API 未测）；
  ② 卡转出（unload）同一个幂等键重发，是否回同一笔（transactionId 相同、钱只转一次）；
  ③ 卡交易列表能不能按 cardId + UNLOAD 查到这笔转出、路径是 /issuing/v1/... 还是文档写的 /v1/...；
  ④ 注销（close）受理后多久变 CLOSED，同键重发回什么；
  ⑤ 已注销的卡再注销、再转出、再充值，分别回什么。

⛔ 会把 --card 这张沙箱卡**永久注销**。只用可以报废的沙箱卡。
⛔ 只打印：状态码、HTTP 码、余额（分）、耗时、本脚本自己生成的幂等键、真假判断。
   不打印卡详情 / 卡列表的其它字段（里面有验证码 verificationCode），不打印 token、密钥、client_secret。

放置与运行（Owner 的 Mac 终端；用 kapok-loader 的虚拟环境和沙箱配置 .env.sandbox）：
  ~/FOS/ccs-probe/ccs_sandbox_probe.py
  列卡： KL_ENV_FILE=~/FOS/kapok-loader/.env.sandbox ~/FOS/kapok-loader/.venv/bin/python ~/FOS/ccs-probe/ccs_sandbox_probe.py list
  预演： KL_ENV_FILE=~/FOS/kapok-loader/.env.sandbox ~/FOS/kapok-loader/.venv/bin/python ~/FOS/ccs-probe/ccs_sandbox_probe.py probe --card <cardId>
  真跑： 同上，末尾加 --live
"""
import argparse
import os
import sys
import time
import typing as t
import uuid

try:
    from kapok_loader import kapok as _k
    from kapok_loader.config import ConfigError, load_config, read_env
except ImportError:                                    # kapok-loader 没装进虚拟环境时，直接用源码目录
    sys.path.insert(0, os.path.expanduser("~/FOS/kapok-loader/src"))
    from kapok_loader import kapok as _k
    from kapok_loader.config import ConfigError, load_config, read_env

UNLOAD_PATH = "/issuing/v1/card/unload"
CLOSE_PATH = "/issuing/v1/card/close"
LIST_PATH = "/issuing/v1/card/list"
TXN_PATHS = ("/issuing/v1/card/transaction/list", "/v1/card/transaction/list")


def new_key(tag: str) -> str:
    return "ccs-sbx-%s-%s" % (tag, uuid.uuid4().hex[:20])


def err(e: "_k.KapokError") -> str:
    return "报错 code=%s http=%s" % (e.code, e.http_status)


def card_brief(client, card_id: str) -> t.Tuple[str, t.Optional[int]]:
    """GET 卡详情，只取 (状态码, 可用余额分)。⛔ 其余字段当场丢掉。"""
    data = client.get(_k.DETAIL_PATH % card_id)
    cs = data.get("cardStatus") if isinstance(data, dict) else None
    code = cs.get("code") if isinstance(cs, dict) else cs
    bal = data.get("balance") if isinstance(data, dict) else None
    avail = bal.get("available") if isinstance(bal, dict) else None
    data = cs = bal = None
    code = str(code or "").strip().upper() or "无"
    avail = avail if isinstance(avail, int) and not isinstance(avail, bool) else None
    return code, avail


def brief_or_err(client, card_id: str) -> str:
    try:
        st, av = card_brief(client, card_id)
        return "状态=%s 可用余额=%s 分" % (st, av)
    except _k.KapokError as e:
        return "读卡" + err(e)


def unload(client, card_id: str, cents: int, key: str) -> t.Tuple[str, t.Optional[str]]:
    """POST card/unload → (status, transactionId)。"""
    data = client.post(UNLOAD_PATH, {"idempotencyKey": key, "cardId": card_id, "amount": cents, "currency": "USD"})
    st = str(data.get("status") or "").strip().upper() if isinstance(data, dict) else ""
    tx = data.get("transactionId") if isinstance(data, dict) else None
    return st or "无", (str(tx) if tx else None)


def close(client, card_id: str, key: str) -> str:
    data = client.post(CLOSE_PATH, {"idempotencyKey": key, "cardId": card_id})
    op = data.get("operationStatus") if isinstance(data, dict) else None
    return str(op or "无").strip().upper()


def load(client, card_id: str, cents: int, key: str) -> t.Tuple[str, t.Optional[str]]:
    r = _k.load_card(client, card_id, cents, key)
    return r.status, r.transaction_id


def wait_status(client, card_id: str, want: str, wait_s: float, sleep, clock, every_s: float = 2.0):
    t0 = clock()
    seen: t.List[str] = []
    while True:
        try:
            st, _ = card_brief(client, card_id)
        except _k.KapokError as e:
            st = "读失败(%s)" % e.code
        if not seen or seen[-1] != st:
            seen.append(st)
        el = clock() - t0
        if st == want or el >= wait_s:
            return st == want, el, seen
        sleep(every_s)


def find_unload(client, card_id: str, tx_id: t.Optional[str]) -> str:
    """按 cardId + UNLOAD 查卡交易列表，两条路径都试。只回：哪条路径通、几行、有没有这笔、这笔的状态和金额。"""
    out = []
    for path in TXN_PATHS:
        q = "%s?cardId=%s&transactionType=UNLOAD&limit=20" % (path, card_id)
        try:
            data = client.get(q)
        except _k.KapokError as e:
            out.append("%s → %s" % (path, err(e)))
            continue
        rows = data.get("data") if isinstance(data, dict) else data
        rows = rows if isinstance(rows, list) else []
        n = len(rows)
        hit = None
        for r in rows:
            if isinstance(r, dict) and tx_id and str(r.get("transactionId") or "") == tx_id:
                ts = r.get("transactionStatus")
                hit = (ts.get("status") if isinstance(ts, dict) else ts, r.get("transactionAmount"),
                       r.get("billingAmount"))
        rows = data = None
        out.append("%s → 通，UNLOAD %d 行，找到这笔=%s%s" % (
            path, n, hit is not None, "（状态=%s 交易金额=%s 账单金额=%s 分）" % hit if hit else ""))
    return "；".join(out)


def probe(client, card_id: str, load_cents: int, wait_s: float, say, sleep=time.sleep, clock=time.monotonic) -> bool:
    ok = True
    # ⓪ 起始
    try:
        s0, a0 = card_brief(client, card_id)
    except _k.KapokError as e:
        say("✗ ⓪ 读不到卡 %s，拒跑" % err(e))
        return False
    say("⓪ 起始：状态=%s 可用余额=%s 分" % (s0, a0))
    if s0 != "ACTIVE" or a0 is None:
        say("✗ 起始不是 ACTIVE 或读不到余额，拒跑（换一张 ACTIVE 的沙箱卡；沙箱冻结的卡解不开）")
        return False

    # ① 余额不足 1 美元就先充（沙箱钱）
    if a0 < 100:
        if load_cents <= 0:
            say("✗ 卡上余额不足 100 分，且没给 --load-cents，测不了「带余额注销」，拒跑")
            return False
        k = new_key("load")
        try:
            st, _ = load(client, card_id, load_cents, k)
            say("① 先充值 %d 分（幂等键=%s）：status=%s" % (load_cents, k, st))
        except _k.KapokError as e:
            say("✗ ① 充值%s，停" % err(e))
            return False
        sleep(3)
        say("   充值后：%s" % brief_or_err(client, card_id))
    else:
        say("① 卡上已有余额，不充值")

    # ② 带余额直接注销
    k = new_key("close-with-bal")
    try:
        op = close(client, card_id, k)
        say("② 带余额注销（幂等键=%s）：受理 operationStatus=%s ←注意：API 受理了" % (k, op))
        got, el, seen = wait_status(client, card_id, "CLOSED", 30, sleep, clock)
        say("   30 秒内状态：%s；%s" % (" → ".join(seen), brief_or_err(client, card_id)))
        if got:
            say("✗ API 允许带余额注销，卡已 CLOSED。后续步骤跳过；把以上原样发给开发者（要查钱是否回到钱包）")
            return False
    except _k.KapokError as e:
        say("② 带余额注销（幂等键=%s）：%s（预期被拒）" % (k, err(e)))

    # ③ 全额转出
    try:
        _, avail = card_brief(client, card_id)
    except _k.KapokError as e:
        say("✗ ③ 转出前读余额%s，停" % err(e))
        return False
    ku = new_key("unload")
    try:
        st1, tx1 = unload(client, card_id, avail, ku)
        say("③ 全额转出 %s 分（幂等键=%s）：status=%s 有 transactionId=%s" % (avail, ku, st1, tx1 is not None))
    except _k.KapokError as e:
        say("✗ ③ 转出%s，停" % err(e))
        return False
    sleep(3)
    # ④ 同键重发
    try:
        st2, tx2 = unload(client, card_id, avail, ku)
        same = tx1 is not None and tx1 == tx2
        say("④ 同一个键重发转出：status=%s transactionId 与第一次相同=%s" % (st2, same))
        ok = ok and same
    except _k.KapokError as e:
        say("④ 同一个键重发转出：%s" % err(e))
        ok = False
    say("⑤ 转出后：%s" % brief_or_err(client, card_id))
    # ⑥ 交易列表直查
    say("⑥ 交易列表直查这笔转出：%s" % find_unload(client, card_id, tx1))

    # ⑦ 注销
    kc = new_key("close")
    try:
        op = close(client, card_id, kc)
        say("⑦ 余额为 0 后注销（幂等键=%s）：受理 operationStatus=%s" % (kc, op))
    except _k.KapokError as e:
        say("✗ ⑦ 注销%s，停" % err(e))
        return False
    try:
        op = close(client, card_id, kc)
        say("⑧ 同一个键重发注销：受理 operationStatus=%s" % op)
    except _k.KapokError as e:
        say("⑧ 同一个键重发注销：%s" % err(e))
    got, el, seen = wait_status(client, card_id, "CLOSED", wait_s, sleep, clock)
    say("⑨ %s（用时约 %.0f 秒；途经：%s）" % ("变成 CLOSED" if got else "✗ %.0f 秒内没变成 CLOSED" % wait_s,
                                        el, " → ".join(seen)))
    if not got:
        return False

    # ⑩–⑫ 已注销的卡
    for no, desc, fn in (
        ("⑩", "换新键再注销", lambda: "受理 operationStatus=%s" % close(client, card_id, new_key("close-again"))),
        ("⑪", "转出 100 分", lambda: "status=%s" % unload(client, card_id, 100, new_key("unload-closed"))[0]),
        ("⑫", "充值 2000 分", lambda: "status=%s" % load(client, card_id, 2000, new_key("load-closed"))[0]),
    ):
        try:
            say("%s 已注销的卡%s：%s" % (no, desc, fn()))
        except _k.KapokError as e:
            say("%s 已注销的卡%s：%s" % (no, desc, err(e)))
    say("⑬ 最后：%s" % brief_or_err(client, card_id))
    return ok


def cmd_list(client, say) -> int:
    try:
        data = client.get(LIST_PATH + "?limit=100")
    except _k.KapokError as e:
        say("✗ 卡列表%s" % err(e))
        return 1
    rows = data.get("data") if isinstance(data, dict) else data
    rows = rows if isinstance(rows, list) else []
    say("沙箱卡 %d 张（只列 cardId / 状态 / 可用余额分）：" % len(rows))
    for r in rows:
        if not isinstance(r, dict):
            continue
        cs = r.get("cardStatus")
        bal = r.get("balance")
        say("  %s  %s  %s" % (r.get("cardId"), cs.get("code") if isinstance(cs, dict) else cs,
                              bal.get("available") if isinstance(bal, dict) else None))
    rows = data = None
    return 0


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="CCS 接 KAPOK：沙箱注销流程实测（只许沙箱）")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("list")
    p = sub.add_parser("probe")
    p.add_argument("--card", required=True)
    p.add_argument("--load-cents", type=int, default=2000)
    p.add_argument("--wait", type=float, default=120)
    p.add_argument("--live", action="store_true")
    a = ap.parse_args(argv)

    try:
        cfg = load_config(read_env(), need_db=False)
    except ConfigError as e:
        print("✗ 配置：%s" % e)
        return 2
    if cfg.target != "sandbox" or cfg.base != _k.BASES["sandbox"]:
        print("✗ 只许 KL_TARGET=sandbox（现在是 %s），拒跑" % cfg.target)
        return 2
    client = _k.make_client(cfg.base, cfg.client_id, cfg.client_secret, cfg.key_path, cfg.connect)

    if a.cmd == "list":
        return cmd_list(client, print)

    if not (a.card.isdigit() and 10 <= len(a.card) <= 30):
        print("✗ --card 要 KAPOK 的 cardId（10–30 位数字）")
        return 2
    if not (0 <= a.load_cents <= 10000) or not (10 <= a.wait <= 600):
        print("✗ --load-cents 要在 0–10000，--wait 要在 10–600 秒")
        return 2
    print("沙箱 %s，卡 %s：读状态 → （余额不足先充 %d 分）→ 带余额注销 → 全额转出 → 同键重发转出 → 交易列表直查"
          " → 注销 → 同键重发注销 → 等 CLOSED（最多 %.0f 秒）→ 已注销的卡再注销 / 转出 / 充值。"
          % (cfg.base, a.card, a.load_cents, a.wait))
    print("⛔ 这张沙箱卡会被永久注销。")
    if not a.live:
        print("（预演，不出网）确认无误后末尾加 --live 真跑。")
        return 0
    ok = probe(client, a.card, a.load_cents, a.wait, print)
    print("结论：%s" % ("✓ 走通；把上面所有行原样发给开发者" if ok else "✗ 有不符合预期的地方；把上面所有行原样发给开发者"))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
