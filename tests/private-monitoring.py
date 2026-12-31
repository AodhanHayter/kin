"""Test Atlas's generated nginx config with temporary sockets and a loopback backend."""

from http.server import BaseHTTPRequestHandler, HTTPServer
import json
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
        assert 'Tailscale-User-Login' not in self.headers
        assert self.headers['Host'] == host + ':' + self.path[1:]
        assert self.headers['X-Forwarded-Proto'] == 'https'
        self.send_response(204)
        self.end_headers()


with tempfile.TemporaryDirectory() as tmp, HTTPServer(('127.0.0.1', 0), Dashboard) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    assert config.count('listen ') == len(ports)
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
    path.write_text(config.replace('/run/nginx/', tmp + '/'))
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
                    *(f'-H{header}' for header in headers), f'http://localhost/{port}',
                ], text=True)
                assert code == expected, (name, headers, code)
    finally:
        proc.terminate()
        proc.wait(5)
print('private-monitoring: 3 dashboards, 6 owner requests accepted, 9 denied')
