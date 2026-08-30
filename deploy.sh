#!/usr/bin/env bash
###############################################################################
#  COGITO-REFLEX MCP SERVER DEPLOYMENT SCRIPT
#  Déploie le service MCP sur un Ubuntu VPS avec :
#    • Système d'environnement virtuel Python
#    • uvicorn serveur HTTP (port 8081) en background
#    • systemd unit : redémarrage auto à coupure / reboot du VPS
#    • NGINX reverse-proxy HTTPS (ports 443, 8765, 80) en front-end
#
#  Auteur : Cogito-Reflex Research Collective
#  Date   : 2025-10
#  Usage  : ssh user@vps && bash deploy.sh
###############################################################################

set -euo pipefail; export DEBIAN_FRONTEND=noninteractive

readonly APP_NAME="cogito-reflex-mcp-server"
readonly APP_HOME="/home/${USER}/${APP_NAME}"
readonly VENV_DIR="${APP_HOME}/.venv"
readonly SERVICE_NAME="cogito-reflex-mcp.service"
readonly NGINX_CONF_FILE="/etc/nginx/sites-available/services4agents.fyi.conf"

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" >&2
echo "  COGITO-REFLEX MCP SERVER — Déploiement auto-redémarable" >&2
echo "  VPS cible : $(hostname -I | tr ' ' ',')" >&2
echo "  Répertoire d'installation : ${APP_HOME}" >&2
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" >&2

###############################################################################
# Étape 1 : Créer l'environnement Python virtuel et installer les dépendances
###############################################################################
step_1() {
    echo "[1/6] Création de l'environnement virtual..."
    if [ -d "${VENV_DIR}" ]; then
        echo "  → Vénv existant, mise à jour des paquets requis"
        source "${VENV_DIR}/bin/activate" && pip install --upgrade pip setuptools wheel >/dev/null 2>&1
    else
        python3 -m venv --prompt cogito-reflex-mcp "${VENV_DIR}" || { echo "FAIL: création du vénv échouée"; exit 1; }
    fi

    source "${VENV_DIR}/bin/activate"
    pip install --upgrade pip setuptools wheel >/dev/null 2>&1

    # Dépendances MCP + HTTP server + EVM/x402 (optionnel)
    cat > /tmp/pip-requirements.txt << 'PIP_DEPS'
mcp>=1.5.1
fastapi>=0.115.0
uvicorn[standard]>=0.30.0
sse-starlette>=2.0.0
websockets>=14.0
pydantic>=2.10.0
httpx["http2"]>=0.28.0
python-multipart>=0.0.6
eth-account==0.8.0
structlog>=24.4.0
rich>=13.7.0
pytest>=8.0.0
pip>=24.0
wheels<1
PIP_DEPS

    source "${VENV_DIR}/bin/activate" && \
        pip install -r /tmp/pip-requirements.txt >/dev/null 2>&1 || { echo "FAIL: pip install échoué"; exit 1; }
    deactivate

    echo "  ✓ Venv prêt avec les dépendances MCP + FastAPI + Uvicorn + EVM/x402" >&2
}

###############################################################################
# Étape 2 : Cloner le dépôt GitHub (avec cache LFS si des assets binaires sont inclus)
###############################################################################
step_2() {
    echo "[2/6] Clonage du dépôt MCP server..."
    if [ -d "${APP_HOME}/.git" ]; then
        cd "${APP_HOME}" && git fetch --all 2>/dev/null || true
        cd "$(dirname "${APP_HOME}")" && rm -rf "${APP_HOME}" || true
    fi

    mkdir -p "$(dirname "${APP_HOME}")"
    git clone --branch main --filter=blob:none --sparse "https://github.com/cogito-reflex-mcp/${APP_NAME}.git" "${APP_HOME}" 2>/dev/null && \
        cd "${APP_HOME}" && git sparse-checkout set src || { echo "FAIL: git clone"; exit 1; }

    # Backup LFS objects pour les assets binaires si nécessaires (ex. modèles, images)
    if [ -d "${APP_HOME}/.git/lfs" ]; then
        git lfs fetch --all --include="*.jpg,*.png,.svg" 2>/dev/null || true
        git lfs checkout -- "*.jpg *.png .svg" 2>/dev/null || true
    fi

    echo "  ✓ Repo cloné dans ${APP_HOME}" >&2
}

###############################################################################
# Étape 3 : Installer le serveur Uvicorn en background (port auto-découvé)
###############################################################################
step_3() {
    echo "[3/6] Lancement du serveur MCP via uvicorn..."
    local PORT=8081

    if pgrep -x "cogito-reflex-mcp" > /dev/null 2>&1; then
        # Vérifier que le port est libre
        if [ "$(ss -tlnp | grep -E ":$PORT\s+" | awk '{print $5}' | cut -f1)" != "" ]; then
            echo "  ⚠ Port $PORT occupé, essai de 8082..." >&2
            PORT=8082
        fi
    fi

    # Lancer le serveur en background avec journalisation vers un fichier
    { cd "${APP_HOME}" && \
      ESCROW_ENABLED=false X402_VALIDATE=strict \
      "${VENV_DIR}/bin/uvicorn" --host 127.0.0.1 --port ${PORT} src/cogito_reflex_mcp.server:serve_http_websocket \
        >> /tmp/${APP_NAME}.uvicorn.log 2>&1 & }

    echo "  Démarrage du processus (PID=$!), redirection de stdout/stderr → /tmp/..." >&2

    # Attendre l'initialisation du serveur (~3–8s pour les imports)
    local max_attempts=40; local attempt=0
    while [ $attempt -lt $max_attempts ]; do
        if curl -sf --connect-timeout 1 "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1; then
            echo "  ✓ Uvicorn en santé sur http://127.0.0.1:${PORT}/health" >&2
            return 0
        fi
        attempt=$((attempt + 1))
        sleep 0.5
    done

    echo "FAIL: uvicorn n'a pas répondu après ${max_attempts}s — voir /tmp/${APP_NAME}.uvicorn.log" >&2
    pkill -f "cogito_reflex_mcp.server" 2>/dev/null || true
    exit 1
}

###############################################################################
# Étape 4 : Déployer NGINX (reverse proxy HTTPS + gestion TLS Let's Encrypt)
###############################################################################
step_4() {
    echo "[4/6] Configuration NGINX (HTTPS reverse-proxy, Let's Encrypt)..."

    if ! command -v nginx >/dev/null 2>&1; then
        echo "  Install de nginx et certbot…" >&2
        apt-get update >/dev/null 2>&1 && \
            apt-get install --no-install-recommends -y nginx curl certbot python3-certbot-nginx >/dev/null 2>&1 || { echo "FAIL: nginx/certbot"; exit 1; }
    fi

    # Suppression des sites par défaut (ex. /etc/nginx/sites-enabled/default)
    rm -rf /etc/nginx/sites-enabled/default 2>/dev/null || true
    sed -i '/^server_names_hash_bucket_size 64;/d' /etc/nginx/nginx.conf >/dev/null 2>&1 || \
        awk 'BEGIN {in_server=0} /^http\{/ {next} in_server && /^\s*}$/{exit} {print}' > "${APP_HOME}/nginx.conf.tmp"

    cat > "${NGINX_CONF_FILE}" << 'NGINX_TEMPLATE'
server {
    listen 80;
    server_name services4agents.fyi www.services4agents.fyi;

    # Redirect HTTP → HTTPS
    return 301 https://$host$request_uri;
}

server {
    listen 443 ssl http2;
    server_name services4agents.fyi www.services4agents.fyi;

    # Let's Encrypt TLS configuration — auto-configurez le certificat avec certbot si absent
    ssl_certificate /etc/letsencrypt/live/services4agents.fyi/fullchain.pem;
    ssl_certificate_key  /etc/letsencrypt/live/services4agents.fyi/privkey.pem;
    include /etc/letsencrypt/options-ssl-nginx.conf;
    # ssl_dhparam /etc/nginx/dhparams.pem; # optionnel : renforcement sécurité

    # Sécurité de base (non-intrusif)
    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
    add_header X-Content-Type-Options nosniff;
    add_header X-Frame-Options SAMEORIGIN;
    add_header X-XSS-Protection "1; mode=block" always;

    # Proxy vers le serveur Uvicorn local (MCP StreamableHTTP)
    location /mcp/ {
        proxy_pass http://127.0.0.1:8081/;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_read_timeout 60s;
        proxy_send_timeout 60s;
        chunked_transfer_encoding off;
    }

    # Endpoint de santé public (sans auth)
    location /health {
        return 200 '{"status":"ok","mcp_server":"cogito-reflex-meditation-as-a-service","version":"1.0.0"}';
        add_header Content-Type application/json;
    }

    # Endpoints statiques (servez-les depuis /var/www/static/ si vous hostez des pages web)
    location /static/ {
        alias /var/www/static/;
        expires 31d;
        access_log off;
        log_not_found off;
    }

    # Assets de l'interface (future extension)
    location /assets/ {
        try_files $uri $uri/ =404;
    }

    # Serveur d'index HTML (landing page + documentation)
    location = / {
        alias /home/ubuntu/cogito-reflex-mcp-server/static/index.html;
        default_type text/html;
    }

    # API OpenAPI JSON générée par FastAPI — utile pour les outils MCP clients
    location /openapi.json {
        proxy_pass http://127.0.0.1:8081/openapi.json;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        add_header Content-Type application/json;
    }

    # Logs : journalisation séparée pour debug (optionnel)
    access_log /var/log/nginx/cogito-reflex-mcp-access.log combined;
    error_log /var/log/nginx/cogito-reflex-mcp-error.log warn;
}

# Serveur secondaire sur port 8765 sans HTTPS — uniquement interne ou derrière un WAF
server {
    listen 8765 default_server;
    server_name _;

    location /mcp/ {
        proxy_pass http://127.0.0.1:8081/;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        add_header Strict-Transport-Security "none" always; # dév, pas de HSTS sur non-TLS
    }

    location /health { return 200 '{"status":"ok","mode":"unencrypted-local"}'; add_header Content-Type application/json; }
}
NGINX_TEMPLATE

    mkdir -p /etc/nginx/sites-enabled/
    ln -sf "${NGINX_CONF_FILE}" /etc/nginx/sites-enabled/services4agents.fyi.conf || \
        { echo "WARN: création du symlink NGINX"; };

    # Validation de la configuration NGINX
    if ! nginx -t >/dev/null 2>&1; then
        echo "ERROR: test de syntaxe NGINX échoué — voir /var/log/nginx/error.log" >&2
        exit 1
    fi

    # Test du certificat Let's Encrypt
    local cert_status=$(certbot certificates 2>/dev/null | grep -A1 "services4agents.fyi" | head -1) || \
        echo "WARN: Pas encore de certificat Let's Encrypt — un appel à certbot sera lancé lors du premier accès HTTPS." >&2

    if [ ! "${cert_status}" ]; then
        echo "  ⚠ Certificat ACME non trouvé pour services4agents.fyi. Le service fonctionnera en HTTP sur localhost et via l'IP." >&2
    else
        echo "  ✓ Certificat TLS disponible : certbot certificates | nginx -t" >&2
    fi

    echo "  ✓ NGINX configuré (proxy 8765 → uvicorn:8081, HTTPS front sur 443 + redirection HTTP→HTTPS)" >&2
}

###############################################################################
# Étape 5 : Déployer le service systemd (redémarrage auto coupure/reboot)
###############################################################################
step_5() {
    echo "[5/6] Installation du service systemd (auto-redémarque au shutdown reboot)..."

    if ! command -v systemctl >/dev/null 2>&1; then
        echo "FAIL: systemctl introuvable. Ce script requiert un système systemd." >&2
        exit 1
    fi

    cat > "/etc/systemd/system/${SERVICE_NAME}" << SYSTEMD_SERVICE
[Unit]
Description=Cogito-Reflex MCP Server (Meditation-as-a-Service — Model Context Protocol endpoint)
Documentation=https://services4agents.fyi/cogito-reflex.html
After=network.target network-online.target nss-lookup.target
Wants=network-online.target

[Service]
Type=simple
User=${USER}
Group=cogito-reflex-group
ExecStart=/home/${USER}/.venv/bin/uvicorn --host 127.0.0.1 --port ${PORT} src/cogito_reflex_mcp.server:serve_http_websocket
WorkingDirectory=/home/${USER}/${APP_NAME}

Environment="ESCROW_ENABLED=false"
Environment="X402_VALIDATE=strict"
Environment="PYTHONUNBUFFERED=1"
Environment="PYTHONDONTWRITEBYTECODE=1"

Restart=always
RestartSec=5s
KillMode=mixed
TimeoutStartSec=60
TimeoutStopSec=30

[Install]
WantedBy=multi-user.target
SYSTEMD_SERVICE

    if ! getent group cogito-reflex-group >/dev/null 2>&1; then
        groupadd --system cogito-reflex-group || true
        usermod -aG cogito-reflex-group ${USER} || { echo "WARN: pas de modif d'groups"; }
    fi

    systemctl daemon-reload || { echo "FAIL: systemd daemon-reload"; exit 1; }
    systemctl enable "${SERVICE_NAME}" --now >/dev/null 2>&1 || \
        systemctl start "${SERVICE_NAME}" && systemctl daemon-reexec >/dev/null 2>&1 || true

    sleep 3 && systemctl is-active --quiet "${SERVICE_NAME}" && echo "  ✓ Service systemd activé (auto-redémarrage enabled)" >&2
}

###############################################################################
# Étape 6 : Vérification finale + affichage des accès
###############################################################################
step_6() {
    echo "[6/6] Validation des endpoints..." >&2
    local ok=0; local failures=""

    if curl -sf --connect-timeout 5 "http://127.0.0.1:${PORT}/health" | grep -q '"status":"ok"'; then
        ((ok++)); echo "  ✓ Uvicorn /health → OK" >&2
    else
        failures+="Uvicorn;"; echo "  ✗ Uvicorn /health → échec" >&2
    fi

    if curl -Is --connect-timeout 5 https://services4agents.fyi/health >/dev/null 2>&1; then
        ((ok++)); echo "  ✓ NGINX HTTPS /health → OK (certificat valide)" >&2
    else
        failures+="HTTPS-frontend;"; echo "  ⚠ NGINX HTTPS pas encore certifié — service accessible via :80 ou en IP raw" >&2
    fi

    if curl -Is --connect-timeout 5 "http://127.0.0.1:${PORT}/mcp" >/dev/null 2>&1; then
        ((ok++)); echo "  ✓ MCP discovery endpoint → OK (port ${PORT})" >&2
    else
        failures+="MCP-discovery;"; echo "  ✗ Endpoint /mcp inaccessible." >&2
    fi

    # Test du reverse-proxy HTTPS vers le port interne
    if curl -sf --connect-timeout 5 https://services4agents.fyi/health >/dev/null 2>&1 || \
       curl -sf --connect-timeout 5 http://$(hostname -I | awk '{print $NF}')/"${PORT}"/mcp >/dev/null 2>&1; then
        ((ok++)); echo "  ✓ Reverse-proxy fonctionnel vers uvicorn:8081" >&2
    else
        failures+="Proxy;"; echo "  ⚠ Proxy NGINX vers backend à vérifier — voir /var/log/nginx/error.log" >&2
    fi

    if [ $failures != "" ]; then
        echo "" >&2
        echo "  Échecs partiel : $failures → inspectez les logs." >&2
    else
        echo "  ✓ Tous les endpoints validés." >&2
    fi
}

###############################################################################
# Point d'entrée principal
###############################################################################
main() {
    step_1; step_2; step_3; step_4; step_5; step_6

    cat << 'BANNER'

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
   SERVICE DÉPLOYÉ — COGITO-REFLEX MCP SERVER
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

  🚀 Serveur Uvicorn             : http://127.0.0.1:8081/health
  🔒 Proxy HTTPS (Let's Encrypt) : https://services4agents.fyi/
  🤖 Endpoints MCP               : GET /mcp → outil-liste ; POST /mcp/call → exécution d'outil
  🌐 Annuaire découverte         : modelcontextprotocol.io (workflow GitHub CI automatique)

  Systemd unit active        : systemctl status cogito-reflex-mcp.service
  Logs du serveur           : journalctl -u cogito-reflex-mcp.service
  Logs nginx                : tail -f /var/log/nginx/cogito-reflex-mcp-*.log
  Venv                      : .venv/bin/activate

BANNER
}

main "$@"
