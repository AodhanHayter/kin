"""Test Atlas's generated nginx config with temporary sockets and a loopback backend."""

from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import socket as net
from pathlib import Path
import shlex
import subprocess
import tempfile
import threading
import time

root = Path(__file__).resolve().parents[1]
base = '.#nixosConfigurations.atlas.config.systemd'
subprocess.run(['nix', 'build', '--no-link', f'{base}.units."nginx.service".unit'], cwd=root, check=True)
units = json.loads(subprocess.check_output([
    'nix', 'eval', '--json', f'{base}.services', '--apply',
    '''s: builtins.mapAttrs (_: v: { inherit (v) after postStart; inherit (v.serviceConfig) ExecStart; })
      (builtins.intersectAttrs { nginx = {}; monitoring-serve-grafana = {};
        monitoring-serve-prometheus = {}; monitoring-serve-alertmanager = {}; } s)''',
], cwd=root))
nginx, _, conf = shlex.split(units['nginx']['ExecStart'])
config = Path(conf).read_text()
host = 'atlas-1.tail30507a.ts.net'
owner = 'Tailscale-User-Login: aodhan.hayter@gmail.com'
ports = {'grafana': 3000, 'prometheus': 9090, 'alertmanager': 9093}


class Dashboard(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == '/auth':
            self.send_response(204)
            if self.headers['Remote-Addr'] == '100.64.0.1':
                self.send_header('Tailscale-User', owner.split(': ')[1])
            self.end_headers()
            return
        assert 'Tailscale-User-Login' not in self.headers
        assert self.headers['Host'] == self.path[1:]
        assert self.headers['X-Forwarded-Proto'] == 'https'
        self.send_response(204)
        self.end_headers()


with tempfile.TemporaryDirectory() as tmp, HTTPServer(('127.0.0.1', 0), Dashboard) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    assert config.count('listen ') == 2 * len(ports)
    assert config.count('listen 127.0.0.1:10443 ssl proxy_protocol') == len(ports)
    with net.socket() as listener:
        listener.bind(('127.0.0.1', 0))
        https = listener.getsockname()[1]
    config = config.replace('127.0.0.1:10443', f'127.0.0.1:{https}').replace(
        'unix:/run/tailscale-nginx-auth/tailscale-nginx-auth.sock', f'127.0.0.1:{server.server_port}')
    # Exercise both generators with disposable keys, never the live issuer.
    ca, leaf = [subprocess.check_output(['nix', 'eval', '--raw',
        f'.#nixosConfigurations.atlas.config.{option}.script'], cwd=root, text=True)
        for option in ('clan.core.vars.generators.kin-admin', 'systemd.services.kin-admin-cert')]
    subprocess.run(['bash', '-ec', 'out=.\n' + ca], cwd=tmp, check=True)
    args = shlex.split(leaf)
    for flag, filename in [('-CA', 'issuer.crt'), ('-CAkey', 'issuer.key'), ('-CAfile', 'root.crt')]:
        leaf = leaf.replace(args[args.index(flag) + 1], filename)
    subprocess.run(['bash', '-ec', 'systemctl() { return 1; }\n' + leaf], cwd=tmp, check=True)
    # A compromised issuer must not be able to certify a public name or IP.
    for san in ['DNS:outside.example.org', 'IP:192.0.2.1', 'IP:2001:db8::1']:
        subprocess.run(['openssl', 'x509', '-req', '-in', 'server.csr', '-CA', 'issuer.crt',
                        '-CAkey', 'issuer.key', '-extfile', '/dev/stdin', '-out', 'outside.pem'],
                       cwd=tmp, input=f'subjectAltName={san}\n', text=True, check=True)
        result = subprocess.run(['openssl', 'verify', '-CAfile', 'root.crt', '-untrusted',
                                 'issuer.crt', 'outside.pem'], cwd=tmp, capture_output=True)
        assert result.returncode and b'subtree violation' in result.stderr, result.stderr
    previous = None
    for name, port in ports.items():
        socket = f'unix:/run/nginx/{name}.sock'
        assert f'listen {socket} ' in config
        unit = units[f'monitoring-serve-{name}']
        assert unit['ExecStart'].endswith(f'/tailscale serve --yes --https={port} {socket}')
        assert socket in unit['postStart']
        if previous:
            assert previous in unit['after']
        previous = f'monitoring-serve-{name}.service'
        dns = f'kube-prometheus-stack-{name}.monitoring.svc.cluster.local'
        assert dns in config
        config = config.replace(dns, '127.0.0.1').replace(
            f'http://$dashboard:{80 if name == "grafana" else port};', f'http://$dashboard:{server.server_port};')
    path = Path(tmp) / 'nginx.conf'
    path.write_text(config.replace('/run/nginx/', tmp + '/').replace('/run/kin-admin/', tmp + '/'))
    proc = subprocess.Popen([nginx, '-e', 'stderr', '-p', tmp, '-c', path])
    try:
        for _ in range(100):
            assert proc.poll() is None
            if (Path(tmp) / 'nginx.pid').exists():
                break
            time.sleep(0.02)
        for name, port in ports.items():
            for headers, expected in [
                ([], '403'), (['Tailscale-User-Login: other@example.org'], '403'),
                ([owner, 'Origin: https://other.example.org'], '403'),
                ([owner], '204'), ([owner, f'Origin: https://{host}:{port}'], '204'),
            ]:
                code = subprocess.check_output([
                    'curl', '-q', '--unix-socket', f'{tmp}/{name}.sock', '--noproxy', '*',
                    '--max-time', '3', '-sS', '-o', '/dev/null', '-w', '%{http_code}',
                    *(f'-H{header}' for header in headers), f'http://localhost/{host}:{port}',
                ], text=True)
                assert code == expected, (name, headers, code)
            dns = ('alerts' if name == 'alertmanager' else name) + '.kin.internal'
            for peer, origin, expected in [('100.64.0.1', dns, '204'), ('100.64.0.2', dns, '403'),
                                           ('100.64.0.1', 'untrusted.example', '403')]:
                code = subprocess.check_output([
                    'curl', '-q', '--noproxy', '*', '--max-time', '3', '-sS', '-o', '/dev/null',
                    '-w', '%{http_code}', '--cacert', f'{tmp}/root.crt', '--haproxy-clientip', peer,
                    '--connect-to', f'{dns}:443:127.0.0.1:{https}', '-H', owner, '-H', f'Origin: https://{origin}',
                    f'https://{dns}/{dns}',
                ], text=True)
                assert code == expected, (dns, peer, origin, code)
    finally:
        proc.terminate()
        proc.wait(5)
print('private-monitoring: 3 dashboards, 9 owner requests accepted, 15 denied')
