#!/bin/bash
# Démarre (ou redémarre) le conteneur sni-relay avec ses garde-fous.
#   ./run.sh <IP libre du LAN>        ex: ./run.sh 192.168.1.50
#   NETWORK=lan-ipvlan ./run.sh 192.168.1.50
set -euo pipefail

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="$APP_DIR/config"
CONTAINER_NAME="sni-relay"
IMAGE="sni-relay"
NETWORK="${NETWORK:-br0}"
CONTAINER_IP="${1:-${CONTAINER_IP:-}}"

die() { echo "erreur: $*" >&2; exit 1; }
info() { echo "==> $*"; }

# --- arguments et fichiers -------------------------------------------------
[[ -n "$CONTAINER_IP" ]] || die "usage: $0 <IP libre du LAN>   (ex: $0 192.168.1.50)"
[[ "$CONTAINER_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] \
  || die "IP invalide: '$CONTAINER_IP'"

[[ -f "$CONFIG_DIR/domains.txt" ]] || die "manquant: $CONFIG_DIR/domains.txt"
[[ -f "$CONFIG_DIR/wg0.conf" ]] \
  || die "manquant: $CONFIG_DIR/wg0.conf
       créer depuis l'exemple: cp $CONFIG_DIR/wg0.conf.example $CONFIG_DIR/wg0.conf"
if grep -q 'REMPLACER' "$CONFIG_DIR/wg0.conf"; then
  die "config/wg0.conf contient encore les marqueurs REMPLACER
       (PrivateKey / PublicKey / Endpoint du fichier Proton à reporter)"
fi

# --- prérequis système -----------------------------------------------------
command -v docker >/dev/null 2>&1 || die "docker introuvable dans le PATH"
docker info >/dev/null 2>&1 || die "démon docker inaccessible (droits ou service arrêté)"
[[ -c /dev/net/tun ]] || die "/dev/net/tun absent (module tun non chargé)"
docker network inspect "$NETWORK" >/dev/null 2>&1 \
  || die "réseau docker '$NETWORK' inexistant
       créer un réseau dédié, ex:
       docker network create -d ipvlan --subnet 192.168.1.0/24 \\
         --gateway 192.168.1.1 -o parent=eth0 lan-ipvlan
       puis: NETWORK=lan-ipvlan $0 $CONTAINER_IP"
docker image inspect "$IMAGE" >/dev/null 2>&1 \
  || die "image '$IMAGE' absente — construire d'abord: docker build -t $IMAGE $APP_DIR"

# --- relance propre --------------------------------------------------------
if docker ps -a --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
  info "conteneur '$CONTAINER_NAME' existant, suppression"
  docker rm -f "$CONTAINER_NAME" >/dev/null
fi

# --- démarrage -----------------------------------------
info "démarrage: $IMAGE sur $NETWORK -> $CONTAINER_IP"
docker run -d \
  --name "$CONTAINER_NAME" \
  --restart unless-stopped \
  --network "$NETWORK" \
  --ip "$CONTAINER_IP" \
  --cap-add NET_ADMIN \
  --device /dev/net/tun \
  -v "$CONFIG_DIR:/etc/sni-relay" \
  "$IMAGE" >/dev/null

# --- vérification réelle ---------------------------------------------------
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
  echo
  info "tunnel actif — IP de sortie vue par les domaines listés :"
  echo "    curl -s --interface wg0 ... (dans le conteneur) ou test --connect-to depuis un client"
else
  echo "attention: 'wg show wg0' n'a rien renvoyé, tunnel non établi" >&2
fi
echo
info "cible de redirection pfSense (NAT port 443) : $CONTAINER_IP:443"
info "domaines suivis : $(grep -vcE '^\s*(#|$)' "$CONFIG_DIR/domains.txt" || echo 0)"
