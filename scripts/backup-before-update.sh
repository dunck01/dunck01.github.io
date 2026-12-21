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

# The installed release: rollback.sh returns to it from this backup (its schema, Compose files and agent approval).
installed_version="$(docker compose $COMPOSE_ARGS config --environment | sed -n 's/^DUNCKOPS_VERSION=//p')"
[[ "$installed_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || installed_version=unknown
printf '%s\n' "$installed_version" > "$BACKUP_DIR/VERSION"

msg "Copiando o .env e os arquivos Compose..." "Backing up .env and the Compose files..."
if [ -f .env ]; then
    cp .env "$BACKUP_DIR/.env.backup"
    msg "Cópia do .env: $BACKUP_DIR/.env.backup" "Env backup: $BACKUP_DIR/.env.backup"
fi
for file in "$COMPOSE_FILE" "$DOCKER_OPS_FILE"; do
    [ ! -f "$file" ] || cp "$file" "$BACKUP_DIR/$file"
done
[ ! -f agent-release/envelope.json ] || cp agent-release/envelope.json "$BACKUP_DIR/agent-release-envelope.json"
# The local backup volume is not copied: an update never changes those files, and a copy per update would double
# the disk space of every installation that keeps its backups on the local disk.

msg "Copiando o banco PostgreSQL de controle..." "Backing up the control-plane PostgreSQL database..."
docker compose $COMPOSE_ARGS exec -T dunckops-db sh -c \
    'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" --format=custom --no-owner --no-acl' \
    > "$BACKUP_DIR/control-plane.dump"

if [ ! -s "$BACKUP_DIR/control-plane.dump" ]; then
    msg "ERRO: o dump do banco de controle está vazio." "ERROR: control-plane dump is empty."
    exit 1
fi

(cd "$BACKUP_DIR" && sha256sum control-plane.dump > SHA256SUMS && sha256sum --check --quiet SHA256SUMS)

# Retention: the newest backup of each of the last two installed releases (enough to roll back one release).
# Older pre-update backups, and repeated ones of the same release (retried updates), are removed.
backup_release() {
    local dir="$1" version=""
    [ ! -f "$dir/VERSION" ] || version="$(head -n 1 "$dir/VERSION")"
    [ -n "$version" ] || version="$(sed -n 's/^DUNCKOPS_VERSION=//p' "$dir/.env.backup" 2> /dev/null | tail -n 1 || true)"
    printf '%s\n' "${version:-unknown}"
}
kept_releases=" "
while IFS= read -r dir; do
    [ -n "$dir" ] || continue
    release="$(backup_release "$dir")"
    if [ "$release" != unknown ] && [[ "$kept_releases" != *" $release "* ]] && [ "$(printf '%s' "$kept_releases" | wc -w)" -lt 2 ]; then
        kept_releases="$kept_releases$release "
        continue
    fi
    [ "$dir" = "$BACKUP_DIR" ] || rm -rf -- "$dir"
done < <(find ./backups -mindepth 1 -maxdepth 1 -type d -name 'pre-update-[0-9]*' | sort -r)

echo ""
msg "=== Backup concluído ===" "=== Backup Complete ==="
echo ""
msg "Local do backup: $BACKUP_DIR" "Backup location: $BACKUP_DIR"
echo ""
msg "Conteúdo:" "Contents:"
ls -lh "$BACKUP_DIR"
echo ""
msg "O banco de controle foi copiado com evidência SHA-256. Ficam guardados os backups das duas últimas versões instaladas." "The control-plane database was captured with SHA-256 evidence. Backups of the last two installed releases are kept."
msg "Agora você pode rodar com segurança: cd $PROJECT_DIR && ./scripts/update.sh" "You can now safely run: cd $PROJECT_DIR && ./scripts/update.sh"
echo ""
