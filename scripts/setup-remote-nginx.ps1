param(
  [string]$KeyPath = ".\cloud_server_key",
  [string]$Server = "root@154.12.16.173",
  [int]$ServerSshPort = 22489,
  [string]$Domain = "",
  [int]$RemotePort = 18080
)

$ErrorActionPreference = "Stop"

if (-not $Domain) {
  throw "Pass -Domain your.domain.name. GPT Actions normally requires a valid HTTPS endpoint, which needs a DNS name."
}

$resolvedKey = (Resolve-Path $KeyPath).Path
$remoteScript = @"
set -euo pipefail
if ! command -v nginx >/dev/null 2>&1; then
  apt-get update
  apt-get install -y nginx certbot python3-certbot-nginx
fi
cat >/etc/nginx/sites-available/local-codex-gpt-action <<'NGINX'
server {
  listen 80;
  server_name $Domain;

  location / {
    proxy_pass http://127.0.0.1:$RemotePort;
    proxy_http_version 1.1;
    proxy_set_header Host `$host;
    proxy_set_header X-Real-IP `$remote_addr;
    proxy_set_header X-Forwarded-For `$proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto `$scheme;
  }
}
NGINX
ln -sf /etc/nginx/sites-available/local-codex-gpt-action /etc/nginx/sites-enabled/local-codex-gpt-action
nginx -t
systemctl reload nginx
certbot --nginx -d $Domain --non-interactive --agree-tos --register-unsafely-without-email --redirect || {
  echo "Certbot failed. Confirm the domain A record points to this server and ports 80/443 are open."
  exit 1
}
"@

$remoteScript | ssh -i $resolvedKey -p $ServerSshPort $Server "bash -s"
