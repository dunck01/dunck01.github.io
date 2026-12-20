#!/usr/bin/env bash
set -euo pipefail
umask 077

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
if [ "${DUNCKOPS_UPDATE_INSTALL_ROOT:-}" = /opt/dunckops ]; then
    PROJECT_DIR=/opt/dunckops
elif [ -f "$SCRIPT_DIR/../docker-compose.prod.yml" ]; then
    PROJECT_DIR="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
else
    PROJECT_DIR="$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)"
fi

cd "$PROJECT_DIR"

# Messages in pt-BR or English: DUNCKOPS_LANG, else the language the installer saved in .env, else the system locale.
DK_LANG="${DUNCKOPS_LANG:-}"
[ -n "$DK_LANG" ] || DK_LANG="$(sed -n 's/^DUNCKOPS_LANG=//p' .env 2> /dev/null | tail -n 1 || true)"
case "${DK_LANG:-${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}}" in pt*|PT*) DK_LANG=pt-BR ;; *) DK_LANG=en ;; esac
L() { if [ "$DK_LANG" = pt-BR ]; then printf '%s' "$1"; else printf '%s' "$2"; fi; }
msg() { L "$1" "$2"; printf '\n'; }

msg "=== DunckOps Platform: backup antes da atualização ===" "=== DunckOps Platform Pre-Update Backup ==="
echo ""

BACKUP_DIR="./backups/pre-update-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP_DIR"

COMPOSE_FILE="docker-compose.prod.yml"
DOCKER_OPS_FILE="docker-compose.docker-ops.prod.yml"

COMPOSE_ARGS="-f $COMPOSE_FILE"
if [ -f "$DOCKER_OPS_FILE" ]; then
    COMPOSE_ARGS="$COMPOSE_ARGS -f $DOCKER_OPS_FILE"
fi

msg "Copiando o .env..." "Backing up .env..."
if [ -f .env ]; then
    cp .env "$BACKUP_DIR/.env.backup"
    msg "Cópia do .env: $BACKUP_DIR/.env.backup" "Env backup: $BACKUP_DIR/.env.backup"
fi

msg "Copiando os volumes Docker..." "Backing up docker volumes..."
docker volume inspect dunckops-local-backups >/dev/null
docker run --rm \
    -v dunckops-local-backups:/source:ro \
    -v "$(pwd)/$BACKUP_DIR":/backup \
    alpine tar czf /backup/volumes.tar.gz -C /source .

msg "Copiando o banco PostgreSQL de controle..." "Backing up the control-plane PostgreSQL database..."
docker compose $COMPOSE_ARGS exec -T dunckops-db sh -c \
    'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" --format=custom --no-owner --no-acl' \
    > "$BACKUP_DIR/control-plane.dump"

if [ ! -s "$BACKUP_DIR/control-plane.dump" ]; then
    msg "ERRO: o dump do banco de controle está vazio." "ERROR: control-plane dump is empty."
    exit 1
fi

sha256sum "$BACKUP_DIR/control-plane.dump" "$BACKUP_DIR/volumes.tar.gz" > "$BACKUP_DIR/SHA256SUMS"
sha256sum --check "$BACKUP_DIR/SHA256SUMS"

echo ""
msg "=== Backup concluído ===" "=== Backup Complete ==="
echo ""
msg "Local do backup: $BACKUP_DIR" "Backup location: $BACKUP_DIR"
echo ""
msg "Conteúdo:" "Contents:"
ls -lh "$BACKUP_DIR"
echo ""
msg "O banco de controle e o volume de backups locais foram copiados com evidência SHA-256." "Control-plane database and local backup volume were captured with SHA-256 evidence."
msg "Agora você pode rodar com segurança: cd $PROJECT_DIR && ./scripts/update.sh" "You can now safely run: cd $PROJECT_DIR && ./scripts/update.sh"
echo ""
