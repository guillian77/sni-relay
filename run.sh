#!/bin/bash
# sni-relay — installation et gestion du conteneur
#
#   ./run.sh install [--rebuild]   construit l'image et prépare le réseau Docker
#   ./run.sh boot <IP>             démarre ou relance le conteneur
#   ./run.sh publish [--no-build]  pousse l'image taguée vers ghcr.io
#   ./run.sh help                  cette aide (comportement par défaut)
#
# Variables d'environnement :
#   NETWORK=br0               réseau Docker à utiliser
#   SUBNET=192.168.1.0/24     requis pour créer le réseau s'il n'existe pas
#   GATEWAY=192.168.1.1       idem
#   PARENT=eth0               interface parente (ipvlan/macvlan uniquement)
#   IMAGE=sni-relay           image utilisée ; une référence de registre
#                             (ex: ghcr.io/guillian77/sni-relay:latest) est téléchargée
#                             au lieu d'être construite
#   REGISTRY_IMAGE            cible de publication (défaut ghcr.io/guillian77/sni-relay)
#   GHCR_USER                 compte ghcr.io (défaut guillian77)
#   GHCR_TOKEN                jeton avec write:packages (à défaut GITHUB_TOKEN)
set -euo pipefail

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="$APP_DIR/config"
CONTAINER_NAME="sni-relay"
IMAGE="${IMAGE:-sni-relay}"
REGISTRY_IMAGE="${REGISTRY_IMAGE:-ghcr.io/guillian77/sni-relay}"
GHCR_USER="${GHCR_USER:-guillian77}"
# version = dernier tag git, sinon commit court ; sert de tag d'image local et publié
TAG="$(git -C "$APP_DIR" describe --tags --always 2>/dev/null || true)"
TAG="${TAG:-dev}"
NETWORK="${NETWORK:-br0}"
SUBNET="${SUBNET:-}"
GATEWAY="${GATEWAY:-}"
PARENT="${PARENT:-eth0}"
IP_RE='^([0-9]{1,3}\.){3}[0-9]{1,3}$'

die()  { echo "erreur: $*" >&2; exit 1; }
info() { echo "==> $*"; }

usage() {
  cat <<'EOF'
sni-relay — relais HTTPS qui sort certains domaines par un tunnel WireGuard

USAGE
  ./run.sh install [--rebuild]   construire l'image, préparer le réseau Docker
  ./run.sh boot <IP>             démarrer ou relancer le conteneur
  ./run.sh publish [--no-build]  pousser l'image taguée vers ghcr.io
  ./run.sh help                  afficher cette aide (défaut)

  ./run.sh <IP>                  raccourci équivalent à « boot <IP> »

INSTALL
  Récupère l'image si IMAGE désigne un registre
  (IMAGE=ghcr.io/guillian77/sni-relay:latest), sinon la construit localement si
  elle est absente (ou si --rebuild est passé), puis crée le réseau Docker
  NETWORK (défaut : br0) s'il n'existe pas.
  Création d'un réseau ipvlan si NETWORK est absent :
    SUBNET=192.168.1.0/24 GATEWAY=192.168.1.1 ./run.sh install
  PARENT=eth0 choisit l'interface parente (ipvlan/macvlan uniquement).

PUBLISH
  Construit l'image sous deux tags — la version courante et « latest » — la
  pousse vers REGISTRY_IMAGE (défaut ghcr.io/guillian77/sni-relay) puis affiche
  le digest. Le jeton se lit dans GHCR_TOKEN, à défaut GITHUB_TOKEN, et doit
  porter le droit d'écrire les paquets (PAT classique : write:packages ;
  jeton fine-grained : Packages = Read and write). Le droit est vérifié auprès
  de ghcr.io avant tout build, donc un jeton insuffisant n'entraîne aucune
  construction inutile.
  --no-build pousse l'image locale sans la reconstruire.
  L'image ne contient aucun secret : wg0.conf reste monté depuis config/.

BOOT
  L'IP doit être une adresse libre du LAN, sur le même sous-réseau que la
  passerelle. Le conteneur a besoin d'une adresse propre : publier le port 443
  sur l'hôte entrerait en conflit avec le nginx d'Unraid.
  Refus si config/wg0.conf est absent ou contient encore REMPLACER.

FICHIERS
  config/domains.txt   domaines à faire sortir par le tunnel (relu à chaud)
  config/wg0.conf      configuration WireGuard, non versionnée (clé privée)

EXEMPLES
  # image publiée par la CI (paquet public, aucun login nécessaire)
  IMAGE=ghcr.io/guillian77/sni-relay:latest ./run.sh install
  ./run.sh boot 192.168.1.140

  # ou construction locale
  cp config/wg0.conf.example config/wg0.conf    # puis coller les clés Proton
  ./run.sh install
  ./run.sh boot 192.168.1.140
  NETWORK=lan-ipvlan ./run.sh boot 192.168.1.50
EOF
}

require_docker() {
  command -v docker >/dev/null 2>&1 || die "docker introuvable dans le PATH"
  docker info >/dev/null 2>&1 || die "démon docker inaccessible (droits ou service arrêté)"
}

# une référence contenant une barre oblique désigne un registre, pas une image locale
is_registry_image() { [[ "$IMAGE" == */* ]]; }

require_tun() {
  [[ -c /dev/net/tun ]] || die "/dev/net/tun absent (module tun non chargé)"
}

# --- install ---------------------------------------------------------------
cmd_install() {
  local rebuild="${1:-}"

  require_docker
  require_tun

  if is_registry_image; then
    if docker image inspect "$IMAGE" >/dev/null 2>&1 && [[ "$rebuild" != "--rebuild" ]]; then
      info "image '$IMAGE' déjà présente (--rebuild pour la retélécharger)"
    else
      info "téléchargement de '$IMAGE'"
      docker pull "$IMAGE" || die "pull de '$IMAGE' impossible (référence ou réseau)"
    fi
  elif docker image inspect "$IMAGE" >/dev/null 2>&1 && [[ "$rebuild" != "--rebuild" ]]; then
    info "image '$IMAGE' déjà présente (utiliser --rebuild pour la reconstruire)"
  else
    info "construction de l'image '$IMAGE:$TAG' depuis $APP_DIR"
    docker build -t "$IMAGE" -t "$IMAGE:$TAG" "$APP_DIR"
  fi

  if docker network inspect "$NETWORK" >/dev/null 2>&1; then
    info "réseau docker '$NETWORK' déjà présent"
  else
    if [[ -z "$SUBNET" || -z "$GATEWAY" ]]; then
      die "le réseau '$NETWORK' n'existe pas — préciser le sous-réseau :
       SUBNET=192.168.1.0/24 GATEWAY=192.168.1.1 ./run.sh install"
    fi
    if command -v ip >/dev/null 2>&1 && ! ip link show "$PARENT" >/dev/null 2>&1; then
      die "interface parente '$PARENT' introuvable (voir PARENT=...)"
    fi
    info "création du réseau ipvlan '$NETWORK' ($SUBNET via $PARENT)"
    docker network create -d ipvlan \
      --subnet "$SUBNET" --gateway "$GATEWAY" \
      -o parent="$PARENT" "$NETWORK" >/dev/null
  fi

  if [[ ! -f "$CONFIG_DIR/wg0.conf" ]]; then
    info "à faire avant le premier boot :
       cp $CONFIG_DIR/wg0.conf.example $CONFIG_DIR/wg0.conf
       puis y reporter PrivateKey / PublicKey / Endpoint du fichier Proton"
  fi
  info "installation terminée — démarrer avec : ./run.sh boot <IP libre du LAN>"
}

# --- boot ------------------------------------------------------------------
cmd_boot() {
  local container_ip="${1:-}"

  [[ -n "$container_ip" ]] \
    || die "usage: $0 boot <IP libre du LAN>   (ex: $0 boot 192.168.1.50)"
  [[ "$container_ip" =~ $IP_RE ]] || die "IP invalide: '$container_ip'"

  [[ -f "$CONFIG_DIR/domains.txt" ]] || die "manquant: $CONFIG_DIR/domains.txt"
  [[ -f "$CONFIG_DIR/wg0.conf" ]] \
    || die "manquant: $CONFIG_DIR/wg0.conf
       créer depuis l'exemple: cp $CONFIG_DIR/wg0.conf.example $CONFIG_DIR/wg0.conf"
  if grep -q 'REMPLACER' "$CONFIG_DIR/wg0.conf"; then
    die "config/wg0.conf contient encore les marqueurs REMPLACER
       (PrivateKey / PublicKey / Endpoint du fichier Proton à reporter)"
  fi

  require_docker
  require_tun
  docker network inspect "$NETWORK" >/dev/null 2>&1 \
    || die "réseau docker '$NETWORK' inexistant — lancer d'abord : ./run.sh install"
  docker image inspect "$IMAGE" >/dev/null 2>&1 \
    || die "image '$IMAGE' absente — lancer d'abord : ./run.sh install"

  if docker ps -a --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
    info "conteneur '$CONTAINER_NAME' existant, suppression"
    docker rm -f "$CONTAINER_NAME" >/dev/null
  fi

  info "démarrage: $IMAGE sur $NETWORK -> $container_ip"
  docker run -d \
    --name "$CONTAINER_NAME" \
    --restart unless-stopped \
    --network "$NETWORK" \
    --ip "$container_ip" \
    --cap-add NET_ADMIN \
    --device /dev/net/tun \
    -v "$CONFIG_DIR:/etc/sni-relay" \
    "$IMAGE" >/dev/null

  sleep 3
  if ! docker ps --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
    echo "--- le conteneur n'a pas démarré ---" >&2
    docker logs "$CONTAINER_NAME" >&2 || true
    exit 1
  fi

  echo
  docker logs --tail 20 "$CONTAINER_NAME"
  echo
  if docker exec "$CONTAINER_NAME" wg show wg0 >/dev/null 2>&1; then
    docker exec "$CONTAINER_NAME" wg show wg0 | sed -n '1,4p'
  else
    echo "attention: 'wg show wg0' n'a rien renvoyé, tunnel non établi" >&2
  fi
  echo
  info "cible de redirection pfSense (NAT port 443) : $container_ip:443"
  info "domaines suivis : $(grep -vcE '^[[:space:]]*(#|$)' "$CONFIG_DIR/domains.txt" || true)"
}

# --- publish ---------------------------------------------------------------
cmd_publish() {
  local no_build=""
  [[ "${1:-}" == "--no-build" ]] && no_build=1

  require_docker
  [[ "$TAG" != "dev" ]] || die "version indéterminée (dépôt git absent ?) — impossible de taguer proprement"

  local token="${GHCR_TOKEN:-${GITHUB_TOKEN:-}}"
  if [[ -z "$token" ]]; then
    die "jeton absent : exporter GHCR_TOKEN (à défaut GITHUB_TOKEN) avec le droit write:packages
       obligatoirement un PAT classique — les jetons fine-grained ne peuvent pas
       publier de paquets (limite documentée par GitHub) :
       https://github.com/settings/tokens/new?scopes=write:packages"
  fi
  command -v curl >/dev/null 2>&1 || die "curl introuvable, nécessaire au contrôle des droits"

  local slug="${REGISTRY_IMAGE#*/}"        # ghcr.io/guillian77/sni-relay -> guillian77/sni-relay
  local host="${REGISTRY_IMAGE%%/*}"

  info "contrôle des droits sur $host ($slug)"
  local api_token code
  api_token=$(curl -s -u "$GHCR_USER:$token" \
      "https://$host/token?service=$host&scope=repository:$slug:pull,push" \
      | sed -n 's/.*"token": *"\([^"]*\)".*/\1/p')
  [[ -n "$api_token" ]] || die "authentification refusée par $host — jeton invalide, expiré ou mauvais compte ($GHCR_USER)"

  code=$(curl -s -o /dev/null -w '%{http_code}' -X POST \
      -H "Authorization: Bearer $api_token" "https://$host/v2/$slug/blobs/uploads/")
  case "$code" in
    202|404) : ;;                        # 404 : dépôt pas encore créé, il le sera au push
    401|403)
      die "le jeton ne peut pas écrire les paquets de '$slug' (HTTP $code)
       créer un PAT classique avec write:packages, puis : export GHCR_TOKEN=<jeton>
       https://github.com/settings/tokens/new?scopes=write:packages" ;;
    *) die "$host a répondu HTTP $code au contrôle des droits" ;;
  esac
  info "droits confirmés"

  if [[ -z "$no_build" ]]; then
    info "construction $REGISTRY_IMAGE:$TAG"
    docker build -t "$REGISTRY_IMAGE:$TAG" -t "$REGISTRY_IMAGE:latest" "$APP_DIR"
  fi
  docker image inspect "$REGISTRY_IMAGE:$TAG" >/dev/null 2>&1 \
    || die "image '$REGISTRY_IMAGE:$TAG' absente — relancer sans --no-build"

  printf '%s' "$token" | docker login "$host" -u "$GHCR_USER" --password-stdin >/dev/null \
    || die "docker login $host refusé"

  docker push "$REGISTRY_IMAGE:$TAG"  || die "push de '$TAG' échoué"
  docker push "$REGISTRY_IMAGE:latest" || die "push de 'latest' échoué"

  echo
  info "publié : $REGISTRY_IMAGE:$TAG et :latest"
  docker inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' \
      "$REGISTRY_IMAGE:$TAG" 2>/dev/null | sed 's/^/   digest /' || true
  info "les identifiants restent dans ~/.docker/config.json — « docker logout $host » pour les retirer"
}

# --- dispatch --------------------------------------------------------------
cmd="${1:-help}"
shift || true

case "$cmd" in
  install)          cmd_install "${1:-}" ;;
  boot)             cmd_boot "${1:-}" ;;
  publish)          cmd_publish "${1:-}" ;;
  help|-h|--help)   usage ;;
  *)
    if [[ "$cmd" =~ $IP_RE ]]; then
      cmd_boot "$cmd"                  # rétrocompatibilité : ./run.sh 192.168.1.50
    else
      echo "commande inconnue: '$cmd'" >&2
      echo >&2
      usage >&2
      exit 1
    fi
    ;;
esac
