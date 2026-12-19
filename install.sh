#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077

# The installer writes to /opt and manages Docker: run it as root. `curl ... | bash` from a regular user re-runs
# itself through sudo (from the file it was started from, or downloaded again when it came through a pipe),
# keeping the operator's DUNCKOPS_* overrides.
if [ "$(id -u)" -ne 0 ]; then
    if ! command -v sudo > /dev/null 2>&1; then
        echo "ERRO: rode o instalador como root (ex.: su -c 'curl -fsSL https://get.dunckops.com/install.sh | bash')."
        exit 1
    fi
    echo "Reexecutando o instalador como root (sudo)..."
    self="${BASH_SOURCE[0]:-}"
    if [ -z "$self" ] || [ ! -f "$self" ]; then
        self="$(mktemp)"
        curl -fsSL "${DUNCKOPS_BASE_URL:-https://get.dunckops.com}/install.sh" -o "$self"
    fi
    keep_env=()
    for name in $(compgen -e); do
        case "$name" in
            DUNCKOPS_*|REGISTRY_OWNER|INSTALL_ACCESS_HOST|Setup__Token|WEB_PORT|API_PORT) keep_env+=("$name=${!name}") ;;
        esac
    done
    exec sudo env "${keep_env[@]}" bash "$self" "$@"
fi

echo "=============================================="
echo "  DunckOps Platform - Instalador de Producao"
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
        echo "ERRO: curl ou wget nao esta instalado."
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
    echo "  infra/docker/postgres/Dockerfile (atualizado)"

    download_file "infra/docker/postgres/wal-push-wrapper.sh" "infra/docker/postgres/wal-push-wrapper.sh"
    chmod +x "infra/docker/postgres/wal-push-wrapper.sh"
    echo "  infra/docker/postgres/wal-push-wrapper.sh (atualizado)"
}

download_support_scripts() {
    download_file "scripts/install-ports.sh" "scripts/install-ports.sh"
    download_file "scripts/update.sh" "scripts/update.sh"
    chmod +x "scripts/update.sh"
    echo "  scripts/update.sh (atualizado)"

    download_file "scripts/rollback.sh" "scripts/rollback.sh"
    chmod +x "scripts/rollback.sh"
    echo "  scripts/rollback.sh (atualizado)"

    download_file "scripts/backup-before-update.sh" "scripts/backup-before-update.sh"
    chmod +x "scripts/backup-before-update.sh"
    echo "  scripts/backup-before-update.sh (atualizado)"
}

build_postgres_images() {
    local dockerfile="infra/docker/postgres/Dockerfile"
    local context="infra/docker/postgres"
    local majors="${POSTGRES_IMAGE_MAJORS:-15 16 17 18}"

    if [ ! -f "$dockerfile" ]; then
        echo "ERRO: Dockerfile do PostgreSQL customizado nao encontrado em $dockerfile."
        exit 1
    fi

    for major in $majors; do
        echo "  - Construindo dunckops-postgres:${major}-alpine..."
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
        echo "ERRO: DUNCKOPS_VERSION exige release X.Y.Z publicada; nunca latest. Nenhum pull ou startup executado."
        return 1
    fi
    for key in PHYSICAL_SNAPSHOTS_ENABLED MULTI_ENGINE_OPERATIONS_ENABLED; do
        value="$(printf '%s\n' "$config" | sed -n "s/.*\"$key\": \"\([^\"]*\)\".*/\1/p" | sort -u)"
        if [[ "$value" != true && "$value" != false ]]; then
            echo "ERRO: $key deve ser true ou false, igual na API e agent."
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
        echo "ERRO: MULTI_ENGINE_RESTORE_SERVER_IMAGES_PULL deve ser true ou false."
        return 1
    fi
    timeout="$(printf '%s\n' "$config" | sed -n 's/.*"PHYSICAL_SNAPSHOT_TIMEOUT_MINUTES": "\([^"]*\)".*/\1/p' | sort -u)"
    if [[ ! "$timeout" =~ ^([1-9]|[1-9][0-9]|1[01][0-9]|120)$ ]]; then
        echo "ERRO: PHYSICAL_SNAPSHOT_TIMEOUT_MINUTES deve ser inteiro 1..120, igual na API e agent."
        return 1
    fi
    # Optional eager preload only. Normal installations prepare engine tools on demand.
    if [ "$(docker compose $COMPOSE_ARGS config --environment | sed -n 's/^ENGINE_RUNTIME_PRELOAD=//p')" = true ]; then
    if printf '%s\n' "$config" | grep -Eiq '"PHYSICAL_SNAPSHOTS_ENABLED": "true"'; then
        if [ ! -f "$DOCKER_OPS_FILE" ]; then
            echo "ERRO: runtimes experimentais indisponiveis. Verifique REGISTRY_OWNER/DUNCKOPS_VERSION e a publicacao de ambas as imagens; ou desative PHYSICAL_SNAPSHOTS_ENABLED. Nenhum servico foi iniciado."
            return 1
        fi
        # Compose parses/interpolates overrides as data, including operator .env values.
        snapshot_overrides="$(docker compose $COMPOSE_ARGS config --environment | sed -n '/^MYSQL_SNAPSHOT_RUNTIME_IMAGE=/p; /^MARIADB_SNAPSHOT_RUNTIME_IMAGE=/p')"
        for engine in mysql mariadb; do
            image="$(printf '%s\n' "$snapshot_overrides" | sed -n "s/^${engine^^}_SNAPSHOT_RUNTIME_IMAGE=//p")"
            if [ -n "$image" ] && docker image inspect -- "$image" > /dev/null 2>&1; then
                echo "Usando imagem local explicitamente configurada para ${engine}-snapshot-runtime."
                continue
            fi
            if ! COMPOSE_PROFILES= docker compose $COMPOSE_ARGS --profile tools pull "${engine}-snapshot-runtime"; then
                echo "ERRO: ${engine}-snapshot-runtime indisponivel. Verifique REGISTRY_OWNER/DUNCKOPS_VERSION e a publicacao da imagem; ou configure o override com uma imagem instalada localmente; ou desative PHYSICAL_SNAPSHOTS_ENABLED. Nenhum servico foi iniciado."
                return 1
            fi
        done
    fi
    if [ "$multi" = true ]; then
        if [ ! -f "$DOCKER_OPS_FILE" ]; then
            echo "ERRO: Compose de ferramentas ausente; nenhum servico foi iniciado."
            return 1
        fi
        # Resolve explicit helper overrides locally; never send local tags/IDs to a registry.
        image="$(docker compose $COMPOSE_ARGS config --environment | sed -n 's/^ENGINE_ARTIFACTS_RUNTIME_IMAGE=//p')"
        if [ -n "$image" ]; then
            docker image inspect -- "$image" > /dev/null 2>&1 || {
                echo "ERRO: ENGINE_ARTIFACTS_RUNTIME_IMAGE deve estar instalada localmente; ou deixe vazio para imagem publicada."
                return 1
            }
        else
            release_version="$(docker compose $COMPOSE_ARGS config --environment | sed -n 's/^DUNCKOPS_VERSION=//p')"
            if [[ ! "$release_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                echo "ERRO: runtime de artefatos exige DUNCKOPS_VERSION fixada em release X.Y.Z, nunca latest."
                return 1
            fi
            COMPOSE_PROFILES= docker compose $COMPOSE_ARGS --profile tools pull engine-artifacts-runtime || echo "AVISO: engine-artifacts-runtime indisponivel para pull; continuando."
        fi
        copy_version="$(docker compose $COMPOSE_ARGS config --environment | sed -n 's/^ENGINE_COPY_RUNTIME_VERSION=//p')"
        copy_version="${copy_version:-$(docker compose $COMPOSE_ARGS config --environment | sed -n 's/^DUNCKOPS_VERSION=//p')}"
        if [[ ! "$copy_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            echo "ERRO: runtimes de copia exigem ENGINE_COPY_RUNTIME_VERSION / DUNCKOPS_VERSION X.Y.Z."
            return 1
        fi
        for variant in mysql-8.0 mysql-8.4 mariadb-10.11 mariadb-11.4; do
            service="engine-copy-${variant//./-}"
            image="$(docker compose $COMPOSE_ARGS --profile tools config --images "$service")" || return 1
            if docker image inspect -- "$image" > /dev/null 2>&1; then
                continue
            fi
            if [[ "$image" == ghcr.io/* ]]; then
                COMPOSE_PROFILES= docker compose $COMPOSE_ARGS --profile tools pull "$service" || echo "AVISO: $service indisponivel para pull; continuando."
            else
                echo "ERRO: runtime de copia local/custom nao instalado: $image. Construa-o ou configure prefixo GHCR publicado."
                return 1
            fi
        done
        for engine in mysql mariadb mongo cassandra; do
            service="${engine}-operations-runtime"
            override_key="${engine^^}_OPERATIONS_RUNTIME_IMAGE"
            image="$(printf '%s\n' "$runtime_overrides" | sed -n "s/^${override_key}=//p")"
            if [ -n "$image" ]; then
                if ! docker image inspect -- "$image" > /dev/null 2>&1; then
                    echo "ERRO: $override_key deve referenciar imagem ja instalada localmente; instale/aprove manualmente ou deixe vazio para download publicado."
                    return 1
                fi
                continue
            fi
            COMPOSE_PROFILES= docker compose $COMPOSE_ARGS --profile tools pull "$service" || echo "AVISO: $service indisponivel para pull; continuando."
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
            echo "  $svc: imagem local $svc_image ja presente (bundle offline)."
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
            echo "Docker configurado para guardar cada imagem uma unica vez (overlay2)."
        else
            echo "Aviso: nao foi possivel ajustar o armazenamento do Docker; seguindo com o padrao."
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
    echo "Docker nao encontrado. Instalando..."
    echo ""

    if command -v fuser &> /dev/null; then
        while package_manager_is_busy; do
            echo "Aguardando o sistema liberar o gerenciador de pacotes... (isso pode levar alguns minutos em uma VPS nova)"
            sleep 10
        done
    fi

    curl -fsSL https://get.docker.com | sh
    configure_new_docker_storage
    echo ""
    echo "Docker instalado com sucesso."
fi

if ! docker compose version &> /dev/null; then
    echo "ERRO: Docker Compose v2 nao esta disponivel."
    echo "O script oficial do Docker deveria ter instalado o Compose."
    echo "Instale manualmente: https://docs.docker.com/compose/install/"
    exit 1
fi

prepare_install_dir

echo ""
echo "[1/5] Preparando instalacao..."
echo "Usando imagens publicas em ghcr.io/${REGISTRY_OWNER}."
echo "Diretorio de instalacao: $INSTALL_DIR"

echo ""
echo "[2/5] Baixando arquivos de configuracao..."

COMPOSE_FILE="docker-compose.prod.yml"
DOCKER_OPS_FILE="docker-compose.docker-ops.prod.yml"
ENV_EXAMPLE=".env.production.example"
REMOTE_ENV_EXAMPLE="env.production.example"

for filename in "$COMPOSE_FILE" "$DOCKER_OPS_FILE"; do
    download_file "$filename" "$filename"
    echo "  $filename (atualizado)"
done

download_file "$REMOTE_ENV_EXAMPLE" "$ENV_EXAMPLE"
echo "  $ENV_EXAMPLE (atualizado)"

download_support_scripts

echo ""
echo "[3/5] Configurando variaveis de ambiente..."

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

    echo "Gerando secrets locais no arquivo .env:"
    echo ""

    enc_key="$(random_secret)"
    jwt_key="$(random_secret)"
    agent_key="$(random_secret)"

    echo ""
    echo "Aplicando valores no .env..."

    set_env_value "DUNCKOPS_DB_PASSWORD" "$(new_db_password)"
    set_env_value "Encryption__MasterKey" "$enc_key"
    set_env_value "Jwt__Key" "$jwt_key"
    set_env_value "DOCKER_AGENT_KEY" "$agent_key"

    echo ""
    echo ".env configurado. Verifique o arquivo antes de continuar."
else
    echo "Arquivo .env ja existe, mantendo configuracao atual."
fi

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
        *) echo "ERRO: $key deve ser true ou false."; exit 1 ;;
    esac
    if [[ -v "$key" && -z "$value" ]]; then
        echo "ERRO: $key deve ser true ou false."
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
        echo "Release publicada mais recente detectada: $DUNCKOPS_VERSION"
    else
        DUNCKOPS_VERSION="$(read_env_value DUNCKOPS_VERSION)"
        if [ -n "$DUNCKOPS_VERSION" ]; then
            echo "Aviso: Nao foi possivel consultar version.json; mantendo versao do .env: $DUNCKOPS_VERSION"
        fi
    fi
fi
if [ -z "${DUNCKOPS_VERSION:-}" ]; then
    echo "ERRO: nao foi possivel detectar release publicada nem versao existente no .env. Defina DUNCKOPS_VERSION=X.Y.Z e tente novamente."
    exit 1
fi
if [[ ! "$DUNCKOPS_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "ERRO: DUNCKOPS_VERSION exige release X.Y.Z publicada, nunca latest."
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
    echo "Aviso: aprovacao assinada do agente remoto indisponivel para v${DUNCKOPS_VERSION}; instalacao de agentes via SSH exigira aprovacao manual."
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
        echo "ERRO: DUNCKOPS_SETUP_TOKEN deve ter pelo menos 32 caracteres e ser seguro para .env (ou ficar vazio)."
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
echo "[4/5] Baixando imagens Docker..."

COMPOSE_ARGS="-f $COMPOSE_FILE"
if [ -f "$DOCKER_OPS_FILE" ]; then
    COMPOSE_ARGS="$COMPOSE_ARGS -f $DOCKER_OPS_FILE"
fi

pull_managed_images

echo ""
echo "[5/5] Iniciando servicos..."

# NAS: DUNCKOPS_BACKUP_NFS=host:/caminho[,opcoes-nfs] cria o volume de backups sobre NFS. API, worker, agente,
# bancos e runtimes montam esse volume em /backups, entao o destino "Disco local / NAS" passa a gravar no NAS.
configure_backup_nfs() {
    local nfs="${DUNCKOPS_BACKUP_NFS:-}" target extra="" host path
    [ -n "$nfs" ] || return 0
    if docker volume inspect dunckops-local-backups >/dev/null 2>&1; then
        echo "Aviso: o volume dunckops-local-backups ja existe; DUNCKOPS_BACKUP_NFS so vale para um volume novo. Nada foi alterado."
        return 0
    fi
    target="${nfs%%,*}"
    [[ "$nfs" == *,* ]] && extra=",${nfs#*,}"
    host="${target%%:*}"
    path="${target#*:}"
    if [ -z "$host" ] || [ "$host" = "$target" ] || [[ "$path" != /* ]] || [[ "$nfs" =~ [[:space:]\'\"] ]]; then
        echo "ERRO: DUNCKOPS_BACKUP_NFS deve ser host:/caminho[,opcoes]. Nenhum servico foi iniciado."
        exit 1
    fi
    docker volume create --driver local --opt type=nfs --opt "o=addr=${host},rw,nfsvers=4.1${extra}" \
        --opt "device=:${path}" dunckops-local-backups >/dev/null
    if ! docker run --rm -v dunckops-local-backups:/probe docker.io/library/busybox:1.36 \
        sh -c 'touch /probe/.dunckops-nfs-check && rm /probe/.dunckops-nfs-check' >/dev/null 2>&1; then
        docker volume rm dunckops-local-backups >/dev/null 2>&1 || true
        echo "ERRO: o NAS ${target} nao aceitou gravacao (verifique export, rede e root_squash). Nenhum servico foi iniciado."
        exit 1
    fi
    echo "Volume de backups criado no NAS ${target}."
}

configure_backup_nfs
docker rm -f dunckops-release-updater >/dev/null 2>&1 || true
COMPOSE_PROFILES="$(install_profiles)" docker compose $COMPOSE_ARGS up -d

echo ""
echo ""
echo "Verificando status..."

wait_install_ready
docker compose $COMPOSE_ARGS ps

echo ""
echo "=============================================="
echo "  Instalacao concluida!"
echo "=============================================="
echo ""
echo "Comandos uteis:"
echo "  Status   : docker compose $COMPOSE_ARGS ps"
echo "  Logs     : docker compose $COMPOSE_ARGS logs -f"
echo "  Atualizar: cd $INSTALL_DIR && ./scripts/update.sh"
echo "  Rollback : cd $INSTALL_DIR && ./scripts/rollback.sh <versao>"
echo ""
report_install_access setup
echo ""
