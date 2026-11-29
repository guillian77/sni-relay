# sni-relay — sortie étrangère pour certains domaines uniquement

Relais transparent HTTPS : pfSense lui envoie le port 443 de l'appareil choisi,
le relais lit le nom du site dans le handshake TLS et décide, connexion par
connexion, entre le tunnel WireGuard (IP étrangère) et la sortie normale
(IP française). Rien n'est déchiffré, aucun certificat à installer.

## Arborescence

```
sni-relay/
├── Dockerfile
├── entrypoint.sh
├── relay.py
├── run.sh             <- démarrage + garde-fous
├── tests/
│   └── watchdog_harness.sh  <- test du garde-fou, sans WireGuard
└── config/            <- monté en volume, modifiable à chaud
    ├── domains.txt
    └── wg0.conf       (non versionné : contient la clé privée)
```

Toute la configuration vit dans `config/`. L'image ne contient que le code :
`domains.txt` et `wg0.conf` sont montés depuis Unraid, donc éditables sans
rebuild ni copie dans le conteneur.

## 1. Compte et tunnel

1. Créer un compte gratuit sur protonvpn.com, puis
   https://account.protonvpn.com/downloads
2. Section **WireGuard configuration**, plateforme **GNU/Linux**, serveur
   **Pays-Bas**. Télécharger.
3. `cp config/wg0.conf.example config/wg0.conf` puis reporter dans
   `config/wg0.conf` : `PrivateKey`, `PublicKey`, `Endpoint`.
   **Conserver la ligne `Table = off`** — sans elle, tout le conteneur passe
   dans le tunnel et le tri par domaine ne sert plus à rien.

## 2. Déploiement sur Unraid

Installation en un clic depuis le template Unraid :
```
wget -O /boot/config/plugins/dockerMan/templates-user/my-sni-relay.xml \
  https://raw.githubusercontent.com/guillian77/sni-relay/master/unraid/sni-relay.xml
```
puis Docker → Add Container → « sni-relay » dans la liste des modèles.

L'image est publiée sur le registre public ghcr.io :
**[`ghcr.io/guillian77/sni-relay`](https://github.com/guillian77/sni-relay/pkgs/container/sni-relay)**
(paquet public — aucun `docker login` nécessaire).

Copier le dossier dans `/mnt/user/appdata/sni-relay/` (il ne sert plus qu'à
`config/` et `run.sh`), puis télécharger l'image et démarrer :

```bash
cd /mnt/user/appdata/sni-relay
IMAGE=ghcr.io/guillian77/sni-relay:latest ./run.sh install
./run.sh boot 192.168.1.140
```

Épingler une version plutôt que suivre `latest` :

```bash
IMAGE=ghcr.io/guillian77/sni-relay:v1.3.0 ./run.sh install
```

`./run.sh install --rebuild` force le retéléchargement. Pour construire l'image
localement à la place (développement, modification du Dockerfile) : `./run.sh
install` sans `IMAGE`.

`./run.sh help` (ou `./run.sh` sans argument) rappelle les commandes.

**`install [--rebuild]`** construit l'image si elle est absente, puis crée le
réseau Docker `NETWORK` (défaut `br0`) s'il n'existe pas. La création d'un
réseau ipvlan demande le sous-réseau :

```bash
SUBNET=192.168.1.0/24 GATEWAY=192.168.1.1 ./run.sh install
NETWORK=lan-ipvlan PARENT=eth0 ./run.sh install
```

**`boot <IP>`** démarre le conteneur. L'IP doit être libre sur le LAN : le
conteneur a besoin d'une adresse propre, publier le port 443 sur l'hôte
entrerait en conflit avec le nginx d'Unraid. Le script vérifie IP valide,
`domains.txt` et `wg0.conf` présents, clés Proton réellement renseignées (refus
si `REMPLACER` subsiste), démon Docker joignable, `/dev/net/tun` disponible,
réseau et image existants, supprime un conteneur de même nom, démarre, puis
affiche les logs et l'état du tunnel (`wg show wg0`). `./run.sh <IP>` reste
accepté comme raccourci.

**Ne montez pas les fichiers un par un** (`-v .../domains.txt:/etc/sni-relay/domains.txt`) :
la plupart des éditeurs remplacent le fichier par un nouveau, le montage pointe
alors sur l'ancien inode et le conteneur lit une version figée. Monter le
dossier `config/` évite ce piège.

Vérifier :
```bash
docker logs sni-relay
```
Attendu : `listening on 0.0.0.0:443 | wg=wg0 | N domains`.

L'image est aussi taguée avec la version git courante (`sni-relay:v1.1.0`), ce
qui permet de revenir à la précédente en une commande si une régression passe :

```bash
docker image ls sni-relay
docker tag sni-relay:v1.0.0 sni-relay && ./run.sh boot 192.168.1.140
```

### Garde-fou tunnel

Un endpoint Proton peut disparaître sans prévenir : les keepalives partent dans
le vide, le handshake ne revient jamais, et le relais continue de router les
domaines listés vers un tunnel mort — chaque connexion échoue alors en timeout
de 10 s, sans autre signe. `entrypoint.sh` surveille donc l'âge du dernier
handshake toutes les 60 s et reconstruit le tunnel au-delà de 5 min :

```
tunnel stale: last handshake <epoch> (age <n>s), reconnecting
```

Une seule tentative par tranche de 5 min (pas de redémarrage en boucle si
l'endpoint est durablement mort), et le relais n'est jamais interrompu : seule
la sortie `wg` échoue pendant les quelques secondes de reconstruction. Deux
variables d'environnement, à passer en `-e` au conteneur si besoin :

- `WG_MAX_AGE` (défaut `300`) — secondes sans handshake avant relance ;
- `WG_CHECK_INTERVAL` (défaut `60`) — période de surveillance.

Vérification manuelle à tout moment :

```bash
docker exec sni-relay wg show wg0 | grep handshake
```

## 3. Liste des domaines

`config/domains.txt`, un domaine par ligne, édité directement sur Unraid.
Les sous-domaines sont couverts automatiquement (`exemple.com` couvre
`a.b.exemple.com`), pas de wildcard à écrire. Le fichier est relu à chaud dès
qu'il change : **aucun redémarrage** nécessaire, la ligne
`domain list reloaded: N entries` apparaît dans les logs.

Après modification de `wg0.conf` en revanche, redémarrer :
```bash
docker restart sni-relay
```

## 4. pfSense

Test préalable, depuis l'appareil choisi, sans toucher à pfSense :
```bash
curl -svI --connect-to LE_DOMAINE:443:192.168.1.50:443 https://LE_DOMAINE
docker logs sni-relay
```
La ligne `-> LE_DOMAINE <ip> via wg` confirme que le tunnel est pris.

Puis, une fois le test concluant, deux règles :

**Firewall → NAT → Port Forward → Add**
- Interface : celle de l'appareil
- Protocol : TCP
- Source : *Single host* = l'appareil (pas tout le LAN pour commencer)
- Source Ports : Any
- Destination : **Invert match ✓** + adresse de l'interface
- Destination Ports : HTTPS (443)
- Redirect target IP : `192.168.1.50`, port 443
- NAT Reflection : Disable
- Filter rule association : Add associated filter rule

**Firewall → Rules → (interface de l'appareil) → Add**
- Action Block · Protocol UDP · Source = l'appareil · Destination Any · Port 443
  (bloque QUIC/HTTP3, sinon les navigateurs contournent le relais)

## 5. Vérification finale

Depuis l'appareil concerné, sur un domaine listé :
```bash
curl -s https://ifconfig.me ; echo
```
→ IP néerlandaise. Sur un domaine non listé, depuis le même appareil :
```bash
curl -s https://ifconfig.me ; echo
```
→ IP française inchangée. Si les deux donnent la même IP, la règle NAT 443
n'est pas chargée (Apply Changes) ou le SNI n'est pas lu (`docker logs`).

## 6. Publication de l'image

Deux voies, au choix.

**Pipeline GitHub (automatique).** `.github/workflows/publish.yml` construit et
pousse l'image à chaque push sur `master` et à chaque tag `v*`, après avoir
lancé `test_relay.py` et `tests/watchdog_harness.sh`. Aucun secret à créer : le
`GITHUB_TOKEN` du workflow suffit (`permissions: packages: write`). Étiquettes
produites :

- `latest` — dernier build ;
- `sha-<court>` — un build identifié par son commit ;
- `v1.2.3` — sur un tag.

Le paquet est public : `docker pull ghcr.io/guillian77/sni-relay:latest`
fonctionne sans authentification, vérifié depuis un client anonyme. Un `latest`
mis à jour par la CI ne met pas le conteneur à jour tout seul — sur Unraid,
« Force Update » sur le conteneur, ou :

```bash
IMAGE=ghcr.io/guillian77/sni-relay:latest ./run.sh install --rebuild
./run.sh boot 192.168.1.140
```

**À la main, depuis Unraid.**

Rien n'oblige à publier : l'image se construit en quelques secondes sur Unraid.
Mais si vous voulez une version identifiable et réinstallable ailleurs :

```bash
export GHCR_TOKEN=<jeton avec le droit d'écrire les paquets>
./run.sh publish            # build + push ghcr.io/guillian77/sni-relay:v1.x.y et :latest
./run.sh publish --no-build # pousse l'image locale telle quelle
```

Le jeton est **obligatoirement un PAT classique** (Tokens (classic)) avec
`write:packages` + `read:packages` : GitHub Packages n'accepte pas les jetons
fine-grained, c'est une limite officielle du produit. Lien direct qui pré-coche
le bon scope :
`https://github.com/settings/tokens/new?scopes=write:packages`.
Le script vérifie ce droit auprès de ghcr.io
**avant** de construire : un jeton insuffisant donne `HTTP 403` et zéro build
inutile. `GHCR_TOKEN` peut être remplacé par `GITHUB_TOKEN`, et la cible par
`REGISTRY_IMAGE=...`.

Le dépôt de paquets doit être privé ou public selon ce que vous choisissez lors
du premier push ; l'image ne contient aucun secret (`config/wg0.conf` reste
monté, jamais copié).

## Tests

```bash
python3 test_relay.py
```
Vérifie le relais avec de vraies poignées de main TLS (certificat auto-signé
généré par openssl) : routage direct, épinglage sur l'interface WireGuard,
héritage des sous-domaines, non-correspondance d'un domaine sosie, et
rechargement à chaud de `domains.txt`. La preuve que l'épinglage est bien
appliqué est l'échec réel du `bind` sur une interface inexistante.

```bash
./tests/watchdog_harness.sh
```
Teste le garde-fou sans noyau ni WireGuard : horloge virtuelle et `wg`,
`wg-quick`, `ip` simulés. Trois scénarios — tunnel sain (aucune relance),
endpoint mort dès le départ, handshake figé en cours de route — et vérifie
qu'une tentative de relance a bien lieu, sans boucle rapprochée.

L'assemblage de l'image Docker n'est pas couvert par ces tests.

## Limites assumées

- TCP 443 uniquement. Pas de HTTP/80, pas d'autres ports.
- Une connexion TLS sans SNI (connexion par IP) est refusée.
- Tout le 443 de l'appareil transite par ce conteneur : point unique.
- Le relais résout via le DNS local, donc possiblement un CDN français ;
  l'IP vue par le service reste celle du tunnel.
