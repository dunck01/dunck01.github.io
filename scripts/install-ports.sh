#!/usr/bin/env bash

# Language helpers (pt-BR | en), unless the calling script already defined them: an older update.sh sources this
# file too. Same order as install.sh: DUNCKOPS_LANG, then the installation's .env, then the system locale.
if ! declare -F msg > /dev/null; then
    DK_LANG="${DUNCKOPS_LANG:-}"
    [ -n "$DK_LANG" ] || DK_LANG="$(sed -n 's/^DUNCKOPS_LANG=//p' .env 2> /dev/null | tail -n 1 || true)"
    case "${DK_LANG:-${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}}" in pt*|PT*) DK_LANG=pt-BR ;; *) DK_LANG=en ;; esac
    L() { if [ "$DK_LANG" = pt-BR ]; then printf '%s' "$1"; else printf '%s' "$2"; fi; }
    msg() { L "$1" "$2"; printf '\n'; }
fi

# Compose remains the authority for dotenv syntax and project-name precedence.
install_compose() {
    docker compose -f docker-compose.prod.yml -f docker-compose.docker-ops.prod.yml "$@"
}

parse_install_binding() {
    local value="$1"
    BIND_HOST=0.0.0.0
    BIND_PORT="$value"
    if [[ "$value" =~ ^\[([0-9a-fA-F:.]+)\]:([0-9]+)$ ]]; then
        BIND_HOST="${BASH_REMATCH[1]}"; BIND_PORT="${BASH_REMATCH[2]}"
    elif [[ "$value" =~ ^([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+):([0-9]+)$ ]]; then
        BIND_HOST="${BASH_REMATCH[1]}"; BIND_PORT="${BASH_REMATCH[2]}"
    fi
    [[ "$BIND_PORT" =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$BIND_PORT <= 65535 )) || {
        msg "ERRO: binding inválido: $value. Use PORTA, IPv4:PORTA ou [IPv6]:PORTA, sem intervalos." "ERROR: invalid binding: $value. Use PORT, IPv4:PORT or [IPv6]:PORT, no ranges." >&2
        return 1
    }
}

bindings_collide() {
    [ "$2" = "$4" ] || return 1
    # IPv6 wildcard may also reserve IPv4 (dual stack); fail conservatively.
    [[ "$1" = '*' || "$3" = '*' || "$1" = :: || "$3" = :: || "$1" = *:*[fF][fF][fF][fF]:* || "$3" = *:*[fF][fF][fF][fF]:* ]] && return 0
    if [[ "$1" = *:* || "$3" = *:* ]]; then
        [[ "$1" = *:* && "$3" = *:* ]] || return 1
        # Different textual IPv6 forms may denote the same address.
        return 0
    fi
    [[ "$1" = 0.0.0.0 || "$3" = 0.0.0.0 || "$1" = "$3" ]]
}

detect_install_access_host() {
    local octet
    local -a octets
    INSTALL_ACCESS_HOST=""
    INSTALL_ACCESS_LABEL="$(L "endereço local de rota/interface" "local route/interface address")"
    if [ "${1:-offline}" = online ] && command -v curl >/dev/null 2>&1; then
        INSTALL_ACCESS_HOST="$(curl -q -4 -fsS --connect-timeout 2 --max-time 5 https://api.ipify.org 2>/dev/null || true)"
        [[ "$INSTALL_ACCESS_HOST" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || INSTALL_ACCESS_HOST=""
        if [ -n "$INSTALL_ACCESS_HOST" ]; then
            IFS=. read -r -a octets <<< "$INSTALL_ACCESS_HOST"
            for octet in "${octets[@]}"; do
                if (( 10#$octet > 255 )) || [[ "$octet" != 0 && "$octet" = 0* ]]; then INSTALL_ACCESS_HOST=""; fi
            done
        fi
        [ -z "$INSTALL_ACCESS_HOST" ] || INSTALL_ACCESS_LABEL="$(L "IPv4 público de saída (pode ser NAT)" "public outbound IPv4 (may be NAT)")"
    fi
    INSTALL_LOCAL_HOST=""
    if command -v ip >/dev/null 2>&1; then
        # Route lookup is local only; never transmit packets in offline mode.
        INSTALL_LOCAL_HOST="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev" && $(i+1) ~ /^(docker|br-|veth|lo)/) next; for(i=1;i<NF;i++) if($i=="src") print $(i+1)}' || true)"
        if [ -z "$INSTALL_LOCAL_HOST" ]; then
            INSTALL_LOCAL_HOST="$(ip -o -4 addr show scope global 2>/dev/null | awk '$2 !~ /^(docker|br-|veth|lo)/ {split($4,a,"/"); print a[1]; exit}' || true)"
        fi
    fi
    if [ -z "$INSTALL_ACCESS_HOST" ]; then
        INSTALL_ACCESS_HOST="$INSTALL_LOCAL_HOST"
    fi
    # Same address on both sides (typical cloud VPS with a public IP on its interface): show it once.
    [ "$INSTALL_LOCAL_HOST" != "$INSTALL_ACCESS_HOST" ] || INSTALL_LOCAL_HOST=""
}

# The bundled MinIO only exists on installations created before it became optional: their .env keeps its credentials.
# New installations store backups on the local disk volume (/backups) or on the operator's own S3/MinIO.
install_bundled_minio() {
    [ -f .env ] && grep -Eq '^[[:space:]]*LOCAL_MINIO_ACCESS_KEY[[:space:]]*=[[:space:]]*[^[:space:]#]' .env
}

# Compose profiles for `up`: the bundled MinIO keeps running where it already exists.
install_profiles() {
    if install_bundled_minio; then echo minio; fi
}

# Persist the profile so a plain `docker compose up` on an existing installation keeps its MinIO too.
configure_bundled_minio_profile() {
    install_bundled_minio || return 0
    local current
    current="$(sed -n 's/^COMPOSE_PROFILES=//p' .env | tail -n 1)"
    case ",$current," in *,minio,*) return 0 ;; esac
    sed -i '/^COMPOSE_PROFILES=/d' .env
    printf 'COMPOSE_PROFILES=%s\n' "${current:+$current,}minio" >> .env
}

configure_install_ports() {
    command -v curl >/dev/null 2>&1 || { msg "ERRO: instale o curl para validar o HTTP local antes de iniciar os serviços." "ERROR: install curl to check local HTTP before starting services."; return 1; }
    local keys=(WEB_PORT API_PORT) defaults=(8585 8586) services=(web api) targets=(80 8080)
    if install_bundled_minio; then
        keys+=(LOCAL_MINIO_API_PORT LOCAL_MINIO_CONSOLE_PORT); defaults+=(127.0.0.1:9002 127.0.0.1:9001)
        services+=(minio minio); targets+=(9000 9001)
    fi
    local -a values hosts ports explicit order
    local environment project sockets sockets_v6 rows="" id key value i j candidate busy host port target service directory owner socket endpoint own hint
    environment="$(install_compose config --environment)" || return 1
    project="$(install_compose config --format json | sed -n 's/^  "name": "\([^"]*\)".*/\1/p')"
    [ -n "$project" ] || { msg "ERRO: não foi possível resolver o nome do projeto Compose." "ERROR: could not resolve the Compose project name."; return 1; }
    if command -v ss >/dev/null 2>&1; then
        sockets="$(ss -4 -H -ltnp)" || return 1
        sockets_v6="$(ss -6 -H -ltnp)" || return 1
        # ss may render both wildcard families as '*'; retain family before matching Docker.
        sockets="$(printf '%s\n' "$sockets" | awk '{sub(/^\*:/,"0.0.0.0:",$4); print}')"$'\n'"$(printf '%s\n' "$sockets_v6" | awk '{sub(/^\*:/,"[::]:",$4); print}')"
    elif command -v netstat >/dev/null 2>&1; then
        sockets="$(netstat -lntp)" || return 1
    else
        msg "ERRO: instale iproute2 (ss) ou net-tools (netstat)." "ERROR: install iproute2 (ss) or net-tools (netstat)."; return 1
    fi
    local ids
    ids="$(docker ps -q)" || return 1
    for id in $ids; do
        rows+="$(docker inspect --format '{{range $port, $bindings := .NetworkSettings.Ports}}{{range $bindings}}{{.HostIp}}|{{.HostPort}}|{{$port}}|{{index $.Config.Labels "com.docker.compose.service"}}|{{index $.Config.Labels "com.docker.compose.project.working_dir"}}|{{index $.Config.Labels "com.docker.compose.project"}}{{println}}{{end}}{{end}}' "$id")"$'\n' || return 1
    done
    for i in "${!keys[@]}"; do
        key="${keys[i]}"
        value="$(printf '%s\n' "$environment" | sed -n "s/^${key}=//p")"
        explicit[i]=false
        [ -z "$value" ] || explicit[i]=true
        value="${value:-${defaults[i]}}"
        parse_install_binding "$value" || return 1
        values[i]="$value"; hosts[i]="$BIND_HOST"; ports[i]="$BIND_PORT"
    done
    for i in "${!keys[@]}"; do [ "${explicit[i]}" = true ] || order+=("$i"); done
    for i in "${!keys[@]}"; do [ "${explicit[i]}" = false ] || order+=("$i"); done
    for i in "${order[@]}"; do
        candidate=8587
        while :; do
            busy=false
            while IFS='|' read -r host port target service directory owner; do
                [[ "$target" = */tcp ]] || continue
                bindings_collide "${hosts[i]}" "${ports[i]}" "$host" "$port" || continue
                if [[ "$directory" != "$(pwd -P)" || "$owner" != "$project" || "$service" != "${services[i]}" || "$target" != "${targets[i]}/tcp" ]]; then
                    busy=true
                elif [[ "$host" != "${hosts[i]}" ]] && ! { [ "${hosts[i]}" = 0.0.0.0 ] && [ "$host" = :: ]; }; then
                    busy=true
                fi
            done <<< "$rows"
            while IFS= read -r socket; do
                endpoint="$(awk '{print $4}' <<< "$socket")"
                port="${endpoint##*:}"; host="${endpoint%:*}"; host="${host#[}"; host="${host%]}"
                bindings_collide "${hosts[i]}" "${ports[i]}" "$host" "$port" || continue
                own=false
                # Exempt only exact Docker proxy sockets, never all sockets on an owned port.
                if [[ "$socket" = *docker-proxy* ]]; then
                    while IFS='|' read -r owner target service directory key value; do
                        if [[ "$owner" = "$host" && "$target" = "$port" && "$service" = "${targets[i]}/tcp" && "$directory" = "${services[i]}" && "$key" = "$(pwd -P)" && "$value" = "$project" ]]; then own=true; fi
                    done <<< "$rows"
                fi
                [ "$own" = true ] || busy=true
            done <<< "$sockets"
            for j in "${!keys[@]}"; do
                [ "$i" = "$j" ] || ! bindings_collide "${hosts[i]}" "${ports[i]}" "${hosts[j]}" "${ports[j]}" || busy=true
            done
            [ "$busy" = true ] || break
            if [ "${explicit[i]}" = true ]; then
                msg "ERRO: ${keys[i]}=${values[i]} já está em uso; nenhum serviço será interrompido." "ERROR: ${keys[i]}=${values[i]} is already in use; no service will be stopped."
                msg "Edite só esse valor em $INSTALL_DIR/.env ou rode (troque 9200 por uma porta livre):" "Edit only that value in $INSTALL_DIR/.env or run (replace 9200 with a free port):"
                hint=9200
                if [[ "${values[i]}" = *:* ]]; then
                    hint="${hosts[i]}:9200"
                    [[ "${hosts[i]}" != *:* ]] || hint="[${hosts[i]}]:9200"
                fi
                if [ -n "${BUNDLE_DIR:-}" ]; then
                    printf 'sudo env DUNCKOPS_INSTALL_DIR=%q %s=%q bash %q\n' "$INSTALL_DIR" "${keys[i]}" "$hint" "$BUNDLE_DIR/install-offline.sh"
                else
                    printf 'curl -fsSL %q | sudo env DUNCKOPS_INSTALL_DIR=%q %s=%q bash\n' "${BASE_URL}/install.sh" "$INSTALL_DIR" "${keys[i]}" "$hint"
                fi
                return 1
            fi
            (( candidate <= 65535 )) || return 1
            # Keep the default host (e.g. MinIO loopback) when relocating an implicit port.
            if [ "${hosts[i]}" = 0.0.0.0 ]; then values[i]="$candidate"; else values[i]="${hosts[i]}:$candidate"; fi
            ports[i]="$candidate"; candidate=$((candidate+1))
        done
    done
    # Validate addresses with Compose before persisting anything.
    for i in "${!keys[@]}"; do export "${keys[i]}=${values[i]}"; done
    install_compose config --quiet || return 1
    for i in "${!keys[@]}"; do
        set_env_value "${keys[i]}" "${values[i]}"
        msg "Porta confirmada: ${keys[i]}=${values[i]}" "Port confirmed: ${keys[i]}=${values[i]}"
    done
    local cors
    cors="$(printf '%s\n' "$environment" | sed -n 's/^CORS_ORIGINS=//p')"
    if [ -z "$cors" ] || { [ "$(read_env_value DUNCKOPS_INSTALL_PORTS_PENDING)" = true ] && [ ! "${CORS_ORIGINS+x}" ] && { [ "$cors" = http://localhost:9000 ] || [ "$cors" = http://localhost:8585 ]; }; }; then
        cors="http://localhost:${ports[0]}"
    fi
    set_env_value CORS_ORIGINS "$cors"; export CORS_ORIGINS="$cors"
    configure_install_minio_endpoint "$environment"
    set_env_value DUNCKOPS_INSTALL_PORTS_PENDING false
}

configure_install_minio_endpoint() {
    local endpoint generated
    install_bundled_minio || return 0
    endpoint="$(printf '%s\n' "$1" | sed -n 's/^LOCAL_MINIO_EXTERNAL_ENDPOINT=//p')"
    generated="$(printf '%s\n' "$1" | sed -n 's/^DUNCKOPS_INSTALL_MINIO_ENDPOINT=//p')"
    if [ -z "$endpoint" ] || { [ -n "$generated" ] && [ "$endpoint" = "$generated" ]; }; then
        install_local_endpoint "$LOCAL_MINIO_API_PORT" || return 1
        endpoint="$LOCAL_ENDPOINT"
        [[ "$LOCAL_MINIO_API_PORT" = *:* ]] || endpoint="http://localhost:$BIND_PORT"
        # Persist for future direct Compose invocations, not only this process.
        sed -i '/^LOCAL_MINIO_EXTERNAL_ENDPOINT=/d; /^DUNCKOPS_INSTALL_MINIO_ENDPOINT=/d' .env
        printf 'LOCAL_MINIO_EXTERNAL_ENDPOINT=%s\n' "$endpoint" >> .env
        printf 'DUNCKOPS_INSTALL_MINIO_ENDPOINT=%s\n' "$endpoint" >> .env
    fi
    export LOCAL_MINIO_EXTERNAL_ENDPOINT="$endpoint"
}

install_local_endpoint() {
    parse_install_binding "$1" || return 1
    case "$BIND_HOST" in 0.0.0.0) BIND_HOST=127.0.0.1 ;; ::) BIND_HOST=::1 ;; esac
    [[ "$BIND_HOST" != *:* ]] || BIND_HOST="[$BIND_HOST]"
    LOCAL_ENDPOINT="http://$BIND_HOST:$BIND_PORT"
}

wait_install_ready() {
    local value path attempt ready endpoint status
    command -v curl >/dev/null 2>&1 || { msg "ERRO: o curl é necessário para validar o serviço local." "ERROR: curl is required to check the local service."; return 1; }
    for value in "$WEB_PORT" "$API_PORT"; do
        path=/; [ "$value" != "$API_PORT" ] || path=/health
        install_local_endpoint "$value" || return 1
        endpoint="$LOCAL_ENDPOINT"
        ready=false
        for ((attempt=0; attempt<30; attempt++)); do
            if status="$(curl -q --noproxy '*' -fs --connect-timeout 2 --max-time 3 "$endpoint$path" -o /dev/null -w '%{http_code}')" && [[ "$status" = 2[0-9][0-9] ]]; then
                ready=true
                break
            fi
            sleep 2
        done
        if [ "$ready" = false ]; then
            msg "ERRO: $endpoint$path não respondeu; a operação NÃO foi concluída." "ERROR: $endpoint$path did not respond; the operation did NOT complete."
            install_compose ps
            msg "Diagnóstico: docker compose -f docker-compose.prod.yml -f docker-compose.docker-ops.prod.yml logs --tail 100 web api" "Diagnostics: docker compose -f docker-compose.prod.yml -f docker-compose.docker-ops.prod.yml logs --tail 100 web api"
            return 1
        fi
    done
}

report_install_access() {
    local path="${1:-login}" web_port web_host api_endpoint base link installed=false
    install_local_endpoint "$API_PORT" || return 1
    api_endpoint="$LOCAL_ENDPOINT"
    parse_install_binding "$WEB_PORT" || return 1
    web_port="$BIND_PORT"
    case "$BIND_HOST" in
        0.0.0.0|::) web_host="${INSTALL_ACCESS_HOST:-$(L IP-DA-VPS VPS-IP)}" ;;
        127.*|::1) web_host="" ;;
        *:*) web_host="[$BIND_HOST]" ;;
        *) web_host="$BIND_HOST" ;;
    esac
    if curl -q --noproxy '*' -fs --connect-timeout 2 --max-time 5 "$api_endpoint/api/v1/setup/status" 2> /dev/null | grep -q '"installed":true'; then
        installed=true
    fi
    if [ -n "$web_host" ]; then base="http://$web_host:$web_port"; else base="http://localhost:$web_port"; fi
    if [ "$path" = setup ] && [ "$installed" = false ]; then
        link="$base/setup"
        # Optional operator token: it travels after '#', so browsers never send it to the server or proxy logs.
        [ -z "${DUNCKOPS_SETUP_TOKEN:-}" ] || link="$link#token=$DUNCKOPS_SETUP_TOKEN"
        msg "Abra no navegador e crie sua conta de administrador agora:" "Open in your browser and create your administrator account now:"
    else
        link="$base/login"
        msg "Abra no navegador para entrar:" "Open in your browser to sign in:"
    fi
    echo ""
    if [ -n "$web_host" ] && [ "$web_host" = "${INSTALL_ACCESS_HOST:-}" ] && [ -n "${INSTALL_LOCAL_HOST:-}" ]; then
        # Behind NAT (home/office network, local VM, cloud with private interface) the public IP only works with port forwarding.
        msg "  Na mesma rede : ${link/"//$web_host:"/"//$INSTALL_LOCAL_HOST:"}" "  Same network : ${link/"//$web_host:"/"//$INSTALL_LOCAL_HOST:"}"
        msg "  Pela internet : $link" "  Internet     : $link"
        echo ""
        msg "Máquina em casa, no escritório ou VM local: use o endereço 'Na mesma rede'." "Machine at home, in the office or a local VM: use the 'Same network' address."
        msg "O endereço 'Pela internet' só abre se o provedor/roteador encaminhar a porta $web_port para esta máquina." "The 'Internet' address only works if the provider/router forwards port $web_port to this machine."
    else
        echo "  $link"
    fi
    echo ""
    if [ "$path" = setup ] && [ "$installed" = false ] && [ -z "${DUNCKOPS_SETUP_TOKEN:-}" ]; then
        msg "Até a primeira conta existir, quem abrir este endereço pode criá-la. Crie a sua antes de divulgar o endereço." "Until the first account exists, whoever opens this address can create it. Create yours before sharing the address."
    fi
    if [ -z "$web_host" ]; then
        msg "O painel escuta apenas nesta VPS ($BIND_HOST:$web_port). Na SUA máquina, abra um túnel SSH e use o link acima:" "The panel only listens on this VPS ($BIND_HOST:$web_port). On YOUR machine, open an SSH tunnel and use the link above:"
        printf '  ssh -N -L %q %s\n' "$web_port:$BIND_HOST:$web_port" "$(L usuario@host-da-vps user@vps-host)"
    else
        [ "$web_host" != "$(L IP-DA-VPS VPS-IP)" ] || msg "Troque IP-DA-VPS pelo endereço desta VPS." "Replace VPS-IP with this VPS's address."
        msg "Não abre? Libere a porta $web_port no firewall da VPS/provedor." "Not loading? Open port $web_port in the VPS/provider firewall."
        msg "Para uso contínuo, coloque um domínio com HTTPS (proxy reverso) na frente da porta $web_port." "For ongoing use, put a domain with HTTPS (reverse proxy) in front of port $web_port."
    fi
}
