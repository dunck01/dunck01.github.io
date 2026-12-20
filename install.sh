#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077

# Messages in Brazilian Portuguese or English: DUNCKOPS_LANG (pt-BR|en), else the language saved by a previous
# installation, else the system locale. The choice is saved in .env, so update.sh and rollback.sh keep it.
dunckops_lang() {
    local value="${DUNCKOPS_LANG:-}"
    if [ -z "$value" ] && [ -r "$1" ]; then value="$(sed -n 's/^DUNCKOPS_LANG=//p' "$1" 2>/dev/null | tail -n 1)"; fi
    [ -n "$value" ] || value="${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}"
    case "$value" in pt*|PT*) printf 'pt-BR' ;; *) printf 'en' ;; esac
}
L() { if [ "$DK_LANG" = pt-BR ]; then printf '%s' "$1"; else printf '%s' "$2"; fi; }
msg() { L "$1" "$2"; printf '\n'; }
DK_LANG="$(dunckops_lang "${DUNCKOPS_INSTALL_DIR:-/opt/dunckops}/.env")"

# The installer writes to /opt and manages Docker: run it as root. `curl ... | bash` from a regular user re-runs
# itself through sudo (from the file it was started from, or downloaded again when it came through a pipe),
# keeping the operator's DUNCKOPS_* overrides.
if [ "$(id -u)" -ne 0 ]; then
    if ! command -v sudo > /dev/null 2>&1; then
        msg "ERRO: rode o instalador como root (ex.: su -c 'curl -fsSL https://get.dunckops.com/install.sh | bash')." \
            "ERROR: run the installer as root (e.g. su -c 'curl -fsSL https://get.dunckops.com/install.sh | bash')."
        exit 1
    fi
    msg "Reexecutando o instalador como root (sudo)..." "Re-running the installer as root (sudo)..."
    self="${BASH_SOURCE[0]:-}"
    if [ -z "$self" ] || [ ! -f "$self" ]; then
        self="$(mktemp)"
        curl -fsSL "${DUNCKOPS_BASE_URL:-https://get.dunckops.com}/install.sh" -o "$self"
    fi
    keep_env=()
    for name in $(compgen -e); do
        case "$name" in
            DUNCKOPS_*|REGISTRY_OWNER|INSTALL_ACCESS_HOST|Setup__Token|WEB_PORT|API_PORT|LANG|LC_ALL|LC_MESSAGES) keep_env+=("$name=${!name}") ;;
        esac
    done
    exec sudo env "${keep_env[@]}" bash "$self" "$@"
fi

echo "=============================================="
msg "  DunckOps Platform - Instalador de produção" "  DunckOps Platform - Production installer"
echo "=============================================="
echo ""

REGISTRY_OWNER="${REGISTRY_OWNER:-dunck01}"
BASE_URL="${DUNCKOPS_BASE_URL:-https://get.dunckops.com}"
LEGACY_DB_PASSWORD="pitr-local"
INSTALL_DIR="${DUNCKOPS_INSTALL_DIR:-/opt/dunckops}"

prompt_input() {
    local prompt_text="$1"
    local result_var="$2"
    local secret="${3:-false}"
    local value=""

    if [ -r /dev/tty ]; then
        if [ "$secret" = "true" ]; then
            printf '%s' "$prompt_text" > /dev/tty
            if ! IFS= read -r -s value < /dev/tty; then
                return 1
            fi
            printf '\n' > /dev/tty
        else
            printf '%s' "$prompt_text" > /dev/tty
            if ! IFS= read -r value < /dev/tty; then
                return 1
            fi
        fi
    else
        if [ "$secret" = "true" ]; then
            printf '%s' "$prompt_text"
            if ! IFS= read -r -s value; then
                return 1
            fi
            printf '\n'
        else
            printf '%s' "$prompt_text"
            if ! IFS= read -r value; then
                return 1
            fi
        fi
    fi

    printf -v "$result_var" '%s' "$value"
}

random_secret() {
    if command -v openssl &> /dev/null; then
        openssl rand -hex 32
    else
        od -An -N32 -tx1 /dev/urandom | tr -d ' \n'
    fi
}

# Fresh installs get a random DB password. A pre-existing Postgres volume was
# initialized with the legacy default, so keep it to avoid locking the API out.
new_db_password() {
    if [ -n "${DUNCKOPS_DEFAULT_DB_PASSWORD:-}" ]; then
        printf '%s' "$DUNCKOPS_DEFAULT_DB_PASSWORD"
    elif docker volume ls -q 2>/dev/null | grep -q 'dunckops-db-data$'; then
        printf '%s' "$LEGACY_DB_PASSWORD"
    else
        random_secret
    fi
}

set_env_value() {
    local key="$1"
    local value="$2"

    if [[ "$key" == DUNCKOPS_SETUP_TOKEN ]]; then
        value="${value//\\/\\\\}"
        value="${value//\"/\\\"}"
        value="${value//\$/\$\$}"
        value="\"$value\""
    fi
    if grep -q "^${key}=" .env; then
        sed -i "/^${key}=/d" .env
        printf '%s=%s\n' "$key" "$value" >> .env
    else
        printf '%s=%s\n' "$key" "$value" >> .env
    fi
}

# Read only data, never source an operator-provided .env as shell code.
read_env_value() {
    local value
    value="$(sed -n "s/^${1}=//p" .env | tail -n 1)"
    value="${value%$'\r'}"
    if [[ "$value" == \'*\' ]]; then
        value="${value:1:${#value}-2}"
        value="${value//\\\'/\'}"
    elif [[ "$value" == \"*\" ]]; then
        value="${value:1:${#value}-2}"
        value="${value//\$\$/\$}"
        value="${value//\\\"/\"}"
        value="${value//\\\\/\\}"
    fi
    printf '%s' "$value"
}

download_file() {
    local remote_path="$1"
    local output_path="$2"

    mkdir -p "$(dirname "$output_path")"

    if command -v curl &> /dev/null; then
        curl -fsSL "${BASE_URL}/${remote_path}" -o "$output_path"
    elif command -v wget &> /dev/null; then
        wget -q "${BASE_URL}/${remote_path}" -O "$output_path"
    else
        msg "ERRO: curl ou wget não está instalado." "ERROR: curl or wget is not installed."
        exit 1
    fi
}

resolve_latest_release_version() {
    local metadata version
    if command -v curl >/dev/null 2>&1; then
        metadata="$(curl -fsSL --max-time 20 "${BASE_URL}/version.json")" || return 1
    elif command -v wget >/dev/null 2>&1; then
        metadata="$(wget -q -T 20 -O - "${BASE_URL}/version.json")" || return 1
    else
        return 1
    fi
    version="$(printf '%s\n' "$metadata" | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([0-9.]*\)".*/\1/p')"
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    printf '%s' "$version"
}

download_postgres_build_assets() {
    download_file "infra/docker/postgres/Dockerfile" "infra/docker/postgres/Dockerfile"
    msg "  infra/docker/postgres/Dockerfile (atualizado)" "  infra/docker/postgres/Dockerfile (updated)"

    download_file "infra/docker/postgres/wal-push-wrapper.sh" "infra/docker/postgres/wal-push-wrapper.sh"
    chmod +x "infra/docker/postgres/wal-push-wrapper.sh"
    msg "  infra/docker/postgres/wal-push-wrapper.sh (atualizado)" "  infra/docker/postgres/wal-push-wrapper.sh (updated)"
}

download_support_scripts() {
    download_file "scripts/install-ports.sh" "scripts/install-ports.sh"
    download_file "scripts/update.sh" "scripts/update.sh"
    chmod +x "scripts/update.sh"
    msg "  scripts/update.sh (atualizado)" "  scripts/update.sh (updated)"

    download_file "scripts/rollback.sh" "scripts/rollback.sh"
    chmod +x "scripts/rollback.sh"
    msg "  scripts/rollback.sh (atualizado)" "  scripts/rollback.sh (updated)"

    download_file "scripts/backup-before-update.sh" "scripts/backup-before-update.sh"
    chmod +x "scripts/backup-before-update.sh"
    msg "  scripts/backup-before-update.sh (atualizado)" "  scripts/backup-before-update.sh (updated)"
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

prepare_install_dir() {
    mkdir -p "$INSTALL_DIR"
    cd "$INSTALL_DIR"
}

pull_managed_images() {
    local config timeout runtime_overrides snapshot_overrides engine image key value multi sql restore_pull service override_key
    config="$(docker compose $COMPOSE_ARGS config --format json)"
    local release_version
    release_version="$(docker compose $COMPOSE_ARGS config --environment | sed -n 's/^DUNCKOPS_VERSION=//p')"
    if [[ ! "$release_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        msg "ERRO: DUNCKOPS_VERSION exige uma release X.Y.Z publicada, nunca latest. Nenhum download ou serviço foi iniciado." "ERROR: DUNCKOPS_VERSION requires a published X.Y.Z release, never latest. Nothing was pulled or started."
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
    # Optional eager preload only. Normal installations prepare engine tools on demand.
    if [ "$(docker compose $COMPOSE_ARGS config --environment | sed -n 's/^ENGINE_RUNTIME_PRELOAD=//p')" = true ]; then
    if printf '%s\n' "$config" | grep -Eiq '"PHYSICAL_SNAPSHOTS_ENABLED": "true"'; then
        if [ ! -f "$DOCKER_OPS_FILE" ]; then
            msg "ERRO: runtimes experimentais indisponíveis. Verifique REGISTRY_OWNER/DUNCKOPS_VERSION e a publicação das imagens, ou desative PHYSICAL_SNAPSHOTS_ENABLED. Nenhum serviço foi iniciado." "ERROR: experimental runtimes unavailable. Check REGISTRY_OWNER/DUNCKOPS_VERSION and that the images are published, or disable PHYSICAL_SNAPSHOTS_ENABLED. No service was started."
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
                msg "ERRO: ${engine}-snapshot-runtime indisponível. Verifique REGISTRY_OWNER/DUNCKOPS_VERSION e a publicação da imagem, configure o override com uma imagem local ou desative PHYSICAL_SNAPSHOTS_ENABLED. Nenhum serviço foi iniciado." "ERROR: ${engine}-snapshot-runtime unavailable. Check REGISTRY_OWNER/DUNCKOPS_VERSION and that the image is published, point the override to a local image, or disable PHYSICAL_SNAPSHOTS_ENABLED. No service was started."
                return 1
            fi
        done
    fi
    if [ "$multi" = true ]; then
        if [ ! -f "$DOCKER_OPS_FILE" ]; then
            msg "ERRO: Compose de ferramentas ausente; nenhum serviço foi iniciado." "ERROR: tools Compose file missing; no service was started."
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
            COMPOSE_PROFILES= docker compose $COMPOSE_ARGS --profile tools pull engine-artifacts-runtime || msg "AVISO: engine-artifacts-runtime indisponível para download; continuando." "WARNING: engine-artifacts-runtime could not be pulled; continuing."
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
                COMPOSE_PROFILES= docker compose $COMPOSE_ARGS --profile tools pull "$service" || msg "AVISO: $service indisponível para download; continuando." "WARNING: $service could not be pulled; continuing."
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
            COMPOSE_PROFILES= docker compose $COMPOSE_ARGS --profile tools pull "$service" || msg "AVISO: $service indisponível para download; continuando." "WARNING: $service could not be pulled; continuing."
        done
        if [ "$restore_pull" = true ]; then
            for engine in mysql mariadb; do
                image="$(printf '%s\n' "$config" | sed -n "s/.*\"${engine^^}_RESTORE_SERVER_IMAGE\": \"\([^\"]*\)\".*/\1/p" | sort -u)"
                docker image inspect -- "$image" > /dev/null 2>&1 && continue
                COMPOSE_PROFILES= docker compose $COMPOSE_ARGS --profile tools pull "${engine}-restore-server" || return 1
            done
            for image in mysql:8.0 mysql:8.4 mariadb:10.11 mariadb:11.4 mongo:6.0 mongo:7.0 mongo:8.0; do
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

package_manager_is_busy() {
    local lock_file
    local lock_files=(
        /var/lib/dpkg/lock-frontend
        /var/lib/dpkg/lock
        /var/cache/apt/archives/lock
    )

    for lock_file in "${lock_files[@]}"; do
        if [ -e "$lock_file" ] && fuser "$lock_file" >/dev/null 2>&1; then
            return 0
        fi
    done

    return 1
}

as_root() {
    if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo "$@"; fi
}

# Only for a Docker Engine this installer just installed (no images yet, no daemon.json of the operator):
# - the classic overlay2 store keeps each image once; the containerd image store (default since Docker 29)
#   also keeps a compressed copy of every layer (~300 MB more for the platform images);
# - the downloaded .deb/.rpm packages are no longer needed (~200 MB).
# Errors here never stop the installation: Docker keeps working with its defaults.
configure_new_docker_storage() {
    if [ ! -e /etc/docker/daemon.json ] && [ -z "$(docker images -q 2>/dev/null || as_root docker images -q 2>/dev/null)" ]; then
        if as_root mkdir -p /etc/docker \
            && printf '{\n  "features": {\n    "containerd-snapshotter": false\n  }\n}\n' | as_root tee /etc/docker/daemon.json > /dev/null \
            && as_root systemctl restart docker; then
            msg "Docker configurado para guardar cada imagem uma única vez (overlay2)." "Docker set to store each image only once (overlay2)."
        else
            msg "Aviso: não foi possível ajustar o armazenamento do Docker; seguindo com o padrão." "Warning: could not adjust Docker storage; keeping the default."
            as_root rm -f /etc/docker/daemon.json 2>/dev/null || true
            as_root systemctl restart docker 2>/dev/null || true
        fi
    fi
    if command -v apt-get &> /dev/null; then
        as_root apt-get clean 2>/dev/null || true
    elif command -v dnf &> /dev/null; then
        as_root dnf clean packages 2>/dev/null || true
    elif command -v yum &> /dev/null; then
        as_root yum clean packages 2>/dev/null || true
    fi
}

if ! command -v docker &> /dev/null; then
    msg "Docker não encontrado. Instalando..." "Docker not found. Installing..."
    echo ""

    if command -v fuser &> /dev/null; then
        while package_manager_is_busy; do
            msg "Aguardando o sistema liberar o gerenciador de pacotes... (pode levar alguns minutos em uma VPS nova)" "Waiting for the system to release the package manager... (may take a few minutes on a new VPS)"
            sleep 10
        done
    fi

    curl -fsSL https://get.docker.com | sh
    configure_new_docker_storage
    echo ""
    msg "Docker instalado com sucesso." "Docker installed successfully."
fi

if ! docker compose version &> /dev/null; then
    msg "ERRO: Docker Compose v2 não está disponível." "ERROR: Docker Compose v2 is not available."
    msg "O script oficial do Docker deveria ter instalado o Compose." "The official Docker script should have installed Compose."
    msg "Instale manualmente: https://docs.docker.com/compose/install/" "Install it manually: https://docs.docker.com/compose/install/"
    exit 1
fi

prepare_install_dir

echo ""
msg "[1/5] Preparando a instalação..." "[1/5] Preparing the installation..."
msg "Usando imagens públicas em ghcr.io/${REGISTRY_OWNER}." "Using public images from ghcr.io/${REGISTRY_OWNER}."
msg "Diretório de instalação: $INSTALL_DIR" "Installation directory: $INSTALL_DIR"

echo ""
msg "[2/5] Baixando arquivos de configuração..." "[2/5] Downloading configuration files..."

COMPOSE_FILE="docker-compose.prod.yml"
DOCKER_OPS_FILE="docker-compose.docker-ops.prod.yml"
ENV_EXAMPLE=".env.production.example"
REMOTE_ENV_EXAMPLE="env.production.example"

for filename in "$COMPOSE_FILE" "$DOCKER_OPS_FILE"; do
    download_file "$filename" "$filename"
    msg "  $filename (atualizado)" "  $filename (updated)"
done

download_file "$REMOTE_ENV_EXAMPLE" "$ENV_EXAMPLE"
msg "  $ENV_EXAMPLE (atualizado)" "  $ENV_EXAMPLE (updated)"

download_support_scripts

echo ""
msg "[3/5] Configurando variáveis de ambiente..." "[3/5] Configuring environment variables..."

INSTALL_FRESH=false
if [ ! -f .env ]; then
    INSTALL_FRESH=true
    if [ -f .env.production.example ]; then
        cp .env.production.example .env
    else
        touch .env
    fi
    # Template ports are implicit until preflight succeeds, including after retries.
    sed -i '/^WEB_PORT=/d; /^API_PORT=/d; /^LOCAL_MINIO_API_PORT=/d; /^LOCAL_MINIO_CONSOLE_PORT=/d' .env
    set_env_value "DUNCKOPS_INSTALL_PORTS_PENDING" "true"

    msg "Gerando os segredos locais no arquivo .env..." "Generating local secrets in the .env file..."
    echo ""

    enc_key="$(random_secret)"
    jwt_key="$(random_secret)"
    agent_key="$(random_secret)"

    echo ""
    msg "Aplicando valores no .env..." "Writing values to .env..."

    set_env_value "DUNCKOPS_DB_PASSWORD" "$(new_db_password)"
    set_env_value "Encryption__MasterKey" "$enc_key"
    set_env_value "Jwt__Key" "$jwt_key"
    set_env_value "DOCKER_AGENT_KEY" "$agent_key"

    echo ""
    msg ".env configurado." ".env configured."
else
    msg "Arquivo .env já existe; mantendo a configuração atual." ".env already exists; keeping the current configuration."
fi

set_env_value "DUNCKOPS_LANG" "$DK_LANG"

# MySQL, MariaDB and MongoDB are public engines: always enabled, also when reinstalling older setups.
set_env_value "MULTI_ENGINE_OPERATIONS_ENABLED" "true"
set_env_value "PHYSICAL_SNAPSHOTS_ENABLED" "true"

# Validate shell overrides only; persisted values and SQL settings are resolved by Compose below.
provisioning_keys=(MULTI_ENGINE_OPERATIONS_ENABLED ENGINE_PROVISIONING_ALLOW_IMAGE_PULL)
for key in "${provisioning_keys[@]}"; do
    if [[ -v "$key" ]]; then
        value="${!key}"
    else
        continue
    fi
    case "$value" in
        ""|true|false) ;;
        *) msg "ERRO: $key deve ser true ou false." "ERROR: $key must be true or false."; exit 1 ;;
    esac
    if [[ -v "$key" && -z "$value" ]]; then
        msg "ERRO: $key deve ser true ou false." "ERROR: $key must be true or false."
        exit 1
    fi
done
for key in "${provisioning_keys[@]}"; do
    if [[ -v "$key" ]]; then
        set_env_value "$key" "${!key}"
    fi
done

if [ -z "${DUNCKOPS_VERSION:-}" ]; then
    latest_release="$(resolve_latest_release_version || true)"
    if [ -n "$latest_release" ]; then
        DUNCKOPS_VERSION="$latest_release"
        msg "Versão publicada mais recente: $DUNCKOPS_VERSION" "Latest published version: $DUNCKOPS_VERSION"
    else
        DUNCKOPS_VERSION="$(read_env_value DUNCKOPS_VERSION)"
        if [ -n "$DUNCKOPS_VERSION" ]; then
            msg "Aviso: não foi possível consultar version.json; mantendo a versão do .env: $DUNCKOPS_VERSION" "Warning: could not read version.json; keeping the version from .env: $DUNCKOPS_VERSION"
        fi
    fi
fi
if [ -z "${DUNCKOPS_VERSION:-}" ]; then
    msg "ERRO: não foi possível detectar a versão publicada nem a versão do .env. Defina DUNCKOPS_VERSION=X.Y.Z e tente de novo." "ERROR: could not find the published version nor a version in .env. Set DUNCKOPS_VERSION=X.Y.Z and try again."
    exit 1
fi
if [[ ! "$DUNCKOPS_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    msg "ERRO: DUNCKOPS_VERSION exige uma release X.Y.Z publicada, nunca latest." "ERROR: DUNCKOPS_VERSION requires a published X.Y.Z release, never latest."
    exit 1
fi
set_env_value "DUNCKOPS_VERSION" "$DUNCKOPS_VERSION"
export DUNCKOPS_VERSION

# Signed approval of this release's Docker Agent image, used to install agents on remote servers over SSH.
# The trust anchor ships inside the API/Worker images; missing envelope only disables remote agent installation.
mkdir -p agent-release
if download_file "releases/v${DUNCKOPS_VERSION}/agent-release-envelope.json" "agent-release/envelope.json.new" 2> /dev/null; then
    mv agent-release/envelope.json.new agent-release/envelope.json
    chmod 644 agent-release/envelope.json
else
    rm -f agent-release/envelope.json.new agent-release/envelope.json
    msg "Aviso: aprovação assinada do agente remoto indisponível para v${DUNCKOPS_VERSION}; instalar agentes via SSH exigirá aprovação manual." "Warning: signed remote agent approval unavailable for v${DUNCKOPS_VERSION}; installing agents over SSH will require manual approval."
fi
chmod 755 agent-release

chmod 600 .env

# Optional first-owner token: kept only when the operator set one (DUNCKOPS_SETUP_TOKEN). Without it, whoever opens
# /setup first creates the administrator, so the installer tells the operator to do it right away.
setup_token="$(read_env_value Setup__Token)"
setup_token="${setup_token:-$(read_env_value DUNCKOPS_SETUP_TOKEN)}"
setup_token="${setup_token:-${Setup__Token:-${DUNCKOPS_SETUP_TOKEN:-}}}"
if [[ -n "${setup_token//[[:space:]]/}" ]]; then
    if [[ ${#setup_token} -lt 32 || "$setup_token" == *[$'\r\n']* ]]; then
        msg "ERRO: DUNCKOPS_SETUP_TOKEN deve ter pelo menos 32 caracteres e ser seguro para o .env (ou ficar vazio)." "ERROR: DUNCKOPS_SETUP_TOKEN must have at least 32 characters and be safe for .env (or be empty)."
        exit 1
    fi
    set_env_value "DUNCKOPS_SETUP_TOKEN" "$setup_token"
    export DUNCKOPS_SETUP_TOKEN="$setup_token" Setup__Token="$setup_token"
else
    unset DUNCKOPS_SETUP_TOKEN Setup__Token
fi

# New installations run the control database on the slim control-db image (PostgreSQL 17 without the JIT).
# An existing control database volume keeps the image it was created with (postgres:17-alpine).
if [ "$INSTALL_FRESH" = true ] && [ -z "$(read_env_value DUNCKOPS_CONTROL_DB_IMAGE)" ] \
    && ! docker volume ls -q 2>/dev/null | grep -q 'dunckops-db-data$'; then
    set_env_value "DUNCKOPS_CONTROL_DB_IMAGE" "ghcr.io/${REGISTRY_OWNER}/dunckops-control-db:${DUNCKOPS_VERSION}"
fi

if ! grep -q "^DUNCKOPS_DB_PASSWORD=" .env; then
    # Existing .env from an older release: its volume used the legacy default.
    set_env_value "DUNCKOPS_DB_PASSWORD" "${DUNCKOPS_DEFAULT_DB_PASSWORD:-$LEGACY_DB_PASSWORD}"
fi

source scripts/install-ports.sh
configure_bundled_minio_profile
detect_install_access_host online
configure_install_ports

echo ""
msg "[4/5] Baixando imagens Docker..." "[4/5] Pulling Docker images..."

COMPOSE_ARGS="-f $COMPOSE_FILE"
if [ -f "$DOCKER_OPS_FILE" ]; then
    COMPOSE_ARGS="$COMPOSE_ARGS -f $DOCKER_OPS_FILE"
fi

pull_managed_images

echo ""
msg "[5/5] Iniciando serviços..." "[5/5] Starting services..."

# NAS: DUNCKOPS_BACKUP_NFS=host:/caminho[,opcoes-nfs] cria o volume de backups sobre NFS. API, worker, agente,
# bancos e runtimes montam esse volume em /backups, entao o destino "Disco local / NAS" passa a gravar no NAS.
configure_backup_nfs() {
    local nfs="${DUNCKOPS_BACKUP_NFS:-}" target extra="" host path
    [ -n "$nfs" ] || return 0
    if docker volume inspect dunckops-local-backups >/dev/null 2>&1; then
        msg "Aviso: o volume dunckops-local-backups já existe; DUNCKOPS_BACKUP_NFS só vale para um volume novo. Nada foi alterado." "Warning: the dunckops-local-backups volume already exists; DUNCKOPS_BACKUP_NFS only applies to a new volume. Nothing was changed."
        return 0
    fi
    target="${nfs%%,*}"
    [[ "$nfs" == *,* ]] && extra=",${nfs#*,}"
    host="${target%%:*}"
    path="${target#*:}"
    if [ -z "$host" ] || [ "$host" = "$target" ] || [[ "$path" != /* ]] || [[ "$nfs" =~ [[:space:]\'\"] ]]; then
        msg "ERRO: DUNCKOPS_BACKUP_NFS deve ser host:/caminho[,opções]. Nenhum serviço foi iniciado." "ERROR: DUNCKOPS_BACKUP_NFS must be host:/path[,options]. No service was started."
        exit 1
    fi
    docker volume create --driver local --opt type=nfs --opt "o=addr=${host},rw,nfsvers=4.1${extra}" \
        --opt "device=:${path}" dunckops-local-backups >/dev/null
    if ! docker run --rm -v dunckops-local-backups:/probe docker.io/library/busybox:1.36 \
        sh -c 'touch /probe/.dunckops-nfs-check && rm /probe/.dunckops-nfs-check' >/dev/null 2>&1; then
        docker volume rm dunckops-local-backups >/dev/null 2>&1 || true
        msg "ERRO: o NAS ${target} não aceitou gravação (verifique export, rede e root_squash). Nenhum serviço foi iniciado." "ERROR: the NAS ${target} refused writes (check the export, network and root_squash). No service was started."
        exit 1
    fi
    msg "Volume de backups criado no NAS ${target}." "Backup volume created on the NAS ${target}."
}

configure_backup_nfs
docker rm -f dunckops-release-updater >/dev/null 2>&1 || true
COMPOSE_PROFILES="$(install_profiles)" docker compose $COMPOSE_ARGS up -d

echo ""
echo ""
msg "Verificando status..." "Checking status..."

wait_install_ready
docker compose $COMPOSE_ARGS ps

echo ""
echo "=============================================="
msg "  Instalação concluída!" "  Installation complete!"
echo "=============================================="
echo ""
msg "Comandos úteis:" "Useful commands:"
echo "  Status   : docker compose $COMPOSE_ARGS ps"
echo "  Logs     : docker compose $COMPOSE_ARGS logs -f"
msg "  Atualizar: cd $INSTALL_DIR && ./scripts/update.sh" "  Update   : cd $INSTALL_DIR && ./scripts/update.sh"
msg "  Rollback : cd $INSTALL_DIR && ./scripts/rollback.sh <versao>" "  Rollback : cd $INSTALL_DIR && ./scripts/rollback.sh <version>"
msg "  Senha    : sudo docker exec -it dunckops-api dunckops reset-password <email>" "  Password : sudo docker exec -it dunckops-api dunckops reset-password <email>"
echo ""
report_install_access setup
echo ""
