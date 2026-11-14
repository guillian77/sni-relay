FROM alpine:3.20
RUN apk add --no-cache python3 wireguard-tools iproute2
COPY relay.py /opt/relay.py
COPY entrypoint.sh /opt/entrypoint.sh
RUN chmod +x /opt/entrypoint.sh
# Valeurs par defaut, ecrasees par le volume monte sur /etc/sni-relay
RUN mkdir -p /etc/sni-relay
COPY config/domains.txt /etc/sni-relay/domains.txt
EXPOSE 443
ENTRYPOINT ["/opt/entrypoint.sh"]
