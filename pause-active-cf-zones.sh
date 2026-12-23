#!/usr/bin/env bash
set -Eeuo pipefail

# Pausa/reanuda hasta 4 (o N) zonas de Cloudflare según blocked-any.txt.
# Requiere: bash, curl, jq, python3, flock, mktemp, date.
#
# Variables obligatorias:
#   CF_API_TOKEN  Token API de Cloudflare con Zone:Read y Zone:Edit (Zone Write)
#   CF_ZONES      Lista de zonas (separadas por coma, espacio o salto de línea),
#                 p. ej. "z1,z2,z3,z4" o "ejemplo.com:z1,otro.es:z2"
#                 (Compatible con CF_ZONE_ID para una sola zona)
#
# Variables opcionales:
#   MONITOR_URL         URL del listado de IP bloqueadas
#   LOCAL_BLOCKED_FILE  Archivo local de IP/CIDR; solo se usa si DRY_RUN=true y existe
#   STATE_DIR           Directorio de estados persistentes por zona
#   LOG_FILE            Archivo de registro
#   DRY_RUN             true (predeterminado) o false
#   COOLDOWN_MINUTES    Minutos mínimos antes de reanudar
#   DOH_ENDPOINT        Endpoint DNS-over-HTTPS
#   MAX_ZONES           Límite de zonas (predeterminado: 4; 0 = sin límite)
#   IPV4_PREFIX         Prefijo IPv4 para coincidencia Anycast (predeterminado: 24)
#   IPV6_PREFIX         Prefijo IPv6 para coincidencia Anycast (predeterminado: 64)
#   VERIFY_ATTEMPTS     Reintentos de verificación tras PATCH (predeterminado: 5)
#   VERIFY_DELAY        Segundos entre reintentos de verificación (predeterminado: 3)
#
# Ejecutar periódicamente mediante cron/systemd timer.
# No cambia registros DNS: solo modifica zones/{zone_id}.paused.

CF_API_TOKEN="${CF_API_TOKEN:-}"
CF_ZONES="${CF_ZONES:-${CF_ZONE_ID:-}}"
MONITOR_URL="${MONITOR_URL:-https://hayahora.futbol/estado/blocked-any.txt}"
LOCAL_BLOCKED_FILE="${LOCAL_BLOCKED_FILE:-}"
STATE_DIR="${STATE_DIR:-/var/lib/pause-active-cf-zones}"
LOG_FILE="${LOG_FILE:-/var/log/pause-active-cf-zones.log}"
DRY_RUN="${DRY_RUN:-true}"
COOLDOWN_MINUTES="${COOLDOWN_MINUTES:-0}"
DOH_ENDPOINT="${DOH_ENDPOINT:-https://dns.google/resolve}"
MAX_ZONES="${MAX_ZONES:-4}"
IPV4_PREFIX="${IPV4_PREFIX:-24}"
IPV6_PREFIX="${IPV6_PREFIX:-64}"
VERIFY_ATTEMPTS="${VERIFY_ATTEMPTS:-5}"
VERIFY_DELAY="${VERIFY_DELAY:-3}"

umask 077
mkdir -p "$(dirname "$LOG_FILE")" "$STATE_DIR"
touch "$LOG_FILE"
chmod 600 "$LOG_FILE"

log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S %z')" "$*" | tee -a "$LOG_FILE"
}
die() { log "[ERROR] $*"; exit 1; }

[[ "$DRY_RUN" == true || "$DRY_RUN" == false ]] || die "DRY_RUN debe ser true o false."
[[ -n "$CF_API_TOKEN" ]] || die "Falta CF_API_TOKEN."
[[ -n "$CF_ZONES" ]] || die "Falta CF_ZONES (o CF_ZONE_ID)."
[[ "$COOLDOWN_MINUTES" =~ ^[0-9]+$ ]] || die "COOLDOWN_MINUTES debe ser un entero no negativo."
[[ "$MAX_ZONES" =~ ^[0-9]+$ ]] || die "MAX_ZONES debe ser un entero no negativo."
[[ "$IPV4_PREFIX" =~ ^([0-9]|[12][0-9]|3[0-2])$ ]] || die "IPV4_PREFIX debe estar entre 0 y 32."
[[ "$IPV6_PREFIX" =~ ^([0-9]|[1-9][0-9]|1[01][0-9]|12[0-8])$ ]] || die "IPV6_PREFIX debe estar entre 0 y 128."
[[ "$VERIFY_ATTEMPTS" =~ ^[1-9][0-9]*$ ]] || die "VERIFY_ATTEMPTS debe ser un entero mayor que 0."
[[ "$VERIFY_DELAY" =~ ^[0-9]+$ ]] || die "VERIFY_DELAY debe ser un entero no negativo."

for bin in curl jq python3 flock mktemp; do
    command -v "$bin" >/dev/null 2>&1 || die "Falta el comando requerido: $bin"
done

[[ ! -L "$STATE_DIR" ]] || die "STATE_DIR no puede ser un enlace simbólico."
[[ ! -L "$LOG_FILE" ]] || die "LOG_FILE no puede ser un enlace simbólico."

# Parsear y validar lista de zonas (acepta "zone_id" o "etiqueta:zone_id")
mapfile -t ZONE_ENTRIES < <(
    printf '%s' "$CF_ZONES" | tr ',[:space:]' '\n' | sed '/^[[:space:]]*$/d'
)
(( ${#ZONE_ENTRIES[@]} > 0 )) || die "No se encontraron zonas válidas en CF_ZONES."
if (( MAX_ZONES > 0 && ${#ZONE_ENTRIES[@]} > MAX_ZONES )); then
    die "Se configuraron ${#ZONE_ENTRIES[@]} zonas; el máximo permitido es MAX_ZONES=${MAX_ZONES}."
fi

PARSED_ZONES=()
for entry in "${ZONE_ENTRIES[@]}"; do
    if [[ "$entry" == *:* ]]; then
        label="${entry%%:*}"
        zid="${entry##*:}"
    else
        label=""
        zid="$entry"
    fi
    [[ "$zid" =~ ^[a-fA-F0-9]{32}$ ]] || die "Zone ID no válido en CF_ZONES: '$entry'"
    PARSED_ZONES+=("${label}|${zid}")
done

# Lock global para evitar solapes entre ejecuciones de cron/systemd
GLOBAL_LOCK="${STATE_DIR}/.run.lock"
exec 9>"$GLOBAL_LOCK"
flock -n 9 || die "Ya hay otra instancia ejecutándose."

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

CURL_CFG="$TMP_DIR/curl.conf"
printf 'header = "Authorization: Bearer %s"\n' "$CF_API_TOKEN" > "$CURL_CFG"
chmod 600 "$CURL_CFG"

api_get() {
    curl -fsS --retry 2 --retry-delay 2 --connect-timeout 8 --max-time 30 \
        --config "$CURL_CFG" -H 'Content-Type: application/json' "$1"
}

api_patch_pause() {
    local zone_id="$1"
    local value="$2"
    curl -fsS --retry 2 --retry-delay 2 --connect-timeout 8 --max-time 30 \
        --config "$CURL_CFG" -H 'Content-Type: application/json' -X PATCH \
        --data "$(jq -cn --argjson paused "$value" '{paused:$paused}')" \
        "https://api.cloudflare.com/client/v4/zones/${zone_id}"
}

save_state() {
    local state_file="$1"
    local json="$2"
    local tmp="${state_file}.tmp.$$"
    printf '%s\n' "$json" > "$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$state_file"
}

verify_pause_state() {
    local zone_id="$1"
    local expected="$2"
    local attempts="${3:-$VERIFY_ATTEMPTS}"
    local delay="${4:-$VERIFY_DELAY}"
    local i verify="" ok paused

    for (( i=1; i<=attempts; i++ )); do
        verify="$(api_get "https://api.cloudflare.com/client/v4/zones/${zone_id}")" || true
        ok="$(jq -r '.success // false' <<<"${verify:-}")"
        paused="$(jq -r 'if .result.paused == null then "" else (.result.paused | tostring) end' <<<"${verify:-}")"
        if [[ "$ok" == true && "$paused" == "$expected" ]]; then
            return 0
        fi
        (( i < attempts )) && sleep "$delay"
    done
    return 1
}

match_prefixes() {
    local blocked_file="$1"
    local target_file="$2"
    local out_file="$3"
    local v4_pfx="$4"
    local v6_pfx="$5"

    python3 - "$blocked_file" "$target_file" "$out_file" "$v4_pfx" "$v6_pfx" <<'PY'
import ipaddress, sys

blocked_path, target_path, out_path, v4_pfx, v6_pfx = sys.argv[1:6]

def to_net(raw: str):
    raw = raw.strip()
    if not raw:
        return None
    if "/" in raw:
        return ipaddress.ip_network(raw, strict=False)
    addr = ipaddress.ip_address(raw)
    pfx = int(v4_pfx) if addr.version == 4 else int(v6_pfx)
    return ipaddress.ip_network(f"{addr}/{pfx}", strict=False)

blocked_nets = []
with open(blocked_path, encoding="ascii") as f:
    for line in f:
        net = to_net(line)
        if net is not None:
            blocked_nets.append(net)

matched = set()
with open(target_path, encoding="ascii") as f:
    for line in f:
        raw = line.strip()
        if not raw:
            continue
        tnet = to_net(raw)
        if tnet is None:
            continue
        if any(tnet.overlaps(bnet) for bnet in blocked_nets):
            matched.add(raw)

with open(out_path, "w", encoding="ascii") as f:
    for item in sorted(matched):
        f.write(item + "\n")
PY
}

empty_state='{"phase":"idle","blocked_ips":[],"paused_at":0}'

log "========== INICIO (DRY_RUN=$DRY_RUN, zonas=${#PARSED_ZONES[@]}, v4=/${IPV4_PREFIX}, v6=/${IPV6_PREFIX}) =========="

# Consultar listado: en DRY_RUN=true usa LOCAL_BLOCKED_FILE si existe; si no, descarga MONITOR_URL.
used_local_file=false
if [[ "$DRY_RUN" == true && -n "$LOCAL_BLOCKED_FILE" ]]; then
    if [[ -L "$LOCAL_BLOCKED_FILE" ]]; then
        die "LOCAL_BLOCKED_FILE no puede ser un enlace simbólico."
    fi
    if [[ -f "$LOCAL_BLOCKED_FILE" ]]; then
        cp -f -- "$LOCAL_BLOCKED_FILE" "$TMP_DIR/monitor.txt" \
            || die "No se pudo copiar LOCAL_BLOCKED_FILE: $LOCAL_BLOCKED_FILE"
        used_local_file=true
        log "Usando listado local (DRY_RUN=true): $LOCAL_BLOCKED_FILE"
    else
        log "[AVISO] LOCAL_BLOCKED_FILE no existe ($LOCAL_BLOCKED_FILE); se usará MONITOR_URL."
    fi
fi

if [[ "$used_local_file" == false ]]; then
    curl -fsS --retry 2 --retry-delay 2 --connect-timeout 8 --max-time 30 \
        -H 'User-Agent: pause-active-cf-zones/1.3' \
        "$MONITOR_URL" -o "$TMP_DIR/monitor.txt" \
        || die "No se pudo descargar blocked-any.txt; no se cambiará ninguna zona."
fi

python3 - "$TMP_DIR/monitor.txt" "$TMP_DIR/blocked.txt" <<'PY'
import ipaddress, sys
src, dst = sys.argv[1:3]
items = set()
try:
    with open(src, encoding="ascii") as f:
        for n, line in enumerate(f, 1):
            value = line.strip()
            if not value:
                continue
            try:
                if "/" in value:
                    items.add(str(ipaddress.ip_network(value, strict=False)))
                else:
                    items.add(str(ipaddress.ip_address(value)))
            except ValueError:
                raise SystemExit(f"Línea {n}: IP o CIDR no válido: {value!r}")
    with open(dst, "w", encoding="ascii") as f:
        for value in sorted(items):
            f.write(value + "\n")
except (OSError, UnicodeError) as e:
    raise SystemExit(f"No se pudo validar el listado: {e}")
PY

BLOCKED_COUNT="$(wc -l < "$TMP_DIR/blocked.txt" | tr -d ' ')"
log "Listado descargado y validado: ${BLOCKED_COUNT} entradas (IP/CIDR)."

process_zone() {
    local label="$1"
    local zone_id="$2"
    local state_file="${STATE_DIR}/state-${zone_id}.json"
    local zdir="$TMP_DIR/zone-${zone_id}"
    mkdir -p "$zdir"

    [[ ! -L "$state_file" ]] || { log "[ERROR][$zone_id] state_file no puede ser un enlace simbólico."; return 1; }

    local state
    if [[ -f "$state_file" ]]; then
        state="$(cat "$state_file")"
        if ! jq -e 'type=="object" and (.phase=="idle" or .phase=="pause_pending" or .phase=="paused") and (.blocked_ips|type=="array")' \
            >/dev/null 2>&1 <<<"$state"; then
            log "[ERROR][$zone_id] Estado inválido en $state_file."
            return 1
        fi
    else
        state="$empty_state"
    fi

    local zone_json zone_name zone_paused phase
    zone_json="$(api_get "https://api.cloudflare.com/client/v4/zones/${zone_id}")" \
        || { log "[ERROR][$zone_id] No se pudo consultar la zona."; return 1; }
    [[ "$(jq -r '.success // false' <<<"$zone_json")" == true ]] \
        || { log "[ERROR][$zone_id] Cloudflare rechazó la consulta: $(jq -c '.errors' <<<"$zone_json")"; return 1; }

    zone_name="$(jq -r '.result.name // empty' <<<"$zone_json")"
    zone_paused="$(jq -r '.result.paused // false' <<<"$zone_json")"
    [[ -n "$zone_name" ]] || { log "[ERROR][$zone_id] Sin nombre de zona."; return 1; }

    local tag="${label:-$zone_name}"
    phase="$(jq -r '.phase' <<<"$state")"
    log "[$tag ($zone_id)] paused=$zone_paused | estado_local=$phase"

    if [[ "$zone_paused" == true && "$phase" == "pause_pending" ]]; then
        state="$(jq '.phase="paused" | .paused_at=(now|floor)' <<<"$state")"
        save_state "$state_file" "$state"
        phase="paused"
        log "[$tag] Recuperada pausa iniciada por este script."
    fi

    if [[ "$zone_paused" == true && "$phase" == "idle" ]]; then
        log "[$tag][SEGURO] Ya estaba pausada manualmente. No se modifica."
        return 0
    fi

    if [[ "$zone_paused" == false && "$phase" == "paused" ]]; then
        log "[$tag][AVISO] Ya no está pausada en Cloudflare. Se limpia estado local."
        state="$empty_state"
        save_state "$state_file" "$state"
        phase="idle"
    fi

    if [[ "$zone_paused" == true && "$phase" == "paused" ]]; then
        local state_ips="$zdir/state-ips.txt"
        local still_file="$zdir/still-blocked.txt"
        jq -r '.blocked_ips[]' <<<"$state" > "$state_ips"
        : > "$still_file"

        if [[ -s "$state_ips" ]]; then
            match_prefixes "$TMP_DIR/blocked.txt" "$state_ips" "$still_file" "$IPV4_PREFIX" "$IPV6_PREFIX"
        fi

        if [[ -s "$still_file" ]]; then
            local ip
            while IFS= read -r ip; do
                log "[$tag][SIGUE BLOQUEADA] $ip (prefijo v4=/${IPV4_PREFIX}, v6=/${IPV6_PREFIX})"
            done < "$still_file"
            log "[$tag][MANTENER] Continúa pausada."
            return 0
        fi

        local paused_at now wait_seconds elapsed remaining
        paused_at="$(jq -r '.paused_at // 0' <<<"$state")"
        now="$(date +%s)"
        wait_seconds=$((COOLDOWN_MINUTES * 60))
        elapsed=$((now - paused_at))
        if (( elapsed < wait_seconds )); then
            remaining=$(( (wait_seconds - elapsed + 59) / 60 ))
            log "[$tag][ESPERA] Reanudación en ~${remaining} minutos."
            return 0
        fi

        if [[ "$DRY_RUN" == true ]]; then
            log "[$tag][SIMULACIÓN] Reanudaría Cloudflare para $zone_name."
            return 0
        fi

        local resp
        resp="$(api_patch_pause "$zone_id" false)" \
            || { log "[$tag][ERROR] Falló al reanudar."; return 1; }
        [[ "$(jq -r '.success // false' <<<"$resp")" == true ]] \
            || { log "[$tag][ERROR] Rechazó reanudar: $(jq -c '.errors' <<<"$resp")"; return 1; }

        verify_pause_state "$zone_id" "false" "$VERIFY_ATTEMPTS" "$VERIFY_DELAY" \
            || { log "[$tag][ERROR] No se confirma reanudación."; return 1; }

        save_state "$state_file" "$empty_state"
        log "[$tag][REANUDADA] Cloudflare activo para $zone_name."
        return 0
    fi

    # Zona activa: enumerar registros A/AAAA proxied
    local records="$zdir/records.ndjson"
    : > "$records"
    local page=1 total resp
    while :; do
        resp="$(api_get "https://api.cloudflare.com/client/v4/zones/${zone_id}/dns_records?per_page=100&page=${page}")" \
            || { log "[$tag][ERROR] Error consultando DNS (página $page)."; return 1; }
        [[ "$(jq -r '.success // false' <<<"$resp")" == true ]] \
            || { log "[$tag][ERROR] Error DNS: $(jq -c '.errors' <<<"$resp")"; return 1; }
        jq -c '.result[] | select((.type=="A" or .type=="AAAA") and .proxied==true) | {name,type}' \
            <<<"$resp" >> "$records"
        total="$(jq -r '.result_info.total_pages // 1' <<<"$resp")"
        (( page >= total )) && break
        page=$((page + 1))
    done

    if [[ ! -s "$records" ]]; then
        log "[$tag][AVISO] Sin registros A/AAAA proxied; se omite."
        return 0
    fi

    : > "$zdir/resolved.txt"
    local rec name type dns_json status
    while IFS= read -r rec; do
        name="$(jq -r '.name' <<<"$rec")"
        type="$(jq -r '.type' <<<"$rec")"
        dns_json="$(curl -fsS --retry 2 --retry-delay 2 --connect-timeout 8 --max-time 20 \
            --get --data-urlencode "name=$name" --data-urlencode "type=$type" \
            -H 'accept: application/dns-json' "$DOH_ENDPOINT")" \
            || { log "[$tag][ERROR] Falló DoH para $name ($type)."; return 1; }
        status="$(jq -r '.Status // 1' <<<"$dns_json")"
        if [[ "$status" != "0" ]]; then
            log "[$tag][AVISO] DoH Status=$status para $name ($type); se omite."
            continue
        fi
        jq -r '.Answer[]?.data // empty' <<<"$dns_json" >> "$zdir/resolved.txt"
    done < "$records"

    python3 - "$zdir/resolved.txt" "$zdir/resolved-valid.txt" <<'PY'
import ipaddress, sys
src, dst = sys.argv[1:3]
out = set()
with open(src, encoding="ascii") as f:
    for line in f:
        value = line.strip()
        if value:
            try:
                out.add(str(ipaddress.ip_address(value)))
            except ValueError:
                pass
with open(dst, "w", encoding="ascii") as f:
    for value in sorted(out):
        f.write(value + "\n")
PY

    if [[ ! -s "$zdir/resolved-valid.txt" ]]; then
        log "[$tag][AVISO] Sin IPs públicas válidas en DoH; se omite."
        return 0
    fi

    local matches="$zdir/matches.txt"
    match_prefixes "$TMP_DIR/blocked.txt" "$zdir/resolved-valid.txt" "$matches" "$IPV4_PREFIX" "$IPV6_PREFIX"
    if [[ ! -s "$matches" ]]; then
        log "[$tag][OK] Sin coincidencias de prefijo en blocked-any.txt."
        return 0
    fi

    log "[$tag][COINCIDENCIA] IPs con prefijo coincidente:"
    local ip
    while IFS= read -r ip; do log "  [$tag] $ip"; done < "$matches"

    if [[ "$DRY_RUN" == true ]]; then
        log "[$tag][SIMULACIÓN] Pausaría Cloudflare para $zone_name."
        return 0
    fi

    local match_json pending final_state
    match_json="$(jq -Rsc 'split("\n") | map(select(length>0))' < "$matches")"
    pending="$(jq -cn --argjson ips "$match_json" '{phase:"pause_pending",blocked_ips:$ips,paused_at:0}')"
    save_state "$state_file" "$pending"

    resp="$(api_patch_pause "$zone_id" true)" \
        || { log "[$tag][ERROR] Falló al pausar (queda pause_pending)."; return 1; }
    [[ "$(jq -r '.success // false' <<<"$resp")" == true ]] \
        || { log "[$tag][ERROR] Rechazó pausar: $(jq -c '.errors' <<<"$resp")"; return 1; }

    verify_pause_state "$zone_id" "true" "$VERIFY_ATTEMPTS" "$VERIFY_DELAY" \
        || { log "[$tag][ERROR] No se confirma pausa (queda pause_pending)."; return 1; }

    final_state="$(jq '.phase="paused" | .paused_at=(now|floor)' <<<"$pending")"
    save_state "$state_file" "$final_state"
    log "[$tag][PAUSADA] Cloudflare pausado para $zone_name."
}

failures=0
for item in "${PARSED_ZONES[@]}"; do
    label="${item%%|*}"
    zid="${item##*|}"
    if ! process_zone "$label" "$zid"; then
        failures=$((failures + 1))
    fi
done

log "========== FIN (fallos=$failures/${#PARSED_ZONES[@]}) =========="
(( failures == 0 )) || exit 1
