#!/usr/bin/env bash
set +x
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

mkdir .platform-update-lock 2>/dev/null || { msg 'ERRO: outra atualização está em andamento, ou uma atualização interrompida precisa ser verificada (pasta .platform-update-lock).' 'ERROR: another update is running, or an interrupted update needs to be checked (.platform-update-lock folder).'; exit 1; }
restarting=false
saved_config="$(mktemp -d .platform-update.XXXXXX)"
update_cleanup() {
    local result=$?
    if [ "$result" -ne 0 ]; then
        if [ "$restarting" = false ]; then
            for file in .env docker-compose.prod.yml docker-compose.docker-ops.prod.yml; do
                [ ! -f "$saved_config/$file" ] || cp -p "$saved_config/$file" "$file"
            done
        fi
        if declare -F update_state >/dev/null; then
            update_state failed update_failed_manual_recovery || true
        fi
    fi
    rm -rf -- "$saved_config"
    rmdir .platform-update-lock
}
trap update_cleanup EXIT
for file in .env docker-compose.prod.yml docker-compose.docker-ops.prod.yml; do
    [ ! -f "$file" ] || cp -p "$file" "$saved_config/$file"
done

msg "=== DunckOps Platform: atualização ===" "=== DunckOps Platform Update ==="
echo ""

if [ -z "${UPDATE_STATUS_FILE:-}" ]; then
    docker rm -f dunckops-release-updater >/dev/null 2>&1 || true
fi

if [ ! -f .env ]; then
    msg "ERRO: arquivo .env não encontrado." "ERROR: .env file not found."
    msg "Rode o install.sh primeiro." "Run install.sh first."
    exit 1
fi

COMPOSE_FILE="docker-compose.prod.yml"
# Updates use persisted installer ports, not unrelated shell overrides.
for port_key in WEB_PORT API_PORT LOCAL_MINIO_API_PORT LOCAL_MINIO_CONSOLE_PORT; do
    unset "$port_key"
done
DOCKER_OPS_FILE="docker-compose.docker-ops.prod.yml"
if [ "$#" -eq 2 ] && [ "$1" = --version ]; then
    TARGET_VERSION="$2"
elif [ "$#" -eq 0 ]; then
    TARGET_VERSION="$(curl --proto '=https' --tlsv1.2 -fsS --max-time 20 https://get.dunckops.com/version.json | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([0-9]*\.[0-9]*\.[0-9]*\)".*/\1/p')"
else
    msg 'Uso: update.sh [--version X.Y.Z]' 'Usage: update.sh [--version X.Y.Z]'; exit 1
fi
[[ "$TARGET_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { msg 'ERRO: versão inválida.' 'ERROR: invalid release version.'; exit 1; }
BASE_URL="https://get.dunckops.com/releases/v${TARGET_VERSION}"
update_state() {
    [ -n "${UPDATE_STATUS_FILE:-}" ] || return 0
    printf '{"operationId":"%s","targetVersion":"%s","state":"%s","code":"%s"}\n' \
        "$UPDATE_OPERATION_ID" "$TARGET_VERSION" "$1" "$2" > "$UPDATE_STATUS_FILE.new"
    mv "$UPDATE_STATUS_FILE.new" "$UPDATE_STATUS_FILE"
}

COMPOSE_ARGS="-f $COMPOSE_FILE"
if [ -f "$DOCKER_OPS_FILE" ]; then
    COMPOSE_ARGS="$COMPOSE_ARGS -f $DOCKER_OPS_FILE"
fi
install_compose() { docker compose $COMPOSE_ARGS "$@"; }

platform_image() {
    local service="$1" image
    # Compose includes dependencies in config --images even when a service is supplied.
    image="$(docker compose $COMPOSE_ARGS config --images "$service" |
        grep -E '^ghcr\.io/[A-Za-z0-9_.-]+/dunckops-'"$service"':[0-9]+[.][0-9]+[.][0-9]+$' | sort -u)" || return 1
    if [ -z "$image" ] || [[ "$image" == *$'\n'* ]]; then
        msg 'ERRO: era esperada exatamente uma imagem fixada do serviço.' 'ERROR: expected exactly one pinned platform service image.' >&2
        return 1
    fi
    printf '%s\n' "$image"
}

pull_managed_images() {
    local config timeout runtime_overrides snapshot_overrides engine image key value multi sql restore_pull service override_key
    config="$(docker compose $COMPOSE_ARGS config --format json)"
    local release_version
    release_version="$(docker compose $COMPOSE_ARGS config --environment | sed -n 's/^DUNCKOPS_VERSION=//p')"
    if [[ ! "$release_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        msg "ERRO: DUNCKOPS_VERSION exige uma release X.Y.Z publicada, nunca latest. Nenhum download ou reinício foi feito." "ERROR: DUNCKOPS_VERSION requires a published X.Y.Z release, never latest. Nothing was pulled or restarted."
        return 1
    fi
    for key in PHYSICAL_SNAPSHOTS_ENABLED MULTI_ENGINE_OPERATIONS_ENABLED; do
        value="$(printf '%s\n' "$config" | sed -n "s/.*\"$key\": \"\([^\"]*\)\".*/\1/p" | sort -u)"
        if [[ "$value" != true && "$value" != false ]]; then
            msg "ERRO: $key deve ser true ou false, igual na API e no agente." "ERROR: $key must be true or false, the same for the API and the agent."
            return 1
        fi
        case "$key" in
            MULTI_ENGINE_OPERATIONS_ENABLED) multi="$value" ;;
        esac
    done
    runtime_overrides="$(docker compose $COMPOSE_ARGS config --environment | sed -n '/^MULTI_ENGINE_RESTORE_SERVER_IMAGES_PULL=/p; /^MYSQL_OPERATIONS_RUNTIME_IMAGE=/p; /^MARIADB_OPERATIONS_RUNTIME_IMAGE=/p; /^MONGO_OPERATIONS_RUNTIME_IMAGE=/p; /^CASSANDRA_OPERATIONS_RUNTIME_IMAGE=/p; /^MYSQL_RESTORE_SERVER_IMAGE=/p; /^MARIADB_RESTORE_SERVER_IMAGE=/p')"
    restore_pull="$(printf '%s\n' "$runtime_overrides" | sed -n 's/^MULTI_ENGINE_RESTORE_SERVER_IMAGES_PULL=//p')"
    restore_pull="${restore_pull:-false}"
    if [[ "$restore_pull" != true && "$restore_pull" != false ]]; then
        msg "ERRO: MULTI_ENGINE_RESTORE_SERVER_IMAGES_PULL deve ser true ou false." "ERROR: MULTI_ENGINE_RESTORE_SERVER_IMAGES_PULL must be true or false."
        return 1
    fi
    timeout="$(printf '%s\n' "$config" | sed -n 's/.*"PHYSICAL_SNAPSHOT_TIMEOUT_MINUTES": "\([^"]*\)".*/\1/p' | sort -u)"
    if [[ ! "$timeout" =~ ^([1-9]|[1-9][0-9]|1[01][0-9]|120)$ ]]; then
        msg "ERRO: PHYSICAL_SNAPSHOT_TIMEOUT_MINUTES deve ser um inteiro de 1 a 120, igual na API e no agente." "ERROR: PHYSICAL_SNAPSHOT_TIMEOUT_MINUTES must be an integer from 1 to 120, the same for the API and the agent."
        return 1
    fi
    # Optional eager preload only. Normal updates prepare engine tools on demand.
    if [ "$(docker compose $COMPOSE_ARGS config --environment | sed -n 's/^ENGINE_RUNTIME_PRELOAD=//p')" = true ]; then
    if printf '%s\n' "$config" | grep -Eiq '"PHYSICAL_SNAPSHOTS_ENABLED": "true"'; then
        if [ ! -f "$DOCKER_OPS_FILE" ]; then
            msg "ERRO: runtimes experimentais indisponíveis. Verifique REGISTRY_OWNER/DUNCKOPS_VERSION e a publicação das imagens, ou desative PHYSICAL_SNAPSHOTS_ENABLED. Os serviços atuais não foram interrompidos." "ERROR: experimental runtimes unavailable. Check REGISTRY_OWNER/DUNCKOPS_VERSION and that the images are published, or disable PHYSICAL_SNAPSHOTS_ENABLED. Current services were not stopped."
            return 1
        fi
        # Compose parses/interpolates overrides as data, including operator .env values.
        snapshot_overrides="$(docker compose $COMPOSE_ARGS config --environment | sed -n '/^MYSQL_SNAPSHOT_RUNTIME_IMAGE=/p; /^MARIADB_SNAPSHOT_RUNTIME_IMAGE=/p')"
        for engine in mysql mariadb; do
            image="$(printf '%s\n' "$snapshot_overrides" | sed -n "s/^${engine^^}_SNAPSHOT_RUNTIME_IMAGE=//p")"
            if [ -n "$image" ] && docker image inspect -- "$image" > /dev/null 2>&1; then
                msg "Usando a imagem local configurada para ${engine}-snapshot-runtime." "Using the configured local image for ${engine}-snapshot-runtime."
                continue
            fi
            if ! COMPOSE_PROFILES= docker compose $COMPOSE_ARGS --profile tools pull "${engine}-snapshot-runtime"; then
                msg "ERRO: ${engine}-snapshot-runtime indisponível. Verifique REGISTRY_OWNER/DUNCKOPS_VERSION e a publicação da imagem, configure o override com uma imagem local ou desative PHYSICAL_SNAPSHOTS_ENABLED. Os serviços atuais não foram interrompidos." "ERROR: ${engine}-snapshot-runtime unavailable. Check REGISTRY_OWNER/DUNCKOPS_VERSION and that the image is published, point the override to a local image, or disable PHYSICAL_SNAPSHOTS_ENABLED. Current services were not stopped."
                return 1
            fi
        done
    fi
    if [ "$multi" = true ]; then
        if [ ! -f "$DOCKER_OPS_FILE" ]; then
            msg "ERRO: Compose de ferramentas ausente; os serviços atuais não foram interrompidos." "ERROR: tools Compose file missing; current services were not stopped."
            return 1
        fi
        # Resolve explicit helper overrides locally; never send local tags/IDs to a registry.
        image="$(docker compose $COMPOSE_ARGS config --environment | sed -n 's/^ENGINE_ARTIFACTS_RUNTIME_IMAGE=//p')"
        if [ -n "$image" ]; then
            docker image inspect -- "$image" > /dev/null 2>&1 || {
                msg "ERRO: ENGINE_ARTIFACTS_RUNTIME_IMAGE deve estar instalada localmente, ou fique vazia para usar a imagem publicada." "ERROR: ENGINE_ARTIFACTS_RUNTIME_IMAGE must be installed locally, or left empty to use the published image."
                return 1
            }
        else
            release_version="$(docker compose $COMPOSE_ARGS config --environment | sed -n 's/^DUNCKOPS_VERSION=//p')"
            if [[ ! "$release_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                msg "ERRO: o runtime de artefatos exige DUNCKOPS_VERSION fixada em uma release X.Y.Z, nunca latest." "ERROR: the artifacts runtime requires DUNCKOPS_VERSION pinned to an X.Y.Z release, never latest."
                return 1
            fi
            COMPOSE_PROFILES= docker compose $COMPOSE_ARGS --profile tools pull engine-artifacts-runtime || { msg "ERRO: engine-artifacts-runtime indisponível; atualização interrompida antes de reiniciar os serviços." "ERROR: engine-artifacts-runtime unavailable; update stopped before restarting services."; return 1; }
        fi
        copy_version="$(docker compose $COMPOSE_ARGS config --environment | sed -n 's/^ENGINE_COPY_RUNTIME_VERSION=//p')"
        copy_version="${copy_version:-$(docker compose $COMPOSE_ARGS config --environment | sed -n 's/^DUNCKOPS_VERSION=//p')}"
        if [[ ! "$copy_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            msg "ERRO: os runtimes de cópia exigem ENGINE_COPY_RUNTIME_VERSION / DUNCKOPS_VERSION X.Y.Z." "ERROR: copy runtimes require ENGINE_COPY_RUNTIME_VERSION / DUNCKOPS_VERSION X.Y.Z."
            return 1
        fi
        for variant in mysql-8.0 mysql-8.4 mariadb-10.11 mariadb-11.4; do
            service="engine-copy-${variant//./-}"
            image="$(docker compose $COMPOSE_ARGS --profile tools config --images "$service")" || return 1
            if docker image inspect -- "$image" > /dev/null 2>&1; then
                continue
            fi
            if [[ "$image" == ghcr.io/* ]]; then
                COMPOSE_PROFILES= docker compose $COMPOSE_ARGS --profile tools pull "$service" || { msg "ERRO: $service indisponível; atualização interrompida antes de reiniciar os serviços." "ERROR: $service unavailable; update stopped before restarting services."; return 1; }
            else
                msg "ERRO: runtime de cópia local/customizado não instalado: $image. Construa-o ou use o prefixo GHCR publicado." "ERROR: local/custom copy runtime not installed: $image. Build it or use the published GHCR prefix."
                return 1
            fi
        done
        for engine in mysql mariadb mongo cassandra; do
            service="${engine}-operations-runtime"
            override_key="${engine^^}_OPERATIONS_RUNTIME_IMAGE"
            image="$(printf '%s\n' "$runtime_overrides" | sed -n "s/^${override_key}=//p")"
            if [ -n "$image" ]; then
                if ! docker image inspect -- "$image" > /dev/null 2>&1; then
                    msg "ERRO: $override_key deve apontar para uma imagem já instalada localmente; instale-a ou deixe vazio para baixar a publicada." "ERROR: $override_key must point to an image already installed locally; install it or leave it empty to pull the published one."
                    return 1
                fi
                continue
            fi
            COMPOSE_PROFILES= docker compose $COMPOSE_ARGS --profile tools pull "$service" || { msg "ERRO: $service indisponível; atualização interrompida antes de reiniciar os serviços." "ERROR: $service unavailable; update stopped before restarting services."; return 1; }
        done
        if [ "$restore_pull" = true ]; then
            for engine in mysql mariadb; do
                image="$(printf '%s\n' "$config" | sed -n "s/.*\"${engine^^}_RESTORE_SERVER_IMAGE\": \"\([^\"]*\)\".*/\1/p" | sort -u)"
                docker image inspect -- "$image" > /dev/null 2>&1 && continue
                COMPOSE_PROFILES= docker compose $COMPOSE_ARGS --profile tools pull "${engine}-restore-server" || return 1
            done
            for image in mysql:8.0 mysql:8.4.11 mariadb:10.11 mariadb:11.4.13 mongo:6.0 mongo:7.0 mongo:8.0 mongo:8.2; do
                docker image inspect -- "$image" > /dev/null 2>&1 && continue
                docker pull "$image" || return 1
            done
        fi
    fi
    fi
    # Ignore inherited tools profiles: engine images are prepared on demand.
    # Offline installs pin some images to local tags (localhost/dunckops-offline/...) that no registry
    # serves: pull only services whose image is not such a local tag already present.
    local pull_services=() svc svc_image
    while read -r svc svc_image; do
        [ -n "$svc" ] || continue
        if [[ "$svc_image" == localhost/* ]] && docker image inspect "$svc_image" > /dev/null 2>&1; then
            msg "  $svc: imagem local $svc_image já presente (pacote offline)." "  $svc: local image $svc_image already present (offline bundle)."
            continue
        fi
        pull_services+=("$svc")
    done < <(COMPOSE_PROFILES= docker compose $COMPOSE_ARGS config | awk '
        /^services:/ { in_services = 1; next }
        in_services && /^[^ ]/ { in_services = 0 }
        in_services && /^  [A-Za-z0-9_.-]+:$/ { service = substr($1, 1, length($1) - 1) }
        in_services && /^    image: / { print service, $2 }')
    if [ "${#pull_services[@]}" -gt 0 ]; then
        COMPOSE_PROFILES= docker compose $COMPOSE_ARGS pull "${pull_services[@]}"
    fi

    if [ -f "$DOCKER_OPS_FILE" ] && [ "$(docker compose $COMPOSE_ARGS config --environment | sed -n 's/^ENGINE_RUNTIME_PRELOAD=//p')" = true ]; then
        docker compose $COMPOSE_ARGS --profile tools pull backup-runtime
    fi
}

build_postgres_images() {
    local dockerfile="infra/docker/postgres/Dockerfile"
    local context="infra/docker/postgres"
    local majors="${POSTGRES_IMAGE_MAJORS:-15 16 17 18}"

    if [ ! -f "$dockerfile" ]; then
        msg "ERRO: Dockerfile do PostgreSQL customizado não encontrado em $dockerfile." "ERROR: custom PostgreSQL Dockerfile not found at $dockerfile."
        exit 1
    fi

    for major in $majors; do
        msg "  - Construindo dunckops-postgres:${major}-alpine..." "  - Building dunckops-postgres:${major}-alpine..."
        docker build \
            -t "dunckops-postgres:${major}-alpine" \
            --build-arg "POSTGRES_MAJOR=${major}" \
            -f "$dockerfile" \
            "$context"
    done
}

download_file() {
    local remote_path="$1"
    local output_path="$2"

    mkdir -p "$(dirname "$output_path")"
    case "$remote_path" in scripts/*) remote_path="infra/$remote_path" ;; esac

    if command -v curl &> /dev/null; then
        curl --proto '=https' --tlsv1.2 -fsS --max-time 60 "${BASE_URL}/${remote_path}" -o "$output_path"
    elif command -v wget &> /dev/null; then
        wget -q "${BASE_URL}/${remote_path}" -O "$output_path"
    else
        msg "ERRO: curl ou wget é necessário." "ERROR: curl or wget is required."
        exit 1
    fi
}

download_postgres_build_assets() {
    download_file "infra/docker/postgres/Dockerfile" "infra/docker/postgres/Dockerfile"
    download_file "infra/docker/postgres/wal-push-wrapper.sh" "infra/docker/postgres/wal-push-wrapper.sh"
    chmod +x "infra/docker/postgres/wal-push-wrapper.sh"
}

msg "Criando backup antes da atualização..." "Creating pre-update backup..."
update_state backup backup_running
command -v curl >/dev/null 2>&1 || { msg "ERRO: instale o curl para validar o serviço local; os serviços não foram interrompidos." "ERROR: install curl to check the local service; services were not stopped."; exit 1; }
# Published installations may not yet contain this helper. Fetch before downtime.
download_file "scripts/install-ports.sh" "scripts/install-ports.sh.new"
mv "scripts/install-ports.sh.new" "scripts/install-ports.sh"
source "scripts/install-ports.sh"
configure_bundled_minio_profile
port_environment="$(docker compose $COMPOSE_ARGS config --environment)"
for port_key in WEB_PORT API_PORT LOCAL_MINIO_API_PORT LOCAL_MINIO_CONSOLE_PORT; do
    port_value="$(printf '%s\n' "$port_environment" | sed -n "s/^${port_key}=//p")"
    case "$port_key" in
        WEB_PORT) port_value="${port_value:-9000}" ;;
        API_PORT) port_value="${port_value:-9100}" ;;
        LOCAL_MINIO_API_PORT) port_value="${port_value:-127.0.0.1:9002}" ;;
        LOCAL_MINIO_CONSOLE_PORT) port_value="${port_value:-127.0.0.1:9001}" ;;
    esac
    parse_install_binding "$port_value"
    export "$port_key=$port_value"
done
configure_install_minio_endpoint "$port_environment"
"$SCRIPT_DIR/backup-before-update.sh"

# Only replace the release pin and public engine switches; never source .env or rewrite secret values.
# MySQL, MariaDB and MongoDB are public engines and always enabled (migrates older installs).
old_version="$(docker compose $COMPOSE_ARGS config --environment | sed -n 's/^DUNCKOPS_VERSION=//p')"
[[ "$old_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { msg 'ERRO: versão instalada inválida.' 'ERROR: invalid installed version.'; exit 1; }
[ "$(printf '%s\n' "$old_version" "$TARGET_VERSION" | sort -V | head -n 1)" = "$old_version" ] && [ "$old_version" != "$TARGET_VERSION" ] || {
    msg 'ERRO: a versão de destino deve ser mais nova que a instalada.' 'ERROR: target must be newer than installed release.'; exit 1;
}
pin_file="$(mktemp .env.update.XXXXXX)"
awk -v version="$TARGET_VERSION" '
    /^[[:space:]]*DUNCKOPS_VERSION[[:space:]]*=/ { if (!found++) print "DUNCKOPS_VERSION=" version; next }
    /^[[:space:]]*MULTI_ENGINE_OPERATIONS_ENABLED[[:space:]]*=/ { if (!multi++) print "MULTI_ENGINE_OPERATIONS_ENABLED=true"; next }
    /^[[:space:]]*PHYSICAL_SNAPSHOTS_ENABLED[[:space:]]*=/ { if (!physical++) print "PHYSICAL_SNAPSHOTS_ENABLED=true"; next }
    { print }
    END {
        if (!found) print "DUNCKOPS_VERSION=" version
        if (!multi) print "MULTI_ENGINE_OPERATIONS_ENABLED=true"
        if (!physical) print "PHYSICAL_SNAPSHOTS_ENABLED=true"
    }
' .env > "$pin_file"
chmod --reference=.env "$pin_file"
chown --reference=.env "$pin_file"
mv "$pin_file" .env
unset DUNCKOPS_VERSION

msg "Baixando os arquivos Compose..." "Downloading current Compose files..."
download_file "$COMPOSE_FILE" "$COMPOSE_FILE.new"
download_file "$DOCKER_OPS_FILE" "$DOCKER_OPS_FILE.new"
mv "$COMPOSE_FILE.new" "$COMPOSE_FILE"
mv "$DOCKER_OPS_FILE.new" "$DOCKER_OPS_FILE"
# SQL Server/Oracle were removed from the product; drop their leftover profile files.
rm -f docker-compose.sqlserver-tls.yml scripts/sqlserver-profile.sh
# Signed approval of the target Docker Agent image (remote agents over SSH). A stale envelope is never kept.
mkdir -p agent-release
if download_file "agent-release-envelope.json" "agent-release/envelope.json.new" 2> /dev/null; then
    mv agent-release/envelope.json.new agent-release/envelope.json
    chmod 644 agent-release/envelope.json
else
    rm -f agent-release/envelope.json.new agent-release/envelope.json
    msg "AVISO: aprovação assinada do agente remoto indisponível para v${TARGET_VERSION}; instalar agentes via SSH exigirá aprovação manual." "WARN: signed remote agent approval unavailable for v${TARGET_VERSION}; SSH agent installation will require manual approval."
fi
chmod 755 agent-release

msg "Baixando as imagens da versão..." "Pulling pinned release images..."
update_state pulling pulling_images
pull_managed_images
for service in api worker web docker-agent; do
    image="$(platform_image "$service")"
    [ "$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.version"}}' "$image")" = "$TARGET_VERSION" ] || {
        msg 'ERRO: a imagem baixada não corresponde à versão aprovada. Nenhum serviço foi reiniciado.' 'ERROR: pulled platform image does not match the approved release. No services restarted.'; exit 1;
    }
done

msg "Reiniciando os serviços..." "Restarting services..."
update_state restarting restarting_platform
restarting=true
# Do not stop PostgreSQL, MinIO, or customer database containers.
# --no-deps skips one-shot init services: fix the backups volume owner (uid 1001) explicitly.
if docker compose $COMPOSE_ARGS config --services | grep -qx backups-init; then
    COMPOSE_PROFILES= docker compose $COMPOSE_ARGS run --rm --no-deps backups-init
fi
COMPOSE_PROFILES= docker compose $COMPOSE_ARGS up -d --no-deps api docker-agent
wait_install_ready
COMPOSE_PROFILES= docker compose $COMPOSE_ARGS up -d --no-deps worker web
wait_install_ready
for service in api worker web docker-agent; do
    container="$(docker compose $COMPOSE_ARGS ps -q "$service")"
    [ -n "$container" ]
    [ "$(docker inspect --format '{{.State.Running}}' "$container")" = true ]
    image="$(docker inspect --format '{{.Image}}' "$container")"
    [ "$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.version"}}' "$image")" = "$TARGET_VERSION" ]
done

download_file "scripts/update.sh" "scripts/update.sh.new"
download_file "scripts/rollback.sh" "scripts/rollback.sh.new"
download_file "scripts/backup-before-update.sh" "scripts/backup-before-update.sh.new"
for script in update.sh rollback.sh backup-before-update.sh; do
    mv "scripts/$script.new" "scripts/$script"
    chmod +x "scripts/$script"
done

# Disk space: remove DunckOps images of older releases, keeping the new one and the previous one (rollback.sh returns
# to it without a download). Images still used by any container, running or stopped, are kept by Docker itself.
# Best effort: a failure here never fails a verified update.
prune_old_release_images() {
    local ref tag removed=0
    while IFS= read -r ref; do
        [[ "$ref" =~ ^ghcr\.io/[A-Za-z0-9_.-]+/dunckops-[a-z0-9-]+:([0-9]+\.[0-9]+\.[0-9]+)$ ]] || continue
        tag="${BASH_REMATCH[1]}"
        if [ "$tag" = "$TARGET_VERSION" ] || [ "$tag" = "$old_version" ]; then continue; fi
        if docker image rm -- "$ref" > /dev/null 2>&1; then removed=$((removed + 1)); fi
    done < <(docker image ls --format '{{.Repository}}:{{.Tag}}' 2> /dev/null || true)
    msg "Imagens de versões antigas removidas: $removed (mantidas: $TARGET_VERSION e $old_version)." "Images of older releases removed: $removed (kept: $TARGET_VERSION and $old_version)."
}
prune_old_release_images || true

echo ""
msg "=== Atualização concluída ===" "=== Update Complete ==="
update_state completed release_verified
if [ -z "${UPDATE_STATUS_FILE:-}" ]; then
    docker rm -f dunckops-release-updater >/dev/null 2>&1 || true
fi
echo ""
msg "Status: docker compose $COMPOSE_ARGS ps" "Check status: docker compose $COMPOSE_ARGS ps"
msg "Logs:   docker compose $COMPOSE_ARGS logs -f" "View logs:    docker compose $COMPOSE_ARGS logs -f"
echo ""
