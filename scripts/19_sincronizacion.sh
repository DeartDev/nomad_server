#!/usr/bin/env bash
# ===========================================================================
#  nomad_server — sincronización entre workstations
# ===========================================================================
#  Propósito : convertir el servidor en el puente siempre encendido entre las
#              workstations: Syncthing como nodo no confiable (datos cifrados
#              en reposo) y un directorio de repositorios git desnudos.
#  Uso       : ./scripts/19_sincronizacion.sh --help
#  Capítulo  : docs/19_sincronizacion_workstations.md
#
#  No requiere root.
# ===========================================================================
set -euo pipefail

# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

mostrar_ayuda() {
    cat <<'AYUDA'
Uso: ./scripts/19_sincronizacion.sh [opciones]

Prepara el servidor como puente de sincronización:

  1. Comprueba Docker, Tailscale y las variables
  2. Crea los directorios de Syncthing y de los repositorios git
  3. Escribe el compose y levanta Syncthing
  4. Fija las opciones de red: solo Tailscale, sin descubrimiento ni relés
  5. Da de alta las workstations indicadas con --dispositivo
  6. Comprueba que nada escucha fuera de Tailscale y la loopback

Opciones:
  --dispositivo NOMBRE=ID   Da de alta (o actualiza) una workstation. Acepta
                            automáticamente las carpetas que comparta, siempre
                            como carpetas cifradas. Repetible.
  --id                      Solo imprime el ID de dispositivo del servidor.
  -n, --check               Muestra qué cambiaría, sin aplicar nada.
  -y, --si                  No pide confirmación.
  -h, --help                Muestra esta ayuda.

El ID de una workstation se obtiene en ella con:  syncthing device-id
AYUDA
}

procesar_argumentos_comunes "$@"
DISPOSITIVOS=()
SOLO_ID=0
set -- "${NOMAD_ARGS_RESTANTES[@]+"${NOMAD_ARGS_RESTANTES[@]}"}"
while (( $# > 0 )); do
    case "$1" in
        --dispositivo)   [[ -n "${2:-}" ]] || die "--dispositivo necesita NOMBRE=ID"
                         DISPOSITIVOS+=("$2"); shift ;;
        --dispositivo=*) DISPOSITIVOS+=("${1#*=}") ;;
        --id)            SOLO_ID=1 ;;
        *)               die "Opción desconocida: $1 (usa --help)" ;;
    esac
    shift
done

for d in "${DISPOSITIVOS[@]+"${DISPOSITIVOS[@]}"}"; do
    [[ "${d}" =~ ^[A-Za-z0-9._-]+=[A-Z0-9]{7}(-[A-Z0-9]{7}){7}$ ]] \
        || die "Dispositivo mal formado: '${d}'. Formato: NOMBRE=XXXXXXX-XXXXXXX-… (8 bloques)"
done

# --- Comprobaciones previas --------------------------------------------------
log_paso "Comprobaciones previas"
requerir_no_root
cargar_entorno
requerir_variables DATOS_RAIZ TS_IP SERVIDOR_HOSTNAME SYNC_IMAGEN SYNC_PUERTO \
                   SYNC_GUI SYNC_PUID SYNC_PGID GIT_REPOS_DIR
requerir_comandos docker curl jq ss

docker ps >/dev/null 2>&1 \
    || die "No se puede hablar con Docker. ¿Estás en el grupo 'docker'?"

DIR_SYNC="${DATOS_RAIZ}/sincronizacion"
CONFIG_XML="${DIR_SYNC}/datos/config/config.xml"
API="http://${SYNC_GUI}/rest"

# Clave de la API REST. La genera Syncthing en su primer arranque.
clave_api() {
    sed -n 's:.*<apikey>\(.*\)</apikey>.*:\1:p' "${CONFIG_XML}" 2>/dev/null | head -1
}

# Llamada a la API REST. Sin cuerpo: GET. Con cuerpo: el método indicado.
#   api GET /system/status
#   api PATCH /config/options '{"…":…}'
api() {
    local metodo="$1" ruta="$2" cuerpo="${3:-}"
    local args=(-fsS -m 10 -X "${metodo}" -H "X-API-Key: ${CLAVE}")
    [[ -n "${cuerpo}" ]] && args+=(-H 'Content-Type: application/json' -d "${cuerpo}")
    curl "${args[@]}" "${API}${ruta}"
}

if (( SOLO_ID == 1 )); then
    CLAVE="$(clave_api)"
    [[ -n "${CLAVE}" ]] || die "Syncthing aún no se ha iniciado: ejecuta antes el script sin --id."
    api GET /system/status | jq -r .myID
    exit 0
fi

# ===========================================================================
#  1. CONDICIONES PREVIAS
# ===========================================================================
log_paso "1/6 · Condiciones previas"

TS_ACTUAL="$(tailscale ip -4 2>/dev/null | head -1 || true)"
if [[ "${TS_ACTUAL}" == "${TS_IP}" ]]; then
    log_ok "Tailscale activo en ${TS_IP}."
else
    die "TS_IP=${TS_IP} pero 'tailscale ip -4' devuelve '${TS_ACTUAL:-nada}'. Corrige TS_IP (capítulo 08)."
fi

# ===========================================================================
#  2. DIRECTORIOS
# ===========================================================================
log_paso "2/6 · Directorios"

for dir in "${DIR_SYNC}/datos" "${GIT_REPOS_DIR}"; do
    if [[ -d "${dir}" ]]; then
        log_sinca "${dir} ya existe."
    else
        ejecutar mkdir -p "${dir}"
    fi
done

# ===========================================================================
#  3. SYNCTHING
# ===========================================================================
log_paso "3/6 · Syncthing"

PROPIETARIO="$(id -un):$(id -gn)"
CAMBIOS_ANTES_COMPOSE="$(cambios)"
instalar_plantilla compose/sincronizacion/docker-compose.yml \
    "${DIR_SYNC}/docker-compose.yml" 644 "${PROPIETARIO}"

if (( MODO_CHECK == 0 )); then
    docker compose -f "${DIR_SYNC}/docker-compose.yml" config >/dev/null \
        || die "El fichero compose no es válido."
    compose_arriba "${DIR_SYNC}"

    log_info "Esperando a que Syncthing esté sano…"
    SALUD=""
    for _ in $(seq 1 40); do
        SALUD="$(docker inspect syncthing --format '{{.State.Health.Status}}' 2>/dev/null || true)"
        [[ "${SALUD}" == "healthy" ]] && break
        sleep 3
    done
    [[ "${SALUD}" == "healthy" ]] || die "Syncthing no está sano (${SALUD:-sin estado}). Revisa: docker logs syncthing"
    log_ok "Syncthing está sano."
else
    compose_arriba "${DIR_SYNC}" "${CAMBIOS_ANTES_COMPOSE}"
fi

# ===========================================================================
#  4. OPCIONES DE RED
# ===========================================================================
log_paso "4/6 · Opciones de red"

# Lo que se quiere, en el formato de /rest/config/options. Sin descubrimiento
# global ni local, sin relés y sin NAT: las direcciones se conocen (Tailscale)
# y nada debe salir hacia los servidores públicos de Syncthing.
OPCIONES_DESEADAS="$(jq -cn --arg dir "tcp://${TS_IP}:${SYNC_PUERTO}" '{
    listenAddresses: [$dir],
    globalAnnounceEnabled: false,
    localAnnounceEnabled: false,
    relaysEnabled: false,
    natEnabled: false,
    urAccepted: -1,
    crashReportingEnabled: false,
    startBrowser: false
}')"
CARPETA_DEFECTO='{"path":"/var/syncthing/carpetas"}'

if (( MODO_CHECK == 1 )) && [[ ! -r "${CONFIG_XML}" ]]; then
    log_check "fijaría las opciones: ${OPCIONES_DESEADAS}"
    marcar_cambio
else
    CLAVE="$(clave_api)"
    [[ -n "${CLAVE}" ]] || die "No se encuentra la clave de la API en ${CONFIG_XML}."

    ACTUALES="$(api GET /config/options | jq -c --argjson d "${OPCIONES_DESEADAS}" \
                'with_entries(select(.key as $k | $d | has($k)))')"
    if [[ "$(jq -S . <<<"${ACTUALES}")" == "$(jq -S . <<<"${OPCIONES_DESEADAS}")" ]]; then
        log_sinca "Las opciones de red ya son las deseadas."
    elif (( MODO_CHECK == 1 )); then
        log_check "cambiaría las opciones de ${ACTUALES} a ${OPCIONES_DESEADAS}"
        marcar_cambio
    else
        api PATCH /config/options "${OPCIONES_DESEADAS}" >/dev/null
        log_ok "Opciones fijadas: solo ${TS_IP}:${SYNC_PUERTO}, sin descubrimiento ni relés."
        marcar_cambio
    fi

    if [[ "$(api GET /config/defaults/folder | jq -r .path)" == "/var/syncthing/carpetas" ]]; then
        log_sinca "Las carpetas nuevas ya se crean en /var/syncthing/carpetas."
    elif (( MODO_CHECK == 1 )); then
        log_check "fijaría la ruta por defecto de las carpetas a /var/syncthing/carpetas"
        marcar_cambio
    else
        api PATCH /config/defaults/folder "${CARPETA_DEFECTO}" >/dev/null
        log_ok "Las carpetas nuevas se crearán en ${DIR_SYNC}/datos/carpetas."
        marcar_cambio
    fi
fi

# ===========================================================================
#  5. WORKSTATIONS
# ===========================================================================
log_paso "5/6 · Workstations"

if (( ${#DISPOSITIVOS[@]} == 0 )); then
    log_sinca "No se ha indicado ninguna con --dispositivo."
fi
for d in "${DISPOSITIVOS[@]+"${DISPOSITIVOS[@]}"}"; do
    NOMBRE="${d%%=*}" ID="${d#*=}"
    # 'dynamic' con el descubrimiento apagado = el servidor no las busca: son
    # ellas las que llaman a ${TS_IP}. autoAcceptFolders hace que cada carpeta
    # compartida aparezca sola; al venir cifrada se crea como receiveencrypted.
    DESEADO="$(jq -cn --arg id "${ID}" --arg n "${NOMBRE}" \
        '{deviceID:$id, name:$n, addresses:["dynamic"], autoAcceptFolders:true}')"
    if (( MODO_CHECK == 1 )) && [[ -z "${CLAVE:-}" ]]; then
        log_check "daría de alta ${NOMBRE} (${ID})"
        marcar_cambio
        continue
    fi
    ACTUAL="$(api GET "/config/devices/${ID}" 2>/dev/null \
              | jq -c '{deviceID, name, addresses, autoAcceptFolders}' || true)"
    if [[ "${ACTUAL}" == "${DESEADO}" ]]; then
        log_sinca "${NOMBRE} ya está dado de alta."
    elif (( MODO_CHECK == 1 )); then
        log_check "daría de alta o actualizaría ${NOMBRE} (${ID})"
        marcar_cambio
    else
        api PUT "/config/devices/${ID}" "${DESEADO}" >/dev/null
        log_ok "${NOMBRE} dado de alta."
        marcar_cambio
    fi
done

# ===========================================================================
#  6. EXPOSICIÓN
# ===========================================================================
log_paso "6/6 · Comprobación de exposición"

if (( MODO_CHECK == 0 )); then
    # Tras cambiar las direcciones, Syncthing cierra el socket por defecto
    # (*:22000) unos segundos después, no en el momento: se espera a que se
    # asiente antes de juzgar.
    for _ in $(seq 1 15); do
        ESCUCHA="$(ss -Hltn "sport = :${SYNC_PUERTO}" | awk '{print $4}' | paste -sd' ')"
        [[ "${ESCUCHA}" == "${TS_IP}:${SYNC_PUERTO}" ]] && break
        sleep 2
    done
    if [[ "${ESCUCHA}" == "${TS_IP}:${SYNC_PUERTO}" ]]; then
        log_ok "El protocolo escucha solo en ${TS_IP}:${SYNC_PUERTO}."
    else
        log_error "El puerto ${SYNC_PUERTO} escucha en: ${ESCUCHA:-nada}. Esperado: ${TS_IP}:${SYNC_PUERTO}."
    fi
    GUI_ESCUCHA="$(ss -Hltn "sport = :${SYNC_GUI##*:}" | awk '{print $4}')"
    if [[ "${GUI_ESCUCHA}" == "${SYNC_GUI}" ]]; then
        log_ok "La interfaz web escucha solo en ${SYNC_GUI}."
    else
        log_error "La interfaz web escucha en: ${GUI_ESCUCHA:-nada}. Esperado: ${SYNC_GUI}."
    fi
    if ss -Hlun "sport = :${SYNC_PUERTO}" | contiene .; then
        log_aviso "Hay un socket UDP en ${SYNC_PUERTO} (QUIC). No sale de Tailscale por el cortafuegos, pero no debería existir."
    fi
fi

# ===========================================================================
#  RESUMEN
# ===========================================================================
resumen_final "19_sincronizacion"

if (( MODO_CHECK == 0 )); then
    echo
    log_info "ID de dispositivo del servidor (va en las workstations):"
    log_info "    $(api GET /system/status | jq -r .myID)"
    log_info "Dirección para las workstations:  tcp://${TS_IP}:${SYNC_PUERTO}"
    log_info "Repositorios git:  ssh://$(id -un)@${TS_IP}${GIT_REPOS_DIR}/<repo>.git"
    log_info "Interfaz web:  ssh -L 8384:${SYNC_GUI} ${SERVIDOR_HOSTNAME}  →  http://localhost:8384"
fi
