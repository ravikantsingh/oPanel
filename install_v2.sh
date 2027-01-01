#!/bin/bash
# ==============================================================================
# Stackrium Control Installer (Hardened)
# Supports: Ubuntu 22.04 LTS & 24.04 LTS (Clean OS Required)
# ==============================================================================

set -euo pipefail

trap 'echo -e "\n\e[31m[ERROR] Installation failed at line $LINENO (command: $BASH_COMMAND)\e[0m" >&2' ERR

GITHUB_REPO="https://github.com/ravikantsingh/oPanel.git"
BRANCH="main"

# Ensure script is run as root
if [ "$EUID" -ne 0 ]; then
    echo "Please run this installer as root (sudo bash install.sh)"
    exit 1
fi

# Helper: Idempotent line append
append_if_missing() {
    local line="$1"
    local file="$2"
    grep -qxF "$line" "$file" 2>/dev/null || echo "$line" >> "$file"
}

# Helper: Detect Public IPv4 with timeout and fallbacks
detect_public_ip() {
    local ip=""
    for url in "https://api.ipify.org" "https://icanhazip.com" "https://ifconfig.me"; do
        ip=$(curl -4 -fsS --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]' || true)
        if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            echo "$ip"
            return 0
        fi
    done
    # Fallback to local primary IPv4
    hostname -I | awk '{print $1}'
}

# 1. Check if the user passed the email as an environment variable (for automation)
if [ -z "${USER_EMAIL:-}" ]; then
    # 2. If not, prompt interactively, bypassing any curl pipe via /dev/tty
    read -r -p "Enter your email address for License Registration: " USER_EMAIL < /dev/tty
fi

# 3. Validate email format
if [ -z "${USER_EMAIL:-}" ] || [[ ! "$USER_EMAIL" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]; then
    echo -e "\e[31mError: A valid email address is required to register the server.\e[0m"
    exit 1
fi

echo -e "\n\e[32mStarting Stackrium Control Installation...\e[0m"
export DEBIAN_FRONTEND=noninteractive

# ==========================================
# 1. PROVISION SWAP MEMORY (OOM Protection)
# ==========================================
echo -e "\e[34m[+] Provisioning 2GB Swap Memory to prevent RAM exhaustion...\e[0m"
if [ ! -f /swapfile ]; then
    if ! fallocate -l 2G /swapfile 2>/dev/null; then
        dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none
    fi
    chmod 600 /swapfile
    mkswap /swapfile >/dev/null
    swapon /swapfile || echo -e "\e[33mWarning: swapon not permitted in this container/kernel. Skipping swap.\e[0m"

    if swapon --show | grep -q '/swapfile'; then
        append_if_missing '/swapfile none swap sw 0 0' /etc/fstab
        sysctl -w vm.swappiness=10 >/dev/null
        append_if_missing 'vm.swappiness=10' /etc/sysctl.conf
        echo -e "\e[32mSwap memory provisioned successfully (2GB).\e[0m"
    else
        rm -f /swapfile
    fi
else
    echo -e "\e[33mSwap file already exists. Skipping...\e[0m"
fi

echo -e "\e[34m[+] Enabling TCP BBR for Network Optimization...\e[0m"
append_if_missing 'net.core.default_qdisc=fq' /etc/sysctl.conf
append_if_missing 'net.ipv4.tcp_congestion_control=bbr' /etc/sysctl.conf
sysctl -p >/dev/null || true

# ==========================================
# 1.5 INSTALL CORE DEPENDENCIES & NODE.JS
# ==========================================
echo -e "\e[34m[1/14] Installing system dependencies...\e[0m"
apt-get update
apt-get upgrade -y
apt-get install -y software-properties-common curl wget git unzip jq quota quotatool ufw ca-certificates gnupg

# Add PHP Repository
add-apt-repository ppa:ondrej/php -y

# Add Node.js Repository (Version 20 LTS)
curl -fsSL https://deb.nodesource.com/setup_20.x | bash -

apt-get update

# Install Nginx, MariaDB, Python, PHP 8.3, and Node.js
apt-get install -y nginx mariadb-server python3-pip python3-mysql.connector zip unzip \
    certbot python3-certbot-nginx \
    bind9 bind9utils bind9-doc \
    pure-ftpd pure-ftpd-common \
    libnginx-mod-http-modsecurity modsecurity-crs \
    php8.3-fpm php8.3-mysql php8.3-cli php8.3-curl php8.3-common \
    php8.3-intl php8.3-xml php8.3-mbstring php8.3-zip php8.3-bcmath php8.3-sqlite3 \
    nodejs fail2ban python3-venv python3-dev build-essential composer

# Install PM2 Globally and Configure Boot Startup
echo -e "\e[34m[+] Installing PM2 Process Manager...\e[0m"
npm install pm2@latest -g
pm2 startup systemd -u root --hp /root || true

# Purge vsftpd just in case it was installed, to prevent Port 21 conflicts
apt-get purge -y vsftpd 2>/dev/null || true

# --- Stackrium Master WAF Provisioning ---
echo "Configuring ModSecurity for Master Panel..."
mkdir -p /etc/nginx/waf
cat <<'EOF' > /etc/nginx/waf/stackrium-master.conf
# Stackrium Master WAF Rules & Exceptions
EOF
systemctl restart nginx

echo -e "\e[34m[+] Tuning PHP 8.3 Opcache...\e[0m"
sed -i 's/^;*opcache.memory_consumption=.*/opcache.memory_consumption=256/' /etc/php/8.3/fpm/php.ini
sed -i 's/^;*opcache.interned_strings_buffer=.*/opcache.interned_strings_buffer=16/' /etc/php/8.3/fpm/php.ini
sed -i 's/^;*opcache.max_accelerated_files=.*/opcache.max_accelerated_files=20000/' /etc/php/8.3/fpm/php.ini
systemctl restart php8.3-fpm

# ==========================================
# 1.6 MARIADB MEMORY TUNING
# ==========================================
echo -e "\e[34m[+] Tuning MariaDB for micro-instance memory efficiency...\e[0m"
cat <<'EOF' > /etc/mysql/mariadb.conf.d/99-stackrium.cnf
[mysqld]
innodb_buffer_pool_size = 64M
max_connections = 60
key_buffer_size = 16M
thread_cache_size = 4
host_cache_size = 0
innodb_ft_cache_size = 1600000
innodb_ft_total_cache_size = 32000000
query_cache_type = 0
query_cache_size = 0
wait_timeout = 60
interactive_timeout = 60
EOF
systemctl restart mariadb

# ==========================================
# 2. CLONE PANEL FILES
# ==========================================
echo -e "\e[34m[2/14] Downloading Stackrium Control core (Branch: $BRANCH)...\e[0m"

rm -rf /tmp/panel_temp
git clone -b "$BRANCH" "$GITHUB_REPO" /tmp/panel_temp

mkdir -p /opt/panel/config

if [ -f /tmp/panel_temp/config/public_key.pem ]; then
    cp /tmp/panel_temp/config/public_key.pem /opt/panel/config/public_key.pem
    sed -i -e 's/\r$//' /opt/panel/config/public_key.pem
fi

cp -r /tmp/panel_temp/daemon /opt/panel/
cp -r /tmp/panel_temp/scripts /opt/panel/
cp -r /tmp/panel_temp/www /opt/panel/
cp -r /tmp/panel_temp/templates /opt/panel/
cp -r /tmp/panel_temp/cli /opt/panel/

# ==========================================
# 3. SECURE LICENSE REGISTRATION
# ==========================================
echo -e "\e[34m[3/14] Registering server with Stackrium Central...\e[0m"

if [ ! -f "/opt/panel/config/public_key.pem" ]; then
    echo -e "\e[31mError: public_key.pem not found in repository. Cannot encrypt registration.\e[0m"
    exit 1
fi

# Safely construct JSON payload and encrypt with public key
JSON_PAYLOAD=$(jq -nc --arg email "$USER_EMAIL" '{email: $email}')
ENCRYPTED_PAYLOAD=$(printf '%s' "$JSON_PAYLOAD" | openssl pkeyutl -encrypt -pubin -inkey "/opt/panel/config/public_key.pem" | base64 -w 0)

RESPONSE=$(curl -fsS --max-time 20 -X POST https://stackrium.com/api/register.php --data-urlencode "payload=$ENCRYPTED_PAYLOAD" || true)
LICENSE_KEY=$(echo "$RESPONSE" | jq -r '.license_key // empty' 2>/dev/null || true)

if [ -z "$LICENSE_KEY" ]; then
    echo -e "\e[31mError: Failed to obtain license key from stackrium.com. Registration failed.\e[0m"
    echo "Response: $RESPONSE"
    exit 1
fi

echo -e "\e[32mLicense activated successfully: $LICENSE_KEY\e[0m"
echo "$LICENSE_KEY" > /opt/panel/license.key
chown root:www-data /opt/panel/license.key
chmod 640 /opt/panel/license.key

# ==========================================
# 4. SET STRICT PERMISSIONS
# ==========================================
echo -e "\e[34m[4/14] Securing file permissions...\e[0m"
mkdir -p /opt/panel/logs
mkdir -p /opt/panel/backups/databases
mkdir -p /opt/panel/backups/websites
mkdir -p /opt/panel/cli/migrations
mkdir -p /opt/panel/www/config
mkdir -p /opt/panel/www/uploads/tickets
mkdir -p /opt/panel/www/pma

echo "<?php define('PANEL_VERSION', '1.0.0'); ?>" > /opt/panel/www/version.php
chown www-data:www-data /opt/panel/www/version.php

# Provision the dynamic WAF settings state
echo '{"waf_branch": "v3.3/master"}' > /opt/panel/www/config/waf_settings.json
chown www-data:www-data /opt/panel/www/config/waf_settings.json
chmod 640 /opt/panel/www/config/waf_settings.json

chown -R www-data:www-data /opt/panel/www /opt/panel/www/uploads
chown -R root:root /opt/panel/daemon /opt/panel/scripts /opt/panel/logs /opt/panel/templates /opt/panel/cli

chmod -R 750 /opt/panel/www/uploads

# Scrub Windows CRLF characters safely (nullglob-safe via find)
find /opt/panel/scripts -maxdepth 1 -type f -name '*.sh' -exec sed -i -e 's/\r$//' {} +
find /opt/panel/daemon  -maxdepth 1 -type f -name '*.py' -exec sed -i -e 's/\r$//' {} +
find /opt/panel/cli     -maxdepth 1 -type f -name '*.php' -exec sed -i -e 's/\r$//' {} +
find /opt/panel/config  -maxdepth 1 -type f -name '*.pem' -exec sed -i -e 's/\r$//' {} +

find /opt/panel/scripts -maxdepth 1 -type f -name '*.sh' -exec chmod +x {} +
[ -f /opt/panel/daemon/worker.py ] && chmod +x /opt/panel/daemon/worker.py
[ -f /opt/panel/daemon/scheduler.py ] && chmod +x /opt/panel/daemon/scheduler.py

chgrp -R www-data /opt/panel/backups
find /opt/panel/backups -type d -exec chmod 750 {} +
find /opt/panel/backups -type f -exec chmod 640 {} +

cat <<'EOF' > /etc/sudoers.d/stackrium-waf
Defaults:www-data !syslog, !pam_session
www-data ALL=(root) NOPASSWD: /opt/panel/scripts/toggle_master_waf.sh *
EOF
chmod 440 /etc/sudoers.d/stackrium-waf

# ==========================================
# 5. INITIALIZE DATABASE
# ==========================================
echo -e "\e[34m[5/14] Bootstrapping MariaDB Environment...\e[0m"
systemctl start mariadb

DB_PASS=$(openssl rand -hex 16)
PMA_SSO_PASS=$(openssl rand -hex 24)

mysql <<EOF
CREATE DATABASE IF NOT EXISTS panel_core;
CREATE USER IF NOT EXISTS 'panel_user'@'localhost' IDENTIFIED BY '${DB_PASS}';
ALTER USER 'panel_user'@'localhost' IDENTIFIED BY '${DB_PASS}';
GRANT ALL PRIVILEGES ON panel_core.* TO 'panel_user'@'localhost';

CREATE USER IF NOT EXISTS 'pma_sso'@'localhost' IDENTIFIED BY '${PMA_SSO_PASS}';
ALTER USER 'pma_sso'@'localhost' IDENTIFIED BY '${PMA_SSO_PASS}';
GRANT ALL PRIVILEGES ON *.* TO 'pma_sso'@'localhost' WITH GRANT OPTION;
FLUSH PRIVILEGES;
EOF

mysql panel_core < /tmp/panel_temp/schema.sql

# Replace hardcoded admin123 password with a unique random password if users table exists
ADMIN_PASS=$(openssl rand -base64 18 | tr -dc 'A-Za-z0-9!@#%^*' | head -c 16)
ADMIN_HASH=$(php -r 'echo password_hash($argv[1], PASSWORD_BCRYPT);' "$ADMIN_PASS")
ADMIN_UPDATED=0
if mysql -N -s panel_core -e "SHOW TABLES LIKE 'users';" | grep -q '^users$'; then
    if mysql -N -s panel_core -e "SHOW COLUMNS FROM users LIKE 'password';" | grep -q '^password$'; then
        mysql panel_core -e "UPDATE users SET password='${ADMIN_HASH}' WHERE username='admin';" && ADMIN_UPDATED=1
    fi
fi

cat <<EOF > /opt/panel/www/config/database.php
<?php
define('DB_HOST', 'localhost');
define('DB_NAME', 'panel_core');
define('DB_USER', 'panel_user');
define('DB_PASS', '${DB_PASS}');
EOF
chown root:www-data /opt/panel/www/config/database.php
chmod 640 /opt/panel/www/config/database.php

# Replace any legacy hardcoded pma_sso password references in panel web files
grep -rlF 'Pma@Master@Key#998877' /opt/panel/www 2>/dev/null | xargs -r sed -i "s|Pma@Master@Key#998877|${PMA_SSO_PASS}|g" || true

# ==========================================
# 6. CONFIGURE PHPMYADMIN
# ==========================================
echo -e "\e[34m[6/14] Installing phpMyAdmin...\e[0m"

rm -f /tmp/pma.zip
wget -q --tries=3 --timeout=15 https://www.phpmyadmin.net/downloads/phpMyAdmin-latest-all-languages.zip -O /tmp/pma.zip || true

if [ ! -s /tmp/pma.zip ]; then
    echo -e "\e[33mWarning: wget failed. Falling back to curl...\e[0m"
    curl -fsSL --max-time 30 https://www.phpmyadmin.net/downloads/phpMyAdmin-latest-all-languages.zip -o /tmp/pma.zip
fi

if [ ! -s /tmp/pma.zip ]; then
    echo -e "\e[31mError: Failed to download phpMyAdmin archive.\e[0m"
    exit 1
fi

rm -rf /tmp/phpMyAdmin-*-all-languages
unzip -q /tmp/pma.zip -d /tmp/

mkdir -p /opt/panel/www/pma
cp -r /tmp/phpMyAdmin-*-all-languages/* /opt/panel/www/pma/
rm -rf /tmp/phpMyAdmin-*-all-languages /tmp/pma.zip

# Secure template cache folder (owned by www-data, no world-write)
mkdir -p /opt/panel/www/pma/tmp
BLOWFISH=$(openssl rand -base64 32 | tr -dc 'a-zA-Z0-9' | head -c 32)
cp /tmp/panel_temp/www/pma/config.inc.php /opt/panel/www/pma/config.inc.php
sed -i "s/'x8y9z0A1b2C3d4E5f6G7h8I9j0K1l2M3'/'${BLOWFISH}'/g" /opt/panel/www/pma/config.inc.php
sed -i "s|Pma@Master@Key#998877|${PMA_SSO_PASS}|g" /opt/panel/www/pma/config.inc.php

chown -R www-data:www-data /opt/panel/www/pma
chmod 750 /opt/panel/www/pma/tmp
chmod 640 /opt/panel/www/pma/config.inc.php

# ==========================================
# 7. CONFIGURE MODSECURITY & PURE-FTPD & BIND9
# ==========================================
echo -e "\e[34m[7/14] Configuring WAF, FTP, and DNS...\e[0m"
SERVER_IP=$(detect_public_ip)
echo -e "\e[32mDetected Public IPv4: ${SERVER_IP}\e[0m"

mkdir -p /etc/modsecurity
wget -q --tries=3 --timeout=15 -O /etc/modsecurity/modsecurity.conf \
    https://raw.githubusercontent.com/owasp-modsecurity/ModSecurity/v3/master/modsecurity.conf-recommended
wget -q --tries=3 --timeout=15 -O /etc/modsecurity/unicode.mapping \
    https://raw.githubusercontent.com/owasp-modsecurity/ModSecurity/v3/master/unicode.mapping

if [ ! -s /etc/modsecurity/modsecurity.conf ]; then
    echo -e "\e[31mError: Failed to download ModSecurity recommended configuration.\e[0m"
    exit 1
fi

# 1. Enforce active blocking and expand body limits
sed -i 's/SecRuleEngine DetectionOnly/SecRuleEngine On/' /etc/modsecurity/modsecurity.conf
sed -i 's/SecRequestBodyLimit 13107200/SecRequestBodyLimit 536870912/g' /etc/modsecurity/modsecurity.conf

# 2. Provision the custom WAF Whitelist (use REQUEST_FILENAME to prevent query-string bypass)
cat <<'EOF' > /etc/nginx/waf/whitelist.conf
SecRule REQUEST_FILENAME "@rx \.(js|css|png|jpg|jpeg|gif|ico|svg|woff|woff2|ttf|txt)$" "id:1001,phase:1,pass,nolog,ctl:ruleEngine=Off"
SecRule REQUEST_FILENAME "@beginsWith /filemanager/" "id:1002,phase:1,pass,nolog,ctl:ruleEngine=DetectionOnly"
EOF

# 3. Inject Includes idempotently (Whitelist FIRST, then Core Rules)
append_if_missing 'Include /etc/nginx/waf/whitelist.conf' /etc/modsecurity/modsecurity.conf
append_if_missing 'Include /usr/share/modsecurity-crs/owasp-crs.load' /etc/modsecurity/modsecurity.conf

# 4. Patch OWASP CRS includes
find /usr/share/modsecurity-crs/ -type f -exec sed -i 's/IncludeOptional/Include/g' {} +
apt-mark hold modsecurity-crs

# Generate initial self-signed SSL cert (used by Nginx Panel & Pure-FTPd TLS)
mkdir -p /etc/ssl/private /etc/ssl/certs
openssl req -x509 -nodes -days 3650 -newkey rsa:2048 \
    -keyout /etc/ssl/private/mypanel-selfsigned.key \
    -out /etc/ssl/certs/mypanel-selfsigned.crt \
    -subj "/C=IN/ST=UP/L=City/O=Stackrium/CN=${SERVER_IP}" >/dev/null 2>&1
chmod 600 /etc/ssl/private/mypanel-selfsigned.key

# Provision initial Pure-FTPd TLS certificate so TLS=1 works immediately
cat /etc/ssl/private/mypanel-selfsigned.key /etc/ssl/certs/mypanel-selfsigned.crt > /etc/ssl/private/pure-ftpd.pem
chmod 600 /etc/ssl/private/pure-ftpd.pem

ln -sf /etc/pure-ftpd/conf/PureDB /etc/pure-ftpd/auth/50pure
echo 'yes' > /etc/pure-ftpd/conf/ChrootEveryone
echo '40000 50000' > /etc/pure-ftpd/conf/PassivePortRange
echo "$SERVER_IP" > /etc/pure-ftpd/conf/ForcePassiveIP
touch /etc/pure-ftpd/pureftpd.passwd
pure-pw mkdb
echo 'yes' > /etc/pure-ftpd/conf/VerboseLog
echo '1' > /etc/pure-ftpd/conf/TLS
systemctl restart pure-ftpd

mkdir -p /etc/bind/zones
chown bind:bind /etc/bind/zones

echo -e "\e[34m[+] Resolving local DNS Port 53 conflicts...\e[0m"
mkdir -p /etc/systemd/resolved.conf.d
cat <<'EOF' > /etc/systemd/resolved.conf.d/stackrium-dns.conf
[Resolve]
DNSStubListener=no
EOF
systemctl restart systemd-resolved
rm -f /etc/resolv.conf
ln -sf /run/systemd/resolve/resolv.conf /etc/resolv.conf

# Verify outbound DNS still works; add fallback resolvers if stub removal broke it
if ! getent hosts stackrium.com >/dev/null 2>&1; then
    echo -e "\e[33mWarning: Outbound DNS resolution degraded after disabling stub listener. Applying fallback nameservers...\e[0m"
    rm -f /etc/resolv.conf
    printf "nameserver 1.1.1.1\nnameserver 8.8.8.8\n" > /etc/resolv.conf
fi

echo -e "\e[34m[+] Configuring BIND9 for Public Access...\e[0m"
cat <<'EOF' > /etc/bind/named.conf.options
options {
        directory "/var/cache/bind";

        // Listen on all IPv4 interfaces
        listen-on { any; };

        // Listen on all IPv6 interfaces
        listen-on-v6 { any; };

        // Allow anyone on the internet to query your DNS server
        allow-query { any; };

        // SECURITY WARNING: Do NOT enable recursion on a public authoritative server!
        recursion no;
};
EOF

systemctl restart bind9

# ==========================================
# 8. CONFIGURE NGINX & SSL
# ==========================================
echo -e "\e[34m[8/14] Provisioning Nginx, SSL, and Custom Errors...\e[0m"

sed -i 's/# server_tokens off;/server_tokens off;/g' /etc/nginx/nginx.conf

echo -e "\e[34m[+] Configuring Native JSON Logging for Nginx...\e[0m"
cat <<'EOF' > /etc/nginx/conf.d/stackrium_logging.conf
# Stackrium Native JSON Access Logs (Optimized for low-RAM parsing)
log_format json_access escape=json
'{'
  '"time": "$time_iso8601",'
  '"ip": "$remote_addr",'
  '"method": "$request_method",'
  '"uri": "$request_uri",'
  '"status": "$status",'
  '"size": "$body_bytes_sent",'
  '"user_agent": "$http_user_agent"'
'}';
EOF

mkdir -p /var/www/stackrium_errors
cp /tmp/panel_temp/www/errors/*.html /var/www/stackrium_errors/ 2>/dev/null || true

chown -R www-data:www-data /var/www/stackrium_errors
find /var/www/stackrium_errors -type f -exec chmod 644 {} +
chmod 755 /var/www/stackrium_errors

rm -f /var/www/html/index.nginx-debian.html /var/www/html/index.html
cp /opt/panel/templates/index.html /var/www/html/index.html
chown www-data:www-data /var/www/html/index.html
chmod 644 /var/www/html/index.html

cat <<'EOF' > /etc/nginx/snippets/stackrium-errors.conf
fastcgi_intercept_errors on;
error_page 403 /stackrium_403.html;
error_page 404 /stackrium_404.html;
error_page 500 502 504 /stackrium_50x.html;
error_page 503 /stackrium_suspended.html;
location = /stackrium_403.html { root /var/www/stackrium_errors; allow all; internal; }
location = /stackrium_404.html { root /var/www/stackrium_errors; allow all; internal; }
location = /stackrium_50x.html { root /var/www/stackrium_errors; allow all; internal; }
location = /stackrium_suspended.html { root /var/www/stackrium_errors; allow all; internal; }
EOF

cat <<'EOF' > /etc/nginx/snippets/domain-suspended.conf
error_page 503 @suspended;
return 503;
location @suspended {
    root /var/www/stackrium_errors;
    rewrite ^(.*)$ /stackrium_suspended.html break;
    allow all;
}
EOF

echo -e "\e[34m[+] Provisioning Layer-7 Botnet Defense...\e[0m"
cat <<'EOF' > /etc/nginx/snippets/block-bots.conf
# Stackrium Global Botnet Drop Rules
# Instantly drops connections for known toxic vulnerability scanners
location ~* (\.env|phpunit|eval-stdin\.php|wp_filemanager\.php|\.git\/config) {
    return 444;
}
EOF

echo -e "\e[34m[+] Configuring Hardened Sudoers Bridges...\e[0m"
# Safe SSL certificate inspection wrapper (prevents arbitrary openssl flag abuse)
cat <<'EOF' > /opt/panel/scripts/inspect_ssl.sh
#!/bin/bash
set -euo pipefail
CERT_PATH="${1:-}"
# Allow only valid certificate paths under /etc/letsencrypt/live/ or /etc/ssl/certs/
REAL_PATH=$(realpath -m "$CERT_PATH")
if [[ "$REAL_PATH" != /etc/letsencrypt/live/* && "$REAL_PATH" != /etc/ssl/certs/* ]]; then
    echo "Error: Certificate path not permitted." >&2
    exit 1
fi
if [ ! -f "$REAL_PATH" ]; then
    echo "Error: Certificate file not found." >&2
    exit 1
fi
exec /usr/bin/openssl x509 -in "$REAL_PATH" -noout -dates -subject -issuer
EOF
chown root:root /opt/panel/scripts/inspect_ssl.sh
chmod 750 /opt/panel/scripts/inspect_ssl.sh

cat <<'EOF' > /etc/sudoers.d/stackrium-ssl
Defaults:www-data !syslog, !pam_session
www-data ALL=(root) NOPASSWD: /opt/panel/scripts/inspect_ssl.sh *
EOF
chmod 440 /etc/sudoers.d/stackrium-ssl

cat <<'EOF' > /etc/sudoers.d/stackrium-redis
Defaults:www-data !syslog, !pam_session
www-data ALL=(root) NOPASSWD: /bin/systemctl restart redis-server
EOF
chmod 440 /etc/sudoers.d/stackrium-redis

cp /tmp/panel_temp/nginx-default.conf /etc/nginx/sites-available/default

mkdir -p /etc/nginx/stackrium/redirects
mkdir -p /etc/nginx/stackrium/mimes
mkdir -p /etc/nginx/stackrium/hotlink
mkdir -p /etc/nginx/conf.d/domains
chown -R root:root /etc/nginx/stackrium
chmod -R 755 /etc/nginx/stackrium

echo -e "\e[34m[+] Provisioning Certbot FTP SSL Hook...\e[0m"
mkdir -p /etc/letsencrypt/renewal-hooks/deploy/

cat <<'EOF' > /etc/letsencrypt/renewal-hooks/deploy/update-ftp-ssl.sh
#!/bin/bash
# Check if the renewed certificate includes the Master Panel domain
PANEL_DOMAIN=$(mysql -N -s -e "SELECT setting_value FROM panel_core.settings WHERE setting_key='panel_domain' LIMIT 1;" 2>/dev/null || true)

if [ -n "$PANEL_DOMAIN" ] && [[ " ${RENEWED_DOMAINS:-} " == *" ${PANEL_DOMAIN} "* ]]; then
    cat "/etc/letsencrypt/live/${PANEL_DOMAIN}/privkey.pem" "/etc/letsencrypt/live/${PANEL_DOMAIN}/fullchain.pem" > /etc/ssl/private/pure-ftpd.pem
    chmod 600 /etc/ssl/private/pure-ftpd.pem
    systemctl restart pure-ftpd
fi
EOF
chmod +x /etc/letsencrypt/renewal-hooks/deploy/update-ftp-ssl.sh

echo -e "\e[34m[+] Provisioning Certbot Mail SSL Hook...\e[0m"
cat <<'EOF' > /etc/letsencrypt/renewal-hooks/deploy/update-mail-ssl.sh
#!/bin/bash
# If the renewed domain includes "mail.", restart installed mail services
if [[ "${RENEWED_DOMAINS:-}" == *"mail."* ]]; then
    systemctl is-active --quiet postfix && systemctl restart postfix
    systemctl is-active --quiet dovecot && systemctl restart dovecot
fi
EOF
chmod +x /etc/letsencrypt/renewal-hooks/deploy/update-mail-ssl.sh

echo -e "\e[34m[+] Provisioning Temporary IP Routing Map...\e[0m"
touch /etc/nginx/stackrium_tenant_map.conf
chown root:root /etc/nginx/stackrium_tenant_map.conf
chmod 644 /etc/nginx/stackrium_tenant_map.conf

cat <<'EOF' > /etc/nginx/conf.d/tenant_mapping.conf
# 1. Extract the domain from the Temporary IP URL
map $request_uri $extracted_domain {
    ~^/~([^/]+)/  $1;
    default       "";
}

# 2. Find the Linux Username that owns the domain
map $extracted_domain $tenant_user {
    default "nobody";
    include /etc/nginx/stackrium_tenant_map.conf;
}
EOF

echo "client_max_body_size 512M;" > /etc/nginx/conf.d/stackrium_limits.conf

# Disable default Ubuntu GZIP before applying Stackrium's GZIP
sed -i 's/gzip on;/# gzip on;/g' /etc/nginx/nginx.conf

cat <<'EOF' > /etc/nginx/conf.d/gzip.conf
gzip on;
gzip_comp_level 5;
gzip_min_length 256;
gzip_proxied any;
gzip_vary on;
gzip_types text/plain text/css application/json application/javascript text/xml application/xml application/xml+rss text/javascript;
open_file_cache max=5000 inactive=20s;
open_file_cache_valid 30s;
open_file_cache_min_uses 2;
open_file_cache_errors on;
EOF

nginx -t
systemctl restart nginx

# ==========================================
# 9. INSTALL & SECURE REDIS CACHE
# ==========================================
echo -e "\e[34m[9/14] Provisioning Redis In-Memory Cache...\e[0m"
apt-get install -y redis-server php8.3-redis
REDIS_PASS=$(openssl rand -hex 16)
sed -i "s/^#* *requirepass .*/requirepass ${REDIS_PASS}/" /etc/redis/redis.conf
append_if_missing 'maxmemory 128mb' /etc/redis/redis.conf
append_if_missing 'maxmemory-policy allkeys-lru' /etc/redis/redis.conf
systemctl restart redis-server
systemctl enable redis-server

# Reload PHP 8.3-FPM so php8.3-redis extension is active
systemctl restart php8.3-fpm

mkdir -p /opt/panel/www/config
cat <<EOF > /opt/panel/www/config/redis.php
<?php
define('REDIS_HOST', '127.0.0.1');
define('REDIS_PORT', 6379);
define('REDIS_PASS', '${REDIS_PASS}');
EOF

chown root:www-data /opt/panel/www/config/redis.php
chmod 640 /opt/panel/www/config/redis.php

# ==========================================
# 10. START PYTHON TASK DAEMON
# ==========================================
echo -e "\e[34m[10/14] Initializing Background Queue Worker...\e[0m"
sed -i "s/YOUR_SECURE_PASSWORD/${DB_PASS}/g" /opt/panel/daemon/worker.py
sed -i "s/YOUR_DB_PASSWORD/${DB_PASS}/g" /opt/panel/daemon/scheduler.py

cp /tmp/panel_temp/panel-daemon.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable panel-daemon
systemctl start panel-daemon

echo -e "\e[34m[+] Configuring System Cron Jobs...\e[0m"

cat <<'EOF' > /etc/cron.d/stackrium-core
# Stackrium Control Automated Tasks
# --------------------------------------------------
# Run Python scheduler every hour
0 * * * * root /usr/bin/python3 /opt/panel/daemon/scheduler.py >> /opt/panel/logs/scheduler.log 2>&1

# Telemetry Heartbeat (2:00 AM)
0 2 * * * root /bin/bash /opt/panel/scripts/heartbeat.sh > /dev/null 2>&1

# Update WAF Rules (3:00 AM)
0 3 * * * root /opt/panel/scripts/waf_updater.sh > /dev/null 2>&1

# Auto-Update Engine (4:00 AM)
0 4 * * * root /usr/bin/php /opt/panel/cli/auto_update.php >> /opt/panel/logs/auto_update.log 2>&1

# Update Cloudflare Proxy IPs (Sunday at 5:00 AM)
0 5 * * 0 root /bin/bash /opt/panel/scripts/update_cdn_ips.sh > /dev/null 2>&1
EOF

chmod 644 /etc/cron.d/stackrium-core
systemctl restart cron

echo -e "\e[34m[+] Configuring Sudoers Bridge for Heartbeat & Updater...\e[0m"
cat <<'EOF' > /etc/sudoers.d/stackrium-heartbeat
Defaults:www-data !syslog, !pam_session
www-data ALL=(root) NOPASSWD: /bin/bash /opt/panel/scripts/heartbeat.sh
EOF
chmod 440 /etc/sudoers.d/stackrium-heartbeat

cat <<'EOF' > /etc/sudoers.d/stackrium-updater
Defaults:www-data !syslog, !pam_session
www-data ALL=(root) NOPASSWD: /bin/bash /opt/panel/scripts/updater.sh *
EOF
chmod 440 /etc/sudoers.d/stackrium-updater

# ==========================================
# 11. CONFIGURE UFW FIREWALL
# ==========================================
echo -e "\e[34m[11/14] Securing perimeter...\e[0m"

# Detect active SSH port(s) to prevent accidental lockout
SSH_PORTS=$(sshd -T 2>/dev/null | awk '/^port / {print $2}' || true)
if [ -n "${SSH_CONNECTION:-}" ]; then
    ACTIVE_SSH_PORT=$(echo "$SSH_CONNECTION" | awk '{print $4}')
    SSH_PORTS="${SSH_PORTS} ${ACTIVE_SSH_PORT}"
fi
SSH_PORTS=$(echo "${SSH_PORTS:-22}" | tr ' ' '\n' | sort -u)

for port in $SSH_PORTS; do
    if [[ "$port" =~ ^[0-9]+$ ]]; then
        ufw allow "${port}/tcp"
    fi
done

ufw allow 80/tcp
ufw allow 443/tcp
ufw allow 7443/tcp
ufw allow 21/tcp
ufw allow 20/tcp
ufw allow 40000:50000/tcp
ufw allow 53/tcp
ufw allow 53/udp
ufw --force enable

[ -x /opt/panel/scripts/sync_firewall.sh ] && /opt/panel/scripts/sync_firewall.sh

# ==========================================
# 12. CONFIGURE FAIL2BAN ACTIVE DEFENSE
# ==========================================
echo -e "\e[34m[12/14] Configuring Fail2ban Intrusion Prevention...\e[0m"
cat <<'EOF' > /etc/fail2ban/filter.d/Stackrium.conf
[Definition]
failregex = ^.*Stackrium Auth Failed:.*IP: <HOST>.*$
ignoreregex =
EOF

cat <<'EOF' > /etc/fail2ban/filter.d/stackrium-bots.conf
[Definition]
# Matches our custom json_access format looking for IP and Status 444
failregex = "ip":\s*"<HOST>",.*"status":\s*"444"
ignoreregex =
EOF

cat <<'EOF' > /etc/fail2ban/filter.d/stackrium-wp.conf
[Definition]
failregex = "ip":\s*"<HOST>",.*"method":\s*"POST",.*"uri":\s*".*(wp-login\.php|xmlrpc\.php)"
ignoreregex =
EOF

cat <<'EOF' > /etc/fail2ban/filter.d/stackrium-waf.conf
[Definition]
failregex = \[client <HOST>\] ModSecurity: Access denied
ignoreregex =
EOF

POSTFIX_ENABLED="false"
DOVECOT_ENABLED="false"
[ -f /var/log/mail.log ] && command -v postfix >/dev/null 2>&1 && POSTFIX_ENABLED="true"
[ -f /var/log/mail.log ] && command -v dovecot >/dev/null 2>&1 && DOVECOT_ENABLED="true"

cat <<EOF > /etc/fail2ban/jail.local
[DEFAULT]
usedns    = no
bantime   = 2h
findtime  = 15m
maxretry  = 3
banaction = ufw

[sshd]
enabled  = true
port     = ssh
logpath  = %(sshd_log)s
backend  = %(sshd_backend)s
maxretry = 3

[pure-ftpd]
enabled  = true
port     = ftp
filter   = pure-ftpd
backend  = systemd
maxretry = 5

[postfix-sasl]
enabled      = ${POSTFIX_ENABLED}
port         = smtp,465,submission
filter       = postfix[mode=auth]
logpath      = /var/log/mail.log
allowmissing = yes
maxretry     = 5

[dovecot]
enabled      = ${DOVECOT_ENABLED}
port         = pop3,pop3s,imap,imaps,submission,465,sieve
filter       = dovecot
logpath      = /var/log/mail.log
allowmissing = yes
maxretry     = 5

[stackrium]
enabled  = true
port     = 7443
filter   = Stackrium
logpath  = /opt/panel/logs/auth.log
backend  = polling
maxretry = 5

[stackrium-bots]
enabled      = true
port         = http,https
filter       = stackrium-bots
logpath      = /home/*/web/*/logs/access.log
allowmissing = yes
backend      = polling
maxretry     = 2
findtime     = 10m
bantime      = 24h

[stackrium-wp]
enabled      = true
port         = http,https
filter       = stackrium-wp
logpath      = /home/*/web/*/logs/access.log
allowmissing = yes
backend      = polling
maxretry     = 10
findtime     = 10m
bantime      = 2h

[stackrium-waf]
enabled      = true
port         = http,https
filter       = stackrium-waf
logpath      = /home/*/web/*/logs/error.log
allowmissing = yes
backend      = polling
maxretry     = 3
findtime     = 10m
bantime      = 24h

[recidive]
enabled  = true
filter   = recidive
logpath  = /var/log/fail2ban.log
backend  = polling
maxretry = 3
findtime = 1d
bantime  = 1w
EOF

touch /opt/panel/logs/auth.log
chown www-data:www-data /opt/panel/logs/auth.log
chmod 660 /opt/panel/logs/auth.log

cat <<'EOF' > /etc/sudoers.d/stackrium-fail2ban
Defaults:www-data !syslog, !pam_session
www-data ALL=(root) NOPASSWD: /usr/bin/fail2ban-client status, /usr/bin/fail2ban-client status *
EOF
chmod 440 /etc/sudoers.d/stackrium-fail2ban

systemctl restart fail2ban
systemctl enable fail2ban

# ==========================================
# 13. OPTIMIZE SYSTEM JOURNAL LOGGING
# ==========================================
echo -e "\e[34m[13/14] Capping System Logs to prevent CPU/Disk exhaustion...\e[0m"
sed -i 's/^#*SystemMaxUse=.*/SystemMaxUse=200M/g' /etc/systemd/journald.conf
systemctl restart systemd-journald

# ==========================================
# 14. CONFIGURE CLI & SERVER BRANDING
# ==========================================
echo -e "\e[34m[14/14] Installing Stackrium CLI and Branding...\e[0m"
chmod +x /opt/panel/cli/stackrium
ln -sf /opt/panel/cli/stackrium /usr/local/bin/stackrium

chmod -x /etc/update-motd.d/* 2>/dev/null || true
rm -f /etc/motd

cat <<'EOF' > /etc/update-motd.d/01-stackrium
#!/bin/bash
echo -e "\e[33m"
echo "     .d0000b.  000                      000              000                        "
echo "    d00P  Y00b 000                      000              000                        "
echo "    Y00b.      000                      000                                         "
echo "     'Y000b.   000000  0000b.   .d0000b 000  000 000d000 000 000  000 00000b.d00b.  "
echo "        'Y00b. 000        '00b d00P'    000 .0P  000P'   000 000  000 000 '000 '00b "
echo "          '000 000    .d000000 000      0000K    000     000 000  000 000  000  000 "
echo "    Y00b  d00P Y00b.  000  000 Y00b.    000 '0b  000     000 Y00b 000 000  000  000 "
echo "     'Y0000P'   'Y000 'Y000000  'Y0000P 000  000 000     000  'Y00000 000  000  000 "
echo -e "\e[34m"
echo "                        00Y00                     00                     00   "
echo "                        0' .000. '0                     00                     00   "
echo "                        0  00000oo0 .d0000b. 00d000b. d0000P 00d000b. .d0000b. 00   "
echo "                        0  00000000 00'  '00 00'  '00   00   00'  '00 00'  '00 00   "
echo "                        0. '000' .0 00.  .00 00    00   00   00       00.  .00 00   "
echo "                        00.......d0 '00000P' 00    00   00   00       '00000P' 00   "
echo -e "\e[0m"
echo -e "\e[1m Welcome to Stackrium Control\e[0m"
echo -e "\e[1m Enterprise Cloud Server Management\e[0m"
echo -e " ----------------------------------------------"
echo -e " \e[32mSystem:\e[0m $(lsb_release -d -s)"
echo -e " \e[32mKernel:\e[0m $(uname -r)"
echo -e " \e[1mAccess:\e[0m Type \e[31msudo stackrium login\e[0m to access the web interface."
echo ""
EOF

chmod +x /etc/update-motd.d/01-stackrium
rm -rf /tmp/panel_temp

echo -e "\e[34m[+] Performing initial Update & Telemetry Sync...\e[0m"
/bin/bash /opt/panel/scripts/heartbeat.sh || true

# ==========================================
# COMPLETE
# ==========================================
echo -e "\e[32m=========================================================\e[0m"
echo -e "\e[32m🎉 Stackrium Control Installation Complete! \e[0m"
echo -e "\e[32m=========================================================\e[0m"
echo -e "Your server is now locked down and running securely on Port 7443."
echo -e ""
echo -e "Login URL: \e[1mhttps://${SERVER_IP}:7443\e[0m"
echo -e "Username:  \e[1madmin\e[0m"
if [ "$ADMIN_UPDATED" -eq 1 ]; then
    echo -e "Password:  \e[1m${ADMIN_PASS}\e[0m  (SAVE THIS NOW - generated randomly)"
else
    echo -e "Password:  \e[1madmin123\e[0m  (CHANGE IMMEDIATELY after first login)"
fi
echo -e ""
echo -e "Access the CLI by running:\e[31m sudo stackrium login\e[0m in the Terminal."
echo -e ""
echo -e "IMPORTANT: You will see a 'Not Private' warning because the"
echo -e "initial certificate is self-signed. Click 'Advanced' to bypass it."
echo -e "Once logged in, use 'System Settings' to secure the panel with a domain!"
echo -e "\e[32m=========================================================\e[0m"
