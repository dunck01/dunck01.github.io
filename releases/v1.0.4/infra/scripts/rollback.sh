#!/usr/bin/env bash
# Returns the installation to the previously installed release, from the pre-update backup taken before the update.
#
#   ./scripts/rollback.sh                       previous release (the newest backup of an older release)
#   ./scripts/rollback.sh 1.2.3                 a specific older release that still has a pre-update backup
#   ./scripts/rollback.sh --restore-control-db  also when the newer release changed the control-database schema
#   ./scripts/rollback.sh --yes                 no confirmation prompt
#
# Without schema changes only the platform services (api, worker, web, docker-agent) change release, and nothing
# recorded since the update is lost. When the newer release migrated the control database, the old release cannot
# run on it: --restore-control-db returns the control database to the backup taken before the update (after saving
# a copy of the current one), so what was recorded after the update is lost. Customer databases, MinIO and the
# control database container itself are never stopped.
set +x
set -euo pipefail
umask 077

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
fail() { L "ERRO: $1" "ERROR: $2"; printf '\n'; exit 1; }

target=""
restore_control_db=false
assume_yes=false
for arg in "$@"; do
    case "$arg" in
        --restore-control-db) restore_control_db=true ;;
        --yes|-y) assume_yes=true ;;
        -h|--help)
            msg "Uso: ./scripts/rollback.sh [X.Y.Z] [--restore-control-db] [--yes]" "Usage: ./scripts/rollback.sh [X.Y.Z] [--restore-control-db] [--yes]"
            msg "Sem versão, volta para a versão instalada antes da última atualização." "Without a version, returns to the release installed before the last update."
            exit 0 ;;
        *)
            target="${arg#v}"
            [[ "$target" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "argumento inválido: $arg" "invalid argument: $arg" ;;
    esac
done

[ -f .env ] || fail "arquivo .env não encontrado em $PROJECT_DIR." ".env file not found in $PROJECT_DIR."
command -v curl > /dev/null 2>&1 || fail "o curl é necessário." "curl is required."

COMPOSE_FILE="docker-compose.prod.yml"
DOCKER_OPS_FILE="docker-compose.docker-ops.prod.yml"
COMPOSE_ARGS="-f $COMPOSE_FILE"
[ ! -f "$DOCKER_OPS_FILE" ] || COMPOSE_ARGS="$COMPOSE_ARGS -f $DOCKER_OPS_FILE"
install_compose() { docker compose $COMPOSE_ARGS "$@"; }
# Ports and release come from the persisted installation, never from unrelated shell overrides.
for port_key in WEB_PORT API_PORT LOCAL_MINIO_API_PORT LOCAL_MINIO_CONSOLE_PORT DUNCKOPS_VERSION; do unset "$port_key"; done

mkdir .platform-update-lock 2> /dev/null || fail 'uma atualização ou rollback está em andamento, ou um interrompido precisa ser verificado (pasta .platform-update-lock).' 'an update or rollback is running, or an interrupted one needs to be checked (.platform-update-lock folder).'
restarting=false
saved_config="$(mktemp -d .platform-rollback.XXXXXX)"
CONFIG_FILES=(.env "$COMPOSE_FILE" "$DOCKER_OPS_FILE" agent-release/envelope.json)
put_back_config() {
    local file
    for file in "${CONFIG_FILES[@]}"; do
        [ ! -f "$saved_config/${file//\//_}" ] || cp -p "$saved_config/${file//\//_}" "$file"
    done
}
rollback_cleanup() {
    local result=$?
    if [ "$result" -ne 0 ] && [ "$restarting" = false ]; then
        put_back_config
        msg "Nada foi alterado: a instalação continua como estava." "Nothing was changed: the installation is as it was."
    fi
    rm -rf -- "$saved_config"
    rmdir .platform-update-lock 2> /dev/null || true
    # Exit codes for the panel: 2 = needs --restore-control-db, 3 = stopped before changing anything, 1 = failed after.
    if [ "$result" -ne 0 ] && [ "$result" -ne 2 ] && [ "$restarting" = false ]; then exit 3; fi
}
trap rollback_cleanup EXIT
for file in "${CONFIG_FILES[@]}"; do
    [ ! -f "$file" ] || cp -p "$file" "$saved_config/${file//\//_}"
done

current="$(docker compose $COMPOSE_ARGS config --environment | sed -n 's/^DUNCKOPS_VERSION=//p')"
[[ "$current" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'versão instalada inválida no .env.' 'invalid installed release in .env.'

# --- Which backup: the newest pre-update backup of the target release (default: the newest older release) ---
backup_release() {
    local dir="$1" version=""
    [ ! -f "$dir/VERSION" ] || version="$(head -n 1 "$dir/VERSION")"
    [ -n "$version" ] || version="$(sed -n 's/^DUNCKOPS_VERSION=//p' "$dir/.env.backup" 2> /dev/null | tail -n 1 || true)"
    printf '%s\n' "$version"
}
older_than_current() { [ "$1" != "$current" ] && [ "$(printf '%s\n%s\n' "$1" "$current" | sort -V | head -n 1)" = "$1" ]; }
backup_dir=""
while IFS= read -r dir; do
    [ -n "$dir" ] && [ -s "$dir/control-plane.dump" ] || continue
    release="$(backup_release "$dir")"
    [[ "$release" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
    if [ -n "$target" ]; then
        [ "$release" = "$target" ] || continue
    else
        older_than_current "$release" || continue
    fi
    backup_dir="$dir"; target="$release"; break
done < <(find ./backups -mindepth 1 -maxdepth 1 -type d -name 'pre-update-[0-9]*' 2> /dev/null | sort -r)
if [ -z "$backup_dir" ]; then
    [ -z "$target" ] || fail "não há backup de pré-atualização da versão $target em ./backups." "there is no pre-update backup of release $target in ./backups."
    fail "não há backup de pré-atualização de uma versão anterior à $current em ./backups." "there is no pre-update backup of a release older than $current in ./backups."
fi
older_than_current "$target" || fail "a versão $target não é anterior à instalada ($current)." "release $target is not older than the installed one ($current)."
if [ -f "$backup_dir/SHA256SUMS" ]; then
    (cd "$backup_dir" && sha256sum --check --quiet --ignore-missing SHA256SUMS) ||
        fail "o backup $backup_dir não confere com o SHA256SUMS." "backup $backup_dir does not match its SHA256SUMS."
fi
backup_taken="$(basename "$backup_dir" | sed -n 's/^pre-update-\([0-9]\{4\}\)\([0-9]\{2\}\)\([0-9]\{2\}\)-\([0-9]\{2\}\)\([0-9]\{2\}\).*/\3\/\2\/\1 \4:\5/p')"

msg "=== DunckOps Platform: voltar da versão $current para a $target ===" "=== DunckOps Platform: roll back from release $current to $target ==="
msg "Backup de pré-atualização: $backup_dir" "Pre-update backup: $backup_dir"
echo ""

# --- Did the newer release change the control-database schema? (EF migration history: current vs backup) ---
db_exec() { docker compose $COMPOSE_ARGS exec -T dunckops-db sh -c "$1"; }
current_migrations="$(printf '%s\n' 'SELECT "MigrationId" FROM "__EFMigrationsHistory";' |
    db_exec 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -At -v ON_ERROR_STOP=1' | LC_ALL=C sort)" ||
    fail 'não foi possível ler o banco de controle (o container dunckops-db está rodando?).' 'could not read the control database (is the dunckops-db container running?).'
backup_migrations="$(db_exec 'pg_restore --data-only --table=__EFMigrationsHistory -f -' < "$backup_dir/control-plane.dump" |
    awk '/^COPY .*__EFMigrationsHistory/ { copying = 1; next } copying && /^\\\.$/ { copying = 0 } copying { print $1 }' |
    LC_ALL=C sort)" || true
[ -n "$current_migrations" ] && [ -n "$backup_migrations" ] ||
    fail 'não foi possível comparar o banco de controle com o backup.' 'could not compare the control database with the backup.'
only_in_backup="$(LC_ALL=C comm -13 <(printf '%s\n' "$current_migrations") <(printf '%s\n' "$backup_migrations"))"
only_in_current="$(LC_ALL=C comm -23 <(printf '%s\n' "$current_migrations") <(printf '%s\n' "$backup_migrations"))"
[ -z "$only_in_backup" ] ||
    fail "o backup tem alterações do banco de controle que o banco atual não tem; ele não é desta instalação." "the backup has control-database changes the current database lacks; it does not belong to this installation."
schema_changed=false
[ -z "$only_in_current" ] || schema_changed=true

if [ "$schema_changed" = true ]; then
    changes="$(printf '%s\n' "$only_in_current" | wc -l | tr -d ' ')"
    msg "A versão $current alterou a estrutura do banco de controle ($changes alteração(ões)); a $target não roda sobre ela." "Release $current changed the control-database schema ($changes change(s)); $target cannot run on it."
    msg "Para voltar, o banco de controle precisa retornar ao backup de $backup_taken: o que foi registrado no painel depois disso (backups, execuções, configurações, usuários) se perde. Os bancos dos clientes e os arquivos de backup no storage não são tocados." "To roll back, the control database must return to the backup from $backup_taken: what was recorded in the panel after that (backups, runs, settings, users) is lost. Customer databases and backup files in storage are not touched."
    if [ "$restore_control_db" != true ]; then
        msg "Para fazer isso, rode de novo com --restore-control-db. Nada foi alterado." "To do that, run again with --restore-control-db. Nothing was changed."
        exit 2
    fi
    msg "Antes de restaurar, uma cópia do banco de controle atual é salva em ./backups." "Before restoring, a copy of the current control database is saved in ./backups."
else
    msg "O banco de controle não muda: nada do que foi registrado após a atualização se perde." "The control database does not change: nothing recorded after the update is lost."
fi
msg "Os serviços api, worker, web e docker-agent reiniciam; os bancos dos clientes continuam rodando." "The api, worker, web and docker-agent services restart; customer databases keep running."
if [ "$assume_yes" != true ]; then
    [ -t 0 ] || fail 'confirmação necessária: rode em um terminal ou use --yes.' 'confirmation required: run in a terminal or pass --yes.'
    printf '%s' "$(L "Continuar? Digite sim: " "Continue? Type yes: ")"
    read -r answer
    case "$answer" in
        sim|SIM|Sim|yes|YES|Yes) ;;
        *) msg "Cancelado. Nada foi alterado." "Cancelled. Nothing was changed."; exit 0 ;;
    esac
fi

# --- Configuration of the target release: version pin, its Compose files and its signed agent approval ---
base_url="https://get.dunckops.com/releases/v${target}"
fetch() { curl --proto '=https' --tlsv1.2 -fsS --max-time 60 "$base_url/$1" -o "$2"; }
for file in "$COMPOSE_FILE" "$DOCKER_OPS_FILE"; do
    if [ -f "$backup_dir/$file" ]; then
        cp "$backup_dir/$file" "$file.rollback"
    elif ! fetch "$file" "$file.rollback" 2> /dev/null; then
        rm -f "$file.rollback"
        [ -f "$file" ] || continue
        fail "não foi possível obter o $file da versão $target (sem cópia no backup e sem acesso a get.dunckops.com)." "could not get $file of release $target (no copy in the backup and no access to get.dunckops.com)."
    fi
done
for file in "$COMPOSE_FILE" "$DOCKER_OPS_FILE"; do [ ! -f "$file.rollback" ] || mv "$file.rollback" "$file"; done
mkdir -p agent-release
if [ -f "$backup_dir/agent-release-envelope.json" ]; then
    cp "$backup_dir/agent-release-envelope.json" agent-release/envelope.json
elif fetch agent-release-envelope.json agent-release/envelope.json.new 2> /dev/null; then
    mv agent-release/envelope.json.new agent-release/envelope.json
else
    rm -f agent-release/envelope.json.new agent-release/envelope.json
fi
[ ! -f agent-release/envelope.json ] || chmod 644 agent-release/envelope.json
chmod 755 agent-release
pin_file="$(mktemp .env.rollback.XXXXXX)"
awk -v version="$target" '
    /^[[:space:]]*DUNCKOPS_VERSION[[:space:]]*=/ { if (!found++) print "DUNCKOPS_VERSION=" version; next }
    { print }
    END { if (!found) print "DUNCKOPS_VERSION=" version }
' .env > "$pin_file"
chmod --reference=.env "$pin_file"
chown --reference=.env "$pin_file"
mv "$pin_file" .env

# --- Images: update.sh keeps the previous release's images; pulled only when missing ---
platform_image() {
    # Compose lists dependencies in config --images even for one service: pick the service's own pinned image.
    docker compose $COMPOSE_ARGS config --images "$1" | grep -E "/dunckops-$1:[0-9]+[.][0-9]+[.][0-9]+$" | head -n 1
}
missing=()
for service in api worker web docker-agent; do
    image="$(platform_image "$service")"
    [ -n "$image" ] || fail "imagem do serviço $service não encontrada no Compose." "image of service $service not found in Compose."
    docker image inspect -- "$image" > /dev/null 2>&1 || missing+=("$service")
done
if [ "${#missing[@]}" -gt 0 ]; then
    msg "Baixando as imagens da versão $target: ${missing[*]}..." "Pulling the $target images: ${missing[*]}..."
    COMPOSE_PROFILES= docker compose $COMPOSE_ARGS pull "${missing[@]}" ||
        fail "não foi possível baixar as imagens da versão $target." "could not pull the $target images."
fi
for service in api worker web docker-agent; do
    image="$(platform_image "$service")"
    [ "$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.version"}}' "$image")" = "$target" ] ||
        fail "a imagem $image não é da versão $target." "image $image is not release $target."
done

# Readiness checks use the installation's persisted ports (same helper as update.sh).
ready_check=false
if [ -f scripts/install-ports.sh ]; then
    # shellcheck source=/dev/null
    source scripts/install-ports.sh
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
    ready_check=true
fi
wait_ready() { if [ "$ready_check" = true ]; then wait_install_ready; else sleep 20; fi; }

# --- Control database (only when the schema changed), then the platform services ---
restarting=true
safety_dir=""
replace_control_db() {
    db_exec 'psql -U "$POSTGRES_USER" -d postgres -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS \"$POSTGRES_DB\" WITH (FORCE)" -c "CREATE DATABASE \"$POSTGRES_DB\" OWNER \"$POSTGRES_USER\""' > /dev/null &&
        db_exec 'pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" --no-owner --no-acl --exit-on-error' < "$1"
}
if [ "$schema_changed" = true ]; then
    msg "Parando api e worker..." "Stopping api and worker..."
    COMPOSE_PROFILES= docker compose $COMPOSE_ARGS stop api worker
    safety_dir="./backups/pre-rollback-$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$safety_dir"
    printf '%s\n' "$current" > "$safety_dir/VERSION"
    for file in .env "$COMPOSE_FILE" "$DOCKER_OPS_FILE"; do
        [ ! -f "$saved_config/$file" ] || cp -p "$saved_config/$file" "$safety_dir/$file"
    done
    [ ! -f "$safety_dir/.env" ] || mv "$safety_dir/.env" "$safety_dir/.env.backup"
    msg "Salvando o banco de controle atual em $safety_dir..." "Saving the current control database to $safety_dir..."
    if ! db_exec 'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" --format=custom --no-owner --no-acl' > "$safety_dir/control-plane.dump" ||
        [ ! -s "$safety_dir/control-plane.dump" ]; then
        put_back_config
        COMPOSE_PROFILES= docker compose $COMPOSE_ARGS start api worker || true
        fail "não foi possível copiar o banco de controle atual; nada foi restaurado e a versão $current continua." "could not copy the current control database; nothing was restored and release $current is still running."
    fi
    (cd "$safety_dir" && sha256sum control-plane.dump > SHA256SUMS)
    msg "Restaurando o banco de controle do backup de $backup_taken..." "Restoring the control database from the backup of $backup_taken..."
    if ! replace_control_db "$backup_dir/control-plane.dump"; then
        msg "A restauração falhou; devolvendo o banco de controle e a versão $current..." "The restore failed; putting back the control database and release $current..."
        replace_control_db "$safety_dir/control-plane.dump" ||
            fail "não foi possível devolver o banco de controle. A cópia está em $safety_dir/control-plane.dump: não apague essa pasta." "could not put back the control database. The copy is in $safety_dir/control-plane.dump: do not delete that folder."
        put_back_config
        COMPOSE_PROFILES= docker compose $COMPOSE_ARGS up -d --no-deps api docker-agent worker web
        fail "o rollback não foi feito; a versão $current continua instalada." "the rollback was not done; release $current is still installed."
    fi
    # Only the two newest safety copies are kept.
    find ./backups -mindepth 1 -maxdepth 1 -type d -name 'pre-rollback-[0-9]*' | sort -r | tail -n +3 |
        while IFS= read -r old; do rm -rf -- "$old"; done
fi

msg "Reiniciando os serviços na versão $target..." "Restarting services on release $target..."
COMPOSE_PROFILES= docker compose $COMPOSE_ARGS up -d --no-deps api docker-agent
wait_ready
COMPOSE_PROFILES= docker compose $COMPOSE_ARGS up -d --no-deps worker web
wait_ready
for service in api worker web docker-agent; do
    container="$(docker compose $COMPOSE_ARGS ps -q "$service")"
    [ -n "$container" ] && [ "$(docker inspect --format '{{.State.Running}}' "$container")" = true ] ||
        fail "o serviço $service não está rodando após o rollback." "service $service is not running after the rollback."
    image="$(docker inspect --format '{{.Image}}' "$container")"
    [ "$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.version"}}' "$image")" = "$target" ] ||
        fail "o serviço $service não está na versão $target." "service $service is not on release $target."
done

echo ""
msg "=== Rollback concluído: DunckOps na versão $target ===" "=== Rollback complete: DunckOps on release $target ==="
[ -z "$safety_dir" ] || msg "Cópia do banco de controle da versão $current: $safety_dir" "Copy of the $current control database: $safety_dir"
msg "Agentes remotos (SSH) já atualizados continuam na versão deles. Para voltar à versão mais nova, atualize pelo painel." "Remote (SSH) agents that were already updated keep their release. To return to the newer release, update from the panel."
msg "Status: docker compose $COMPOSE_ARGS ps" "Check status: docker compose $COMPOSE_ARGS ps"
echo ""
