#!/bin/sh
set -e
CONF=${CONF:-/etc/sni-relay}
[ -f "$CONF/wg0.conf" ] || { echo "manquant: $CONF/wg0.conf (monter le volume config/)"; exit 1; }
[ -f "$CONF/domains.txt" ] || { echo "manquant: $CONF/domains.txt"; exit 1; }
chmod 600 "$CONF/wg0.conf" 2>/dev/null || true

# Un tunnel WireGuard peut mourir sans bruit : l'endpoint Proton disparait, les
# keepalives partent dans le vide, le handshake ne revient jamais. Le relais
# continuerait de router les domaines listes vers wg0 et chaque connexion
# echouerait en timeout, sans autre signe. On surveille donc l'age du dernier
# handshake et on reconstruit le tunnel quand il est perime.
WG_IFACE=${WG_IFACE:-wg0}
WG_MAX_AGE=${WG_MAX_AGE:-300}          # secondes sans handshake avant relance
WG_CHECK=${WG_CHECK_INTERVAL:-60}      # periode de surveillance

LAST_UP=$(date +%s)
LAST_TRY=0                             # dernière tentative de relance (anti-thrash)

tunnel_up() {
    wg-quick up "$CONF/wg0.conf"
    LAST_UP=$(date +%s)
}

watchdog() {
    while sleep "$WG_CHECK"; do
        ts=$(wg show "$WG_IFACE" latest-handshakes 2>/dev/null | awk 'NR==1{print $2}')
        case "$ts" in ''|*[!0-9]*) ts=0 ;; esac
        now=$(date +%s)
        if [ "$ts" -gt 0 ]; then
            age=$((now - ts))
        else
            age=$((now - LAST_UP))     # jamais de handshake : on compte depuis la mise en place
        fi
        if [ "$age" -gt "$WG_MAX_AGE" ]; then
            # pas plus d'une tentative par WG_MAX_AGE, sinon un endpoint
            # durablement mort ferait redémarrer le tunnel toutes les minutes
            if [ "$LAST_TRY" -gt 0 ] && [ $((now - LAST_TRY)) -lt "$WG_MAX_AGE" ]; then
                continue
            fi
            LAST_TRY=$now
            echo "tunnel stale: last handshake ${ts} (age ${age}s), reconnecting"
            wg-quick down "$CONF/wg0.conf" 2>/dev/null || true
            ip link del "$WG_IFACE" 2>/dev/null || true
            tunnel_up || echo "tunnel reconnect FAILED, nouvelle tentative dans ${WG_MAX_AGE}s"
        fi
    done
}

tunnel_up
watchdog &

exec python3 /opt/relay.py --listen 0.0.0.0:443 \
     --domains "$CONF/domains.txt" --wg-iface "$WG_IFACE"
