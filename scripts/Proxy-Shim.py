"""
CFST Proxy-Shim: HTTPS_PROXY forever points here; auto-switches between
direct-connect and tunnel-forward based on data/proxy_mode file.

Usage: python scripts/Proxy-Shim.py [--port <port>]
Default CFST_PROXY_SHIM_PORT=10815, tunnel port CFST_TUNNEL_PORT=10808 (bucket 'us').
The active bucket comes from data/quota_active: us (10808), hk-a (10818), hk-b (10828).

Design decisions:
- Uses plain HTTP (mixed) proxy protocol, NOT SOCKS. curl/Python/caddy/etc
  all support HTTP CONNECT natively via --proxy or HTTPS_PROXY env var.
- Each client connection handled by a single async coroutine:
  read request → parse → connect downstream → pipe both ways.
- Two gates protect against a tunnel that is *up* but not *working*
  (the normal campus failure mode, measured 2026-11-12):
    1. health gate — read data/tunnel_health written by Keep-Mux-Alive.ps1;
       a fresh snapshot with a poor success rate means "go direct".
    2. first-byte gate — for TLS over the tunnel, if the upstream produces no
       byte within CFST_TUNNEL_FIRSTBYTE_TIMEOUT, replay the buffered client
       block on a fresh direct connection.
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
import queue
import socket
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
# instance bound to two Hong Kong IPv4s). Switching is just rewriting this file —
# no process restart, no environment change.
QUOTA_FILE    = os.path.join(DATA_DIR, 'quota_active')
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
#   us   -> v2rayN mux profile (CF edge IPs, shown as "the US bucket")
#   hk-a -> local xray instance, HK machine IPv4 #1
#   hk-b -> local xray instance, HK machine IPv4 #2
BUCKET_PORTS = {
    'us':   TUNNEL_PORT,
    'hk-a': _env_int('CFST_TUNNEL_PORT_HK_A', 10818),
    'hk-b': _env_int('CFST_TUNNEL_PORT_HK_B', 10828),
}
DEFAULT_BUCKET = 'us'
# Seconds to wait for a peer to *start* speaking (request headers, TLS
# ClientHello). Only used before a stream is established.
PIPE_TIMEOUT = 60
# Seconds the WHOLE connection may stay idle (no byte in either direction)
# before it is reaped. Must be much larger than PIPE_TIMEOUT: a streaming
# response writes nothing client→upstream for minutes while the upstream keeps
# sending, and treating that as "idle" is what cut long answers at ~60 s
# (fixed 2026-12-10, see AGENTS.md bug #13).
PIPE_IDLE_TIMEOUT = _env_int('CFST_PIPE_IDLE_TIMEOUT', 300)
DOWNSTREAM_TIMEOUT = 15  # seconds to establish the downstream socket, per path

# Tunnel-health gate. Keep-Mux-Alive.ps1 rewrites data/tunnel_health every round
# with '<epoch> <ok> <total> <alive> <running|paused>'.
HEALTH_MIN_RATE   = _env_float('CFST_TUNNEL_HEALTH_MIN_RATE', 0.8)
HEALTH_MAX_AGE    = _env_int('CFST_TUNNEL_HEALTH_MAX_AGE', 60)
# First-byte gate: how long to wait for the tunnel to answer after we forward the
# client's first block (TLS ClientHello) before retrying the same bytes direct.
FIRSTBYTE_TIMEOUT = _env_int('CFST_TUNNEL_FIRSTBYTE_TIMEOUT', 8)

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
    Read data/proxy_mode ('direct' | 'proxy'), cached on mtime.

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
        if mode in ('direct', 'proxy'):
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

    The file holds one of 'us' | 'hk-a' | 'hk-b' (anything else, or a missing
    file, means 'us' — the existing working path). Cached on mtime so a burst of
    connections costs one stat; a bucket switch is picked up within milliseconds.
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
    return data


def tunnel_health_usable(bucket: str):
    """
    Decide whether the tunnel *for this bucket* is worth using.

    Returns (usable, reason). Fails open — missing/stale/paused/empty snapshots
    mean "not measured", not "broken", so the old port-only behaviour stays.
    Only a fresh running snapshot with a poor success rate flips it to False.
    A snapshot measured on another bucket is ignored: right after a switch the
    old bucket's numbers say nothing about the new one.
    """
    health = read_tunnel_health()
    if not health:
        return True, '无快照'
    if health.get('bucket') and health['bucket'] != bucket:
        return True, f"快照属于其他桶({health['bucket']})"
    if health['state'] != 'running':
        return True, '心跳已暂停'
    if health['age'] > HEALTH_MAX_AGE:
        return True, f"快照过期 {int(health['age'])}s"
    if health['total'] <= 0:
        return True, '无样本'
    if health['ok'] <= 0:
        # 0/30 right after a restart means "not measured yet", not "broken".
        # Never demote to direct on this evidence: on campus direct is exactly
        # the path that does not work (measured 2026-12-05 11:58:43 — the gate
        # sent a fresh tunnel to direct and every request died with 502).
        # A tunnel that is really dead is still caught per connection by the
        # first-byte gate.
        return True, '无成功样本'
    rate = health['ok'] / health['total']
    if rate < HEALTH_MIN_RATE:
        return False, f"ok={health['ok']}/{health['total']} ({rate:.0%})"
    return True, f"ok={health['ok']}/{health['total']} ({rate:.0%})"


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


async def connect_direct(host, port):
    """
    TCP connect to host, racing every resolved address in parallel.

    Why not asyncio.open_connection(host, port): it walks the addresses in DNS
    order and a blackholed one consumes the whole timeout, so the working
    address is never tried. Measured 2026-12-05 — opencode.ai resolved to
    104.18.11.66 (dead) first and 104.18.10.66 (alive) second, and every direct
    request failed with TimeoutError. Racing them makes a dead address cost
    ADDR_CONNECT_TIMEOUT instead of the caller's entire budget.
    """
    addrs = await asyncio.wait_for(_resolve(host, port), ADDR_RESOLVE_TIMEOUT)
    if not addrs:
        raise ConnectionError(f'no address resolved for {host}')

    tasks = {}
    for ip, family in _order_addrs(host, addrs):
        tasks[asyncio.ensure_future(_connect_one(ip, port, family))] = ip

    last_err = None
    try:
        while tasks:
            done, _ = await asyncio.wait(list(tasks), return_when=asyncio.FIRST_COMPLETED)
            for task in done:
                ip = tasks.pop(task)
                if task.cancelled():
                    continue
                exc = task.exception()
                if exc is None:
                    _note_addr_ok(host, ip)
                    return task.result()
                last_err = exc
                _note_addr_fail(host, ip)
    finally:
        for task in tasks:
            task.cancel()
        if tasks:
            await asyncio.gather(*tasks, return_exceptions=True)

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
                    connect_via_proxy(host, port, tunnel_port), DOWNSTREAM_TIMEOUT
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
async def pipe(reader_a, writer_a, reader_b, writer_b):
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
    Side effects: heartbeat of activity updates `last_activity`; both writers
        are closed when the pipe finishes.
    """
    last_activity = [time.monotonic()]

    async def forward(src, dst):
        """Pump one direction; half-close the peer when this side reaches EOF."""
        try:
            while True:
                # No per-read timeout: idleness is judged for the pair below.
                chunk = await src.read(8192)
                if not chunk:
                    break                      # peer closed → normal EOF
                last_activity[0] = time.monotonic()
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


async def pipe_with_firstbyte_guard(client_r, client_w, up_r, up_w, host, port):
    """
    Forward one client block through the tunnel, then require the upstream to
    answer within FIRSTBYTE_TIMEOUT; otherwise replay that block on a direct
    connection.

    Why this exists: a dead-but-listening tunnel accepts CONNECT (200) and then
    swallows everything. Plain pipe() would not reap the pair until
    PIPE_IDLE_TIMEOUT (5 min), far longer than the caller's own timeout, so the
    request is lost before we ever notice. Buffering the first block is safe
    because for TLS the client speaks first — the bytes can be replayed on a
    fresh socket.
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

    if not reply:
        # Tunnel took the stream but produced nothing: retry the same bytes direct.
        try:
            direct_r, direct_w = await asyncio.wait_for(
                connect_direct(host, port), timeout=DOWNSTREAM_TIMEOUT
            )
        except Exception as exc:
            write_log(f'[ERR] {host}:{port} 首字节超时后直连失败({type(exc).__name__})')
            _close_all(client_w, up_w)
            return
        write_log(f'[FIRSTBYTE] {host}:{port} 隧道 {FIRSTBYTE_TIMEOUT}s 无响应 → 直连重试')
        _close_all(up_w)
        try:
            direct_w.write(first)
            await direct_w.drain()
        except (ConnectionResetError, BrokenPipeError, OSError):
            _close_all(client_w, direct_w)
            return
        await pipe(client_r, client_w, direct_r, direct_w)
        return

    try:
        client_w.write(reply)
        await client_w.drain()
    except (ConnectionResetError, BrokenPipeError, OSError):
        _close_all(client_w, up_w)
        return

    await pipe(client_r, client_w, up_r, up_w)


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
        mode = read_mode()
        bucket = read_quota()

        # ---- Step 4: Connect downstream ----
        # The heartbeat's own measurements can say the tunnel is not delivering
        # (data/tunnel_health), in which case we start with direct. Either path
        # then falls back to the other one, so a dead tunnel and an unreachable
        # direct route both degrade instead of failing the caller.
        use_tunnel = (mode == 'proxy')
        prefix = ''
        if use_tunnel:
            usable, reason = tunnel_health_usable(bucket)
            if not usable:
                use_tunnel = False
                prefix = 'health->'
                write_log(f'[HEALTH] {dest_host}:{dest_port} 隧道健康度 {reason} → 直连')

        try:
            downstream_pr, downstream_tr, mode_used = await _connect_downstream(
                dest_host, dest_port, use_tunnel
            )
            mode_used = prefix + mode_used
        except Exception as exc:
            write_log(f'[ERR] {dest_host}:{dest_port} [{mode}] 连接失败({exc})')
            send_error(writer, 502, 'Connect failed')
            return
        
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

        write_log(f'[{method}] {dest_host}:{dest_port} -> {dest_path} [{mode_used}] bucket={bucket}')
        if SHIM_VERBOSE:
            print(f'[{method}] {dest_host}:{dest_port} [{mode_used}] bucket={bucket}', flush=True)

        # ---- Step 6: Two-way pipe ----
        # For TLS over the tunnel the upstream can accept the stream and then go
        # silent, so guard the first byte and retry it direct on timeout.
        if method == 'CONNECT' and mode_used == 'proxy' and dest_port == 443:
            await pipe_with_firstbyte_guard(
                reader, writer, downstream_pr, downstream_tr, dest_host, dest_port
            )
        else:
            await pipe(reader, writer, downstream_pr, downstream_tr)
    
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
        await _close_writers(writer)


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
    banner = (f'Shim started on http://127.0.0.1:{SHIM_PORT} '
              f'(tunnel :{tunnel_port_for(bucket)} bucket={bucket}, '
              f'mode={read_mode()}, pid={os.getpid()})')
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
