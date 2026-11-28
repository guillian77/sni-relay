#!/bin/sh
# Harnais du watchdog de entrypoint.sh — sans noyau, sans WireGuard réel.
# date/sleep pilotent une horloge virtuelle (+60 s par tour) ;
# wg/wg-quick/ip/python3 sont simulés.
#
#   mode sain   : wg annonce un handshake vieux de 30 s à chaque interrogation
#   mode dead   : aucun handshake (0)
#   mode frozen : handshake figé (endpoint disparu en cours de route)
#
# Usage : ./tests/watchdog_harness.sh
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T="$ROOT/tests/tmp"; rm -rf "$T"; mkdir -p "$T/bin" "$T/conf"
printf '[Interface]\nTable = off\n' > "$T/conf/wg0.conf"
echo example.com > "$T/conf/domains.txt"
echo 7420000 > "$T/frozen_hs"
FAIL=0

cat > "$T/bin/date" <<EOF
#!/bin/sh
case "\${1:-}" in +%s) cat "$T/clock" ;; *) exec /bin/date "\$@" ;; esac
EOF
cat > "$T/bin/sleep" <<EOF
#!/bin/sh
c=\$(( \$(cat "$T/clock") + \${1:-1} )); echo "\$c" > "$T/clock"
[ -n "\${HARNESS_LIMIT:-}" ] && [ "\$c" -gt "\${HARNESS_LIMIT}" ] && exec /bin/sleep 600
exit 0
EOF
cat > "$T/bin/wg" <<EOF
#!/bin/sh
if [ -n "\${HARNESS_DEAD:-}" ]; then echo "wg0 0"
elif [ -n "\${HARNESS_FROZEN:-}" ]; then echo "wg0 \$(( \$(cat "$T/clock") - 600 ))"
else echo "wg0 \$(( \$(cat "$T/clock") - 30 ))"; fi
EOF
cat > "$T/bin/ip" <<EOF
#!/bin/sh
echo "ip \$*" >> "$T/log"
EOF
cat > "$T/bin/wg-quick" <<EOF
#!/bin/sh
echo "wg-quick \$1" >> "$T/log"
exit 0
EOF
cat > "$T/bin/python3" <<'EOF'
#!/bin/sh
echo "relay-started"
exec /bin/sleep 600
EOF
chmod +x "$T/bin"/*

check() { # check <libellé> <attendu> <obtenu>
  if [ "$2" = "$3" ]; then printf '  OK    %s = %s\n' "$1" "$3"
  else printf '  ECHEC %s : attendu %s, obtenu %s\n' "$1" "$2" "$3"; FAIL=1; fi
}

check_range() { # check_range <libellé> <min> <max> <obtenu>
  if [ "$4" -ge "$2" ] && [ "$4" -le "$3" ]; then printf '  OK    %s = %s (dans [%s,%s])\n' "$1" "$4" "$2" "$3"
  else printf '  ECHEC %s : obtenu %s hors [%s,%s]\n' "$1" "$4" "$2" "$3"; FAIL=1; fi
}

run() { # run <nom> <limite-horloge> <up-min> <up-max> [env...]
  name=$1; limit=$2; min_up=$3; max_up=$4; shift 4
  : > "$T/log"; echo 10000 > "$T/clock"
  out=$(PATH="$T/bin:/usr/bin:/bin" CONF="$T/conf" HARNESS_LIMIT="$limit" \
        "$@" timeout 20 sh "$ROOT/entrypoint.sh" 2>&1)
  up=$(grep -c "wg-quick up" "$T/log" || true)
  down=$(grep -c "wg-quick down" "$T/log" || true)
  echo "[$name] $((limit - 10000)) s simulées — up=$up down=$down"
  printf '%s\n' "$out" | grep "tunnel stale" | head -2 | sed 's/^/       /'
  check_range "up" "$min_up" "$max_up" "$up"
  check_range "down" "$((min_up - 1))" "$((max_up - 1))" "$down"
  case "$out" in *relay-started*) echo "  OK    relais démarré";; *) echo "  ECHEC relais non démarré"; FAIL=1;; esac
}

echo "== watchdog : scénarios =="
# sain sur 1 h : un seul wg-quick up (le démarrage), aucune relance
run "sain"   13600 1 1
# endpoint mort / tunnel figé sur 30 min simulées : relance après ~6 min,
# puis une tentative toutes les 6 min environ, jamais toutes les minutes
run "dead"   11800 4 8 env HARNESS_DEAD=1
run "frozen" 11800 4 8 env HARNESS_FROZEN=1

echo
[ "$FAIL" = 0 ] && echo "RESULTAT: tous les scénarios passent" || echo "RESULTAT: echec"
exit "$FAIL"
