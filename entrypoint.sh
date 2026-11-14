#!/bin/sh
set -e
CONF=/etc/sni-relay
[ -f "$CONF/wg0.conf" ] || { echo "manquant: $CONF/wg0.conf (monter le volume config/)"; exit 1; }
[ -f "$CONF/domains.txt" ] || { echo "manquant: $CONF/domains.txt"; exit 1; }
chmod 600 "$CONF/wg0.conf" 2>/dev/null || true
wg-quick up "$CONF/wg0.conf"
exec python3 /opt/relay.py --listen 0.0.0.0:443 \
     --domains "$CONF/domains.txt" --wg-iface wg0
