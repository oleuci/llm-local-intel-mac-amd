#!/usr/bin/env bash
# owui-autoupdate.sh : mise a jour automatique d'Open WebUI (Docker), avec
# sauvegarde, controles fonctionnels et retour arriere automatique.
#
# Lance la nuit et au demarrage (launchd sur macOS, timer systemd sur Linux).
# Ne fait rien si la version installee est deja la derniere version stable
# publiee sur GitHub (open-webui/open-webui, /releases/latest).
#
# Configuration : fichier passe en 1er argument (variables shell, voir
# owui-autoupdate.conf.example). Option --check : dit seulement s'il y a une
# version plus recente. Option --force-version X.Y.Z : vise cette version
# (tests). Variable OWUI_AU_FAIL_TEST=1 : simule un echec des controles apres
# bascule, pour tester le retour arriere.
#
# Ne journalise jamais le contenu des conversations : le seul message envoye
# est un message de test synthetique, et seule sa reussite est consignee.

set -uo pipefail

CONF="${1:?usage: owui-autoupdate.sh <fichier.conf> [--check|--force-version X.Y.Z]}"
shift
# shellcheck disable=SC1090
. "$CONF"

: "${MODE:?MODE=run ou compose}"            # run : docker run ; compose : docker compose
: "${CTR:=open-webui}"
: "${DATA:?dossier de donnees cote hote}"
: "${BACKUP_DIR:?}"
: "${STATE_DIR:?}"
: "${DOCKER:=docker}"
: "${PORT_URL:=http://127.0.0.1:3000}"
: "${IMAGE_REPO:=ghcr.io/open-webui/open-webui}"
: "${KEEP_BACKUPS:=3}"
: "${HEALTH_TIMEOUT:=900}"
: "${CHAT_MODEL:=ministral3:3b}"
: "${EXPECT_OWNERS:=ollama}"                # sources de modeles attendues (owned_by)
: "${REPORT_CMD:=}"                          # commande qui lit le rapport sur stdin (1re ligne = sujet)
: "${HOSTLABEL:=$(hostname)}"
: "${TAR_EXCLUDES:=}"                        # ex. "cache"

ACTION=update; FORCE_VER=""
while [ $# -gt 0 ]; do
  case "$1" in
    --check) ACTION=check ;;
    --force-version) FORCE_VER="$2"; shift ;;
    *) echo "option inconnue: $1" >&2; exit 2 ;;
  esac
  shift
done

mkdir -p "$STATE_DIR" "$BACKUP_DIR"; chmod 700 "$STATE_DIR" "$BACKUP_DIR" 2>/dev/null
LOG="$STATE_DIR/owui-autoupdate.log"
REPORT="$STATE_DIR/last-report.txt"
TS=$(date +%Y%m%d-%H%M%S)
: > "$STATE_DIR/current-run.txt"

log() { local m="$(date '+%F %T') $*"; echo "$m" | tee -a "$LOG" >> "$STATE_DIR/current-run.txt"; }
D() { $DOCKER "$@"; }

send_report() {  # $1 = sujet ; corps = current-run.txt
  { echo "$1"; echo "Machine : $HOSTLABEL"; echo; cat "$STATE_DIR/current-run.txt"; } > "$REPORT"
  if [ -n "$REPORT_CMD" ]; then
    if ! sh -c "$REPORT_CMD" < "$REPORT" >/dev/null 2>&1; then
      echo "$(date '+%F %T') envoi du rapport en echec" >> "$LOG"
    fi
  fi
  if command -v osascript >/dev/null 2>&1; then
    osascript -e "display notification \"$1\" with title \"Open WebUI\"" >/dev/null 2>&1 || true
  fi
}

# ---- verrou ------------------------------------------------------------
LOCK="$STATE_DIR/lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  # verrou perime (> 2 h) : on le reprend
  if [ -n "$(find "$LOCK" -maxdepth 0 -mmin +120 2>/dev/null)" ]; then rm -rf "$LOCK"; mkdir "$LOCK"
  else echo "deja en cours" >&2; exit 0; fi
fi
trap 'rm -rf "$LOCK"' EXIT

# ---- attendre Docker (cas du demarrage) ---------------------------------
for i in $(seq 1 90); do D info >/dev/null 2>&1 && break; sleep 10; done
if ! D info >/dev/null 2>&1; then log "Docker indisponible apres 15 min, abandon"; exit 1; fi

wait_healthy() {  # $1 = delai max (s)
  local t=0 s
  while [ $t -lt "$1" ]; do
    s=$(D inspect -f '{{.State.Health.Status}}' "$CTR" 2>/dev/null || echo absent)
    [ "$s" = healthy ] && return 0
    sleep 5; t=$((t+5))
  done
  return 1
}
cur_version() { curl -s -m 10 "$PORT_URL/api/version" | sed -n 's/.*"version":"\([0-9.]*\)".*/\1/p'; }

# au demarrage, laisser l'instance finir de demarrer avant de juger sa version
wait_healthy 600 || true
CUR=$(cur_version)
if [ -z "$CUR" ]; then log "Version installee illisible (instance arretee ou en panne) : pas de mise a jour"; exit 1; fi

if [ -n "$FORCE_VER" ]; then NEW="$FORCE_VER"
else
  NEW=$(curl -s -m 20 -H 'Accept: application/vnd.github+json' \
        https://api.github.com/repos/open-webui/open-webui/releases/latest \
        | sed -n 's/.*"tag_name": *"v\{0,1\}\([^"]*\)".*/\1/p' | head -1)
fi
if ! echo "$NEW" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then log "Derniere version GitHub illisible ('$NEW')"; exit 1; fi

newer=$(printf '%s\n%s\n' "$CUR" "$NEW" | sort -V | tail -1)
if [ "$NEW" = "$CUR" ] || [ "$newer" = "$CUR" ]; then
  [ "$ACTION" = check ] && echo "a jour ($CUR)"
  echo "$(date '+%F %T') a jour ($CUR, derniere $NEW)" >> "$LOG"; exit 0
fi
if [ "$ACTION" = check ]; then echo "mise a jour disponible : $CUR -> $NEW"; exit 0; fi
# une version en echec est retentee une seule fois (echec passager), puis ignoree
NFAIL=$(cat "$STATE_DIR/failed-$NEW" 2>/dev/null || echo 0)
if [ -z "$FORCE_VER" ] && [ "$NFAIL" -ge 2 ]; then
  echo "$(date '+%F %T') $NEW deja en echec 2 fois, ignoree (supprimer $STATE_DIR/failed-$NEW pour reessayer)" >> "$LOG"; exit 0
fi

log "Mise a jour Open WebUI $CUR -> $NEW"

# ---- jeton de controle : connexion d'un compte de service dedie ---------
# Depuis 0.14.2, un jeton doit correspondre a une SESSION reelle (sid/jti en
# base) : on ne peut plus forger un JWT nu. On se connecte donc par la porte
# d'entree (/api/v1/auths/signin) avec un compte de service dedie. Le mot de
# passe vit dans un fichier a acces restreint (root-600), jamais dans argv ni
# journalise ; le corps JSON part par stdin pour rester hors de `ps`.
: "${HC_EMAIL:=healthcheck@local}"
: "${HC_CRED_FILE:=$STATE_DIR/healthcheck.cred}"
signin_token() {
  [ -s "$HC_CRED_FILE" ] || { echo ""; return; }
  HC_EMAIL="$HC_EMAIL" HC_CRED_FILE="$HC_CRED_FILE" python3 -c '
import os,sys,json
pw=open(os.environ["HC_CRED_FILE"]).read().strip()
sys.stdout.write(json.dumps({"email":os.environ["HC_EMAIL"],"password":pw}))' 2>/dev/null \
    | curl -s -m 30 -X POST "$PORT_URL/api/v1/auths/signin" -H 'Content-Type: application/json' -d @- \
    | python3 -c 'import sys,json; print(json.load(sys.stdin).get("token",""))' 2>/dev/null
}
snapshot() {  # ecrit la liste des modeles (id|owned_by) et des fonctions actives
  local tok="$1" out="$2"
  curl -s -m 60 -H "Authorization: Bearer $tok" "$PORT_URL/api/models" \
    | python3 -c 'import sys,json; d=json.load(sys.stdin); [print("M",m["id"],m.get("owned_by","")) for m in d.get("data",[])]' > "$out" 2>/dev/null
  curl -s -m 30 -H "Authorization: Bearer $tok" "$PORT_URL/api/v1/functions/" \
    | python3 -c 'import sys,json; [print("F",f["id"]) for f in json.load(sys.stdin) if f.get("is_active")]' >> "$out" 2>/dev/null
}

TOK=$(signin_token)
BASE="$STATE_DIR/base-$TS.txt"; AFTER="$STATE_DIR/after-$TS.txt"
[ -n "$TOK" ] && snapshot "$TOK" "$BASE"
cnt() { grep -c "$1" "$2" 2>/dev/null || true; }
NBASE=$(cnt '^M' "$BASE")
if [ -s "$BASE" ]; then log "Avant : $NBASE modeles, $(cnt '^F' "$BASE") fonctions actives"
else log "Releve avant mise a jour impossible : la comparaison des modeles sera limitee"; fi

# ---- telechargement de l'image (avant tout arret) -----------------------
if ! D pull -q "$IMAGE_REPO:v$NEW" >/dev/null 2>&1; then
  log "ECHEC du telechargement de l'image v$NEW : rien n'a ete modifie"
  send_report "ECHEC telechargement v$NEW (rien modifie)"; exit 1
fi
OLD_IMAGE=$(D inspect -f '{{.Config.Image}}' "$CTR")

# ---- arret + sauvegarde --------------------------------------------------
D stop -t 30 "$CTR" >/dev/null
BK="$BACKUP_DIR/owui-data-$CUR-to-$NEW-$TS.tgz"
EXC=""; for e in $TAR_EXCLUDES; do EXC="$EXC --exclude=$(basename "$DATA")/$e"; done
# shellcheck disable=SC2086
if ! tar -C "$(dirname "$DATA")" $EXC -czf "$BK" "$(basename "$DATA")"; then
  log "ECHEC de la sauvegarde : redemarrage de l'ancienne version, rien modifie"
  D start "$CTR" >/dev/null; send_report "ECHEC sauvegarde avant v$NEW (rien modifie)"; exit 1
fi
chmod 600 "$BK"; log "Sauvegarde : $BK ($(du -h "$BK" | cut -f1))"

# ---- bascule -------------------------------------------------------------
PREV="open-webui-prev-$CUR"
if [ "$MODE" = run ]; then
  ENVF="$STATE_DIR/env-$TS"; ( umask 077
    comm -23 <(D inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$CTR" | sort) \
             <(D image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$OLD_IMAGE" | sort) \
      | grep -v '^$' > "$ENVF" )
  D rm "$PREV" >/dev/null 2>&1
  D rename "$CTR" "$PREV"; D update --restart no "$PREV" >/dev/null
  # shellcheck disable=SC2086
  D run -d --name "$CTR" --restart unless-stopped $RUN_ARGS --env-file "$ENVF" "$IMAGE_REPO:v$NEW" >/dev/null
  rc=$?; rm -f "$ENVF"
else
  cp -p "$COMPOSE_DIR/docker-compose.yml" "$STATE_DIR/docker-compose.yml.bak-$CUR-$TS"
  sed -i.tmp -E "s#($IMAGE_REPO):v[0-9]+\.[0-9]+\.[0-9]+#\1:v$NEW#" "$COMPOSE_DIR/docker-compose.yml" && rm -f "$COMPOSE_DIR/docker-compose.yml.tmp"
  (cd "$COMPOSE_DIR" && D compose up -d "$COMPOSE_SERVICE" >/dev/null 2>&1); rc=$?
fi

# ---- controles -----------------------------------------------------------
fail=""
[ $rc -eq 0 ] || fail="creation du conteneur"
if [ -z "$fail" ] && ! wait_healthy "$HEALTH_TIMEOUT"; then fail="pas sain apres ${HEALTH_TIMEOUT}s"; fi
if [ -z "$fail" ]; then v=$(cur_version); [ "$v" = "$NEW" ] || fail="version affichee '$v' au lieu de $NEW"; fi
if [ -z "$fail" ]; then
  c=$(curl -s -o /dev/null -w '%{http_code}' -H 'Authorization: Bearer x.y.z' "$PORT_URL/api/v1/auths/")
  [ "$c" = 401 ] || fail="jeton invalide accepte ou erreur ($c)"
fi
if [ -z "$fail" ]; then
  T2=$(signin_token); [ -n "$T2" ] || fail="connexion du compte de controle refusee"
fi
if [ -z "$fail" ]; then
  r=$(curl -s -m 30 -H "Authorization: Bearer $T2" "$PORT_URL/api/v1/auths/" | python3 -c 'import sys,json; print(json.load(sys.stdin).get("role",""))' 2>/dev/null)
  [ "$r" = admin ] || fail="session admin refusee"
fi
if [ -z "$fail" ]; then
  snapshot "$T2" "$AFTER"
  missing=$(comm -23 <(sort "$BASE") <(sort "$AFTER") | tr '\n' ' ')
  [ -z "$missing" ] || fail="elements disparus : $missing"
fi
if [ -z "$fail" ]; then
  for o in $EXPECT_OWNERS; do grep -q "^M .* $o\$" "$AFTER" || fail="aucun modele $o"; done
fi
if [ -z "$fail" ]; then
  ans=$(curl -s -m 240 -H "Authorization: Bearer $T2" -H 'Content-Type: application/json' "$PORT_URL/api/chat/completions" \
        -d "{\"model\":\"$CHAT_MODEL\",\"stream\":false,\"messages\":[{\"role\":\"user\",\"content\":\"Reponds uniquement par le mot : bonjour\"}]}" \
        | python3 -c 'import sys,json; print(json.load(sys.stdin)["choices"][0]["message"]["content"].strip())' 2>/dev/null)
  echo "$ans" | grep -qi bonjour || fail="conversation de test sans reponse attendue ($CHAT_MODEL)"
fi
[ "${OWUI_AU_FAIL_TEST:-0}" = 1 ] && [ -z "$fail" ] && fail="echec simule (OWUI_AU_FAIL_TEST=1)"

if [ -z "$fail" ]; then
  log "OK : v$NEW saine, connexion OK, $(cnt '^M' "$AFTER") modeles (avant $NBASE), fonctions presentes, conversation de test OK"
  # menage : sauvegardes au-dela de KEEP_BACKUPS, anciens conteneurs prev du script
  ls -1t "$BACKUP_DIR"/owui-data-*.tgz 2>/dev/null | tail -n +$((KEEP_BACKUPS+1)) | while read -r f; do rm -f "$f"; done
  if [ "$MODE" = run ]; then
    for c in $(D ps -a --format '{{.Names}}' | grep '^open-webui-prev-' | grep -vx "$PREV"); do
      img=$(D inspect -f '{{.Config.Image}}' "$c"); D rm "$c" >/dev/null && D image rm "$img" >/dev/null 2>&1; done
  else
    ls -1t "$STATE_DIR"/docker-compose.yml.bak-* 2>/dev/null | tail -n +$((KEEP_BACKUPS+1)) | while read -r f; do rm -f "$f"; done
  fi
  rm -f "$BASE" "$AFTER"
  log "Retour arriere possible : voir ROLLBACK.txt dans $STATE_DIR"
  cat > "$STATE_DIR/ROLLBACK.txt" <<EOF
Derniere mise a jour : $CUR -> $NEW ($TS)
Sauvegarde des donnees : $BK
Pour revenir a $CUR : arreter $CTR, restaurer la sauvegarde dans $DATA,
puis $( [ "$MODE" = run ] && echo "supprimer $CTR, renommer $PREV en $CTR et le demarrer" || echo "remettre $STATE_DIR/docker-compose.yml.bak-$CUR-$TS dans $COMPOSE_DIR et faire docker compose up -d $COMPOSE_SERVICE" ).
EOF
  send_report "OK : Open WebUI mis a jour $CUR -> $NEW"
  exit 0
fi

# ---- retour arriere automatique -----------------------------------------
log "ECHEC apres bascule : $fail. Retour arriere vers $CUR"
echo $((NFAIL+1)) > "$STATE_DIR/failed-$NEW"
D logs --tail 80 "$CTR" 2>&1 | grep -i -E 'error|traceback|exception|alembic' | cut -c1-200 | tail -15 >> "$STATE_DIR/current-run.txt"
D stop -t 20 "$CTR" >/dev/null 2>&1
if [ "$MODE" = run ]; then D rm "$CTR" >/dev/null 2>&1; fi
rm -f "$DATA"/webui.db "$DATA"/webui.db-wal "$DATA"/webui.db-shm
if tar -C "$(dirname "$DATA")" -xzf "$BK"; then log "Donnees restaurees depuis $BK"; else log "ERREUR restauration des donnees"; fi
if [ "$MODE" = run ]; then
  D rename "$PREV" "$CTR"; D update --restart unless-stopped "$CTR" >/dev/null; D start "$CTR" >/dev/null
else
  cp -p "$STATE_DIR/docker-compose.yml.bak-$CUR-$TS" "$COMPOSE_DIR/docker-compose.yml"
  (cd "$COMPOSE_DIR" && D compose up -d "$COMPOSE_SERVICE" >/dev/null 2>&1)
fi
if wait_healthy 600 && [ "$(cur_version)" = "$CUR" ]; then
  log "Retour arriere reussi : v$CUR de nouveau en service. echec n. $((NFAIL+1)) pour v$NEW (retentee une fois au plus)."
  send_report "ECHEC v$NEW, retour arriere OK sur $CUR"
  exit 1
fi
log "RETOUR ARRIERE EN ECHEC : intervention manuelle necessaire (sauvegarde $BK)"
send_report "URGENT : echec v$NEW ET echec du retour arriere"
exit 3
