#!/usr/bin/env bash
# ===========================================================================
#  nomad_server — verificación del servidor
# ===========================================================================
#  Propósito : recorrer las comprobaciones de los capítulos 04 a 14 y dar un
#              veredicto único sobre el estado del servidor.
#  Uso       : ./scripts/verificar_sistema.sh --help
#  Capítulo  : docs/15_mantenimiento_y_actualizaciones.md § 6
#
#  Este script NO modifica nada: solo lee. Se puede ejecutar siempre.
#  Algunas comprobaciones necesitan sudo; sin él se omiten con un aviso.
# ===========================================================================
set -euo pipefail

# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

SECCION="todo"
RAPIDO=0

mostrar_ayuda() {
    cat <<'AYUDA'
Uso: ./scripts/verificar_sistema.sh [opciones]

Comprueba el estado del servidor recorriendo lo que dejaron los capítulos
04 a 14. No modifica nada.

Opciones:
  --rapido            Solo lo esencial: contenedores, disco y respaldos.
                      Es la rutina semanal (unos 30 segundos).
  --seccion <nombre>  Ejecuta solo un bloque:
                        sistema | seguridad | red | docker |
                        publicacion | respaldos | auditoria | pantalla
  -h, --help          Muestra esta ayuda.

Código de salida:
  0  todo correcto
  1  hay comprobaciones fallidas

Algunas comprobaciones necesitan privilegios. Para el informe completo:
    sudo ./scripts/verificar_sistema.sh
AYUDA
}

# --- Argumentos --------------------------------------------------------------
while (( $# > 0 )); do
    case "$1" in
        --rapido)  RAPIDO=1 ;;
        --seccion) SECCION="${2:-}"; shift ;;
        -h|--help) mostrar_ayuda; exit 0 ;;
        *)         die "Opción desconocida: $1 (usa --help)" ;;
    esac
    shift
done

cargar_entorno

FALLOS=0
AVISOS=0
fallo()  { log_error "$*"; FALLOS=$((FALLOS + 1)); }
aviso()  { log_aviso "$*"; AVISOS=$((AVISOS + 1)); }

# Ejecuta un comando con sudo si somos root o si sudo no pide contraseña.
# Devuelve 1 si no se puede comprobar, para poder omitir con aviso.
puede_sudo() { (( EUID == 0 )) || sudo -n true 2>/dev/null; }

# ===========================================================================
#  SISTEMA
# ===========================================================================
verificar_sistema() {
    log_paso "Sistema"

    if [[ -r /etc/os-release ]]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        if [[ "${VERSION_CODENAME:-}" == "${DEBIAN_SUITE:-trixie}" ]]; then
            log_ok "Debian ${VERSION_ID:-?} (${VERSION_CODENAME})"
        else
            aviso "Versión ${VERSION_CODENAME:-?}, esperada ${DEBIAN_SUITE:-trixie}"
        fi
    fi

    if [[ -f /var/run/reboot-required ]]; then
        aviso "Hay un reinicio pendiente: $(cat /var/run/reboot-required.pkgs 2>/dev/null | tr '\n' ' ')"
    else
        log_ok "Sin reinicios pendientes."
    fi

    local pendientes
    pendientes="$(apt-get -s upgrade 2>/dev/null | grep -c '^Inst' || true)"
    if (( pendientes == 0 )); then
        log_ok "Sistema al día."
    else
        aviso "${pendientes} paquetes actualizables. Ejecuta la rutina mensual."
    fi

    if [[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" == "yes" ]]; then
        log_ok "Reloj sincronizado ($(timedatectl show -p Timezone --value))."
    else
        fallo "El reloj NO está sincronizado. Afecta a TLS, registros y Tailscale."
    fi

    local dormidos=0 objetivo
    for objetivo in sleep.target suspend.target hibernate.target hybrid-sleep.target; do
        [[ "$(systemctl is-enabled "${objetivo}" 2>/dev/null || true)" == "masked" ]] || dormidos=1
    done
    if (( dormidos == 0 )); then
        log_ok "Suspensión desactivada."
    else
        fallo "Algún objetivo de suspensión no está enmascarado: el servidor podría dormirse."
    fi

    local uso
    while read -r punto uso; do
        uso="${uso%\%}"
        if (( uso > 90 )); then
            fallo "${punto} al ${uso}% de ocupación."
        elif (( uso > 80 )); then
            aviso "${punto} al ${uso}% de ocupación."
        else
            log_ok "${punto} al ${uso}%."
        fi
    done < <(df --output=target,pcent / /var /srv 2>/dev/null | tail -n +2 | awk '{print $1, $2}')
}

# ===========================================================================
#  SEGURIDAD
# ===========================================================================
verificar_seguridad() {
    log_paso "Seguridad"

    if systemctl is-active --quiet ssh.service; then
        log_ok "ssh.service activo."
    else
        fallo "ssh.service NO está activo."
    fi

    if systemctl is-enabled --quiet ssh.socket 2>/dev/null; then
        aviso "ssh.socket está habilitado: 'systemctl reload ssh' fallará (capítulo 05 § 3.2)."
    else
        log_ok "ssh.socket desactivado."
    fi

    if puede_sudo; then
        local config
        config="$(sudo sshd -T 2>/dev/null || true)"
        grep -q '^passwordauthentication no' <<<"${config}" \
            && log_ok "Autenticación por contraseña desactivada." \
            || fallo "La autenticación por CONTRASEÑA sigue activa en SSH."
        grep -q '^permitrootlogin no' <<<"${config}" \
            && log_ok "Acceso de root por SSH denegado." \
            || fallo "root PUEDE entrar por SSH."

        if sudo passwd -S root 2>/dev/null | awk '{print $2}' | contiene -x L; then
            log_ok "Cuenta de root bloqueada."
        else
            aviso "La cuenta de root no está bloqueada."
        fi
    else
        aviso "Sin sudo: se omiten las comprobaciones de sshd y de la cuenta root."
    fi

    if systemctl is-active --quiet fail2ban 2>/dev/null; then
        log_ok "fail2ban activo."
        if puede_sudo; then
            sudo fail2ban-client status sshd 2>/dev/null | contiene 'Journal matches' \
                && log_ok "fail2ban lee el journal (backend correcto)." \
                || aviso "fail2ban podría no estar leyendo nada: revisa 'backend = systemd'."
        fi
    else
        aviso "fail2ban no está activo."
    fi

    if systemctl is-active --quiet apparmor 2>/dev/null; then
        log_ok "AppArmor activo."
    else
        aviso "AppArmor no está activo."
    fi

    if systemctl is-enabled --quiet apt-daily-upgrade.timer 2>/dev/null; then
        log_ok "Actualizaciones automáticas habilitadas."
    else
        fallo "Las actualizaciones automáticas NO están habilitadas."
    fi

    # Nada debe escuchar en 0.0.0.0 salvo SSH y los puertos que el
    # administrador declara en ESCUCHAS_PERMITIDAS.
    #
    # El criterio de fondo es el del capítulo 07 § 5: importa lo que deja pasar
    # el cortafuegos, no dónde escucha un proceso. Por la LAN, nftables solo
    # admite SSH; por Tailscale lo admite todo. Así que un puerto en 0.0.0.0
    # que no es SSH solo es alcanzable desde la tailnet. Hay programas que no
    # permiten elegir la dirección de escucha (el modo LAN de PhoneBox, por
    # ejemplo, existe justo para que el teléfono llegue por Tailscale): para
    # esos, la lista. Se avisan, no se dan por buenos en silencio, para que
    # cada informe recuerde que siguen ahí.
    local escuchando
    escuchando="$(ss -tlnH 2>/dev/null | awk '{print $4}' | grep -E '^(0\.0\.0\.0|\*|\[::\]):' | sort -u || true)"
    local -a inesperados=() permitidos=()
    local direccion puerto
    while IFS= read -r direccion; do
        [[ -n "${direccion}" ]] || continue
        puerto="${direccion##*:}"
        if [[ "${puerto}" == "${SSH_PUERTO:-22}" ]]; then
            continue
        fi
        # 'case' y no 'grep -qw': mismo motivo que en nomad-conserje.sh (pipefail).
        case " ${ESCUCHAS_PERMITIDAS:-} " in
            *" ${puerto} "*) permitidos+=("${direccion}") ;;
            *)               inesperados+=("${direccion}") ;;
        esac
    done <<<"${escuchando}"

    if (( ${#inesperados[@]} == 0 )); then
        log_ok "Solo SSH escucha en todas las interfaces, salvo lo declarado en ESCUCHAS_PERMITIDAS."
    else
        fallo "Hay servicios escuchando en 0.0.0.0 además de SSH:"
        printf '          %s\n' "${inesperados[@]}" >&2
    fi
    if (( ${#permitidos[@]} > 0 )); then
        aviso "Escuchas declaradas en ESCUCHAS_PERMITIDAS (solo alcanzables por Tailscale): ${permitidos[*]}"
    fi
}

# ===========================================================================
#  RED
# ===========================================================================
verificar_red() {
    log_paso "Red y cortafuegos"

    if puede_sudo; then
        if sudo nft list chain inet nomad_filter entrada 2>/dev/null | contiene 'policy drop'; then
            log_ok "Cortafuegos con política 'drop' en entrada."
        else
            fallo "El cortafuegos NO tiene política 'drop' en entrada."
        fi

        # 'flush ruleset' borraría las reglas de Docker al recargar.
        if grep -q '^\s*flush ruleset' /etc/nftables.conf 2>/dev/null; then
            fallo "/etc/nftables.conf tiene 'flush ruleset': al recargar dejaría a Docker sin red."
        else
            log_ok "El cortafuegos no borra las reglas de Docker al recargarse."
        fi
    else
        aviso "Sin sudo: se omiten las comprobaciones del cortafuegos."
    fi

    if systemctl is-enabled --quiet nftables 2>/dev/null; then
        log_ok "nftables se carga al arrancar."
    else
        fallo "nftables NO está habilitado: tras un reinicio no habría cortafuegos."
    fi

    local ip_actual
    ip_actual="$(ip -o -4 addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep -v '^100\.' | head -1)"
    if [[ "${ip_actual}" == "${LAN_IP:-}" ]]; then
        log_ok "Dirección local correcta: ${ip_actual}"
    else
        aviso "La dirección local es ${ip_actual:-ninguna}, esperada ${LAN_IP:-?}"
    fi

    if getent hosts deb.debian.org >/dev/null 2>&1; then
        log_ok "Resolución de nombres correcta."
    else
        fallo "El servidor NO resuelve nombres. Revisa /etc/resolv.conf."
    fi

    if command -v tailscale >/dev/null 2>&1; then
        if tailscale status >/dev/null 2>&1 && ! tailscale status 2>&1 | contiene 'Logged out'; then
            log_ok "Tailscale conectado ($(tailscale ip -4 2>/dev/null | head -1))."
            local caducidad
            caducidad="$(tailscale status --json 2>/dev/null | jq -r '.Self.KeyExpiry // "null"' 2>/dev/null || echo null)"
            if [[ "${caducidad}" == "null" ]]; then
                log_ok "La clave del nodo no caduca."
            else
                fallo "La clave del nodo CADUCA el ${caducidad}: ese día perderás el acceso remoto."
            fi
        else
            fallo "Tailscale no está conectado."
        fi
    else
        aviso "Tailscale no está instalado."
    fi
}

# ===========================================================================
#  DOCKER
# ===========================================================================
verificar_docker() {
    log_paso "Docker"

    if ! command -v docker >/dev/null 2>&1; then
        aviso "Docker no está instalado."
        return
    fi

    if ! docker ps >/dev/null 2>&1; then
        fallo "No se puede hablar con Docker. ¿Está el demonio activo? ¿Estás en el grupo docker?"
        return
    fi
    log_ok "Docker responde."

    systemctl is-enabled --quiet docker 2>/dev/null \
        && log_ok "Docker arranca al iniciar el sistema." \
        || fallo "Docker NO está habilitado: tras un reinicio no arrancaría nada."

    local red
    for red in "${DOCKER_RED_PROXY:-proxy}" "${DOCKER_RED_SOCKET:-socket}"; do
        docker network inspect "${red}" >/dev/null 2>&1 \
            && log_ok "Red '${red}' presente." \
            || fallo "Falta la red '${red}'."
    done

    # La regla central del servidor.
    local publicados
    publicados="$(docker ps --format '{{.Names}} {{.Ports}}' | grep '0\.0\.0\.0' || true)"
    if [[ -z "${publicados}" ]]; then
        log_ok "Ningún contenedor publica en 0.0.0.0."
    else
        fallo "Contenedores publicando en 0.0.0.0 (saltan el cortafuegos):"
        sed 's/^/          /' <<<"${publicados}" >&2
    fi

    # Contenedores caídos o enfermos.
    local total sanos enfermos
    total="$(docker ps -q | wc -l)"
    enfermos="$(docker ps --filter health=unhealthy -q | wc -l)"
    sanos="$(docker ps --filter health=healthy -q | wc -l)"
    log_info "Contenedores en marcha: ${total} (sanos: ${sanos})"
    if (( enfermos > 0 )); then
        fallo "${enfermos} contenedores en estado 'unhealthy':"
        docker ps --filter health=unhealthy --format '          {{.Names}}\t{{.Status}}' >&2
    fi

    local parados
    parados="$(docker ps -a --filter status=exited --format '{{.Names}}' | head -5 || true)"
    # Un 'cond && accion' aquí haría que la función devolviera 1 cuando la
    # condición es falsa —o sea, cuando NO hay contenedores parados— y con
    # 'set -e' eso aborta el script entero. La verificación fallaba justo en
    # los servidores que estaban bien.
    if [[ -n "${parados}" ]]; then
        aviso "Contenedores parados: $(tr '\n' ' ' <<<"${parados}")"
    fi
}

# ===========================================================================
#  PUBLICACIÓN
# ===========================================================================
verificar_publicacion() {
    log_paso "Publicación"

    command -v docker >/dev/null 2>&1 && docker ps >/dev/null 2>&1 || {
        aviso "Sin acceso a Docker: se omite."
        return
    }

    if docker ps --format '{{.Names}}' | contiene -x traefik; then
        log_ok "Traefik en marcha."
        docker exec traefik traefik healthcheck --ping >/dev/null 2>&1 \
            && log_ok "Traefik responde a su comprobación de salud." \
            || fallo "Traefik no responde a su comprobación de salud."
    else
        fallo "Traefik NO está en marcha: ningún proyecto es accesible."
    fi

    if docker ps --format '{{.Names}}' | contiene -x socket-proxy; then
        log_ok "Intermediario del socket en marcha."
    else
        fallo "El intermediario del socket no está en marcha: Traefik no verá los contenedores."
    fi

    if docker ps --format '{{.Names}}' | contiene -x cloudflared; then
        local conexiones
        conexiones="$(docker logs cloudflared 2>&1 | grep -c 'Registered tunnel connection' || true)"
        if (( conexiones >= 2 )); then
            log_ok "Túnel conectado (${conexiones} conexiones registradas)."
        else
            fallo "El túnel tiene ${conexiones} conexiones registradas: los proyectos no son accesibles."
        fi
    else
        aviso "cloudflared no está en marcha."
    fi

    # Comprobación de extremo a extremo, si hay dominio configurado.
    if [[ -n "${DOMINIO_PUBLICO:-}" && "${DOMINIO_PUBLICO}" != "ejemplo.com" ]]; then
        local codigo
        codigo="$(curl -s -o /dev/null -w '%{http_code}' -m 10 \
                  "https://prueba.${DOMINIO_PUBLICO}" 2>/dev/null || echo 000)"
        case "${codigo}" in
            200|301|302|404) log_ok "El dominio responde desde internet (HTTP ${codigo})." ;;
            000)             aviso "No se ha podido comprobar el dominio (¿sin salida a internet?)." ;;
            502|503)         fallo "El dominio responde ${codigo}: el túnel llega pero el origen no." ;;
            *)               aviso "El dominio responde HTTP ${codigo}." ;;
        esac
    fi
}

# ===========================================================================
#  RESPALDOS
# ===========================================================================
verificar_respaldos() {
    log_paso "Respaldos"

    if ! command -v restic >/dev/null 2>&1; then
        fallo "restic no está instalado: no hay respaldos."
        return
    fi

    # Con RESTIC_USB_UUID vacía el respaldo va directo al remoto y no hay disco
    # que montar: exigirlo informaba de un fallo inexistente (capítulo 14 § 3.3).
    local repo_principal modo_respaldo
    if [[ -n "${RESTIC_USB_UUID:-}" ]]; then
        modo_respaldo="local"
        repo_principal="${RESTIC_REPO_LOCAL}"
        if mountpoint -q "${RESTIC_USB_MOUNT:-/mnt/respaldo}" 2>/dev/null; then
            log_ok "Disco de respaldo montado."
            local libre
            libre="$(df -BG --output=avail "${RESTIC_USB_MOUNT}" 2>/dev/null | tail -1 | tr -dc '0-9')"
            if (( libre < 10 )); then
                fallo "Solo quedan ${libre} GB en el disco de respaldo."
            else
                log_ok "Espacio libre en el disco de respaldo: ${libre} GB."
            fi
        else
            fallo "El disco de respaldo NO está montado: los respaldos están fallando."
        fi
    else
        modo_respaldo="remoto"
        repo_principal="${RESTIC_REPO_REMOTO:-}"
        if [[ -n "${repo_principal}" ]]; then
            log_ok "Respaldo remoto: ${repo_principal}"
        else
            fallo "Ni disco USB ni destino remoto: NO hay respaldos configurados."
        fi
    fi

    if systemctl is-enabled --quiet nomad-respaldo.timer 2>/dev/null; then
        log_ok "Temporizador de respaldo habilitado."
    else
        fallo "El temporizador de respaldo NO está habilitado."
    fi

    local resultado
    resultado="$(systemctl show nomad-respaldo.service -p Result --value 2>/dev/null || echo '')"
    case "${resultado}" in
        success) log_ok "La última ejecución del respaldo terminó bien." ;;
        "")      aviso "El respaldo aún no se ha ejecutado nunca." ;;
        *)       fallo "La última ejecución del respaldo terminó con: ${resultado}" ;;
    esac

    local repo_accesible=0
    if puede_sudo && [[ -n "${repo_principal}" ]]; then
        if [[ "${modo_respaldo}" == "local" ]]; then
            mountpoint -q "${RESTIC_USB_MOUNT:-/mnt/respaldo}" 2>/dev/null && repo_accesible=1
        else
            repo_accesible=1
        fi
    fi

    if (( repo_accesible == 1 )); then
        local ultima horas
        # '-E' conserva las credenciales del proveedor remoto, que sudo borraría.
        ultima="$(sudo -E bash -c '
                    [[ -r /etc/nomad/restic-remoto.env ]] && { set -a; . /etc/nomad/restic-remoto.env; set +a; }
                    restic snapshots --json --repo "$1" --password-file "$2"' \
                    _ "${repo_principal}" "${RESTIC_PASSWORD_FILE}" 2>/dev/null \
                  | jq -r '.[-1].time // empty' 2>/dev/null || true)"
        if [[ -n "${ultima}" ]]; then
            horas=$(( ( $(date +%s) - $(date -d "${ultima}" +%s) ) / 3600 ))
            if (( horas > 30 )); then
                fallo "La última copia tiene ${horas} horas: el respaldo diario no se está ejecutando."
            else
                log_ok "Última copia hace ${horas} horas."
            fi
        else
            aviso "No se han podido leer las instantáneas del repositorio."
        fi
    else
        aviso "Sin sudo o sin repositorio accesible: se omite la comprobación de instantáneas."
    fi

    # Tener respaldos y saber que sirven son cosas distintas.
    local marca="/var/backups/nomad/ultima-prueba-restauracion"
    if [[ -r "${marca}" ]]; then
        local dias
        dias=$(( ( $(date +%s) - $(date -d "$(cat "${marca}")" +%s) ) / 86400 ))
        if (( dias <= 40 )); then
            log_ok "Prueba de restauración superada hace ${dias} días."
        else
            fallo "La última prueba de restauración tiene ${dias} días."
        fi
    else
        fallo "NUNCA se ha superado una prueba de restauración."
    fi
}

verificar_auditoria() {
    log_paso "Auditoría automática"

    # El capítulo 17 es opcional. Que no esté instalado no es un fallo.
    if [[ "${AUDITORIA_HABILITADA:-no}" != "si" ]]; then
        log_sinca "AUDITORIA_HABILITADA no es 'si': el capítulo 17 no está instalado."
        return
    fi

    local dir_informes="${DATOS_RAIZ}/auditoria/informes"
    local sello="${dir_informes}/sello.txt"

    # Esto va ANTES de mirar el sello, y no es una comprobación de cortesía.
    # Sin permiso para entrar en el directorio, la prueba '[[ -e ]]' del sello
    # también falla, así que el mensaje sería "no hay informe" cuando la verdad
    # es "no puedo mirar". Se tarda más en descubrirlo que en escribirlo.
    if [[ ! -r "${dir_informes}" || ! -x "${dir_informes}" ]]; then
        fallo "No puedes leer ${dir_informes}, así que no se puede saber si hay informe."
        fallo "El directorio debe tener el grupo de ${ADMIN_USUARIO}. Corrígelo con:"
        fallo "    sudo ./scripts/17_auditoria.sh"
        return
    fi

    if systemctl is-enabled --quiet nomad-auditoria.timer 2>/dev/null; then
        log_ok "nomad-auditoria.timer habilitado."
    else
        fallo "nomad-auditoria.timer no está habilitado: no habrá informe diario."
    fi

    if systemctl is-enabled --quiet nomad-conserje.path 2>/dev/null; then
        log_ok "nomad-conserje.path habilitado."
    else
        fallo "nomad-conserje.path no está habilitado: los proyectos nuevos no se validan solos."
    fi

    # Aviso y no fallo: la primera vez que se instala el capítulo todavía no ha
    # corrido ninguna auditoría, y el propio recolector ejecuta este verificador.
    # Marcarlo como fallo haría que la PRIMERA auditoría correcta se avisara
    # como fallida.
    if [[ ! -r "${sello}" ]]; then
        aviso "Todavía no hay ${sello}: la auditoría no ha llegado a publicar."
        aviso "Lánzala a mano: sudo systemctl start nomad-auditoria.service"
        return
    fi

    # Un informe viejo es peor que ninguno: se lee con la misma confianza que
    # uno de esta mañana. 36 horas dan margen a un reinicio o a un apagón sin
    # convertir cada incidencia en un fallo.
    local edad_horas
    edad_horas=$(( ( $(date +%s) - $(stat -c %Y "${sello}") ) / 3600 ))
    if (( edad_horas > 36 )); then
        fallo "El último informe tiene ${edad_horas} horas: la auditoría no está corriendo."
    else
        log_ok "Informe de hace ${edad_horas} h."
    fi

    # 'fuga-detectada' significa que la redacción no dejó limpio el informe y el
    # recolector se negó a publicarlo. Es un fallo, no un aviso: mientras dure,
    # no hay informe y el que se lee es el aviso.
    local resultado
    resultado="$(sed -n 's/^resultado=//p' "${sello}")"
    case "${resultado}" in
        publicado)      log_ok "Último informe publicado correctamente." ;;
        fuga-detectada) fallo "La redacción detectó una fuga y no se publicó informe (capítulo 17 § 9)." ;;
        *)              aviso "Resultado desconocido en el sello: '${resultado}'" ;;
    esac

    # Proyectos que no cumplen el anexo 96, según lo que dejó el conserje.
    local incumplen=0 informe
    for informe in "${dir_informes}"/*.auditoria; do
        [[ -f "${informe}" ]] || continue
        local proyecto
        proyecto="$(basename "${informe}" .auditoria)"

        # No poder leer el informe NO es incumplir. Sin esta distinción, un
        # problema de permisos se disfraza de proyecto defectuoso y se busca
        # el fallo donde no está.
        if [[ ! -r "${informe}" ]]; then
            fallo "No se puede leer el informe de '${proyecto}': permisos incorrectos."
            fallo "    sudo ./scripts/17_auditoria.sh   (corrige dueño y grupo)"
            incumplen=$(( incumplen + 1 ))
            continue
        fi

        if ! sed -n 's/^\[codigo de salida: \([0-9]*\)\]$/\1/p' "${informe}" | contiene -x 0; then
            fallo "El proyecto '${proyecto}' no cumple el anexo 96."
            fallo "    Detalle: ${informe}"
            incumplen=$(( incumplen + 1 ))
        fi
    done
    # 'if' y no 'condición && acción': una lista '&&' como última orden de una
    # función devuelve 1 cuando la condición es falsa, y con 'set -e' arriba
    # eso mata al llamante. Lo vigila verificar_repositorio.sh.
    if (( incumplen == 0 )); then
        log_ok "Ningún proyecto incumple el contrato de dockerización."
    fi
}

# ===========================================================================
#  PANTALLA EXTENDIDA (capítulo 18, opcional)
# ===========================================================================
verificar_pantalla() {
    log_paso "Pantalla extendida"

    # El capítulo 18 es opcional. Que no esté instalado no es un fallo.
    if [[ "${PANTALLA_HABILITADA:-no}" != "si" ]]; then
        log_sinca "PANTALLA_HABILITADA no es 'si': el capítulo 18 no está instalado."
        return
    fi

    local dir="/opt/nomad-pantalla/moonlight"
    local usuario="${PANTALLA_USUARIO:-pantalla}"

    # Los paquetes no piden privilegios: dpkg-query lo ve cualquiera.
    if command -v dpkg-query >/dev/null 2>&1; then
        local paquete faltan=()
        for paquete in "${PAQUETES_PANTALLA[@]}"; do
            if ! dpkg-query -W -f='${Status}' "${paquete}" 2>/dev/null | contiene "ok installed"; then
                faltan+=("${paquete}")
            fi
        done
        if (( ${#faltan[@]} == 0 )); then
            log_ok "Paquetes de la pantalla instalados."
        else
            fallo "Faltan paquetes: ${faltan[*]}. Ejecuta sudo ./scripts/18_pantalla.sh"
        fi
    else
        aviso "No puedo comprobar los paquetes sin dpkg-query."
    fi

    # Moonlight: ejecutable por SU usuario, que es quien lo lanza. Que lo pueda
    # ejecutar quien verifica no prueba nada: la extracción hereda modos 700. Si
    # sudo no puede actuar como él, es «no puedo mirar», no «está mal».
    if puede_sudo && sudo -n -u "${usuario}" true 2>/dev/null; then
        if sudo -n -u "${usuario}" test -x "${dir}/AppRun" 2>/dev/null; then
            log_ok "Moonlight instalado en ${dir}, ejecutable por ${usuario}."
        else
            fallo "${usuario} no puede ejecutar ${dir}/AppRun: sudo ./scripts/18_pantalla.sh"
        fi
    else
        aviso "No puedo comprobar sin sudo que ${usuario} ejecute ${dir}/AppRun."
    fi

    local version
    version="$(cat "${dir}/.version" 2>/dev/null || true)"
    if [[ -z "${MOONLIGHT_VERSION:-}" ]]; then
        fallo "MOONLIGHT_VERSION está vacía: no hay versión contra la que comparar."
    elif [[ "${version}" == "${MOONLIGHT_VERSION}" ]]; then
        log_ok "Moonlight ${version}, la versión fijada."
    else
        fallo "Moonlight instalado: '${version:-ninguna}'; fijado: '${MOONLIGHT_VERSION:-?}'. Ejecuta sudo ./scripts/18_pantalla.sh"
    fi

    # El usuario de la pantalla no debe poder administrar nada.
    if id -u "${usuario}" >/dev/null 2>&1; then
        local grupos grupo malo=0
        grupos="$(id -nG "${usuario}")"
        for grupo in sudo docker adm input; do
            if tr ' ' '\n' <<<"${grupos}" | contiene -x "${grupo}"; then
                fallo "El usuario '${usuario}' pertenece a '${grupo}': sudo gpasswd -d ${usuario} ${grupo}"
                malo=1
            fi
        done
        if (( malo == 0 )); then
            log_ok "${usuario} sin grupos sudo, docker, adm ni input."
        fi
    else
        fallo "No existe el usuario '${usuario}': sudo ./scripts/18_pantalla.sh"
    fi

    # Se lanza a demanda: habilitada al arranque no es lo diseñado.
    # La unidad no tiene [Install] a propósito: 'is-enabled' dice 'static' y
    # sale con 0, así que se compara el estado impreso, no el código de salida.
    # Una plantilla sin [Install] no se puede habilitar, pero una instancia sí
    # podría estarlo por un enlace hecho a mano: se mira cada una.
    local estado_unidad instancia
    for instancia in nomad-pantalla@fedora.service nomad-pantalla@windows.service; do
        estado_unidad="$(systemctl is-enabled "${instancia}" 2>/dev/null || true)"
        if [[ "${estado_unidad}" == "enabled" || "${estado_unidad}" == "enabled-runtime" ]]; then
            fallo "${instancia} está habilitado al arranque (${estado_unidad}); debe lanzarse a demanda: sudo systemctl disable ${instancia}"
        else
            log_ok "${instancia} no se habilita al arranque."
        fi
    done

    # Un gestor de pantalla competiría con 'cage' por la GPU.
    if systemctl cat display-manager.service >/dev/null 2>&1; then
        fallo "Hay un display-manager.service: competiría con 'cage' por la GPU."
    else
        log_ok "No hay gestor de pantalla."
    fi

    # El sudoers es 440 root: sin privilegios no se puede LEER, y eso es
    # "no puedo mirar", no "está mal".
    local regla_unica="${ADMIN_USUARIO} ALL=(root) NOPASSWD: /usr/bin/systemctl start nomad-pantalla@fedora.service, /usr/bin/systemctl stop nomad-pantalla@fedora.service, /usr/bin/systemctl start nomad-pantalla@windows.service, /usr/bin/systemctl stop nomad-pantalla@windows.service"
    if puede_sudo; then
        local contenido reglas
        if ! contenido="$(sudo -n cat /etc/sudoers.d/nomad-pantalla 2>/dev/null)" || [[ -z "${contenido}" ]]; then
            # Que 'cat' falle no prueba que el archivo falte: puede ser sudo.
            if sudo -n test ! -e /etc/sudoers.d/nomad-pantalla 2>/dev/null; then
                fallo "No existe /etc/sudoers.d/nomad-pantalla: sudo ./scripts/18_pantalla.sh"
            else
                aviso "No puedo leer /etc/sudoers.d/nomad-pantalla (existe, o sudo falló)."
            fi
        else
            # Todo lo que no sea comentario debe ser esa línea y nada más: una
            # regla de más también es un fallo, por eso no basta con buscarla.
            reglas="$(grep -vE '^[[:space:]]*(#|$)' <<<"${contenido}" || true)"
            if [[ "${reglas}" == "${regla_unica}" ]]; then
                log_ok "sudoers con las cuatro reglas exactas (start y stop de fedora y windows)."
            else
                fallo "/etc/sudoers.d/nomad-pantalla no contiene exactamente las reglas esperadas (start y stop de nomad-pantalla@fedora y @windows). Si es de la versión anterior: sudo ./scripts/18_pantalla.sh"
            fi
        fi
    else
        aviso "No puedo comprobar /etc/sudoers.d/nomad-pantalla sin sudo (es 440 root)."
    fi

    # vainfo necesita el nodo de render del usuario de la pantalla.
    if puede_sudo; then
        if sudo -n -u "${usuario}" vainfo 2>/dev/null | contiene "VAEntrypointVLD"; then
            log_ok "VA-API: decodificación por hardware disponible."
        else
            fallo "vainfo no muestra decodificación (VAEntrypointVLD) para ${usuario}."
        fi
    else
        aviso "No puedo comprobar VA-API sin sudo."
    fi
}

# ===========================================================================
#  EJECUCIÓN
# ===========================================================================
echo
log_paso "Verificación de ${SERVIDOR_HOSTNAME:-este servidor} — $(date '+%F %T')"

if (( RAPIDO == 1 )); then
    verificar_docker
    verificar_respaldos
    log_paso "Espacio en disco"
    df -h / /var /srv 2>/dev/null | sed 's/^/          /'
else
    case "${SECCION}" in
        todo)        verificar_sistema; verificar_seguridad; verificar_red
                     verificar_docker; verificar_publicacion; verificar_respaldos
                     verificar_auditoria; verificar_pantalla ;;
        sistema)     verificar_sistema ;;
        seguridad)   verificar_seguridad ;;
        red)         verificar_red ;;
        docker)      verificar_docker ;;
        publicacion) verificar_publicacion ;;
        respaldos)   verificar_respaldos ;;
        auditoria)   verificar_auditoria ;;
        pantalla)    verificar_pantalla ;;
        *) die "Sección desconocida: '${SECCION}'. Usa --help." ;;
    esac
fi

# ===========================================================================
#  VEREDICTO
# ===========================================================================
echo
if (( FALLOS == 0 && AVISOS == 0 )); then
    log_ok "Todas las comprobaciones han pasado."
    exit 0
elif (( FALLOS == 0 )); then
    log_ok "Sin fallos. Avisos que merecen un vistazo: ${AVISOS}"
    exit 0
else
    log_error "Comprobaciones fallidas: ${FALLOS}   ·   Avisos: ${AVISOS}"
    log_error "Consulta la sección 9 (errores frecuentes) del capítulo correspondiente."
    exit 1
fi
