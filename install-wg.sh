#!/bin/bash
set -e
exec > /var/log/wireguard-setup.log 2>&1

echo "=== FreedomVPN WireGuard Setup starting at $(date) ==="

# Update and install
apt-get update -y
apt-get install -y wireguard wireguard-tools python3

# Generate WireGuard keys
PRIVATE_KEY=$(wg genkey)
echo "$PRIVATE_KEY" > /etc/wireguard/privatekey
chmod 600 /etc/wireguard/privatekey
PUBLIC_KEY=$(echo "$PRIVATE_KEY" | wg pubkey)
echo "$PUBLIC_KEY" > /root/wireguard_publickey.txt
chmod 644 /root/wireguard_publickey.txt

echo "Public key: $PUBLIC_KEY"

# Enable IP forwarding
sysctl -w net.ipv4.ip_forward=1
echo "net.ipv4.ip_forward=1" >> /etc/sysctl.conf

# Write WireGuard config
cat > /etc/wireguard/wg0.conf << EOF
[Interface]
PrivateKey = ${PRIVATE_KEY}
Address = 10.66.66.1/24
ListenPort = 53285
PostUp = iptables -A FORWARD -i wg0 -j ACCEPT; iptables -t nat -A POSTROUTING -o eth0 -j MASQUERADE; iptables -A INPUT -p udp -m udp --dport 53285 -j ACCEPT
PostDown = iptables -D FORWARD -i wg0 -j ACCEPT; iptables -t nat -D POSTROUTING -o eth0 -j MASQUERADE; iptables -D INPUT -p udp -m udp --dport 53285 -j ACCEPT
EOF
chmod 600 /etc/wireguard/wg0.conf

# Start WireGuard
systemctl enable wg-quick@wg0
systemctl start wg-quick@wg0

sleep 2
if ! ip link show wg0 > /dev/null 2>&1; then
  echo "ERROR: wg0 interface failed to come up"
  systemctl status wg-quick@wg0
  exit 1
fi
echo "WireGuard is running"

# Install management API
cat > /usr/local/bin/wg-mgmt-api.py << 'PYEOF'
#!/usr/bin/env python3
import json, subprocess
from http.server import BaseHTTPRequestHandler, HTTPServer

class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        print(f"{self.log_date_time_string()} - {fmt % args}", flush=True)

    def send_json(self, code, data):
        body = json.dumps(data).encode()
        self.send_response(code)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', len(body))
        self.end_headers()
        self.wfile.write(body)

    def read_body(self):
        try:
            length = int(self.headers.get('Content-Length', 0))
            return json.loads(self.rfile.read(length)) if length else {}
        except:
            return {}

    def do_POST(self):
        try:
            body = self.read_body()
            pub = body.get('public_key', '').strip()
            ips = body.get('allowed_ips', '').strip()

            if self.path == '/peer/add':
                if not pub or not ips:
                    return self.send_json(400, {'error': 'public_key and allowed_ips required'})
                r = subprocess.run(f'wg set wg0 peer {pub} allowed-ips {ips}', shell=True, capture_output=True, text=True)
                if r.returncode != 0:
                    return self.send_json(500, {'error': r.stderr or 'wg set failed'})
                return self.send_json(200, {'ok': True})

            elif self.path == '/peer/remove':
                if not pub:
                    return self.send_json(400, {'error': 'public_key required'})
                r = subprocess.run(f'wg set wg0 peer {pub} remove', shell=True, capture_output=True, text=True)
                if r.returncode != 0:
                    return self.send_json(500, {'error': r.stderr or 'wg remove failed'})
                return self.send_json(200, {'ok': True})

            else:
                return self.send_json(404, {'error': 'Not found'})
        except Exception as e:
            return self.send_json(500, {'error': str(e)})

    def do_GET(self):
        if self.path == '/health':
            r = subprocess.run('wg show', shell=True, capture_output=True, text=True)
            return self.send_json(200, {'ok': True, 'output': r.stdout})
        self.send_json(404, {'error': 'Not found'})

if __name__ == '__main__':
    server = HTTPServer(('0.0.0.0', 8080), Handler)
    print('API listening on :8080', flush=True)
    server.serve_forever()
PYEOF

chmod +x /usr/local/bin/wg-mgmt-api.py

# Create systemd service
cat > /etc/systemd/system/wg-mgmt-api.service << 'SVCEOF'
[Unit]
Description=WireGuard Management API
After=wg-quick@wg0.service
Requires=wg-quick@wg0.service

[Service]
Type=simple
ExecStart=/usr/bin/python3 /usr/local/bin/wg-mgmt-api.py
Restart=always
RestartSec=3
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
SVCEOF

systemctl daemon-reload
systemctl enable wg-mgmt-api
systemctl start wg-mgmt-api

sleep 2
if systemctl is-active --quiet wg-mgmt-api; then
  echo "Management API is running on port 8080"
else
  echo "WARNING: Management API failed to start"
  systemctl status wg-mgmt-api
fi

# Open firewall ports
ufw allow 53285/udp 2>/dev/null || true
ufw allow 8080/tcp 2>/dev/null || true

echo ""
echo "=== Setup complete at $(date) ==="
echo "=== Your WireGuard public key is: ==="
cat /root/wireguard_publickey.txt
echo ""
echo "=== Test the management API with: ==="
echo "curl http://$(hostname -I | awk '{print $1}'):8080/health"