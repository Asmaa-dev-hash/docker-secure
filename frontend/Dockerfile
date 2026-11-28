# --- étape 1 : build ---
FROM node:20-alpine AS build

WORKDIR /src

COPY package*.json ./

RUN if [ -f package-lock.json ]; then npm ci --ignore-scripts; else npm install --ignore-scripts; fi

COPY . .

RUN npm run build

# Donner les droits de lecture aux fichiers statiques
RUN chmod -R a=rX /src/dist


# --- étape 2 : image finale ---
FROM nginxinc/nginx-unprivileged:1-alpine3.24

USER root
RUN apk upgrade --no-cache
USER 101
# Configuration Nginx lisible par l'utilisateur 101
COPY --chmod=644 nginx.conf /etc/nginx/conf.d/default.conf

COPY --from=build /src/dist /usr/share/nginx/html

EXPOSE 8080

HEALTHCHECK --interval=15s --timeout=3s --retries=3 \
  CMD wget -qO- http://127.0.0.1:8080/ >/dev/null || exit 1
