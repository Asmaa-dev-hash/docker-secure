#!/usr/bin/env bash
# =============================================================================
# audit.sh : teste la sécurité des conteneurs d'un projet docker compose
# Usage : ./audit.sh [nom_projet]        (def. secure-stack)
#   FRONT_PORT=8081 ./audit.sh insecure-stack
#   SCAN=1 ./audit.sh secure-stack       (ajoute un scan de vulnérabilités Trivy)
# Sortie : affichage + reports/audit-<projet>-<date>.txt ; code retour 1 si échec
# =============================================================================
set -uo pipefail
PROJECT="${1:-secure-stack}"
FRONT_PORT="${FRONT_PORT:-8080}"
mkdir -p reports
OUT="reports/audit-${PROJECT}-$(date +%Y%m%d-%H%M%S).txt"
exec > >(tee "$OUT") 2>&1

PASS=0; FAIL=0
ok(){ echo "  [PASS] $1"; PASS=$((PASS+1)); }
ko(){ echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }
check(){ local d="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else ko "$d"; fi; }
insp(){ docker inspect -f "$1" "$2" 2>/dev/null; }
cid(){ docker ps -q --filter "label=com.docker.compose.project=$PROJECT" \
                    --filter "label=com.docker.compose.service=$1" | head -1; }

pos_int(){ [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -gt 0 ]; }

audit_container(){
  local svc="$1" c="$2"
  echo; echo "=== Conteneur : $svc ($(insp '{{.Name}}' "$c")) image=$(insp '{{.Config.Image}}' "$c")"

  check "C01 Processus non-root (uid != 0)"          bash -c "[ \"\$(docker exec $c id -u)\" != 0 ]"
  check "C02 Système de fichiers racine en lecture seule" bash -c "[ \"\$(docker inspect -f '{{.HostConfig.ReadonlyRootfs}}' $c)\" = true ]"
  check "C03 Écriture dans / impossible (test touch)" bash -c "! docker exec $c sh -c 'touch /probe_$$'"
  check "C04 Capabilities : cap_drop ALL"             bash -c "docker inspect -f '{{.HostConfig.CapDrop}}' $c | grep -qi all"
  check "C05 no-new-privileges activé"                bash -c "docker inspect -f '{{.HostConfig.SecurityOpt}}' $c | grep -q no-new-privileges"
  check "C06 Pas en mode privileged"                  bash -c "[ \"\$(docker inspect -f '{{.HostConfig.Privileged}}' $c)\" = false ]"
  check "C07 seccomp/AppArmor non désactivés"         bash -c "! docker inspect -f '{{.HostConfig.SecurityOpt}}' $c | grep -qi unconfined"
  check "C08 docker.sock non monté"                   bash -c "! docker inspect -f '{{range .Mounts}}{{.Source}} {{end}}' $c | grep -q docker.sock"
  check "C09 Pas de réseau/PID hôte"                  bash -c "! docker inspect -f '{{.HostConfig.NetworkMode}} {{.HostConfig.PidMode}}' $c | grep -qw host"
  check "C10 Limite mémoire définie"                  pos_int "$(insp '{{.HostConfig.Memory}}' "$c")"
  check "C11 Limite CPU définie"                      pos_int "$(insp '{{.HostConfig.NanoCpus}}' "$c")"
  check "C12 Limite de processus (pids) définie"      pos_int "$(insp '{{.HostConfig.PidsLimit}}' "$c")"
  check "C13 HEALTHCHECK présent"                     bash -c "[ \"\$(docker inspect -f '{{.Config.Healthcheck}}' $c)\" != '<nil>' ]"
  check "C14 Aucun secret en clair dans les variables d'env" bash -c "! docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' $c | grep -Eiq '(PASSWORD|SECRET|TOKEN|API_KEY)='"
  check "C15 Image non taguée :latest"                bash -c "! docker inspect -f '{{.Config.Image}}' $c | grep -Eq ':latest$'"
  check "C16 Ports publiés uniquement sur 127.0.0.1"  bash -c "! docker port $c | grep -v '127.0.0.1'"
  check "C17 Politique de logs limitée (max-size)"    bash -c "docker inspect -f '{{.HostConfig.LogConfig.Config}}' $c | grep -q max-size"
}

echo "##### AUDIT projet: $PROJECT -- $(date) #####"
FOUND=0
for svc in frontend backend db; do
  c=$(cid "$svc")
  [ -n "$c" ] && { FOUND=1; audit_container "$svc" "$c"; }
done
[ "$FOUND" = 0 ] && { echo "Aucun conteneur pour le projet $PROJECT"; exit 2; }

echo; echo "=== Tests réseau et segmentation"
F=$(cid frontend); B=$(cid backend); D=$(cid db)
if [ -n "$D" ]; then
  check "N01 La base n'est publiée sur aucun port hôte" bash -c "[ -z \"\$(docker port $D)\" ]"
  check "N02 Réseau de la base en mode internal (sans sortie)" bash -c "for n in \$(docker inspect -f '{{range \$k,\$v := .NetworkSettings.Networks}}{{\$k}} {{end}}' $D); do [ \"\$(docker network inspect -f '{{.Internal}}' \$n)\" = true ] || exit 1; done"
fi
if [ -n "$D" ] && [ -n "$F" ]; then
  nets(){ docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$1"; }
  common=0
  for n in $(nets "$F"); do for m in $(nets "$D"); do [ "$n" = "$m" ] && common=1; done; done
  check "N03 Frontend et base sans réseau commun (isolation)" test "$common" = 0
fi
if [ -n "$B" ]; then
  check "N04 Backend non joignable directement depuis l'hôte (:3000)" bash -c "! curl -s --max-time 3 -o /dev/null http://127.0.0.1:3000/health"
fi

if [ -n "$F" ]; then
  echo; echo "=== Tests applicatifs HTTP (port $FRONT_PORT)"
  H=$(curl -sI --max-time 5 "http://127.0.0.1:${FRONT_PORT}/" || true)
  echo "$H" | sed 's/^/    | /'
  check "H01 X-Content-Type-Options: nosniff"  bash -c "echo \"$H\" | grep -qi 'x-content-type-options: nosniff'"
  check "H02 X-Frame-Options présent"          bash -c "echo \"$H\" | grep -qi 'x-frame-options'"
  check "H03 Content-Security-Policy présent"  bash -c "echo \"$H\" | grep -qi 'content-security-policy'"
  check "H04 Version du serveur masquée"       bash -c "! echo \"$H\" | grep -Eqi '^server: nginx/[0-9]'"
  check "H05 Méthode TRACE/DELETE refusée"     bash -c "[ \"\$(curl -s -o /dev/null -w '%{http_code}' -X DELETE --max-time 5 http://127.0.0.1:${FRONT_PORT}/)\" != 200 ]"
  check "H06 API joignable via le proxy (/api/health)" bash -c "[ \"\$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:${FRONT_PORT}/api/health)\" = 200 ]"
  check "H07 Fichiers cachés bloqués (/.env)"  bash -c "[ \"\$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:${FRONT_PORT}/.env)\" != 200 ]"
fi

if [ "${SCAN:-0}" = 1 ]; then
  echo; echo "=== Scan de vulnérabilités (Trivy, HIGH/CRITICAL)"
  for img in $(docker ps --filter "label=com.docker.compose.project=$PROJECT" --format '{{.Image}}'); do
    echo "--- $img"
    docker run --rm -v /var/run/docker.sock:/var/run/docker.sock aquasec/trivy:latest \
      image --quiet --severity HIGH,CRITICAL "$img" | tail -n 30
  done
fi

TOTAL=$((PASS+FAIL))
echo; echo "##### RÉSULTAT $PROJECT : $PASS/$TOTAL tests réussis ($((100*PASS/TOTAL))%), $FAIL échec(s) #####"
echo "Rapport enregistré : $OUT"
[ "$FAIL" = 0 ]
