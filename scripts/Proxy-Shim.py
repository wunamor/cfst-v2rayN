"""
CFST Proxy-Shim: HTTPS_PROXY forever points here; auto-switches between
direct-connect and tunnel-forward based on data/proxy_mode file
(direct = all direct, proxy = all through tunnel, quota = only quota hosts
through tunnel and the rest direct).

Usage: python scripts/Proxy-Shim.py [--port <port>]
Default CFST_PROXY_SHIM_PORT=10815, tunnel port CFST_TUNNEL_PORT=10808 (bucket 'us').
The active bucket comes from data/quota_active: us (10808), hk-a (10818), hk-b (10828),
aliyun (10838).

Design decisions:
- Uses plain HTTP (mixed) proxy protocol, NOT SOCKS. curl/Python/caddy/etc
  all support HTTP CONNECT natively via --proxy or HTTPS_PROXY env var.
- Each client connection handled by a single async coroutine:
  read request → parse → connect downstream → pipe both ways.
- Two gates protect against a tunnel that is *up* but not *working*
  (the normal campus failure mode, measured 2026-11-12):
    1. health gate — read data/tunnel_health written by Keep-Mux-Alive.ps1.
       Three verdicts (revised 2026-12-13, see docs/bugs.md #15):
         good    measured OK, or a recent real probe succeeded  -> use the tunnel
         bad     measured below CFST_TUNNEL_HEALTH_MIN_RATE     -> start direct
         unknown missing / paused / stale / other-bucket        -> depends on target
       'unknown' is *not* evidence of failure. Targets under CFST_QUOTA_HOSTS
       (opencode.ai — the free gateway counts quota per egress IP) prefer the
       tunnel, because campus direct has an exhausted egress and is a guaranteed
       429; everything else keeps the 2026-12-11 fail-closed behaviour, which is
       what stopped app launches from waiting 8 s on an unmeasured bucket.
       A throttled background probe converts 'unknown' into real evidence either
       way (trusted for CFST_GATE_PROBE_TRUST_TTL seconds).
    2. first-byte gate — for TLS over the tunnel, if the upstream produces no
       byte within CFST_TUNNEL_FIRSTBYTE_TIMEOUT, recover per host class
       (revised 2026-12-14): quota hosts retry the same bucket on a fresh tunnel
       connection first (CFST_QUOTA_TUNNEL_RETRIES × CFST_QUOTA_RETRY_TIMEOUT),
       because their direct exit is the one with no free quota and the old
       "replay direct" produced bogus 429s; other hosts replay direct at once.
       The last-resort direct replay for a quota host is logged separately as
       [FIRSTBYTE-DIRECT], and since 2026-12-17 it is *gated* by the egress ledger
        below; when it does happen the line also names the leg that carried it
        (member=direct-v4 / direct-v6), because quota is metered per egress IP.
    3. per-bucket breaker — N consecutive first-byte timeouts take that bucket
       out of service for CFST_TUNNEL_BREAK_SECONDS (300 s), then one
       half-open trial decides whether it recovers. Per bucket on purpose:
       campus direct still blackholes some Cloudflare hosts (bug #9). During a
       cool-down a quota host still gets one real tunnel trial every
       CFST_BREAK_QUOTA_TRIAL_GAP seconds, because direct is a 429 for it and a
       recovered bucket should not stay locked out for the full 5 minutes.
 - Egress ledger + tunnel-fail signal (added 2026-12-17; kills the false
   "quota gone" symptom). Measured cause of the 2026-12-16 incident: the tunnel
   was dead for 9 hours (the standalone HK xray never reloaded the refreshed
   edge IPs), every connection hit the first-byte gate and fell back to direct,
   and that direct leg *does* reach the gateway (curl -4 https://opencode.ai =
   200/2.05 s) but has no free quota left — so a broken path was reported as
   "quota exhausted", and Watch-Quota then blacklisted the healthy tunnel bucket.
     * data/egress_ledger : written by Watch-Quota, read here — which egress
       member is 'quota'-exhausted or 'route'-unreachable, and until when.
     * data/tunnel_fail   : written here (throttled per bucket), read by
       Watch-Quota — tunnel-side failures, so a route problem can never be
       counted as a quota problem.
     * CFST_QUOTA_DIRECT_FALLBACK decides what a quota host may do after the
       tunnel fails: 'auto' (default) only if some direct leg is not marked
       quota-exhausted, otherwise fail fast with [NO-EGRESS]; '0' never;
       '1' always (the pre-2026-12-17 behaviour, kept as an escape hatch).
   Direct legs are discovered, not hardcoded: campus usually has no global IPv6
   route at all (measured 2026-12-17), and data/egress_pool.json carries that
   snapshot together with the pool generation logged in the startup banner.
- Direct connections race *every* resolved address in parallel (3 s each)
  instead of letting asyncio walk them in DNS order. Measured 2026-12-05:
  opencode.ai resolves to 104.18.11.66 (blackholed here) first and
  104.18.10.66 (alive) second; open_connection() burned the whole 15 s timeout
  on the dead one and every direct request died with 502. A dead address now
  costs 3 s and is remembered for a while so it is tried last.
- Fallback is symmetric: proxy→direct covers "v2rayN stopped", direct→proxy
  covers "this network cannot reach Cloudflare directly" (the hotspot case).
- Resilience (added 2026-12-05 after the shim wedged for 3 minutes):
    * log lines go through a bounded queue + writer thread, so the event loop
      never touches the disk on the hot path;
    * a lag watchdog dumps every thread stack and exits when the loop stops
      making progress, so Watch-OpencodeProxy can restart a dead-but-listening
      process;
    * GET http://<CFST_SHIM_HEALTH_HOST>/ is answered from memory — that is the
      probe the watchdog uses to tell "listening" from "working";
    * a semaphore caps concurrent connections and DNS answers are cached for
      CFST_DNS_CACHE_TTL seconds.
- Idleness is judged per connection, not per direction (fixed 2026-12-10):
  a streaming answer sends nothing client→upstream for the whole generation,
  so the old per-direction timeout reset long replies ~60 s in. A connection
  is now reaped only after CFST_PIPE_IDLE_TIMEOUT (300 s) with no byte in
  either direction, and EOF on one side is forwarded as a proper half-close.
- On any crash inside handle_client, writes 'CRASH' to shim_crash.log
  and closes the connection cleanly.
"""

import os
import sys
import time
import json
import queue
import socket
import ssl
import asyncio
import argparse
import signal
import threading
import traceback
from urllib.parse import urlparse

# Project layout: Proxy-Shim lives in scripts/, so the repo root is its parent.
# (Do NOT treat dirname(__file__) as the root — that is scripts\.)
SCRIPTS_DIR   = os.path.dirname(os.path.abspath(__file__))
PROJECT_ROOT  = os.path.normpath(os.path.join(SCRIPTS_DIR, '..'))
DATA_DIR      = os.path.join(PROJECT_ROOT, 'data')
MODE_FILE     = os.path.join(DATA_DIR, 'proxy_mode')
HEALTH_FILE   = os.path.join(DATA_DIR, 'tunnel_health')
# Which "quota bucket" the tunnel should use. opencode's free tier is metered per
# source IP, so when one bucket runs out we switch the egress to another machine's
# IP and get a fresh allowance. Values: us (v2rayN mux), hk-a, hk-b (local xray
# instance bound to two Hong Kong IPv4s), aliyun (local xray direct to Aliyun).
# Switching is just rewriting this file — no process restart, no environment change.
QUOTA_FILE    = os.path.join(DATA_DIR, 'quota_active')
# 回收信号：Watch-Quota 检测到额度耗尽（并切桶）后把里面的序号 +1。
# shim 看到序号变化就断开所有已建立的连接，逼客户端重连——老连接永远不会
# 自己换出口，只有重连才会重新 read_quota()/read_mode()。
RECYCLE_FILE  = os.path.join(DATA_DIR, 'shim_recycle')
# ── 出口台账 / 出口池（2026-12-17 新增）────────────────────────────────
# 台账由 scripts\Watch-Quota.ps1 写，shim 只读。它回答一个此前无法回答的问题：
# “那条兜底直连的出口，是不是已经被证明没额度了”。
# 为什么 shim 必须知道：2026-12-16 实测，隧道断掉 → 首字节超时 → 兜底直连 → 直连出口
# 恰好是额度已耗尽的那条（校园网共享 CGNAT），于是用户看到“额度没了”，而病因是链路。
# 更糟的是 Watch-Quota 又把这条 429 记到隧道桶头上，把好桶拉黑（docs\bugs.md #17）。
# 台账行格式（详见 Watch-Quota.ps1 顶部）：E|member|kind|until|step|marked|reason
LEDGER_FILE   = os.path.join(DATA_DIR, 'egress_ledger')
# 出口池快照：Gen-Sub 每轮刷新产出，带 generation。这里只用它的 direct.v6_present，
# 避免对着一条根本不存在的 IPv6 腿做决策（实测校园网常常只有 v4）。
POOL_FILE     = os.path.join(DATA_DIR, 'egress_pool.json')
# shim 的反向通道：把“隧道没回应”写成信号，让 Watch-Quota 能把
# route（链路不可达）与 quota（额度耗尽）分开记账，而不是只看额度文案。
# 行格式：'<epoch> <bucket> <host> <kind>'，kind = firstbyte | break | connect
TUNNEL_FAIL_FILE = os.path.join(DATA_DIR, 'tunnel_fail')
LOG_FILE      = os.path.join(DATA_DIR, 'shim_proxy.log')
CRASH_LOG     = os.path.join(DATA_DIR, 'shim_crash.log')

# Honour .env like the PowerShell scripts do: an already-exported variable wins.
# Without this, launching from Start-ShimProxy.vbs (which does not load .env) would
# ignore CFST_PROXY_SHIM_PORT and bind the default port while Set-OpencodeProxy.ps1
# points HTTPS_PROXY at the .env value — a silent mismatch.
def _load_dotenv(path):
    try:
        with open(path, 'r', encoding='utf-8-sig') as f:
            for raw in f:
                line = raw.strip()
                if not line or line.startswith('#') or '=' not in line:
                    continue
                k, _, v = line.partition('=')
                k = k.strip()
                v = v.strip()
                if k and k not in os.environ:
                    os.environ[k] = v
    except FileNotFoundError:
        pass
    except Exception:
        pass


_load_dotenv(os.path.join(PROJECT_ROOT, '.env'))


def _env_int(name, default):
    try:
        v = int(os.environ.get(name, '') or '')
        return v if v > 0 else default
    except (TypeError, ValueError):
        return default


def _env_float(name, default):
    try:
        v = float(os.environ.get(name, '') or '')
        return v if v > 0 else default
    except (TypeError, ValueError):
        return default


SHIM_PORT    = _env_int('CFST_PROXY_SHIM_PORT', 10815)
TUNNEL_PORT  = _env_int('CFST_TUNNEL_PORT', 10808)

# Bucket -> local mixed-proxy port. Every bucket is an independent xray/v2rayN
# listener that egresses through a different source IP:
#   us     -> v2rayN mux profile (CF edge IPs, shown as "the US bucket")
#   hk-a   -> local xray instance, HK machine IPv4 #1
#   hk-b   -> local xray instance, HK machine IPv4 #2
#   aliyun -> local xray instance, Aliyun single direct egress IP
BUCKET_PORTS = {
    'us':     TUNNEL_PORT,
    'hk-a':   _env_int('CFST_TUNNEL_PORT_HK_A', 10818),
    'hk-b':   _env_int('CFST_TUNNEL_PORT_HK_B', 10828),
    'aliyun': _env_int('CFST_TUNNEL_PORT_ALIYUN', 10838),
}
DEFAULT_BUCKET = 'us'
# Seconds to wait for a peer to *start* speaking (request headers, TLS
# ClientHello). Only used before a stream is established.
PIPE_TIMEOUT = 60
# Seconds the WHOLE connection may stay idle (no byte in either direction)
# before it is reaped. Must be much larger than PIPE_TIMEOUT: a streaming
# response writes nothing client→upstream for minutes while the upstream keeps
# sending, and treating that as "idle" is what cut long answers at ~60 s
# (fixed 2026-12-10, see docs/bugs.md #13).
PIPE_IDLE_TIMEOUT = _env_int('CFST_PIPE_IDLE_TIMEOUT', 300)
DOWNSTREAM_TIMEOUT = 15  # seconds to establish the downstream socket, per path

# Tunnel-health gate. Keep-Mux-Alive.ps1 rewrites data/tunnel_health every round
# with '<epoch> <ok> <total> <alive> <running|paused>'.
HEALTH_MIN_RATE   = _env_float('CFST_TUNNEL_HEALTH_MIN_RATE', 0.8)
# 迟滞门控（2026-12-24，docs/bugs.md #22）。单阈值 0.8 在"软封锁边缘"会来回抖：实测
# 同一分钟里 ok=22/30(73%) 判坏 → 新连接被送去直连，下一份 ok=24/30(80%) 又判好 → 送回
# 隧道。而直连腿往往正是额度已经耗尽的那条 —— 抖动本身就会造出 [NO-EGRESS]，还会让
# Watch-Quota 把额度错误归因到直连（记台账），最后变成"隧道判坏 + 直连被锁"的死锁。
# 所以降级要同时满足两条：成功率 <= CFST_TUNNEL_HEALTH_BAD_RATE（默认 0.6，明显差才算坏），
# 且连续 CFST_TUNNEL_HEALTH_BAD_STREAK（默认 2）份**不同 epoch** 的坏快照。
# 恢复仍要求 >= CFST_TUNNEL_HEALTH_MIN_RATE(0.8)；两者之间的中间带维持原判，不动作。
HEALTH_BAD_RATE   = min(max(_env_float('CFST_TUNNEL_HEALTH_BAD_RATE', 0.6), 0.0), 1.0)
HEALTH_BAD_STREAK = max(1, _env_int('CFST_TUNNEL_HEALTH_BAD_STREAK', 2))
HEALTH_MAX_AGE    = _env_int('CFST_TUNNEL_HEALTH_MAX_AGE', 60)
# Fail-closed window (2026-12-11). A snapshot that is missing, belongs to another
# bucket, is paused, or is older than this many MINUTES is treated as "unknown"
# and the connection starts direct instead of paying FIRSTBYTE_TIMEOUT on every
# new connection. Before this, the gate failed open and a whole day of
# unmeasured hk-a traffic turned into "8 s wait, then direct" for every app.
HEALTH_MAX_AGE_MIN = _env_float('CFST_HEALTH_MAX_AGE_MIN', 10.0) * 60.0
# First-byte gate: how long to wait for the tunnel to answer after we forward the
# client's first block (TLS ClientHello) before retrying the same bytes direct.
# 2 s since 2026-12-11: the old 8 s added a visible stall to every app launch
# when a bucket was dead. A healthy local tunnel answers in milliseconds.
FIRSTBYTE_TIMEOUT = _env_int('CFST_TUNNEL_FIRSTBYTE_TIMEOUT', 2)
# A local mixed proxy must answer CONNECT almost instantly. Giving it the full
# DOWNSTREAM_TIMEOUT (15 s) turned a wedged xray into a 15 s app stall before the
# direct fallback even started, so the tunnel path gets its own short budget.
TUNNEL_CONNECT_TIMEOUT = _env_float('CFST_TUNNEL_CONNECT_TIMEOUT', 3.0)

# Per-bucket breaker (2026-12-11). Only a first-byte timeout counts; a success
# clears the counter. Three consecutive timeouts take that bucket out of service
# for CFST_TUNNEL_BREAK_SECONDS, then one half-open trial decides whether it
# recovers. Per-bucket on purpose: campus direct still blackholes some Cloudflare
# hosts (docs/bugs.md #9), so a global "tunnel off" would hurt more than help.
BUCKET_FAIL_THRESHOLD = _env_int('CFST_TUNNEL_BREAK_AFTER', 3)
BUCKET_BREAK_SECONDS  = _env_int('CFST_TUNNEL_BREAK_SECONDS', 300)
BUCKET_BREAK_LOG_GAP  = 60          # seconds between repeated "[BREAK] ... 熔断中" lines
BUCKET_PROBE_GAP      = 60          # seconds between background probes for one bucket
# ---- 额度主机的首字节重试（2026-12-14）----
# 实测：2026-12-14 那两条 429 都是"隧道 5 秒没回首字节 → 被静默改道直连"造成的。
# 直连出口的免费额度按出口 IP + 时间窗计，那一刻已经耗尽，于是本来有额度的请求
# 拿到 429，Watch-Quota 再据此换桶，白烧一轮。额度主机必须先在同一个桶里重开一条
# 隧道连接、重放首包（换连接 = 换 mux 会话 = 换节点），全部失败才兜底直连。
# 默认只 1 次：最坏 5s(首次) + 3s(CONNECT) + 3s(重试) 仍落在客户端的等待预算内；
# 调大到 2 只为极端抖动，代价是死桶上每条请求多等 3 秒。
QUOTA_TUNNEL_RETRIES  = _env_int('CFST_QUOTA_TUNNEL_RETRIES', 1)
QUOTA_RETRY_TIMEOUT   = _env_float('CFST_QUOTA_RETRY_TIMEOUT', 3.0)
# 熔断期为额度主机留的试验间隔（秒）：300 秒硬冷却会把已恢复的桶一起关在门外，
# 实测 hk-b 08:30:37 就恢复了，额度请求却硬等到 08:39:31 才重新走隧道。
BREAK_QUOTA_TRIAL_GAP = _env_float('CFST_BREAK_QUOTA_TRIAL_GAP', 30.0)
# ---- 额度主机最后到底允不允许兜底直连（2026-12-17，取代 2026-12-14 的无条件兜底）----
# CFST_QUOTA_DIRECT_FALLBACK：
#   auto（默认）→ 台账里所有"直连出口成员"都没被判定 quota 耗尽时才试。已知没额度就不试，
#                 因为试了必然 429，还会让 Watch-Quota 误以为"是隧道桶没额度"。
#   0          → 绝不兜底，直接快速失败（502 no usable egress）。症状最诚实。
#   1          → 总是兜底（2026-12-16 之前的行为，保留为逃生口）。
QUOTA_DIRECT_FALLBACK = (os.environ.get('CFST_QUOTA_DIRECT_FALLBACK') or 'auto').strip().lower()
if QUOTA_DIRECT_FALLBACK not in ('auto', '0', '1'):
    QUOTA_DIRECT_FALLBACK = 'auto'
# 隧道失效信号的写入节流（每个桶最多这么多秒一条），避免刷屏与热路径 IO。
TUNNEL_FAIL_LOG_GAP = _env_float('CFST_TUNNEL_FAIL_LOG_GAP', 10.0)
# ---- 证据缺失时走哪条路（2026-12-13 实测修正）----
# tunnel_health 只能说明"心跳有没有在测这个桶"。心跳一暂停（切网、切节点、刚换桶），
# 快照就变成 paused / 桶不符。2026-12-11 把"没测过"直接当成"隧道坏了"去推直连，
# 在校园网下是**更坏**的选择：实测校园网直连出口（CGNAT IPv4 / 设备 IPv6）的免费额度
# 已经耗尽，走直连必吃 429 —— 20:28 / 20:29 / 20:32 三次"切桶没效果"全是闸门把连接
# 推去了直连，而同一秒 [GATE] probe 对 hk-a / hk-b 都返回 TLS ok。
# 所以拆开两种判据：'bad'（实测低于阈值）仍然走直连；'unknown'（没测过）按主机决定 ——
# 吃免费网关额度的主机优先隧道（让首字节闸去证伪），其它主机保持 fail-closed，
# 不能回退掉"程序启动不再卡 8 秒"那个修复。
GATE_QUOTA_HOST = (os.environ.get('CFST_GATE_QUOTA_HOST') or 'tunnel').strip().lower()
GATE_OTHER_HOST = (os.environ.get('CFST_GATE_OTHER_HOST') or 'direct').strip().lower()
# 后台探测成功后信任多久（秒）。心跳没在测当前桶时，这是唯一拿得到的真实证据。
PROBE_TRUST_TTL = _env_float('CFST_GATE_PROBE_TRUST_TTL', 60.0)

# Direct-connection address racing. Cloudflare anycast returns several A/AAAA
# records and right now one of opencode.ai's two A records is blackholed from
# this network, so "first address wins or 15 s timeout" is not good enough.
ADDR_CONNECT_TIMEOUT = _env_float('CFST_ADDR_CONNECT_TIMEOUT', 3.0)
ADDR_RESOLVE_TIMEOUT = _env_float('CFST_ADDR_RESOLVE_TIMEOUT', 5.0)
# An address that fails this many times in a row is deprioritised for a while.
ADDR_FAIL_THRESHOLD  = 2
ADDR_COOLDOWN        = _env_int('CFST_ADDR_COOLDOWN', 600)

# Resilience knobs (see the module docstring).
# MAX_CONNECTIONS caps in-flight client handlers; each one can hold buffers for
# up to PIPE_IDLE_TIMEOUT, so an unbounded burst is exactly how the process grew
# on 2026-12-05. Over the cap the client gets an immediate 503.
MAX_CONNECTIONS   = _env_int('CFST_SHIM_MAX_CONN', 256)
# How long the event loop may make no progress before the watchdog dumps stacks
# and exits. 15 s is well above any legitimate disk/console hiccup and well
# below the 10 s timeout opencode applies to its model-list request.
LAG_TIMEOUT       = _env_float('CFST_SHIM_LAG_TIMEOUT', 15.0)
# Resolver answers are reused for this long; a page load opens dozens of
# connections to the same handful of hosts.
DNS_CACHE_TTL     = _env_float('CFST_DNS_CACHE_TTL', 30.0)
# Host that is answered locally with 200 OK (health probe). Deliberately not a
# real domain: nothing is ever dialled for it.
HEALTH_PROBE_HOST = (os.environ.get('CFST_SHIM_HEALTH_HOST') or
                     'cfst-shim-health.local').strip().lower()
# Extra per-connection console output (the hidden console is not readable in
# normal operation, and writing to it on the hot path can block on Windows).
SHIM_VERBOSE      = os.environ.get('CFST_SHIM_VERBOSE', '') == '1'
# 出口地址族偏好：auto（默认）| ipv4 | ipv6。只作用于直连；隧道本来就落在 127.0.0.1。
# 需要它的原因：同一台机器可能同时具备 IPv4 和 IPv6 出口（热点会下发 IPv6），
# 而免费额度按出口 IP 计——固定一族才能让"这次请求走哪个 IP"可复现。
EGRESS_FAMILY     = (os.environ.get('CFST_EGRESS_FAMILY') or 'auto').strip().lower()
# 用户显式固定族时（ipv4/ipv6）恒等于它；auto 时为 None，改由下面的 _egress_af 决定。
_PINNED_AF        = {'ipv4': socket.AF_INET, 'ipv6': socket.AF_INET6}.get(EGRESS_FAMILY)
# 当前生效的优先族。auto 模式下每次 [RECYCLE] 翻到另一族，原因见 flip_egress_family()。
_egress_af        = _PINNED_AF
# 最近一次成功连上的族，翻转时以它取反（比"猜系统会选哪族"可靠）。
_egress_last      = None
# 只对这几个主机记录实际上游地址（peer=...），否则日志会被广告域名淹没。
PEER_LOG_HOSTS    = {h.strip().lower() for h in
                     (os.environ.get('CFST_LOG_PEER_HOSTS') or
                      'opencode.ai,api.opencode.ai,models.opencode.ai').split(',') if h.strip()}
# "额度主机"= 按出口 IP 记账免费额度的域名后缀。这些域名走直连会撞上已经耗尽的
# 出口额度（实测 2026-12-13 校园网：直连 429、经隧道 200），所以它们在"没有健康证据"时
# 必须优先隧道，而不是像其它主机那样优先直连（普通直连最多慢，额度主机直连必失败）。
QUOTA_DOMAINS     = tuple(d.strip().lower().lstrip('.') for d in
                          (os.environ.get('CFST_QUOTA_HOSTS') or 'opencode.ai').split(',')
                          if d.strip())


def is_quota_host(host):
    """opencode.ai 及其任意子域名 = 走免费网关、按出口 IP 计额度的目标。"""
    h = (host or '').strip().lower().rstrip('.')
    return any(h == d or h.endswith('.' + d) for d in QUOTA_DOMAINS)
# 回收开关与轮询间隔（CFST_SHIM_RECYCLE=0 可整体关掉）
RECYCLE_ENABLED   = (os.environ.get('CFST_SHIM_RECYCLE') or '1') != '0'
RECYCLE_POLL      = _env_float('CFST_SHIM_RECYCLE_POLL', 5.0)
# ---- 健康快照判坏时回收僵死的额度主机隧道连接（2026-12-20；同日收紧）----
# 为什么需要：tunnel_health 明确测出当前桶全失败（ok=0/30）时，已经建立的
# opencode 流式连接仍钉在那个桶的旧 mux 会话上，不会自己迁移，只能等
# PIPE_IDLE_TIMEOUT=300s 才被回收（12-19 两次 304~307s 的 ECONNRESET 就是它）。
# 为什么不能直接按门控的 0.8 阈值切：21~23/30（70~77%）只是部分抖动，12-20
# 11:51~11:54 它把仍在 120 tok/s 流式输出的长回答连着切了 4 次（bugs.md #20）。
# 所以回收只看"全失败/极低成功率 + 连续 N 份坏快照"，且只切静默 >= IDLE 秒的
# 连接——仍在吐字节的流永远不动；也不改变 300s 空闲语义（Bug #13）。
HEALTH_REAP_ENABLED   = (os.environ.get('CFST_SHIM_HEALTH_REAP') or '1') != '0'
HEALTH_REAP_POLL      = _env_float('CFST_SHIM_HEALTH_REAP_POLL', 5.0)
# 回收阈值：成功率 <= 该值才算坏快照（默认 0.0 = 仅 ok=0 全失败；门控仍用 0.8）
HEALTH_REAP_MAX_RATE  = min(max(_env_float('CFST_SHIM_HEALTH_REAP_MAX_RATE', 0.0), 0.0), 1.0)
HEALTH_REAP_STREAK    = max(1, _env_int('CFST_SHIM_HEALTH_REAP_STREAK', 2))
HEALTH_REAP_IDLE      = max(0.0, _env_float('CFST_SHIM_HEALTH_REAP_IDLE', 60.0))
HEALTH_REAP_GAP       = max(0.0, _env_float('CFST_SHIM_HEALTH_REAP_GAP', 120.0))


def af_name(family):
    """Human-readable name of an address family (for logs)."""
    return {socket.AF_INET: 'ipv4', socket.AF_INET6: 'ipv6'}.get(family, 'auto')


def note_egress_family(family):
    """Remember which family the last successful direct connection used."""
    global _egress_last
    _egress_last = family


def flip_egress_family():
    """
    Point the next connection at the other family (auto mode only).

    Why: the free quota may be counted per egress IP, and this machine has two
    genuinely different exits — a shared carrier-NAT IPv4 (223.104.x.x, one
    pool for many subscribers) and a device-unique IPv6. When a quota error
    shows up we cannot tell which one is spent, so the cheapest recovery is to
    use the other one on the next connection instead of guessing.

    A pinned family (CFST_EGRESS_FAMILY=ipv4|ipv6) is never flipped — that is
    the user saying "keep it there".
    Returns:
        (old, new) families, or (f, f) when pinned.
    """
    global _egress_af
    if _PINNED_AF is not None:
        return _egress_af, _egress_af
    base = _egress_af if _egress_af is not None else (
        _egress_last if _egress_last is not None else socket.AF_INET6)
    new = socket.AF_INET if base == socket.AF_INET6 else socket.AF_INET6
    old = _egress_af
    _egress_af = new
    # The resolver cache stores address lists; preference lives in connect_direct,
    # but a stale list would still be fine — clearing it keeps the timeline honest.
    try:
        _dns_cache.clear()
    except NameError:
        pass
    return old, new


# ── Non-blocking logger (queue + writer thread) ───────────────────────
# The event loop must never do file I/O on the hot path. Measured 2026-12-05
# 17:03: a burst of 13 CONNECTs in 3 s, then the log went silent for 3 minutes
# while the port stayed in LISTEN — the shape of a synchronous call inside the
# loop. Lines are now handed to a writer thread; if the queue is full the line
# is dropped rather than stalling every connection.
_log_queue = queue.Queue(maxsize=4096)
_log_thread = None
_sync_write_lock = threading.Lock()


def _rotate_log():
    """Rotate the log once it passes 2 MB (writer thread only)."""
    try:
        if os.path.exists(LOG_FILE) and os.path.getsize(LOG_FILE) > 2 * 1024 * 1024:
            os.replace(LOG_FILE, LOG_FILE + '.1')
    except Exception:
        pass


def _write_line_sync(line):
    """Append one already-formatted line directly to the log (fallback path)."""
    with _sync_write_lock:
        _rotate_log()
        try:
            with open(LOG_FILE, 'a', encoding='utf-8') as f:
                f.write(line)
        except Exception:
            pass


def _log_writer_loop():
    """Drain the queue into the log file until the None sentinel arrives."""
    while True:
        line = _log_queue.get()
        if line is None:
            return
        _write_line_sync(line)


def write_log(msg, sync=False):
    """
    Log one line without blocking the caller.

    Args:
        msg: text without timestamp/newline.
        sync: True writes on the calling thread. Reserved for startup, shutdown
            and the lag watchdog, where the line must reach disk even if the
            event loop is already wedged.
    Side effects: appends to data/shim_proxy.log (rotated at 2 MB).
    """
    line = f'{time.strftime("%Y-%m-%d %H:%M:%S")} {msg}\n'
    if sync:
        _write_line_sync(line)
        return
    try:
        _log_queue.put_nowait(line)
    except queue.Full:
        pass


def _start_log_writer():
    """Start the background writer thread (idempotent)."""
    global _log_thread
    if _log_thread is not None:
        return
    _log_thread = threading.Thread(target=_log_writer_loop, name='log-writer', daemon=True)
    _log_thread.start()


def _flush_log(timeout=2.0):
    """Best-effort: wait until queued lines reach the disk (shutdown path)."""
    deadline = time.time() + timeout
    while not _log_queue.empty() and time.time() < deadline:
        time.sleep(0.02)


# ── Event-loop lag watchdog ───────────────────────────────────────────
# A single synchronous call in the loop (disk, console, resolver) is enough to
# stop the whole proxy: the socket stays in LISTEN, the accept backlog fills,
# clients get ECONNREFUSED and the log goes silent. That is exactly what
# happened 2026-12-05 17:03:12 -> 17:06:16 and nothing in the logs said where.
_loop_beat = 0


async def _heartbeat():
    """Advance the progress counter once per second from inside the loop."""
    global _loop_beat
    while True:
        _loop_beat += 1
        await asyncio.sleep(1.0)


def _dump_all_stacks():
    """Write the current stack of every thread to the log (synchronous)."""
    frames = sys._current_frames()
    chunks = ['[LAG] event loop stalled, dumping all thread stacks']
    for thread in threading.enumerate():
        frame = frames.get(thread.ident)
        stack = ''.join(traceback.format_stack(frame)) if frame else '    <no frame>\n'
        chunks.append(f'--- thread {thread.name} (ident={thread.ident}) ---\n{stack}')
    write_log('\n'.join(chunks), sync=True)


def _start_lag_watchdog():
    """
    Start the watchdog thread that turns a wedged loop into a restartable exit.

    Every 2 s it compares the loop's progress counter. LAG_TIMEOUT seconds
    without progress means the loop is stuck: dump all stacks (so the next
    occurrence names the blocking line) and os._exit(3). Watch-OpencodeProxy
    then restarts the process — far better than a listener that accepts nothing.
    Must only be called once the heartbeat task is running, otherwise startup
    would look like a stall.
    """
    def watch():
        last_value = _loop_beat
        last_change = time.time()
        while True:
            time.sleep(2.0)
            current = _loop_beat
            now = time.time()
            if current != last_value:
                last_value = current
                last_change = now
                continue
            if now - last_change < LAG_TIMEOUT:
                continue
            _dump_all_stacks()
            write_log(f'[LAG] 事件循环 {int(LAG_TIMEOUT)}s 无进展，退出(3) 让看护重启', sync=True)
            os._exit(3)

    threading.Thread(target=watch, name='lag-watchdog', daemon=True).start()


_start_log_writer()


# ── Mode file reader (cached ~1s TTL) ─────────────────────────────────
_last_mode = 'direct'
_last_mtime = 0.0


def read_mode() -> str:
    """
    Read data/proxy_mode ('direct' | 'proxy' | 'quota'), cached on mtime.

    The stat is kept per call so a network switch takes effect on the very next
    connection; only the file read is skipped when the mtime is unchanged.
    """
    global _last_mode, _last_mtime
    try:
        mtime = os.stat(MODE_FILE).st_mtime
        if mtime == _last_mtime:
            return _last_mode
        with open(MODE_FILE, 'r', encoding='utf-8-sig') as f:
            mode = f.read().strip()
        if mode in ('direct', 'proxy', 'quota'):
            _last_mode = mode
            _last_mtime = mtime
            return mode
    except FileNotFoundError:
        pass
    except Exception:
        pass
    return 'direct'


# ── Quota bucket reader (cached on mtime) ─────────────────────────────
_last_quota = DEFAULT_BUCKET
_last_quota_mtime = 0.0


def read_quota() -> str:
    """
    Read data/quota_active and return a valid bucket name.

    The file holds one of 'us' | 'hk-a' | 'hk-b' | 'aliyun' (anything else, or a
    missing file, means 'us' — the existing working path). Cached on mtime so a
    burst of connections costs one stat; a bucket switch is picked up within
    milliseconds.
    """
    global _last_quota, _last_quota_mtime
    try:
        mtime = os.stat(QUOTA_FILE).st_mtime
        if mtime == _last_quota_mtime:
            return _last_quota
        with open(QUOTA_FILE, 'r', encoding='utf-8-sig') as f:
            raw = f.read().strip().lower()
        bucket = raw if raw in BUCKET_PORTS else DEFAULT_BUCKET
        if bucket != _last_quota:
            write_log(f'[QUOTA] 额度桶 {_last_quota} -> {bucket} '
                      f'(tunnel 127.0.0.1:{BUCKET_PORTS[bucket]})')
        _last_quota = bucket
        _last_quota_mtime = mtime
        return bucket
    except FileNotFoundError:
        pass
    except Exception:
        pass
    return _last_quota


def tunnel_port_for(bucket: str) -> int:
    """Map a bucket name to its local mixed-proxy port (unknown -> default)."""
    return BUCKET_PORTS.get(bucket, BUCKET_PORTS[DEFAULT_BUCKET])


# ── 出口台账（Watch-Quota 写，shim 只读；mtime 缓存）───────────────────────
_last_ledger = {}
_last_ledger_mtime = 0.0


def read_ledger() -> dict:
    """
    解析 data/egress_ledger，返回 {member: {'kind': str, 'until': float}}，只保留未过期项。

    行格式 'E|member|kind|until|step|marked|reason'；未知类型与坏行一律跳过。
    这条路径在每条连接上都会被调用，所以：按 mtime 缓存、任何异常都退化成"没有台账"，
    绝不让台账读取本身把连接带崩（历史 Bug #12 就是热路径同步 IO 卡死事件循环）。
    """
    global _last_ledger, _last_ledger_mtime
    try:
        mtime = os.stat(LEDGER_FILE).st_mtime
    except (FileNotFoundError, OSError):
        return {}
    except Exception:
        return {}
    if mtime == _last_ledger_mtime:
        return _last_ledger
    entries = {}
    try:
        with open(LEDGER_FILE, 'r', encoding='utf-8-sig') as f:
            for line in f:
                t = line.strip()
                if not t or not t.startswith('E|'):
                    continue
                parts = t.split('|')
                if len(parts) < 6:
                    continue
                member = parts[1].strip().lower()
                kind = parts[2].strip().lower()
                try:
                    until = float(parts[3])
                except (TypeError, ValueError):
                    continue
                if member and kind in ('quota', 'route'):
                    entries[member] = {'kind': kind, 'until': until}
    except Exception:
        return _last_ledger
    _last_ledger = entries
    _last_ledger_mtime = mtime
    return entries


def ledger_blocks(member: str, kind: str = '') -> bool:
    """该出口成员是否仍被台账判定不可用（未过期）。kind 非空时只匹配该类失效。"""
    e = read_ledger().get(member)
    if not e:
        return False
    if e['until'] <= time.time():
        return False
    return (not kind) or (e['kind'] == kind)


# ── 直连出口成员（v4 恒定；v6 由池快照 + 实测缓存决定）─────────────────────
_last_pool_gen = ''
_v6_state = {'present': None, 'checked_at': 0.0}
_V6_TTL = 300.0
_tunnel_fail_last = {}


def direct_members() -> list:
    """
    返回当前**可能存在**的直连出口成员名列表，如 ['direct-v4'] 或 ['direct-v4','direct-v6']。

    为什么不能硬编两条腿：额度按出口 IP 计，本机若没有全局 IPv6 地址/默认路由，v6 那条
    根本不存在——把它当候选只会让决策依据变脏。实测（2026-12-17 校园网）：无全局 v6 地址、
    无 ::/0 路由，直连只有共享 CGNAT 的 v4 一条。
    数据来源：Gen-Sub 每轮写进 data/egress_pool.json 的 direct.v6_present（缓存 _V6_TTL 秒）。
    读不到池就按"只有 v4"处理——保守，不会因为一个不存在的成员放开或收紧兜底。
    """
    global _last_pool_gen
    now = time.time()
    if _v6_state['present'] is None or (now - _v6_state['checked_at']) > _V6_TTL:
        present = False
        try:
            with open(POOL_FILE, 'r', encoding='utf-8-sig') as f:
                pool = json.load(f)
            d = pool.get('direct') or {}
            present = bool(d.get('v6_present'))
            gen = pool.get('generation')
            if gen is not None:
                gen = str(gen)
                if _last_pool_gen and gen != _last_pool_gen:
                    write_log(f'[POOL] 出口池 generation 变化 {_last_pool_gen} -> {gen}')
                _last_pool_gen = gen
        except FileNotFoundError:
            present = False
        except Exception:
            present = False
        _v6_state['present'] = present
        _v6_state['checked_at'] = now
    names = ['direct-v4']
    if _v6_state['present']:
        names.append('direct-v6')
    return names


def direct_family_of(sockname) -> str:
    """按实际绑定到的源地址判断这次直连用的是哪条腿（'direct-v4' / 'direct-v6'）。"""
    try:
        addr = sockname[0] if isinstance(sockname, (tuple, list)) and sockname else ''
    except Exception:
        addr = ''
    return 'direct-v6' if (addr and ':' in str(addr)) else 'direct-v4'


def direct_fallback_allowed():
    """
    额度主机在隧道失败后是否还允许兜底直连。返回 (允许?, 原因字符串)。

    这是 2026-12-17 的核心修正：以前只要隧道首字节超时就无条件改道直连，而校园网直连出口
    往往正是额度已耗尽的那条（实测 -4 直连 opencode.ai 能拿到 200/2.05s，说明链路是通的，
    429 是真·额度应答）——于是"隧道坏了"被显示成"额度没了"，Watch-Quota 还会据此拉黑好桶。
    """
    if QUOTA_DIRECT_FALLBACK == '0':
        return False, 'CFST_QUOTA_DIRECT_FALLBACK=0'
    if QUOTA_DIRECT_FALLBACK == '1':
        return True, '总是兜底(逃生口)'
    names = direct_members()
    # 台账里任何未过期记录（quota 或 route）都说明这条直连腿当前不可用：
    # route 记录来自直连不可达/复探没走成隧道，继续兜底只会把链路故障伪装成额度错误。
    blocked = [m for m in names if ledger_blocks(m)]
    if blocked and len(blocked) == len(names):
        return False, f'直连出口都在台账里({",".join(blocked)})'
    if blocked:
        return True, f'仍有可用直连腿({",".join(m for m in names if m not in blocked)})'
    return True, f'直连腿未被台账判定耗尽({",".join(names)})'


def note_tunnel_fail(bucket: str, host: str, kind: str):
    """
    把"这条隧道没干活"写进 data/tunnel_fail，供 Watch-Quota 区分 route 与 quota。

    按桶节流 TUNNEL_FAIL_LOG_GAP 秒一条；写文件走后台日志线程之外的最小同步写
    （一个 ~40 字节的小文件，且只在失败路径上触发，不在健康热路径上）。
    """
    now = time.time()
    key = bucket or '?'
    last = _tunnel_fail_last.get(key, 0.0)
    if now - last < TUNNEL_FAIL_LOG_GAP:
        return
    _tunnel_fail_last[key] = now
    try:
        line = '%d %s %s %s\n' % (int(now), key, (host or '?').split(':')[0], kind)
        with open(TUNNEL_FAIL_FILE, 'a', encoding='utf-8') as f:
            f.write(line)
        if os.path.getsize(TUNNEL_FAIL_FILE) > 256 * 1024:
            os.replace(TUNNEL_FAIL_FILE, TUNNEL_FAIL_FILE + '.1')
    except Exception as exc:
        write_log(f'[WARN] 写 tunnel_fail 失败：{type(exc).__name__}')


_tunnel_fail_last = {}


# ── Tunnel health snapshot (written by Keep-Mux-Alive.ps1 every round) ─
_health_mtime = 0.0
_health_data = None


def read_tunnel_health():
    """
    Parse data/tunnel_health: '<epoch> <ok> <total> <alive> <state> [bucket]'.

    Returns a dict with an extra 'age' (seconds since the snapshot epoch), or
    None when the file is missing or unreadable. Cached on mtime: the heartbeat
    rewrites the file every round, so a stat per connection is cheap and a burst
    of connections reuses one parse. The optional 6th field names the quota
    bucket the measurement belongs to (older heartbeats omit it).
    """
    global _health_mtime, _health_data
    try:
        mtime = os.stat(HEALTH_FILE).st_mtime
    except OSError:
        return None
    if mtime != _health_mtime:
        _health_mtime = mtime
        try:
            with open(HEALTH_FILE, 'r', encoding='utf-8-sig') as f:
                parts = f.read().split()
            _health_data = {
                'epoch': int(parts[0]),
                'ok': int(parts[1]),
                'total': int(parts[2]),
                'alive': int(parts[3]),
                'state': parts[4] if len(parts) > 4 else 'running',
                'bucket': parts[5].lower() if len(parts) > 5 else '',
            }
        except Exception:
            _health_data = None
    if not _health_data:
        return None
    data = dict(_health_data)
    data['age'] = time.time() - data['epoch']
    data['mtime'] = mtime
    # Freshness of the FILE, not just of the epoch it claims: a heartbeat that
    # froze mid-write (or a snapshot copied from yesterday) must not look fresh.
    data['file_age'] = max(0.0, time.time() - mtime)
    return data


def _valid_health_snapshot(bucket: str):
    """
    读取并校验 data/tunnel_health 是否是一份属于 bucket 的新鲜快照。

    Returns (health, None) 表示可用于评分；否则 (None, reason)。
    无快照 / 桶不符 / 心跳暂停 / 过期 / 无样本都归入 unknown，不能当坏桶。
    """
    health = read_tunnel_health()
    if not health:
        return None, '无快照'
    snap_bucket = health.get('bucket') or ''
    if snap_bucket != bucket:
        return None, f"快照桶={snap_bucket or 'unknown'} 与活动桶不符"
    if health['state'] != 'running':
        return None, f"心跳状态={health['state']}"
    if health['age'] > HEALTH_MAX_AGE_MIN or health['file_age'] > HEALTH_MAX_AGE_MIN:
        return None, f"快照过期 {int(max(health['age'], health['file_age']))}s"
    if health['total'] <= 0:
        return None, '无样本'
    return health, None


# 门控迟滞状态（单线程事件循环，普通 dict 即可，与 _bucket_fails 同一取向）
_gate_state = {}      # bucket -> 'good' | 'bad'：上一次的判定，中间带沿用它
_gate_bad_run = {}    # bucket -> [快照身份键, 连续坏快照份数]


def _gate_note_bad(bucket: str, key) -> int:
    """
    累计"明确坏"的快照份数。同一份快照被多条连接重复读到只算一次。

    身份键用 (epoch, ok, total, mtime) 而不是只用 epoch：心跳每轮都重写文件，
    两轮内容相同但 mtime 不同 —— 那是**两次独立测量**，必须各算一份，否则
    "连续 2 份坏快照"会被同秒写入的 epoch 撞掉，门控永远不降级。
    与 health_reaper 的 _health_snapshot_key 同一取向（docs/bugs.md #20）。
    """
    prev = _gate_bad_run.get(bucket)
    if prev and prev[0] == key:
        return prev[1]
    n = (prev[1] if prev else 0) + 1
    _gate_bad_run[bucket] = [key, n]
    return n


def snapshot_health_verdict(bucket: str):
    """
    只看 data/tunnel_health 快照判断该桶好坏（不看 _probe_ok_until 探测信任）。

    这是**新建连接的门控**判据，2026-12-24 起带迟滞（见 HEALTH_BAD_RATE 注释）：
      好  : rate >= HEALTH_MIN_RATE(0.8) → 立即恢复并清零坏计数
      坏  : rate <= HEALTH_BAD_RATE(0.6) 且连续 HEALTH_BAD_STREAK 份不同快照
      中间带：维持上一次判定（不来回切，免得把额度错误喂给直连腿）
    Returns (level, reason)，level 取值与 tunnel_health_usable 一致：
      'good'    快照新鲜、桶匹配、心跳在跑且成功率达标
      'bad'     快照明确测出这个桶不干活（全失败或连续多份低于降级阈值）
      'unknown' 无快照 / 桶不符 / 心跳暂停 / 过期 / 无样本
    """
    health, why = _valid_health_snapshot(bucket)
    if why:
        return 'unknown', why
    rate = health['ok'] / health['total']
    reason = f"ok={health['ok']}/{health['total']} ({rate:.0%})"
    prev = _gate_state.get(bucket, 'good')
    if rate >= HEALTH_MIN_RATE:
        _gate_bad_run.pop(bucket, None)
        _gate_state[bucket] = 'good'
        return 'good', reason
    if rate > HEALTH_BAD_RATE:
        return prev, f"{reason} 迟滞带内，维持 {prev}"
    streak = _gate_note_bad(bucket, (health['epoch'], health['ok'], health['total'], health['mtime']))
    if prev == 'bad' or streak >= HEALTH_BAD_STREAK:
        _gate_state[bucket] = 'bad'
        return 'bad', f"{reason} 连续 {streak} 份坏快照"
    return prev, f"{reason} 坏快照 {streak}/{HEALTH_BAD_STREAK}，暂不降级"


def snapshot_reap_verdict(bucket: str):
    """
    单独给 health_reaper 用的快照判据：只有全失败/极低成功率才算坏。

    为什么不复用 snapshot_health_verdict 的 0.8 阈值：那是新连接门控阈值，
    21/30~23/30 仍有七成节点工作，当作"桶坏了"去切已有连接会误杀正在流式
    输出的长回答（docs/bugs.md #20）。未知/过期/暂停/桶不符仍不切。
    Returns (level, reason)，level 为 'bad' / 'good' / 'unknown'。
    """
    health, why = _valid_health_snapshot(bucket)
    if why:
        return 'unknown', why
    rate = health['ok'] / health['total']
    reason = f"ok={health['ok']}/{health['total']} ({rate:.0%})"
    if rate <= HEALTH_REAP_MAX_RATE:
        return 'bad', reason
    return 'good', reason


def tunnel_health_usable(bucket: str):
    """
    Decide what the evidence says about *this bucket's* tunnel.

    Returns (level, reason) with level in:
      'good'    有证据说隧道在干活（心跳成功率达标，或近期真实探测成功）
      'bad'     有证据说不干活（测过、成功率低于阈值或全失败）→ 走直连
      'unknown' **没测过**（无快照 / 桶不符 / 心跳暂停 / 过期 / 无样本）

    'unknown' 不等于 'bad'，这是 2026-12-13 的修正。2026-12-11 把两者合并成
    fail-closed（"没测过就别为它付首字节超时"），当时假定"直连是已知能用的路"；
    但校园网下这个假定不成立：直连出口的免费额度已经耗尽，推直连等于推 429。
    实测三次"切桶无效"（hk-a / hk-b）全是闸门把连接送去了直连，
    而同一秒的 [GATE] probe 对同一个桶返回 TLS ok。
    由调用方按主机类型决定 unknown 走哪边（额度主机优先隧道）。
    """
    now = time.monotonic()
    trusted_until = _probe_ok_until.get(bucket, 0.0)
    if trusted_until > now:
        return 'good', f"探测实测可用（剩余 {int(trusted_until - now)}s）"
    return snapshot_health_verdict(bucket)


# ── Per-bucket breaker + background probe ─────────────────────────────
# Single-threaded event loop: plain dicts are fine, no locks.
_bucket_fails = {}            # bucket -> consecutive first-byte timeouts
_bucket_open_until = {}       # bucket -> monotonic deadline of the cool-down
_bucket_halfopen = set()      # buckets whose single half-open trial is in flight
_bucket_gate_log = {}         # bucket -> last monotonic time we logged "[BREAK] 熔断中"
_bucket_probe_last = {}       # bucket -> last monotonic time we started a probe
# bucket -> monotonic time of the last "熔断期中放行 1 条额度主机隧道试验"。
# 与 _bucket_probe_last 分开：那个是后台 TLS 探测，这个是真实业务请求。
_break_quota_trial_last = {}
# bucket -> monotonic deadline until which a successful real probe counts as
# evidence. Without it, a paused heartbeat (switching networks / switching nodes
# / right after a bucket rotation) means "no evidence", and the only fallback the
# old gate knew was direct — which for the quota hosts is the exhausted egress.
_probe_ok_until = {}


def _log_gate(bucket: str, action: str, reason: str):
    """Throttled '[GATE]' line so a stuck snapshot can't flood the log."""
    now = time.monotonic()
    key = 'gate:' + bucket
    if now - _bucket_gate_log.get(key, 0.0) < BUCKET_BREAK_LOG_GAP:
        return
    _bucket_gate_log[key] = now
    snap = (read_tunnel_health() or {}).get('bucket') or 'unknown'
    write_log(f'[GATE] {action} bucket={snap} active={bucket} ({reason})')


def bucket_gate(bucket: str) -> str:
    """
    Classify the breaker state for a bucket.

    Returns 'ok' (use the tunnel), 'open' (cooling down, go direct) or
    'halfopen' (first caller after the cool-down may try the tunnel once).
    """
    until = _bucket_open_until.get(bucket, 0.0)
    if until <= 0.0:
        return 'ok'
    now = time.monotonic()
    if now < until:
        return 'open'
    if bucket in _bucket_halfopen:
        return 'open'                      # a trial is already in flight
    _bucket_halfopen.add(bucket)
    write_log(f'[HALFOPEN] bucket={bucket} 冷却结束，放行 1 条连接试隧道')
    return 'halfopen'


def note_bucket_result(bucket: str, ok: bool, count_failure: bool = True):
    """
    Record the outcome of a real tunnelled first byte.

    A success clears the bucket completely. A failure either re-breaks a
    half-open trial immediately or increments the consecutive counter.

    Args:
        bucket: quota bucket name (us / hk-a / hk-b).
        ok: whether the tunnel answered.
        count_failure: False for the break-period "trial" of a quota host — a
            dead bucket must not keep extending its own cool-down every 30 s,
            and the trial exists to notice recovery, not to score the bucket.
    Only call this from the first-byte gate: connect-level failures have their
    own fallback and must not count (they are usually the peer, not the tunnel).
    """
    if ok:
        _bucket_fails.pop(bucket, None)
        if _bucket_open_until.pop(bucket, 0.0) or bucket in _bucket_halfopen:
            write_log(f'[BREAK] bucket={bucket} 半开探测成功，恢复正常')
        _bucket_halfopen.discard(bucket)
        return
    if bucket in _bucket_halfopen:
        _bucket_halfopen.discard(bucket)
        _bucket_open_until[bucket] = time.monotonic() + BUCKET_BREAK_SECONDS
        write_log(f'[BREAK] bucket={bucket} 半开探测失败 cool-down {BUCKET_BREAK_SECONDS}s')
        return
    if not count_failure:
        # 熔断期的额度主机试验失败：只记一行（节流），不动冷却时间。
        now = time.monotonic()
        key = 'trialfail:' + bucket
        if now - _bucket_gate_log.get(key, 0.0) >= BUCKET_BREAK_LOG_GAP:
            _bucket_gate_log[key] = now
            write_log(f'[BREAK-TRIAL] bucket={bucket} 隧道试验仍无响应（冷却不变）')
        return
    fails = _bucket_fails.get(bucket, 0) + 1
    _bucket_fails[bucket] = fails
    if fails >= BUCKET_FAIL_THRESHOLD:
        _bucket_fails[bucket] = 0
        _bucket_open_until[bucket] = time.monotonic() + BUCKET_BREAK_SECONDS
        write_log(f'[BREAK] bucket={bucket} 连续 {fails} 次首字节超时 cool-down {BUCKET_BREAK_SECONDS}s')


def abort_bucket_trial(bucket: str):
    """Half-open trial could not even establish the downstream socket."""
    if bucket in _bucket_halfopen:
        _bucket_halfopen.discard(bucket)
        _bucket_open_until[bucket] = time.monotonic() + BUCKET_BREAK_SECONDS
        write_log(f'[BREAK] bucket={bucket} 半开探测无法建立连接 cool-down {BUCKET_BREAK_SECONDS}s')


def _probe_bucket_sync(port: int, host: str = 'cp.cloudflare.com'):
    """
    Blocking probe: CONNECT through the bucket's mixed proxy, then a real TLS
    handshake. Runs in the default executor so the event loop never blocks.
    Returns (ok, detail).
    """
    timeout = max(3.0, FIRSTBYTE_TIMEOUT + 3.0)
    sock = None
    try:
        sock = socket.create_connection(('127.0.0.1', port), timeout=timeout)
        sock.settimeout(timeout)
        sock.sendall(
            f'CONNECT {host}:443 HTTP/1.1\r\nHost: {host}:443\r\n\r\n'.encode()
        )
        buf = b''
        while b'\r\n\r\n' not in buf:
            chunk = sock.recv(4096)
            if not chunk:
                return False, 'tunnel closed during CONNECT'
            buf += chunk
            if len(buf) > 8192:
                return False, 'CONNECT header too large'
        status = buf.split(b'\r\n', 1)[0].decode('latin-1', errors='replace')
        if '200' not in status and '101' not in status:
            return False, f'CONNECT rejected: {status[:60]}'
        ctx = ssl.create_default_context()
        tls = ctx.wrap_socket(sock, server_hostname=host)
        tls.close()
        return True, 'TLS ok'
    except Exception as exc:
        return False, type(exc).__name__
    finally:
        if sock:
            try:
                sock.close()
            except OSError:
                pass


async def probe_bucket(bucket: str):
    """Background probe for one bucket; never raises into the caller."""
    port = tunnel_port_for(bucket)
    loop = asyncio.get_running_loop()
    started = time.monotonic()
    try:
        ok, detail = await loop.run_in_executor(None, _probe_bucket_sync, port)
    except Exception as exc:               # executor explosion: treat as failure
        ok, detail = False, type(exc).__name__
    write_log(
        f'[GATE] probe bucket={bucket} port={port} '
        f'{"ok" if ok else "fail"} {detail} {int((time.monotonic() - started) * 1000)}ms'
    )
    if ok:
        note_bucket_result(bucket, True)
        # 这条证据比快照可靠：它是我们刚刚真的拨出去、真的完成 TLS 握手拿到的。
        _probe_ok_until[bucket] = time.monotonic() + PROBE_TRUST_TTL
    else:
        _probe_ok_until.pop(bucket, None)


def schedule_bucket_probe(bucket: str):
    """Throttled fire-and-forget probe, so an unknown snapshot becomes evidence."""
    now = time.monotonic()
    if now - _bucket_probe_last.get(bucket, 0.0) < BUCKET_PROBE_GAP:
        return
    _bucket_probe_last[bucket] = now
    asyncio.ensure_future(probe_bucket(bucket))


# ── Downstream connectors ─────────────────────────────────────────────
# Address-level memory: (host, ip) -> (consecutive_failures, cooldown_until).
# Only the event loop touches it, so no lock is needed.
_addr_health = {}


def _order_addrs(host, addrs):
    """
    Put addresses that recently failed at the end, keeping DNS order otherwise.

    Args:
        host: destination hostname (used as the memory key).
        addrs: list of (ip, family) tuples in resolver order.
    Returns:
        A new list with cooling addresses moved last.
    """
    now = time.time()

    def rank(item):
        fails, until = _addr_health.get((host, item[0]), (0, 0.0))
        return (1 if until > now else 0, fails)

    return sorted(addrs, key=rank)


def _note_addr_fail(host, ip):
    """Record a failed attempt; start a cooldown once failures pile up."""
    fails, _ = _addr_health.get((host, ip), (0, 0.0))
    fails += 1
    until = time.time() + ADDR_COOLDOWN if fails >= ADDR_FAIL_THRESHOLD else 0.0
    _addr_health[(host, ip)] = (fails, until)
    if len(_addr_health) > 512:                 # keep the map bounded
        now = time.time()
        for key in [k for k, v in _addr_health.items() if v[1] and v[1] <= now]:
            _addr_health.pop(key, None)


def _note_addr_ok(host, ip):
    """Forget previous failures for this address."""
    _addr_health.pop((host, ip), None)


# ── Resolver cache ────────────────────────────────────────────────────
# (host, port) -> (expires_at, [(ip, family), ...]). A page load opens dozens
# of connections to the same few hosts, and each getaddrinfo hop is a thread in
# the default executor plus a resolver round trip. 30 s is short enough that a
# DNS change (Cloudflare rotating an anycast address) is picked up quickly.
_dns_cache = {}


async def _resolve(host, port):
    """Resolve host to a de-duplicated list of (ip, family) tuples."""
    key = (host, port)
    now = time.time()
    cached = _dns_cache.get(key)
    if cached and cached[0] > now:
        return list(cached[1])

    loop = asyncio.get_running_loop()
    infos = await loop.getaddrinfo(host, port, type=socket.SOCK_STREAM)
    addrs, seen = [], set()
    for family, _, _, _, sockaddr in infos:
        ip = sockaddr[0]
        if (family, ip) in seen:
            continue
        seen.add((family, ip))
        addrs.append((ip, family))

    # 注意：这里不做地址族过滤。家族偏好放在 connect_direct 里做"分组竞速"——
    # 过滤掉另一族就等于"优先族全挂时整条链路不可用"，而本机确实会碰到
    # IPv6 整段不通的网络（校园网曾如此）。缓存的应是完整列表，偏好变化才不会
    # 被缓存钉住 30 秒。
    if addrs:
        if len(_dns_cache) > 256:            # keep the map bounded
            _dns_cache.clear()
        _dns_cache[key] = (now + DNS_CACHE_TTL, list(addrs))
    return addrs


async def _connect_one(ip, port, family):
    """Connect to exactly one address, giving up after ADDR_CONNECT_TIMEOUT."""
    return await asyncio.wait_for(
        asyncio.open_connection(ip, port, family=family),
        ADDR_CONNECT_TIMEOUT,
    )


async def _race_group(group, host, port):
    """
    Race one address group in parallel; first success wins.

    Args:
        group: list of (ip, family) tuples to dial concurrently.
        host: destination hostname (failure bookkeeping key).
        port: destination port.
    Returns:
        ((reader, writer), None) on success, (None, last_error) when every
        address in the group failed.
    """
    tasks = {}
    for ip, family in group:
        tasks[asyncio.ensure_future(_connect_one(ip, port, family))] = (ip, family)

    last_err = None
    try:
        while tasks:
            done, _ = await asyncio.wait(list(tasks), return_when=asyncio.FIRST_COMPLETED)
            for task in done:
                ip, family = tasks.pop(task)
                if task.cancelled():
                    continue
                exc = task.exception()
                if exc is None:
                    _note_addr_ok(host, ip)
                    note_egress_family(family)
                    return task.result(), None
                last_err = exc
                _note_addr_fail(host, ip)
    finally:
        for task in tasks:
            task.cancel()
        if tasks:
            await asyncio.gather(*tasks, return_exceptions=True)

    return None, last_err


async def connect_direct(host, port):
    """
    TCP connect to host, racing every resolved address in parallel.

    Why not asyncio.open_connection(host, port): it walks the addresses in DNS
    order and a blackholed one consumes the whole timeout, so the working
    address is never tried. Measured 2026-12-05 — opencode.ai resolved to
    104.18.11.66 (dead) first and 104.18.10.66 (alive) second, and every direct
    request failed with TimeoutError. Racing them makes a dead address cost
    ADDR_CONNECT_TIMEOUT instead of the caller's entire budget.

    Address-family preference is applied as two sequential rounds: the preferred
    family only, then everybody else. Doing it this way (instead of dropping the
    other family during resolution) keeps the exit deterministic while still
    having a fallback — a network with IPv6 blackholed degrades to IPv4 instead
    of failing outright.
    """
    addrs = await asyncio.wait_for(_resolve(host, port), ADDR_RESOLVE_TIMEOUT)
    if not addrs:
        raise ConnectionError(f'no address resolved for {host}')

    ordered = _order_addrs(host, addrs)
    if _egress_af is None:
        rounds = [ordered]
    else:
        preferred = [a for a in ordered if a[1] == _egress_af]
        others = [a for a in ordered if a[1] != _egress_af]
        rounds = [preferred, others]

    last_err = None
    for group in rounds:
        if not group:
            continue
        result, err = await _race_group(group, host, port)
        if result is not None:
            return result
        if err is not None:
            last_err = err

    raise last_err or ConnectionError(f'no usable address for {host}')


async def connect_via_proxy(host, port, tunnel_port=None):
    """
    Establish an HTTP CONNECT tunnel through a local mixed proxy.

    Args:
        host: destination hostname or IP.
        port: destination port.
        tunnel_port: local mixed-proxy port; None uses CFST_TUNNEL_PORT.
    """
    if tunnel_port is None:
        tunnel_port = TUNNEL_PORT
    reader, writer = await asyncio.open_connection('127.0.0.1', tunnel_port)
    req = (
        f'CONNECT {host}:{port} HTTP/1.1\r\n'
        f'Host: {host}:{port}\r\n'
        f'Connection: close\r\n\r\n'
    )
    writer.write(req.encode())
    try:
        # Python 3.12 dropped readuntil(sep=...); read line by line until CRLFCRLF.
        resp_buf = bytearray()
        while True:
            line = await asyncio.wait_for(reader.readline(), timeout=15)
            if not line:                      # tunnel closed before answering
                raise ConnectionError('tunnel closed during CONNECT handshake')
            resp_buf.extend(line)
            if b'\r\n\r\n' in resp_buf:
                break
        status_line = resp_buf.split(b'\r\n')[0].decode('utf-8', errors='replace')
        if '200' not in status_line and '101' not in status_line:
            writer.close()
            raise ConnectionError(f'CONNECT rejected: {status_line}')
        return reader, writer
    except (asyncio.TimeoutError, ConnectionError, OSError):
        await _close_writers(writer)
        raise


async def _connect_downstream(host, port, prefer_tunnel):
    """
    Open the downstream socket, falling back to the other path on failure.

    Fallback is symmetric on purpose:
      * proxy → direct: v2rayN stopped, or the tunnel rejects CONNECT.
      * direct → proxy: this network cannot reach the target directly (the
        hotspot case — Cloudflare edge addresses that the campus tunnel can
        still reach).

    The "proxy" path follows data/quota_active: us -> v2rayN (10808),
    hk-a/hk-b -> the local Hong Kong xray instance.

    Args:
        host: destination hostname or IP address.
        port: destination port.
        prefer_tunnel: True to try the local tunnel first, False for direct.
    Returns:
        (reader, writer, mode_used); mode_used is 'proxy', 'direct',
        'proxy->direct' or 'direct->proxy'.
    Raises:
        ConnectionError listing every path that failed.
    """
    order = ['proxy', 'direct'] if prefer_tunnel else ['direct', 'proxy']
    bucket = read_quota()
    tunnel_port = tunnel_port_for(bucket)
    errors = []
    for idx, path in enumerate(order):
        label = '隧道' if path == 'proxy' else '直连'
        try:
            if path == 'proxy':
                reader, writer = await asyncio.wait_for(
                    connect_via_proxy(host, port, tunnel_port),
                    min(DOWNSTREAM_TIMEOUT, TUNNEL_CONNECT_TIMEOUT)
                )
            else:
                reader, writer = await asyncio.wait_for(
                    connect_direct(host, port), DOWNSTREAM_TIMEOUT
                )
            mode_used = path if idx == 0 else f'{order[0]}->{path}'
            return reader, writer, mode_used
        except Exception as exc:
            errors.append(f'{path}: {type(exc).__name__}')
            if idx + 1 < len(order):
                nxt = '隧道' if order[idx + 1] == 'proxy' else '直连'
                write_log(
                    f'[FALLBACK] {host}:{port} {label}不可用'
                    f'({type(exc).__name__}: {str(exc)[:120]}) → {nxt}'
                )
    raise ConnectionError(' / '.join(errors))


# ── Async bidirectional pipe ──────────────────────────────────────────
async def pipe(reader_a, writer_a, reader_b, writer_b, meta=None):
    """
    Copy bytes bidirectionally until both directions end, or until the
    connection as a WHOLE has been idle for PIPE_IDLE_TIMEOUT seconds.

    Why not a per-direction timeout (the old behaviour): a streaming response
    sends nothing client→upstream for the entire generation while the upstream
    keeps producing tokens. Treating "this direction is quiet" as "the
    connection is dead" reset every long answer about 60 s after the request
    body, which the caller reported as "disconnects every ~1 minute".

    Args:
        reader_a / writer_a: client side (read from a, write to a).
        reader_b / writer_b: downstream (tunnel or direct) side.
        meta: optional _pair_meta entry; its last_activity (monotonic) is
            refreshed on every forwarded chunk so health reaper never cuts
            an actively streaming answer.
    Side effects: heartbeat of activity updates `last_activity`; both writers
        are closed when the pipe finishes.
    """
    now = time.monotonic()
    last_activity = [now]
    if meta is not None:
        meta['last_activity'] = now

    async def forward(src, dst):
        """Pump one direction; half-close the peer when this side reaches EOF."""
        try:
            while True:
                # No per-read timeout: idleness is judged for the pair below.
                chunk = await src.read(8192)
                if not chunk:
                    break                      # peer closed → normal EOF
                last_activity[0] = time.monotonic()
                if meta is not None:
                    meta['last_activity'] = last_activity[0]
                dst.write(chunk)
                await dst.drain()
        except (ConnectionResetError, BrokenPipeError, OSError):
            return                             # dead peer: end this direction
        # Normal EOF on one side: signal it to the other side but let the
        # opposite direction keep running (legitimate TCP half-close).
        try:
            if dst.can_write_eof():
                dst.write_eof()
        except (ConnectionResetError, BrokenPipeError, OSError):
            pass

    async def monitor():
        """
        Wait until both directions are done, reaping the pair when nothing has
        moved in either direction for PIPE_IDLE_TIMEOUT.

        Returns 'closed' when both directions finished, 'idle' when reaped.
        Polling every 15 s keeps the idle check cheap; FIRST_COMPLETED makes
        normal closure immediate instead of waiting for the next tick.
        """
        pending = {t1, t2}
        while pending:
            done, pending = await asyncio.wait(
                pending, timeout=15, return_when=asyncio.FIRST_COMPLETED
            )
            if not pending:
                return 'closed'
            idle = time.monotonic() - last_activity[0]
            if idle >= PIPE_IDLE_TIMEOUT:
                write_log(f'[IDLE] 连接双向空闲 {int(idle)}s，回收')
                return 'idle'
        return 'closed'

    t1 = asyncio.create_task(forward(reader_a, writer_b))
    t2 = asyncio.create_task(forward(reader_b, writer_a))

    try:
        await monitor()
    finally:
        for t in (t1, t2):
            if not t.done():
                t.cancel()
        await asyncio.gather(t1, t2, return_exceptions=True)
        await _close_writers(writer_a, writer_b)


def _close_all(*writers):
    """Close every writer, ignoring ones that are already gone."""
    for w in writers:
        try:
            w.close()
        except Exception:
            pass


async def _close_writers(*writers):
    """
    Close writers and wait for the transports to release their sockets.

    close() only schedules the close; without wait_closed() the transport (and
    its buffers) can linger until the loop gets around to it, which under a
    burst of failed/aborted connections is how the process memory crept up.
    """
    _close_all(*writers)
    for w in writers:
        try:
            await w.wait_closed()
        except Exception:
            pass


async def _tunnel_retry(host, port, bucket, first):
    """
    用同一个额度桶重开一条隧道连接，并把客户端首包原样重放上去。

    为什么需要：额度主机的免费额度按出口 IP 计，直连出口通常是"没有额度"的那条腿。
    把一条只是慢了一拍的隧道请求改道直连，等于用一个必然 429 的出口去重试。
    重开连接会拿到新的 mux 会话（us 是 30 节点 roundRobin），成功率远高于直连。

    Args:
        host / port: 目标。
        bucket: 额度桶，决定用哪个本地隧道口。
        first: 已缓存的客户端首包（TLS 场景就是 ClientHello，重放无副作用）。
    Returns:
        (reader, writer, reply) —— 重试连接有回包；
        None —— 建不起来，或 QUOTA_RETRY_TIMEOUT 内仍无回包（连接已关闭）。
    """
    try:
        r, w = await asyncio.wait_for(
            connect_via_proxy(host, port, tunnel_port_for(bucket)),
            min(DOWNSTREAM_TIMEOUT, TUNNEL_CONNECT_TIMEOUT),
        )
    except Exception:
        return None
    try:
        w.write(first)
        await w.drain()
        reply = await asyncio.wait_for(r.read(8192), QUOTA_RETRY_TIMEOUT)
    except (asyncio.TimeoutError, ConnectionResetError, BrokenPipeError, OSError):
        reply = b''
    if reply:
        return r, w, reply
    await _close_writers(w)
    return None


def _set_pair_direct(client_w):
    """首字节闸改走直连后更新元数据，健康回收不应再把它当成经桶隧道连接。"""
    meta = _pair_meta.get(client_w)
    if meta is not None:
        meta['via_tunnel'] = False


async def pipe_with_firstbyte_guard(client_r, client_w, up_r, up_w, host, port, bucket,
                                    break_trial=False):
    """
    Forward one client block through the tunnel, then require the upstream to
    answer within FIRSTBYTE_TIMEOUT; otherwise recover.

    Recovery depends on the host class (2026-12-14):
      * quota host (opencode.ai …): retry the SAME bucket on a fresh tunnel
        connection first. Its direct exit is the one that has no free quota, so
        the old "just go direct" turned a slow tunnel into a bogus 429. Only
        when every retry is silent do we fall back to direct, logged as
        [FIRSTBYTE-DIRECT] so the two cases stay countable.
      * any other host: unchanged — go direct immediately; that is faster and
        cannot be worse.

    This is also the only place that feeds the per-bucket breaker: a first byte
    proves that bucket's tunnel works right now, silence is the failure signal.

    Why this exists: a dead-but-listening tunnel accepts CONNECT (200) and then
    swallows everything. Plain pipe() would not reap the pair until
    PIPE_IDLE_TIMEOUT (5 min), far longer than the caller's own timeout, so the
    request is lost before we ever notice. Buffering the first block is safe
    because for TLS the client speaks first — the bytes can be replayed on a
    fresh socket.

    Args:
        client_r / client_w: client side.
        up_r / up_w: current downstream (tunnel) side; replaced in place on retry.
        host / port / bucket: target and quota bucket (logging + tunnel port).
        break_trial: True when this request is the break-period trial of a quota
            host, so a failure must not extend the cool-down.
    Side effects: swaps _active_pairs entry when the downstream is replaced —
        otherwise [RECYCLE] would close the dead socket and miss the live one.
    """
    try:
        first = await asyncio.wait_for(client_r.read(8192), PIPE_TIMEOUT)
    except (asyncio.TimeoutError, ConnectionResetError, OSError):
        first = b''
    if not first:
        _close_all(client_w, up_w)
        return

    reply = None
    try:
        up_w.write(first)
        await up_w.drain()
        reply = await asyncio.wait_for(up_r.read(8192), FIRSTBYTE_TIMEOUT)
    except (asyncio.TimeoutError, ConnectionResetError, BrokenPipeError, OSError):
        reply = None

    if not reply and is_quota_host(host):
        write_log(f'[FIRSTBYTE] {host}:{port} bucket={bucket} '
                  f'隧道 {FIRSTBYTE_TIMEOUT}s 无响应')
        # 原来那条已经没救，先关掉；重试成功后回收表指向新连接。
        _close_all(up_w)
        for attempt in range(1, QUOTA_TUNNEL_RETRIES + 1):
            got = await _tunnel_retry(host, port, bucket, first)
            if got:
                up_r, up_w, reply = got
                _active_pairs[client_w] = up_w
                write_log(f'[FIRSTBYTE-RETRY] {host}:{port} bucket={bucket} '
                          f'第 {attempt}/{QUOTA_TUNNEL_RETRIES} 次重试隧道成功')
                break
            write_log(f'[FIRSTBYTE-RETRY] {host}:{port} bucket={bucket} '
                      f'第 {attempt}/{QUOTA_TUNNEL_RETRIES} 次仍无响应')

    if not reply:
        # 隧道（含额度主机的同桶重试）都没给回应：记一次桶失败，并给 Watch-Quota 留 route 信号。
        note_bucket_result(bucket, False, count_failure=not break_trial)
        if is_quota_host(host):
            note_tunnel_fail(bucket, host, 'firstbyte')
            allow_direct, why_direct = direct_fallback_allowed()
            if not allow_direct:
                # 不把额度主机交给一条"已知没额度"的路。那样请求必然以 429 收场：症状被伪装成
                # 额度问题（用户看到"额度没了"，实际是隧道坏了），并且 Watch-Quota 会把这条 429
                # 记到隧道桶头上、把好桶拉黑（docs\bugs.md #16/#17 的完整成因链）。
                # 这里直接断开：客户端看到的是连接中断并自行重试，与真实病因一致。
                write_log(f'[NO-EGRESS] {host}:{port} bucket={bucket} '
                          f'隧道无响应且直连不可用（{why_direct}）→ 断开，不伪装成额度错误')
                _close_all(client_w, up_w)
                return
        try:
            direct_r, direct_w = await asyncio.wait_for(
                connect_direct(host, port), timeout=DOWNSTREAM_TIMEOUT
            )
        except Exception as exc:
            write_log(f'[ERR] {host}:{port} 首字节超时后直连失败({type(exc).__name__})')
            _close_all(client_w, up_w)
            return
        if is_quota_host(host):
            # 额度主机走直连 = 很可能 429，单独标记，便于按标签统计误降级。
            # 同时记下 peer/local：额度按出口 IP 计，只有本机源地址能说明这次
            # 落在哪条出口（CGNAT IPv4 / 设备 IPv6），否则 429 无法归因。
            info = ''
            member = 'direct-v4'
            try:
                pn = direct_w.get_extra_info('peername')
                if pn:
                    info += f' peer={pn[0]}'
                sn = direct_w.get_extra_info('sockname')
                if sn:
                    info += f' local={sn[0]}'
                    member = direct_family_of(sn)
            except Exception:
                pass
            write_log(f'[FIRSTBYTE-DIRECT] {host}:{port} bucket={bucket} member={member} '
                      f'隧道重试 {QUOTA_TUNNEL_RETRIES} 次仍无响应 → 直连兜底{info}')
        else:
            write_log(f'[FIRSTBYTE] {host}:{port} bucket={bucket} '
                      f'隧道 {FIRSTBYTE_TIMEOUT}s 无响应 → 直连重试')
        _close_all(up_w)
        _active_pairs[client_w] = direct_w
        _set_pair_direct(client_w)
        try:
            direct_w.write(first)
            await direct_w.drain()
        except (ConnectionResetError, BrokenPipeError, OSError):
            _close_all(client_w, direct_w)
            return
        await pipe(client_r, client_w, direct_r, direct_w, _pair_meta.get(client_w))
        return

    note_bucket_result(bucket, True)

    try:
        client_w.write(reply)
        await client_w.drain()
    except (ConnectionResetError, BrokenPipeError, OSError):
        _close_all(client_w, up_w)
        return

    await pipe(client_r, client_w, up_r, up_w, _pair_meta.get(client_w))


# ── Parse HTTP request URI into (host, port, path) ────────────────────
def parse_target(method, raw_uri):
    """
    Extract destination host, port, and path from a client request.
    
    For CONNECT method: uri = "host:port", path ignored.
    For GET/POST/etc:  uri may be origin-form (full URL) or absolute.
    """
    if method == 'CONNECT':
        parts = raw_uri.split(':')
        if len(parts) >= 2:
            try:
                return parts[0], int(parts[-1]), '/'
            except ValueError:
                return raw_uri, 443, '/'
        return raw_uri, 443, '/'
    
    parsed = urlparse(raw_uri)
    host = parsed.hostname or ''
    port = parsed.port or (443 if raw_uri.startswith('https://') else 80)
    path = parsed.path + ('?' + parsed.query if parsed.query else '')
    return host, port, path


# ── Send HTTP error response ──────────────────────────────────────────
def send_error(writer, code, message):
    """Send a simple HTTP error to the client."""
    body = f'{code} {message}\n'.encode('utf-8')
    header = (
        f'HTTP/1.1 {code} {message}\r\n'
        f'Content-Length: {len(body)}\r\n'
        f'Connection: close\r\n\r\n'
    ).encode('utf-8')
    try:
        writer.write(header + body)
    except Exception:
        pass


# ── Per-client handler ────────────────────────────────────────────────
# Created in main_loop; None only before the server starts.
_conn_sem = None

# 已建立的转发对 {客户端 writer: 上游 writer}。[RECYCLE] 成对关掉它们：
# 只关一侧的话另一个方向的 read() 会一直挂着，handler 退不出去。
# 用 dict 而不是 set：首字节闸降级/重试会换掉下游 socket，表里必须能跟着换，
# 否则 [RECYCLE] 关的是已经死掉的那条，真正在用的连接一个都没断。
_active_pairs = {}
# 每条活动连接的来源信息 {客户端 writer: host/bucket/created/via_tunnel}，
# 供健康降级回收只切"经该桶的额度主机（opencode）连接"，不误伤直连与普通主机。
_pair_meta = {}


async def handle_client(reader, writer):
    """
    Connection entry point: enforce the concurrency cap, then run the handler.

    Without a cap a burst (VSCode opens 13 sockets at once, then a browser)
    leaves dozens of handlers alive for up to PIPE_IDLE_TIMEOUT each, every one
    holding read/write buffers — the shape of the memory growth seen on
    2026-12-05. Over the cap the client gets an immediate 503 instead of a
    stall that looks like a hang.
    """
    if _conn_sem is None:
        await _handle_client(reader, writer)
        return
    if _conn_sem.locked():
        write_log(f'[BUSY] 并发连接已达上限 {MAX_CONNECTIONS}，拒绝新连接')
        send_error(writer, 503, 'Too many connections')
        await _close_writers(writer)
        return
    async with _conn_sem:
        await _handle_client(reader, writer)


async def _handle_client(reader, writer):
    """
    Handle one HTTP(S) client connection.
    
    Flow:
    1. Read client headers (until CRLFCRLF)
    2. Parse method, URI → (host, port, path)
    3. Choose connector (direct or proxy) based on mode file
    4. Connect downstream
    5. Send response to client
    6. Pipe data both ways until either side closes
    """
    registered = False
    try:
        # ---- Step 1: Read headers ----
        header_buf = bytearray()
        while True:
            try:
                line = await asyncio.wait_for(
                    reader.readline(), PIPE_TIMEOUT
                )
            except asyncio.TimeoutError:
                send_error(writer, 408, 'Request timeout')
                return
            
            header_buf.extend(line)
            
            # Check for end-of-headers
            if b'\r\n\r\n' in header_buf or b'\n\n' in header_buf:
                break
            elif len(header_buf) > 4096:
                send_error(writer, 414, 'Request URI too long')
                return
        
        # ---- Step 2: Parse request ----
        header_text = header_buf.decode('utf-8', errors='replace')
        lines = header_text.split('\r\n')
        
        # Handle potential bare \n instead of \r\n
        first_line = lines[0].split('\n')[0] if '\n' in lines[0] else lines[0]
        parts = first_line.split(' ')
        
        if len(parts) < 2:
            send_error(writer, 400, 'Bad request line')
            return
        
        method = parts[0].upper()
        raw_uri = parts[1]
        
        dest_host, dest_port, dest_path = parse_target(method, raw_uri)
        
        if not dest_host or dest_port <= 0:
            send_error(writer, 400, 'Invalid target')
            return

        # ---- Step 2.5: local health probe ----
        # Watch-OpencodeProxy asks for this host and requires a reply within 2 s.
        # Answering from memory (no resolver, no dial, no mode/quota read) is what
        # tells "port is listening" apart from "the event loop still works".
        if dest_host.lower() == HEALTH_PROBE_HOST:
            body = b'ok\n'
            writer.write(
                b'HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n'
                b'Content-Length: ' + str(len(body)).encode() + b'\r\n'
                b'Connection: close\r\n\r\n' + body
            )
            try:
                await writer.drain()
            except (ConnectionResetError, OSError):
                pass
            return
        
        # ---- Step 3: Determine mode + which quota bucket to egress from ----
        # mode: direct = 全部直连；proxy = 全部按门控走隧道（校园）；
        #       quota = 仅额度主机走隧道，其余直连（热点，见 docs\bugs.md #23）
        mode = read_mode()
        bucket = read_quota()

        # ---- Step 4: Connect downstream ----
        # 一条规则（2026-12-13 定案）：隧道有"好证据"就走隧道；证据缺失(unknown)或
        # 偏弱(bad)时按目标主机类型决定退路——
        #   额度主机（opencode.ai 等，免费网关按出口 IP 计额度）默认仍走隧道：
        #     实测校园网下直连出口的额度已经耗尽，推直连 = 必吃 429。今天三次
        #     "切桶没效果"（20:28 hk-a / 20:29 hk-b / 20:32 hk-b）全是闸门把连接
        #     推去直连造成的，而同一秒 [GATE] probe 对同一个桶返回 TLS ok。
        #   普通主机保持 2026-12-11 的 fail-closed 走直连：那套治的是"程序首次启动
        #     卡 8~25 秒"，不能回退。
        # 能压过这条规则的只有**桶级熔断**（真实首字节超时攒够次数）——
        # 那才是"隧道活着但不干活"的直接证据。两条路都保留互相回退。
        use_tunnel = mode in ('proxy', 'quota')
        prefix = ''
        if mode == 'quota' and not is_quota_host(dest_host):
            # 热点 quota 模式：只有按出口 IP 计额度的网关主机才值得走隧道，
            # 普通网站直连即可——不做健康门控、不探针、不付首字节预算。
            use_tunnel = False
            prefix = 'quota->'
        elif use_tunnel:
            level, reason = tunnel_health_usable(bucket)
            if level != 'good':
                quota_host = is_quota_host(dest_host)
                prefer = GATE_QUOTA_HOST if quota_host else GATE_OTHER_HOST
                if prefer != 'tunnel':
                    use_tunnel = False
                    prefix = 'gate->'
                _log_gate(bucket,
                          f"health {level} → {'tunnel' if use_tunnel else 'direct'}"
                          f"（{'额度' if quota_host else '普通'}主机默认优先"
                          f"{'隧道' if use_tunnel else '直连'}）",
                          reason)
                schedule_bucket_probe(bucket)      # 把没证据变成有证据
        # 熔断处理：普通主机维持"冷却期直接走直连"（它们直连更快，且这条
        # fail-closed 治的是程序启动卡 8~25 秒）；额度主机则每 BREAK_QUOTA_TRIAL_GAP
        # 秒放 1 条真实隧道试验 —— 直连对它们等于判 429，而硬等 300 秒会把
        # 已经恢复的桶一起关在门外（实测 hk-b 08:30:37 就恢复了）。
        break_trial = False
        quota_host = is_quota_host(dest_host)
        if use_tunnel:
            state = bucket_gate(bucket)
            if state == 'open':
                now = time.monotonic()
                if (quota_host and
                        now - _break_quota_trial_last.get(bucket, 0.0) >= BREAK_QUOTA_TRIAL_GAP):
                    _break_quota_trial_last[bucket] = now
                    break_trial = True
                    write_log(f'[BREAK-TRIAL] bucket={bucket} 熔断中，额度主机放行 1 条隧道试验')
                else:
                    # 熔断期里的额度主机：改道直连前先看台账。如果所有直连腿都已被判定额度
                    # 耗尽，就把连接直接拒掉（此时还没回 CONNECT 200，可以干净地回 502），
                    # 而不是让客户拿着一条必然 429 的路当成"没额度"（docs\bugs.md #17）。
                    if quota_host:
                        allow_direct, why_direct = direct_fallback_allowed()
                        note_tunnel_fail(bucket, dest_host, 'break')
                        if not allow_direct:
                            write_log(f'[NO-EGRESS] bucket={bucket} 熔断中且直连不可用（{why_direct}）'
                                      f'→ 502，不伪装成额度错误')
                            send_error(writer, 502, 'No usable egress')
                            return
                    use_tunnel = False
                    prefix = 'break->'
                    key = 'open:' + bucket
                    if now - _bucket_gate_log.get(key, 0.0) >= BUCKET_BREAK_LOG_GAP:
                        _bucket_gate_log[key] = now
                        write_log(f'[BREAK] bucket={bucket} 熔断中 → direct')

        try:
            downstream_pr, downstream_tr, mode_used = await _connect_downstream(
                dest_host, dest_port, use_tunnel
            )
            mode_used = prefix + mode_used
        except Exception as exc:
            if use_tunnel:
                abort_bucket_trial(bucket)
                if is_quota_host(dest_host):
                    # 隧道口连不上也是"链路"证据，不能让它混进额度判定
                    note_tunnel_fail(bucket, dest_host, 'connect')
            write_log(f'[ERR] {dest_host}:{dest_port} [{mode}] 连接失败({exc})')
            send_error(writer, 502, 'Connect failed')
            return
        
        # 登记到回收表：切桶/换网后这些连接必须被主动断开，客户端才会用新出口重连
        _active_pairs[writer] = downstream_tr
        _pair_meta[writer] = {
            'host': dest_host,
            'bucket': bucket,
            'created': time.time(),
            'via_tunnel': mode_used.split('->')[-1] == 'proxy',
            'last_activity': time.monotonic(),
        }
        registered = True

        # ---- Step 5: Answer the client, then forward ----
        ok = b'HTTP/1.1 200 Connection Established\r\n\r\n'
        writer.write(ok)
        await writer.drain()

        if method != 'CONNECT':
            # Plain HTTP request: rewrite the absolute-form request line to
            # origin-form and pass the original headers through untouched
            # (keeps Host / Content-Length etc.; the body itself flows via pipe).
            path_bytes = dest_path.encode('utf-8', errors='replace')
            rest = header_buf[header_buf.find(b' ') + 1:]        # drop "METHOD "
            newline = rest.find(b'\r\n')
            after_line = rest[newline + 2:] if newline >= 0 else rest
            downstream_tr.write(
                f'{method} '.encode() + path_bytes + b' HTTP/1.1\r\n' + after_line
            )
            await downstream_tr.drain()

        # 对关注的主机记录实际上游地址：额度 429 时能一眼看出是哪条出口出的问题。
        # 直连还要记本机源地址（local=）：额度按出口 IP 计，peer= 只是对端地址，
        # 看不出这次用的是哪条腿，2026-12-14 排查 429 就卡在这一步。
        peer = ''
        local = ''
        if dest_host.lower() in PEER_LOG_HOSTS or is_quota_host(dest_host):
            try:
                pn = downstream_tr.get_extra_info('peername')
                if pn:
                    peer = f' peer={pn[0]}'
            except Exception:
                peer = ''
            if 'direct' in mode_used:
                try:
                    sn = downstream_tr.get_extra_info('sockname')
                    if sn:
                        local = f' local={sn[0]}'
                except Exception:
                    local = ''
        write_log(f'[{method}] {dest_host}:{dest_port} -> {dest_path} '
                  f'[{mode_used}] bucket={bucket}{peer}{local}')
        if SHIM_VERBOSE:
            print(f'[{method}] {dest_host}:{dest_port} [{mode_used}] bucket={bucket}', flush=True)

        # ---- Step 6: Two-way pipe ----
        # For TLS over the tunnel the upstream can accept the stream and then go
        # silent, so guard the first byte and (for quota hosts) retry the tunnel
        # before ever falling back to the direct exit.
        if method == 'CONNECT' and mode_used == 'proxy' and dest_port == 443:
            await pipe_with_firstbyte_guard(
                reader, writer, downstream_pr, downstream_tr, dest_host, dest_port,
                bucket, break_trial
            )
        else:
            await pipe(reader, writer, downstream_pr, downstream_tr, _pair_meta.get(writer))
    
    except Exception as exc:
        # Catch-all: if anything unexpected happens, log and close cleanly
        msg = f'{type(exc).__name__}: {exc}'[:300]
        write_log(f'[HANDLER CRASH] {msg}')
        try:
            with open(CRASH_LOG, 'a', encoding='utf-8') as f:
                f.write(f'{time.strftime("%Y-%m-%d %H:%M:%S")} {msg}\n')
        except Exception:
            pass
        try:
            writer.close()
        except Exception:
            pass
    
    finally:
        if registered:
            _active_pairs.pop(writer, None)
            _pair_meta.pop(writer, None)
        await _close_writers(writer)


async def recycle_watcher():
    """监听 data/shim_recycle 的序号；一变就断开全部已建立连接（客户端会自动重连）。

    为什么需要：shim 按连接决定出口（bucket 只在建连时读一次），换桶/换网都不会让
    已建好的连接迁移，只有断开重连才会走到新出口。Watch-Quota 在检测到额度耗尽、
    切桶之后 +1 这个序号：回收只发生在那一刻，平时一个字节都不动。
    """

    def read_seq():
        try:
            with open(RECYCLE_FILE, 'r', encoding='utf-8-sig') as f:
                return f.read().strip()
        except FileNotFoundError:
            return ''
        except Exception:
            return ''

    if not RECYCLE_ENABLED:
        write_log('[RECYCLE] 已禁用（CFST_SHIM_RECYCLE=0）')
        return

    last = read_seq()
    while True:
        await asyncio.sleep(RECYCLE_POLL)
        cur = read_seq()
        if cur == last:
            continue
        last = cur
        # 门控迟滞随回收一起作废：Watch-Quota 动过出口（切桶/清台账/隧道重载）之后，
        # 上一轮的"坏"判定已经不代表现在这个桶，继续沿用会把新出口一棍子打死。
        _gate_state.clear()
        _gate_bad_run.clear()
        pairs = list(_active_pairs.items())
        write_log(f'[RECYCLE] 序号 {cur or "(empty)"} 变化，关闭 {len(pairs)} 条已建立连接')
        for client_w, upstream_w in pairs:
            for w in (client_w, upstream_w):
                try:
                    w.close()
                except Exception:
                    pass
        # 换族必须排在断开之后：先断开，重连时才会读到新的优先族。
        old_af, new_af = flip_egress_family()
        write_log(f'[RECYCLE] 优先出口族 {af_name(old_af)} -> {af_name(new_af)}'
                  f'{"（固定族，不翻转）" if _PINNED_AF is not None else "（下次重连生效）"}')


def _health_snapshot_key(health):
    """一份快照的唯一键：同一份快照只累计一次连续坏计数。"""
    return (health['epoch'], health['ok'], health['total'], health['alive'], health['mtime'])


def _select_health_victims(bucket: str, cutoff: float, idle_before: float):
    """
    挑出健康回收该断开的连接对：经该桶隧道、额度主机、早于快照写入时间，
    并且双向静默到 idle_before（monotonic 时刻）之前，即已僵死而非活跃流。
    Returns: [(client_writer, upstream_writer), ...]
    """
    victims = []
    for client_w, meta in list(_pair_meta.items()):
        if not meta.get('via_tunnel') or meta.get('bucket') != bucket:
            continue
        if not is_quota_host(meta.get('host', '')):
            continue
        if meta.get('created', 0.0) > cutoff:
            continue
        if meta.get('last_activity', float('inf')) > idle_before:
            continue
        upstream_w = _active_pairs.get(client_w)
        if upstream_w is not None:
            victims.append((client_w, upstream_w))
    return victims


def _reap_health_once(seen, streak, last_cut):
    """
    健康回收单次巡检；满足条件时断开僵死连接并返回一行日志，否则返回 None。

    seen / streak / last_cut 是跨轮状态（bucket -> 快照键 / 连续坏快照数 /
    上次回收 monotonic 时间）。只有新的坏快照才累加连续计数，非坏快照清零；
    连续 HEALTH_REAP_STREAK 份坏快照且距上次回收 >= HEALTH_REAP_GAP 才动手。
    """
    health = read_tunnel_health()
    if not health or not health.get('bucket'):
        for b in list(streak):
            streak[b] = 0
        return None
    bucket = health['bucket']
    for other in list(streak):
        if other != bucket:
            streak[other] = 0
    level, reason = snapshot_reap_verdict(bucket)
    if level != 'bad':
        streak[bucket] = 0
        return None
    key = _health_snapshot_key(health)
    if seen.get(bucket) == key:
        return None
    seen[bucket] = key
    streak[bucket] = streak.get(bucket, 0) + 1
    if streak[bucket] < HEALTH_REAP_STREAK:
        return None
    now_mono = time.monotonic()
    if now_mono - last_cut.get(bucket, -float('inf')) < HEALTH_REAP_GAP:
        return None
    cutoff = health.get('mtime', float(health['epoch']))
    victims = _select_health_victims(bucket, cutoff, now_mono - HEALTH_REAP_IDLE)
    if not victims:
        return None
    for client_w, upstream_w in victims:
        _close_all(client_w, upstream_w)
    last_cut[bucket] = now_mono
    streak[bucket] = 0
    return (f'[HEALTH-CUT] bucket={bucket} 快照 {reason} 连续 {HEALTH_REAP_STREAK} 轮；'
            f'断开 {len(victims)} 条静默≥{HEALTH_REAP_IDLE:g}s 的额度主机连接（客户端将重连）')


async def health_reaper():
    """
    仅在快照连续判坏（默认 ok=0/30 连续 2 份）时，断开经该桶、额度主机、
    早于快照建立且已静默 >= HEALTH_REAP_IDLE 秒的僵死隧道连接。

    活跃流式连接每次转发都会刷新 last_activity，不会被选中；直连/普通主机/
    未知或 good 快照不动。每桶回收后冷却 HEALTH_REAP_GAP 秒。
    """
    if not HEALTH_REAP_ENABLED:
        write_log('[HEALTH-CUT] 已禁用（CFST_SHIM_HEALTH_REAP=0）')
        return
    seen, streak, last_cut = {}, {}, {}
    while True:
        await asyncio.sleep(HEALTH_REAP_POLL)
        try:
            message = _reap_health_once(seen, streak, last_cut)
            if message:
                write_log(message)
        except Exception as exc:
            write_log(f'[HEALTH-CUT] 巡检异常：{type(exc).__name__}: {str(exc)[:120]}')


# ── Main ──────────────────────────────────────────────────────────────
_server = None
_shutting_down = False


def _handle_signal(signum, frame):
    """Handle SIGINT/SIGTERM gracefully."""
    global _shutting_down
    _shutting_down = True
    loop = asyncio.get_event_loop()
    loop.call_soon_threadsafe(loop.stop)


async def main_loop():
    global _server, _conn_sem
    
    loop = asyncio.get_event_loop()

    # Start the loop-progress heartbeat before anything else: the lag watchdog
    # treats "no beat for LAG_TIMEOUT" as a stall, so it must never be running
    # while the heartbeat is not.
    asyncio.ensure_future(_heartbeat())
    _start_lag_watchdog()
    _conn_sem = asyncio.Semaphore(MAX_CONNECTIONS)
    asyncio.ensure_future(recycle_watcher())
    asyncio.ensure_future(health_reaper())
    
    # Register signal handlers (limited Windows support)
    for sig_name in ('SIGINT', 'SIGTERM'):
        try:
            sig_val = getattr(signal, sig_name)
            loop.add_signal_handler(sig_val, _handle_signal, sig_val, None)
        except (AttributeError, NotImplementedError, RuntimeError):
            # Windows doesn't always support signal.signal with event loops
            pass
    
    # Ensure data directory + default mode file exist
    os.makedirs(DATA_DIR, exist_ok=True)
    if not os.path.exists(MODE_FILE):
        with open(MODE_FILE, 'w', encoding='utf-8') as f:
            f.write('direct\n')
    if not os.path.exists(QUOTA_FILE):
        # Default bucket keeps the pre-existing behaviour (v2rayN on 10808).
        with open(QUOTA_FILE, 'w', encoding='utf-8') as f:
            f.write(DEFAULT_BUCKET + '\n')

    bucket = read_quota()
    # banner 里带上池/台账/兜底策略：这三项决定了"隧道失败时这条连接会怎么走"，
    # 排障时必须一眼看到，否则又要靠翻日志反推（docs\bugs.md #17 的排查成本就在这）。
    direct_names = direct_members()
    blocked = [m for m in direct_names if ledger_blocks(m)]
    banner = (f'Shim started on http://127.0.0.1:{SHIM_PORT} '
              f'(tunnel :{tunnel_port_for(bucket)} bucket={bucket}, '
              f'mode={read_mode()}, egress={EGRESS_FAMILY}/{af_name(_egress_af)}, '
              f'pool_gen={_last_pool_gen or "-"}, ledger={len(read_ledger())}, '
              f'direct={",".join(direct_names)} blocked={",".join(blocked) or "-"}, '
              f'quota_fallback={QUOTA_DIRECT_FALLBACK}, pid={os.getpid()})')
    write_log(banner)
    print(banner, flush=True)
    
    # Start TCP server. Binding the port is also the single-instance guard:
    # a second copy exits quietly instead of dumping an OSError traceback.
    try:
        _server = await asyncio.start_server(handle_client, '127.0.0.1', SHIM_PORT)
    except OSError as exc:
        write_log(f'[SKIP] 端口 {SHIM_PORT} 已被占用（可能已有 shim 在跑）：{exc}')
        print(f'[SKIP] port {SHIM_PORT} already in use, exiting', flush=True)
        _flush_log()
        return

    addr = _server.sockets[0].getsockname()
    print(f'Listening on http://{addr[0]}:{addr[1]}', flush=True)
    write_log(f'Server socket opened on {addr[0]}:{addr[1]}')

    # Test-only hook: CFST_SHIM_TEST_STALL=<seconds> blocks the event loop once,
    # two seconds after startup, so the lag watchdog can be verified end to end.
    # Unset in normal operation.
    stall = _env_int('CFST_SHIM_TEST_STALL', 0)
    if stall > 0:
        write_log(f'[TEST] 2s 后阻塞事件循环 {stall}s（用于验证 [LAG] 看门狗）', sync=True)
        loop.call_later(2.0, time.sleep, stall)
    
    try:
        await _server.serve_forever()
    except asyncio.CancelledError:
        pass
    finally:
        if _server:
            _server.close()
            await _server.wait_closed()
        write_log('Shim stopped')
        print('Shim stopped', flush=True)
        _flush_log()


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description='CFST Proxy-Shim')
    parser.add_argument('--port', type=int, default=0,
                        help=f'Port (default: {SHIM_PORT})')
    args = parser.parse_args()
    
    if args.port > 0:
        SHIM_PORT = args.port
    
    try:
        asyncio.run(main_loop())
    except KeyboardInterrupt:
        pass
