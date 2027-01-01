"""Opt-in local transport comparison. No WARP registration or public traffic."""
import base64
import hashlib
import json
import os
from pathlib import Path
import secrets
import socket
import statistics
import subprocess
import tempfile
import threading
import time

XRAY = str(Path(os.environ['XRAY_BIN']).resolve())
HOST = '127.0.0.1'
MIB = 1024 ** 2
SIZE = int(os.getenv('BENCH_MIB', '4')) * MIB
DATA = secrets.token_bytes(65536)
DIGEST = hashlib.sha256()
for _ in range(SIZE // len(DATA)):
    DIGEST.update(DATA)


def port(kind=socket.SOCK_STREAM):
    with socket.socket(type=kind) as sock:
        sock.bind((HOST, 0))
        return sock.getsockname()[1]


def pair():
    lines = subprocess.check_output([XRAY, 'x25519'], text=True).splitlines()
    return [base64.b64encode(base64.urlsafe_b64decode(x.split(': ')[1] + '===')).decode()
            for x in lines[:2]]


def target(listener):
    while True:
        try:
            conn, _ = listener.accept()
        except OSError:
            return
        with conn:
            conn.settimeout(8)
            try:
                if conn.recv(1) == b'x':
                    for _ in range(SIZE // len(DATA)):
                        conn.sendall(DATA)
            except OSError:
                pass


def take(conn, size):
    data = b''
    while len(data) < size:
        block = conn.recv(size - len(data))
        if not block:
            raise IOError('short read')
        data += block
    return data


def transfer(proxy, dest):
    with socket.create_connection((HOST, proxy), 12) as conn:
        conn.sendall(b'\x05\x01\x00')
        if take(conn, 2) != b'\x05\x00':
            raise IOError('SOCKS handshake failed')
        conn.sendall(b'\x05\x01\x00\x01' + socket.inet_aton('192.0.2.1') + dest.to_bytes(2, 'big'))
        reply = take(conn, 4)
        if reply[1]:
            raise IOError('SOCKS connect failed')
        take(conn, (4 if reply[3] == 1 else 16) + 2)
        conn.sendall(b'x')
        received = hashlib.sha256()
        for _ in range(SIZE // len(DATA)):
            received.update(take(conn, len(DATA)))
        if received.digest() != DIGEST.digest():
            raise IOError('payload mismatch')


def config(mode, addr, cert, key):
    if mode == 'wg':
        sk, pk = pair()
        ck, cp = pair()
        inbound = dict(protocol='wireguard', settings=dict(secretKey=sk, mtu=1280,
                       peers=[dict(publicKey=cp, allowedIPs=['10.17.0.2/32'])]))
        outbound = dict(protocol='wireguard', settings=dict(secretKey=ck, mtu=1280,
                        noKernelTun=True, address=['10.17.0.2/32'],
                        peers=[dict(publicKey=pk, endpoint=f'{HOST}:{addr}')]))
    else:
        def stream(server):
            tls = dict(alpn=[mode], minVersion='1.3')
            if server:
                tls.update(certificates=[dict(certificate=cert, key=key)])
            else:
                tls.update(serverName='bench.example', disableSystemRoot=True,
                           certificates=[dict(certificate=cert, usage='verify')])
            auth = {} if server else dict(user='test@example.com', **{'pass': password})
            return dict(network='masque', security='tls', tlsSettings=tls, masqueSettings=auth)

        password = secrets.token_hex(16)
        inbound = dict(protocol='masque', streamSettings=stream(True), settings=dict(
            address=['10.17.0.1/24'], users=[{'email': 'test@example.com', 'pass': password}]))
        outbound = dict(protocol='masque', streamSettings=stream(False),
                        settings=dict(address=HOST, port=addr))
    return inbound, outbound


def metric(pid, name):
    status = Path(f'/proc/{pid}/status')
    if not status.exists():
        return 0
    return int(status.read_text().split(name + ':')[1].split()[0]) / 1024


def bench(mode, dest, directory, cert, key):
    addr = port(socket.SOCK_STREAM if mode == 'h2' else socket.SOCK_DGRAM)
    proxy = port()
    inbound, outbound = config(mode, addr, cert, key)
    inbound.update(listen=HOST, port=addr)
    outbound.update(tag='warp-out')
    server = dict(inbounds=[inbound], outbounds=[dict(protocol='freedom', settings=dict(redirect=f'{HOST}:{dest}',
        firewall=[dict(action='allow', ip=['127.0.0.1/32', '192.0.2.1/32']), dict(action='block')]))])
    client = dict(inbounds=[dict(listen=HOST, port=proxy, protocol='socks')],
                  outbounds=[dict(tag='warp-v6v4-out', protocol='freedom',
                                  streamSettings=dict(sockopt=dict(domainStrategy='ForceIPv6v4',
                                                                   dialerProxy='warp-out'))), outbound])
    procs = []
    try:
        for name, obj in [('server', server), ('client', client)]:
            cfg = directory / f'{name}.json'
            obj.update(log=dict(loglevel='info'))
            cfg.write_text(json.dumps(obj))
            with (directory / f'{name}.log').open('wb') as out:
                proc = subprocess.Popen([XRAY, 'run', '-c', str(cfg)], stdout=out, stderr=out)
            procs.append(proc)
        time.sleep(.6)
        if any(p.poll() is not None for p in procs):
            raise RuntimeError('startup failed')
        idle = metric(proc.pid, 'VmRSS')
        speeds = []
        for _ in range(4):
            start = time.monotonic()
            transfer(proxy, dest)
            speeds.append(SIZE * 8 / (time.monotonic() - start) / 1e6)
        peak = metric(proc.pid, 'VmHWM')
        log = (directory / 'server.log').read_text(errors='replace')
        if log.count(f'accepted tcp:192.0.2.1:{dest}') < 4:
            raise IOError('missing tunneled connections on server')

        print(f'{mode} payload verified 4x{SIZE // MIB}MiB warm median '
              f'{statistics.median(speeds[1:]):.1f} Mbps '
              + (f'client idle={idle:.1f} peak={peak:.1f} MiB' if peak else ''), flush=True)
    except Exception:
        for log in directory.glob('*.log'):
            print(log.name, log.read_text(errors='replace')[-1100:])
        raise
    finally:
        for proc in procs:
            if proc.poll() is None:
                proc.terminate()
            proc.wait(timeout=5)


def main():
    with tempfile.TemporaryDirectory() as tmp, socket.socket() as listener:
        directory = Path(tmp)
        if os.getenv('BENCH_CERT_DIR'):
            src = Path(os.environ['BENCH_CERT_DIR'])
        else:
            src = directory
            subprocess.run(['openssl', 'req', '-x509', '-newkey', 'ec', '-pkeyopt',
                            'ec_paramgen_curve:prime256v1', '-nodes', '-days', '1',
                            '-subj', '/CN=bench.example', '-addext', 'subjectAltName=DNS:bench.example',
                            '-keyout', 'key.pem', '-out', 'cert.pem'], cwd=src, check=True)
        cert, key = [(src / f'{f}.pem').read_text().splitlines() for f in ('cert', 'key')]
        for stat in ('cpu.max', 'memory.max'):
            file = Path('/sys/fs/cgroup') / stat
            if file.is_file():
                print(stat, file.read_text().strip(), flush=True)
        listener.bind((HOST, 0))
        listener.listen()
        threading.Thread(target=target, args=(listener,), daemon=True).start()
        for mode in os.getenv('BENCH_MODES', 'wg h2 h3 wg').split():
            bench(mode, listener.getsockname()[1], directory, cert, key)


if __name__ == '__main__':
    main()
