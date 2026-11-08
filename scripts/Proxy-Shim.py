"""
CFST Proxy-Shim: HTTPS_PROXY forever points here; auto-switches between
direct-connect and tunnel-forward based on data/proxy_mode file.

Usage: python scripts/Proxy-Shim.py [--port <port>]
Default CFST_PROXY_SHIM_PORT=10815, tunnel port CFST_TUNNEL_PORT=10808

Design decisions:
- Uses plain HTTP (mixed) proxy protocol, NOT SOCKS. curl/Python/caddy/etc
  all support HTTP CONNECT natively via --proxy or HTTPS_PROXY env var.
- Each client connection handled by a single async coroutine:
  read request → parse → connect downstream → pipe both ways.
- Thread-safe logging via threading.Lock so log messages survive crashes.
- On any crash inside handle_client, writes 'CRASH' to shim_crash.log
  and closes the connection cleanly.
"""

import os
import sys
import time
import asyncio
import argparse
import signal
import threading
from urllib.parse import urlparse

# Project layout: Proxy-Shim lives in scripts/, so the repo root is its parent.
# (Do NOT treat dirname(__file__) as the root — that is scripts\.)
SCRIPTS_DIR   = os.path.dirname(os.path.abspath(__file__))
PROJECT_ROOT  = os.path.normpath(os.path.join(SCRIPTS_DIR, '..'))
DATA_DIR      = os.path.join(PROJECT_ROOT, 'data')
MODE_FILE     = os.path.join(DATA_DIR, 'proxy_mode')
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


SHIM_PORT    = _env_int('CFST_PROXY_SHIM_PORT', 10815)
TUNNEL_PORT  = _env_int('CFST_TUNNEL_PORT', 10808)
PIPE_TIMEOUT = 60  # seconds of idle before giving up per direction


# ── Thread-safe logger ────────────────────────────────────────────────
_log_lock = threading.Lock()


def _rotate_log():
    """Rotate log if over 2 MB."""
    try:
        if os.path.exists(LOG_FILE) and os.path.getsize(LOG_FILE) > 2 * 1024 * 1024:
            os.replace(LOG_FILE, LOG_FILE + '.1')
    except Exception:
        pass


def write_log(msg):
    """Thread-safe synchronous log writer."""
    try:
        _rotate_log()
        ts = time.strftime('%Y-%m-%d %H:%M:%S')
        line = f'{ts} {msg}\n'
        with _log_lock:
            with open(LOG_FILE, 'a', encoding='utf-8') as f:
                f.write(line)
    except Exception as e:
        sys.stderr.write(f'WRITE_LOG ERROR: {e}\n')
        sys.stderr.flush()


async def log_async(msg):
    """Async wrapper around write_log."""
    loop = asyncio.get_event_loop()
    await loop.run_in_executor(None, lambda: write_log(msg))


# ── Mode file reader (cached ~1s TTL) ─────────────────────────────────
_last_mode = 'direct'
_last_mtime = 0.0


def read_mode() -> str:
    """Read data/proxy_mode file. Returns 'direct' or 'proxy'."""
    global _last_mode, _last_mtime
    try:
        st = os.stat(MODE_FILE)
        mtime = st.st_mtime
        mode = open(MODE_FILE, 'r').read().strip()
        if mode in ('direct', 'proxy'):
            if mtime == _last_mtime:
                return _last_mode
            _last_mode = mode
            _last_mtime = mtime
            return mode
    except FileNotFoundError:
        pass
    except Exception:
        pass
    return 'direct'


# ── Downstream connectors ─────────────────────────────────────────────
async def connect_direct(host, port):
    """Plain TCP connect straight to the target."""
    reader, writer = await asyncio.open_connection(host, port)
    return reader, writer


async def connect_via_proxy(host, port):
    """Establish an HTTP CONNECT tunnel through the local mixed proxy (10808)."""
    reader, writer = await asyncio.open_connection('127.0.0.1', TUNNEL_PORT)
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
        try:
            writer.close()
        except Exception:
            pass
        raise


# ── Async bidirectional pipe ──────────────────────────────────────────
async def pipe(reader_a, writer_a, reader_b, writer_b):
    """
    Copy bytes bidirectionally between two streams; return as soon as either
    direction ends (EOF / error / idle timeout), then cancel the other side.

    Cancelling the idle side matters: without it a half-closed tunnel would keep
    the connection alive for the full PIPE_TIMEOUT after the client already left.
    """
    async def forward(src, dst):
        try:
            while True:
                chunk = await asyncio.wait_for(src.read(8192), PIPE_TIMEOUT)
                if not chunk:
                    break                      # peer closed → normal EOF
                dst.write(chunk)
                await dst.drain()
        except (asyncio.TimeoutError, ConnectionResetError, BrokenPipeError, OSError):
            pass                               # idle / dead peer: treat as end of stream

    t1 = asyncio.create_task(forward(reader_a, writer_b))
    t2 = asyncio.create_task(forward(reader_b, writer_a))

    try:
        await asyncio.wait([t1, t2], return_when=asyncio.FIRST_COMPLETED)
    finally:
        for t in (t1, t2):
            if not t.done():
                t.cancel()
        await asyncio.gather(t1, t2, return_exceptions=True)
        for w in (writer_a, writer_b):
            try:
                w.close()
            except Exception:
                pass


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
async def handle_client(reader, writer):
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
        
        # ---- Step 3: Determine mode ----
        mode = read_mode()
        
        # ---- Step 4: Connect downstream ----
        # In proxy mode the tunnel may simply not be up (v2rayN stopped / core not
        # listening). Dying with 502 would break the caller for no reason, so fall
        # back to a direct connection — the request is then just unproxied.
        mode_used = mode
        try:
            connector = connect_direct if mode == 'direct' else connect_via_proxy
            downstream_pr, downstream_tr = await asyncio.wait_for(
                connector(dest_host, dest_port), timeout=15
            )
        except Exception as exc:
            first_err = f'{type(exc).__name__}: {str(exc)[:120]}'
            if mode == 'proxy':
                try:
                    downstream_pr, downstream_tr = await asyncio.wait_for(
                        connect_direct(dest_host, dest_port), timeout=15
                    )
                    mode_used = 'proxy->direct'
                    write_log(f'[FALLBACK] {dest_host}:{dest_port} 隧道不可用({first_err}) → 直连')
                except Exception as exc2:
                    write_log(f'[ERR] {dest_host}:{dest_port} [{mode}] 隧道 {first_err} / 直连 {type(exc2).__name__}')
                    send_error(writer, 502, f'Connect failed: {first_err}')
                    return
            else:
                write_log(f'[ERR] {dest_host}:{dest_port} [direct] {first_err}')
                send_error(writer, 502, f'Connect failed: {first_err}')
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

        write_log(f'[{method}] {dest_host}:{dest_port} -> {dest_path} [{mode_used}]')
        print(f'[{method}] {dest_host}:{dest_port} [{mode_used}]', flush=True)

        # ---- Step 6: Two-way pipe ----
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
        try:
            writer.close()
        except Exception:
            pass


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
    global _server
    
    loop = asyncio.get_event_loop()
    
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

    banner = (f'Shim started on http://127.0.0.1:{SHIM_PORT} '
              f'(tunnel :{TUNNEL_PORT}, mode={read_mode()}, pid={os.getpid()})')
    write_log(banner)
    print(banner, flush=True)
    
    # Start TCP server. Binding the port is also the single-instance guard:
    # a second copy exits quietly instead of dumping an OSError traceback.
    try:
        _server = await asyncio.start_server(handle_client, '127.0.0.1', SHIM_PORT)
    except OSError as exc:
        write_log(f'[SKIP] 端口 {SHIM_PORT} 已被占用（可能已有 shim 在跑）：{exc}')
        print(f'[SKIP] port {SHIM_PORT} already in use, exiting', flush=True)
        return

    addr = _server.sockets[0].getsockname()
    print(f'Listening on http://{addr[0]}:{addr[1]}', flush=True)
    write_log(f'Server socket opened on {addr[0]}:{addr[1]}')
    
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
