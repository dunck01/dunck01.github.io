#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
if [ -f "$SCRIPT_DIR/../docker-compose.prod.yml" ]; then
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

VERSION="${1:-}"

if [ -z "$VERSION" ]; then
    msg "Uso: ./rollback.sh <versao>" "Usage: ./rollback.sh <version>"
    msg "Exemplo: ./rollback.sh v1.0.0" "Example: ./rollback.sh v1.0.0"
    exit 1
fi

msg "=== DunckOps Platform: voltando para $VERSION ===" "=== DunckOps Platform Rollback to $VERSION ==="
echo ""

if [ ! -f .env ]; then
    msg "ERRO: arquivo .env não encontrado." "ERROR: .env file not found."
    exit 1
fi

COMPOSE_FILE="docker-compose.prod.yml"
DOCKER_OPS_FILE="docker-compose.docker-ops.prod.yml"

COMPOSE_ARGS="-f $COMPOSE_FILE"
if [ -f "$DOCKER_OPS_FILE" ]; then
    COMPOSE_ARGS="$COMPOSE_ARGS -f $DOCKER_OPS_FILE"
fi

msg "Parando os serviços atuais..." "Stopping current services..."
docker compose $COMPOSE_ARGS down

msg "Definindo a versão $VERSION..." "Setting version to $VERSION..."
export DUNCKOPS_VERSION="$VERSION"

msg "Iniciando os serviços com $VERSION..." "Starting services with $VERSION..."
docker compose $COMPOSE_ARGS up -d

echo ""
msg "=== Rollback concluído ===" "=== Rollback Complete ==="
echo ""
msg "Status: docker compose $COMPOSE_ARGS ps" "Check status: docker compose $COMPOSE_ARGS ps"
msg "Logs:   docker compose $COMPOSE_ARGS logs -f" "View logs:    docker compose $COMPOSE_ARGS logs -f"
echo ""
