#!/bin/bash
# sni-relay — installation et gestion du conteneur
#
#   ./run.sh install [--rebuild]   construit l'image et prépare le réseau Docker
#   ./run.sh boot <IP>             démarre ou relance le conteneur
#   ./run.sh help                  cette aide (comportement par défaut)
#
# Variables d'environnement :
#   NETWORK=br0               réseau Docker à utiliser
#   SUBNET=192.168.1.0/24     requis pour créer le réseau s'il n'existe pas
#   GATEWAY=192.168.1.1       idem
#   PARENT=eth0               interface parente (ipvlan/macvlan uniquement)
set -euo pipefail

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="$APP_DIR/config"
CONTAINER_NAME="sni-relay"
IMAGE="sni-relay"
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
  ./run.sh help                  afficher cette aide (défaut)

  ./run.sh <IP>                  raccourci équivalent à « boot <IP> »

INSTALL
  Construit l'image sni-relay si elle est absente (ou si --rebuild est passé),
  puis crée le réseau Docker NETWORK (défaut : br0) s'il n'existe pas.
  Création d'un réseau ipvlan si NETWORK est absent :
    SUBNET=192.168.1.0/24 GATEWAY=192.168.1.1 ./run.sh install
  PARENT=eth0 choisit l'interface parente (ipvlan/macvlan uniquement).

BOOT
  L'IP doit être une adresse libre du LAN, sur le même sous-réseau que la
  passerelle. Le conteneur a besoin d'une adresse propre : publier le port 443
  sur l'hôte entrerait en conflit avec le nginx d'Unraid.
  Refus si config/wg0.conf est absent ou contient encore REMPLACER.

FICHIERS
  config/domains.txt   domaines à faire sortir par le tunnel (relu à chaud)
  config/wg0.conf      configuration WireGuard, non versionnée (clé privée)

EXEMPLES
  cp config/wg0.conf.example config/wg0.conf    # puis coller les clés Proton
  ./run.sh install
  ./run.sh boot 192.168.1.50
  NETWORK=lan-ipvlan ./run.sh boot 192.168.1.50
EOF
}

require_docker() {
  command -v docker >/dev/null 2>&1 || die "docker introuvable dans le PATH"
  docker info >/dev/null 2>&1 || die "démon docker inaccessible (droits ou service arrêté)"
}

require_tun() {
  [[ -c /dev/net/tun ]] || die "/dev/net/tun absent (module tun non chargé)"
}

# --- install ---------------------------------------------------------------
cmd_install() {
  local rebuild="${1:-}"

  require_docker
  require_tun

  if docker image inspect "$IMAGE" >/dev/null 2>&1 && [[ "$rebuild" != "--rebuild" ]]; then
    info "image '$IMAGE' déjà présente (utiliser --rebuild pour la reconstruire)"
  else
    info "construction de l'image '$IMAGE' depuis $APP_DIR"
    docker build -t "$IMAGE" "$APP_DIR"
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

# --- dispatch --------------------------------------------------------------
cmd="${1:-help}"
shift || true

case "$cmd" in
  install)          cmd_install "${1:-}" ;;
  boot)             cmd_boot "${1:-}" ;;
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
