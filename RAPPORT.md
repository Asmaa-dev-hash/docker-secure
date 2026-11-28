# Mini-projet : sécurisation d'une stack Docker (React + Backend + Base de données)

**Module :** Sécurité des applications et des services
**Environnement de test :** Killercoda (Ubuntu + Docker)
**Livrables :** `secure-init.sh`, `audit.sh`, `docker-compose.insecure.yml`, ce rapport

---

## 1. Introduction et objectif

Un conteneur Docker n'est pas sécurisé par défaut : il tourne souvent en root, avec un système de fichiers modifiable, sans limite de ressources, avec des ports publiés sur toutes les interfaces et des secrets en clair. Ce projet :

1. fournit un script (`secure-init.sh`) qui **initialise** une stack (frontend React, backend, base de données), installe le nécessaire et applique les mesures de sécurité ;
2. fournit un script d'audit (`audit.sh`) qui **teste objectivement** le résultat ;
3. compare une stack volontairement vulnérable (**avant**) à la stack durcie (**après**) sur Killercoda.

## 2. Architecture et modèle de menace

```
Internet/Hôte ──► [frontend nginx :8080] ──► [backend Node :3000] ──► [db PostgreSQL]
                    réseau "front"            réseaux "front"+"back"     réseau "back" (internal)
```

| Menace | Exemple | Mesure principale |
|---|---|---|
| Évasion / élévation de privilèges | root dans le conteneur, `privileged`, `docker.sock` | user non-root, `cap_drop ALL`, `no-new-privileges`, pas de socket |
| Persistance / altération | écriture d'un webshell dans le conteneur | FS en lecture seule, `tmpfs` |
| Déni de service | boucle infinie, fork bomb | limites mémoire, CPU, pids, rate limiting nginx |
| Mouvement latéral | frontend compromis → base de données | segmentation réseau, réseau `internal` |
| Fuite d'informations | version du serveur, secrets dans `docker inspect` | `server_tokens off`, Docker secrets |
| Attaques web | XSS, clickjacking, MIME sniffing | CSP, X-Frame-Options, nosniff |
| Supply chain | image/dépendance vulnérable ou malveillante | version épinglée, `--ignore-scripts`, scan Trivy, hadolint |

## 3. Aspects de sécurité et ce que fait le script

| # | Aspect | Ce que fait le script | Où dans le code | Test |
|---|---|---|---|---|
| 1 | **Image de base** | Images Alpine (surface réduite), versions épinglées, build multi-stage pour React (node/npm absents de l'image finale), `.dockerignore` | Dockerfiles | C15, scan Trivy |
| 2 | **Utilisateur non-root** | `USER node` (backend), `user: 101` (nginx-unprivileged, port 8080 > 1024), `user: 70` (postgres) | Dockerfiles + compose | C01 |
| 3 | **FS en lecture seule** | `read_only: true` + `tmpfs` uniquement sur `/tmp` (et le socket postgres) | compose `x-hardening` | C02, C03 |
| 4 | **Capabilities Linux** | `cap_drop: [ALL]`, aucune ajoutée | compose | C04 |
| 5 | **Escalade de privilèges** | `no-new-privileges:true` ; profils seccomp et AppArmor par défaut conservés | compose | C05, C07 |
| 6 | **Pas de privilèges dangereux** | ni `privileged`, ni `docker.sock`, ni réseau/PID hôte | compose | C06, C08, C09 |
| 7 | **Ressources (anti-DoS)** | `mem_limit`, `cpus`, `pids_limit` par service | compose | C10 à C12 |
| 8 | **Réseau** | réseaux `front` / `back`, `back` en `internal: true` ; backend avec `expose` (non publié) ; frontend publié sur `127.0.0.1` par défaut (`BIND_ADDR`) ; base jamais publiée | compose | C16, N01 à N04 |
| 9 | **Secrets** | mot de passe DB aléatoire généré (`/dev/urandom`), fourni via Docker secret (`POSTGRES_PASSWORD_FILE`), absent des variables d'env et de l'image ; dossier `secrets/` en 700 | script + compose | C14 |
| 10 | **Frontend React / nginx** | `server_tokens off`, CSP, X-Frame-Options, nosniff, Referrer-Policy, Permissions-Policy, méthodes limitées (GET/HEAD/POST), `limit_req`, `client_max_body_size`, blocage des fichiers cachés, proxy `/api/` | `frontend/nginx.conf` | H01 à H07 |
| 11 | **Backend** | exécuté non-root, en-têtes `nosniff`/`no-store`, `npm ci --omit=dev --ignore-scripts`, `NODE_ENV=production` | Dockerfile + `server.js` | C01, H06, N04 |
| 12 | **Base de données** | réseau interne, secret par fichier, utilisateur applicatif dédié, non publiée | compose | N01, N02, C14 |
| 13 | **Supply chain** | lint `hadolint` pendant l'exécution du script ; scan Trivy via `SCAN=1 ./audit.sh` ; `--ignore-scripts` | script + audit | scan |
| 14 | **Daemon Docker (hôte)** | `--host` : `no-new-privileges`, `live-restore`, `userland-proxy:false`, `icc:false`, rotation des logs | `daemon.json` | C17, docker-bench (optionnel) |
| 15 | **Disponibilité et traçabilité** | `HEALTHCHECK`, `restart: unless-stopped`, logs json-file limités (10m x 3) | Dockerfiles + compose | C13, C17 |

### Ce qui reste hors du script (à mentionner dans la discussion)

- **Code applicatif** : validation des entrées, authentification, requêtes préparées, `helmet`, `express-rate-limit` côté Node. Un conteneur durci ne protège pas contre une injection SQL.
- **React** : tout ce qui est préfixé `VITE_` / `REACT_APP_` finit **dans le bundle public** ; ne jamais y mettre de secret.
- **Épinglage par digest** (`image@sha256:...`), signature d'images (cosign), SBOM : recommandés en production.
- **Rootless Docker / user namespaces** : renforcent l'isolation de l'hôte mais changent le fonctionnement de Docker ; non activés ici.
- **TLS** : à terminer sur un reverse proxy (Traefik, Caddy, nginx) avec certificats valides.

## 4. Protocole de test sur Killercoda

1. Ouvrir un scénario Killercoda avec Docker (Ubuntu playground).
2. Copier les 4 fichiers dans un dossier `docker-secure/` (git clone, `scp` ou copier-coller avec `cat > fichier`).
3. Rendre exécutables : `chmod +x secure-init.sh audit.sh`.
4. **Lancer l'ensemble (avant puis après)** :
   ```bash
   sudo ./secure-init.sh --host --baseline
   ```
   Cette commande : durcit le daemon, génère le projet, lance la stack vulnérable, l'audite (**AVANT**), la supprime, lance hadolint, construit et démarre la stack sécurisée et l'audite (**APRÈS**).
5. Récupérer les preuves : `ls reports/` (un fichier `audit-*.txt` par stack) ; faire des captures d'écran des sorties.
6. Tests complémentaires manuels (section 5), puis `SCAN=1 ./audit.sh secure-stack` pour le scan de vulnérabilités.
7. Nettoyage : `docker compose down -v`.

> Remarque : si Killercoda a déjà un `/etc/docker/daemon.json`, le script ne l'écrase pas et affiche les valeurs conseillées.

## 5. Tests manuels complémentaires (attaque simulée)

À exécuter sur **les deux stacks** (noms : `insecure-stack-*` / `secure-stack-*`).

| Test | Commande (stack sécurisée) | Résultat attendu (sécurisée) | Résultat attendu (vulnérable) |
|---|---|---|---|
| Identité du processus | `docker exec secure-stack-backend-1 id` | uid=1000(node) | uid=0(root) |
| Écriture dans le FS | `docker exec secure-stack-backend-1 touch /x` | `Read-only file system` | succès |
| Installation d'un outil | `docker exec secure-stack-backend-1 apk add curl` | échec | succès (root) |
| Capabilities effectives | `docker exec secure-stack-backend-1 grep CapEff /proc/1/status` | `0000000000000000` | valeur élevée |
| Accès à la base depuis l'extérieur | `nc -zv 127.0.0.1 5432` | refusé | ouvert |
| Accès direct à l'API | `curl -m3 http://127.0.0.1:3000/health` | échec | 200 |
| Secret visible | `docker inspect <db> \| grep -i password` | seul `..._FILE` apparaît | `POSTGRES_PASSWORD=admin123` |
| Contrôle de l'hôte | `docker exec insecure-stack-backend-1 sh -c "ls /var/run/docker.sock"` | n/a | présent = prise de contrôle de l'hôte possible |
| Fork bomb limitée | `docker exec secure-stack-backend-1 sh -c ':(){ :\|:& };:'` (lab uniquement) | bloquée par `pids_limit` | l'hôte sature |
| Saturation requêtes | `for i in $(seq 100); do curl -s -o /dev/null -w "%{http_code}\n" localhost:8080; done \| sort \| uniq -c` | des `503` (rate limit) | aucun filtrage |

## 6. Résultats

> **À compléter après exécution sur Killercoda.** Je n'ai pas pu exécuter ces tests moi-même : les scores ci-dessous sont donc volontairement vides. Recopier ceux affichés par `audit.sh`.

### 6.1 Score global

| Stack | Tests réussis | Total | Pourcentage |
|---|---|---|---|
| insecure-stack (AVANT) | ... | ... | ... % |
| secure-stack (APRÈS) | ... | ... | ... % |

### 6.2 Détail par contrôle (PASS / FAIL)

| Contrôle | AVANT | APRÈS |
|---|---|---|
| C01 non-root | | |
| C02 FS lecture seule | | |
| C03 écriture impossible | | |
| C04 cap_drop ALL | | |
| C05 no-new-privileges | | |
| C06 pas privileged | | |
| C07 seccomp/AppArmor actifs | | |
| C08 pas de docker.sock | | |
| C09 pas de réseau/PID hôte | | |
| C10 limite mémoire | | |
| C11 limite CPU | | |
| C12 limite pids | | |
| C13 HEALTHCHECK | | |
| C14 pas de secret en clair | | |
| C15 pas de `:latest` | | |
| C16 ports sur 127.0.0.1 | | |
| C17 logs limités | | |
| N01 DB non publiée | | |
| N02 réseau DB internal | | |
| N03 isolation frontend/DB | | |
| N04 backend non exposé | | |
| H01 à H07 en-têtes/API | | |

### 6.3 Scan de vulnérabilités (Trivy, HIGH/CRITICAL)

| Image | HIGH | CRITICAL |
|---|---|---|
| nginx:latest (avant) | | |
| node:20-alpine / secure-stack/backend | | |
| secure-stack/frontend | | |
| postgres:16-alpine | | |

### 6.4 Captures d'écran

Insérer : sortie `audit.sh` avant, sortie `audit.sh` après, tests manuels de la section 5, résultat hadolint.

## 7. Analyse (à adapter avec vos résultats)

- Expliquer chaque FAIL de la stack vulnérable et la mesure qui le corrige.
- Discuter les FAIL éventuels restants sur la stack sécurisée (par exemple, un `:latest` ou un port non lié à 127.0.0.1 si `BIND_ADDR=0.0.0.0` a été utilisé pour accéder via le trafic Killercoda).
- Si PostgreSQL ne démarre pas avec `read_only` + `user: 70`, indiquer l'erreur, la correction appliquée (ex. ajout d'un `tmpfs` ou d'une capability minimale) et pourquoi.

## 8. Limites

- Le durcissement est **statique** : le score 100 % de `audit.sh` ne prouve pas l'absence de vulnérabilité applicative.
- L'audit couvre les contrôles les plus courants, sans remplacer CIS Docker Benchmark (voir `docker-bench-security`, optionnel).
- Le backend de démonstration est minimal : en réel, ajouter authentification, validation et TLS.
- Les images ne sont pas épinglées par digest ni signées.

## 9. Conclusion

La combinaison de privilèges minimaux (non-root, `cap_drop ALL`, `no-new-privileges`), d'immutabilité (FS en lecture seule), de limitation des ressources, de segmentation réseau, de gestion des secrets et d'en-têtes HTTP de sécurité réduit fortement la surface d'attaque par rapport à une configuration Docker par défaut. Les scripts rendent la démarche **reproductible** et **vérifiable**.

## Annexe : commandes utiles

```bash
docker compose ps
docker inspect secure-stack-backend-1 --format '{{json .HostConfig}}' | head -c 1500
SCAN=1 ./audit.sh secure-stack
git clone https://github.com/docker/docker-bench-security.git && cd docker-bench-security && sudo ./docker-bench-security.sh
```
