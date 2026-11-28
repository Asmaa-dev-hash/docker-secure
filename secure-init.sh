#!/usr/bin/env bash
# =============================================================================
# secure-init.sh : initialise et durcit une stack Docker (React + backend + DB)
#
# Usage : sudo ./secure-init.sh [--host] [--baseline] [--no-audit]
#   --host      durcit le daemon Docker (/etc/docker/daemon.json) [aspect hôte]
#   --baseline  lance d'abord une stack VOLONTAIREMENT non sécurisée + audit
#               (= test "avant"), puis la stack sécurisée + audit (= "après")
#   --no-audit  ne lance pas audit.sh à la fin
# Variables : BIND_ADDR (def. 127.0.0.1), FRONT_PORT (def. 8080)
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")"

HOST=0; BASELINE=0; AUDIT=1
for a in "$@"; do
  case "$a" in
    --host) HOST=1 ;;
    --baseline) BASELINE=1 ;;
    --no-audit) AUDIT=0 ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "Option inconnue: $a"; exit 1 ;;
  esac
done
log(){ echo -e "\n\033[1;34m[+] $*\033[0m"; }

# ---------------------------------------------------------------- 1. Prérequis
log "1/7 Prérequis Docker"
if ! command -v docker >/dev/null 2>&1; then
  echo "Docker absent -> installation (script officiel)"
  curl -fsSL https://get.docker.com | sh
fi
docker compose version >/dev/null 2>&1 || { echo "Docker Compose v2 requis"; exit 1; }

# ---------------------------------------------------- 2. Durcissement de l'hôte
if [ "$HOST" = 1 ]; then
  log "2/7 Durcissement du daemon Docker"
  DJ=/etc/docker/daemon.json
  if [ -s "$DJ" ]; then
    echo "$DJ existe déjà : non modifié (pour ne rien casser). Valeurs conseillées :"
    echo '{"no-new-privileges":true,"live-restore":true,"userland-proxy":false,"icc":false,"log-driver":"json-file","log-opts":{"max-size":"10m","max-file":"3"}}'
  else
    cat > "$DJ" <<'EOF'
{
  "no-new-privileges": true,
  "live-restore": true,
  "userland-proxy": false,
  "icc": false,
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "3" }
}
EOF
    systemctl restart docker && echo "daemon.json appliqué"
  fi
else
  log "2/7 Durcissement hôte ignoré (utiliser --host)"
fi

# ------------------------------------------------------------ 3. Scaffold appli
log "3/7 Génération du projet (les dossiers existants ne sont pas écrasés)"
mkdir -p backend frontend secrets reports

# ---- Backend (Node, sans dépendance pour la démo) ----
[ -f backend/package.json ] || cat > backend/package.json <<'EOF'
{ "name": "backend", "version": "1.0.0", "private": true,
  "scripts": { "start": "node server.js" } }
EOF
[ -f backend/server.js ] || cat > backend/server.js <<'EOF'
const http = require('http');
const H = {
  'Content-Type': 'application/json',
  'X-Content-Type-Options': 'nosniff',
  'Cache-Control': 'no-store'
};
http.createServer((req, res) => {
  if (req.url === '/health') { res.writeHead(200, H); return res.end('{"status":"ok"}'); }
  res.writeHead(404, H); res.end('{"error":"not found"}');
}).listen(3000, '0.0.0.0');
EOF
[ -f backend/Dockerfile ] || cat > backend/Dockerfile <<'EOF'
FROM node:20-alpine
ENV NODE_ENV=production
WORKDIR /app
# dépendances d'abord (cache) ; --ignore-scripts bloque les scripts npm malveillants
COPY package*.json ./
RUN if [ -f package-lock.json ]; then npm ci --omit=dev --ignore-scripts; \
    else npm install --omit=dev --ignore-scripts; fi \
 && npm cache clean --force
COPY --chown=node:node . .
USER node
EXPOSE 3000
HEALTHCHECK --interval=15s --timeout=3s --retries=3 \
  CMD node -e "require('http').get('http://127.0.0.1:3000/health',r=>process.exit(r.statusCode===200?0:1)).on('error',()=>process.exit(1))"
CMD ["node","server.js"]
EOF

# ---- Frontend (React : build multi-stage, servi par nginx non-root) ----
[ -f frontend/package.json ] || cat > frontend/package.json <<'EOF'
{ "name": "frontend", "version": "1.0.0", "private": true,
  "scripts": { "build": "mkdir -p dist && cp index.html dist/" } }
EOF
[ -f frontend/index.html ] || cat > frontend/index.html <<'EOF'
<!doctype html><html lang="fr"><head><meta charset="utf-8"><title>Stack sécurisée</title></head>
<body><h1>Frontend OK</h1></body></html>
EOF
[ -f frontend/Dockerfile ] || cat > frontend/Dockerfile <<'EOF'
# --- étape 1 : build (contient node, npm, sources : JAMAIS en production) ---
FROM node:20-alpine AS build
WORKDIR /src
COPY package*.json ./
RUN if [ -f package-lock.json ]; then npm ci --ignore-scripts; else npm install --ignore-scripts; fi
COPY . .
RUN npm run build
# --- étape 2 : image finale minimale, non-root (uid 101), port 8080 ---
FROM nginxinc/nginx-unprivileged:1.27-alpine
COPY nginx.conf /etc/nginx/conf.d/default.conf
COPY --from=build /src/dist /usr/share/nginx/html
EXPOSE 8080
HEALTHCHECK --interval=15s --timeout=3s --retries=3 \
  CMD wget -qO- http://127.0.0.1:8080/ >/dev/null || exit 1
EOF
[ -f frontend/nginx.conf ] || cat > frontend/nginx.conf <<'EOF'
limit_req_zone $binary_remote_addr zone=perip:10m rate=10r/s;

server {
    listen 8080;
    server_name _;
    server_tokens off;                     # cache la version de nginx
    client_max_body_size 1m;               # limite la taille des requêtes

    root /usr/share/nginx/html;
    index index.html;

    # En-têtes de sécurité
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "DENY" always;
    add_header Referrer-Policy "no-referrer" always;
    add_header Permissions-Policy "geolocation=(), camera=(), microphone=()" always;
    add_header Content-Security-Policy "default-src 'self'; frame-ancestors 'none'; base-uri 'self'; form-action 'self'" always;

    # Méthodes autorisées
    if ($request_method !~ ^(GET|HEAD|POST)$) { return 405; }

    location / {
        limit_req zone=perip burst=20 nodelay;
        try_files $uri /index.html;        # routage React (SPA)
    }

    location /api/ {
        limit_req zone=perip burst=20 nodelay;
        proxy_pass http://backend:3000/;   # le backend n'est joignable que via nginx
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
    }

    location ~ /\. { deny all; }           # .git, .env, etc.
}
EOF
for d in backend frontend; do
  [ -f $d/.dockerignore ] || printf 'node_modules\n.git\n.env\n*.md\nDockerfile\n' > $d/.dockerignore
done

# ---- Secret DB généré aléatoirement (jamais dans une variable d'env) ----
if [ ! -f secrets/db_password.txt ]; then
  head -c 32 /dev/urandom | base64 | tr -d '\n=+/' > secrets/db_password.txt
fi
chmod 700 secrets; chmod 444 secrets/db_password.txt   # dossier fermé aux autres users de l'hôte

# ---- docker-compose sécurisé ----
cat > docker-compose.yml <<'EOF'
name: secure-stack

x-hardening: &hardening
  read_only: true                       # système de fichiers en lecture seule
  cap_drop: [ALL]                       # aucune capability Linux
  security_opt: ["no-new-privileges:true"]
  restart: unless-stopped
  logging:
    driver: json-file
    options: { max-size: "10m", max-file: "3" }

services:
  frontend:
    <<: *hardening
    build: ./frontend
    image: secure-stack/frontend:1.0
    user: "101:101"
    tmpfs: ["/tmp"]
    ports: ["${BIND_ADDR:-127.0.0.1}:${FRONT_PORT:-8080}:8080"]
    networks: [front]
    depends_on: { backend: { condition: service_healthy } }
    mem_limit: 128m
    cpus: 0.5
    pids_limit: 100

  backend:
    <<: *hardening
    build: ./backend
    image: secure-stack/backend:1.0
    user: "node"
    tmpfs: ["/tmp"]
    expose: ["3000"]                    # pas de ports: => pas publié sur l'hôte
    networks: [front, back]
    mem_limit: 256m
    cpus: 0.5
    pids_limit: 100

  db:
    <<: *hardening
    image: postgres:16-alpine
    user: "70:70"
    tmpfs: ["/tmp", "/var/run/postgresql:mode=1777"]
    environment:
      POSTGRES_DB: appdb
      POSTGRES_USER: appuser
      POSTGRES_PASSWORD_FILE: /run/secrets/db_password
    secrets: [db_password]
    volumes: [dbdata:/var/lib/postgresql/data]
    networks: [back]                    # réseau interne : aucun accès Internet/hôte
    mem_limit: 256m
    cpus: 0.5
    pids_limit: 200
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U appuser -d appdb"]
      interval: 15s
      timeout: 3s
      retries: 5

networks:
  front: {}
  back: { internal: true }

volumes:
  dbdata: {}

secrets:
  db_password:
    file: ./secrets/db_password.txt
EOF

# ------------------------------------------------ 4. Baseline (test "avant")
if [ "$BASELINE" = 1 ]; then
  log "4/7 BASELINE : stack volontairement non sécurisée + audit"
  docker compose -f docker-compose.insecure.yml up -d
  sleep 8
  FRONT_PORT=8081 ./audit.sh insecure-stack || true
  docker compose -f docker-compose.insecure.yml down -v
else
  log "4/7 Baseline ignorée (utiliser --baseline)"
fi

# ------------------------------------------------ 5/6. Build + lancement
log "5/7 Lint du Dockerfile (hadolint)"
for f in backend/Dockerfile frontend/Dockerfile; do
  echo "--- $f"; docker run --rm -i hadolint/hadolint < "$f" || true
done

log "6/7 Build et démarrage de la stack sécurisée"
docker compose up -d --build --wait --wait-timeout 180

# ------------------------------------------------------------ 7. Audit final
if [ "$AUDIT" = 1 ]; then
  log "7/7 Audit de la stack sécurisée"
  FRONT_PORT="${FRONT_PORT:-8080}" ./audit.sh secure-stack || true
fi
log "Terminé. Rapports dans ./reports/"
