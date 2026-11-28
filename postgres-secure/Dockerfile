FROM postgres:16-alpine

USER root

# Mise à jour des paquets Alpine
RUN apk update && apk upgrade --no-cache

# Installation de gosu recompilé avec Go 1.24.13
COPY --chmod=755 gosu /usr/local/bin/gosu

USER postgres
