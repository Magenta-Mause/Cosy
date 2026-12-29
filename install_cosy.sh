#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# COSY Installation Script
# ─────────────────────────────────────────────────────────────────────────────
# Usage:  ./install_cosy.sh <command> [OPTIONS]
#
# Commands:
#   docker                        Deploy using Docker Compose
#   kubernetes (k8s)              Deploy to a Kubernetes cluster
#
# Run './install_cosy.sh <command> --help' for command-specific options.
# ─────────────────────────────────────────────────────────────────────────────
# License & liability
# ─────────────────────────────────────────────────────────────────────────────
# COSY is free and open-source software licensed under the MIT License and is
# provided "AS IS", WITHOUT WARRANTY OF ANY KIND. By installing and running it
# you become the operator of your own instance and are solely responsible for
# its operation, security, data protection/privacy (e.g. GDPR) and legal
# compliance. The COSY authors and copyright holders accept no liability for
# how your instance is run or for any data processed by it.
# See the LICENSE file for the full terms.
# ─────────────────────────────────────────────────────────────────────────────

# ── Color & helpers ────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m' # No Color

info()    { echo -e "${BLUE}[INFO]${NC}  $*"; }
success() { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }
fatal()   { error "$*"; exit 1; }

# ── Constants ────────────────────────────────────────────────────────────────
# Image / config versions. Each is overridable via the environment (e.g.
# `BACKEND_TAG=sha-abc123 ./install_cosy.sh docker`) or the corresponding CLI
# flag (--backend-tag / --frontend-tag / --config-ref). CONFIG_FILES_URL_PREFIX
# is computed later, after all overrides are resolved.
: "${COSY_TAG:=v1.1.0}"
: "${FRONTEND_TAG:=sha-2659b07}"
: "${BACKEND_TAG:=sha-ecc4c14}"

K8S_NAMESPACE="cosy"
INFLUXDB_ORG="cosy-org"
INFLUXDB_BUCKET="cosy-bucket"
BACKEND_HEALTH_PATH="/api/actuator/health"

# ── Defaults ─────────────────────────────────────────────────────────────────
INSTALL_PATH_DEFAULT="/opt"
ADMIN_USERNAME_DEFAULT="admin"
PORT_DEFAULT="80"
DOMAIN_DEFAULT=$(cat /etc/hostname 2>/dev/null || echo "localhost")

# Initialized here; overridden during Docker pre-flight check
COMPOSE_CMD="docker compose"

# ── Parse CLI arguments ─────────────────────────────────────────────────────
usage() {
    echo -e "${BOLD}COSY Installer ${COSY_TAG}${NC}"
    echo ""
    echo "Usage: $0 <command> [OPTIONS]"
    echo ""
    echo "Commands:"
    echo "  docker                        Deploy using Docker Compose"
    echo "  kubernetes, k8s               Deploy to a Kubernetes cluster"
    echo ""
    echo "Run '$0 <command> --help' for command-specific options."
    echo ""
    echo "Options:"
    echo "  -h, --help                    Show this help message"
    exit 0
}

usage_docker() {
    echo -e "${BOLD}COSY Installer ${COSY_TAG} - Docker deployment${NC}"
    echo ""
    echo "Usage: $0 docker [OPTIONS]"
    echo ""
    echo "Options:"
    echo "  --path     /path/to/install   Base directory (cosy/ created inside)  (default: /opt)"
    echo "  --port     <port>             Port for the reverse proxy / CORS     (default: 80)"
    echo "  --tls                         Enable TLS/HTTPS via Let's Encrypt   (cannot combine with --port)"
    echo "  --tls-email <email>           Email for Let's Encrypt notifications (required with --tls)"
    echo "  --username <name>             Admin account username               (default: admin)"
    echo "  --domain   <domain>           Domain for CORS configuration        (default: ${DOMAIN_DEFAULT})"
    echo "  --footer-fullname <name>      Footer contact full name             (default: empty)"
    echo "  --footer-email    <email>     Footer contact email                 (default: empty)"
    echo "  --footer-phone    <phone>     Footer contact phone number          (default: empty)"
    echo "  --footer-street   <street>    Footer contact street address        (default: empty)"
    echo "  --footer-city     <city>      Footer contact city & zip code       (default: empty)"
    echo "  --backend-tag <tag>           Override the backend image tag       (default: ${BACKEND_TAG})"
    echo "  --frontend-tag <tag>          Override the frontend image tag      (default: ${FRONTEND_TAG})"
    echo "  --config-ref <git-ref>        Git ref for downloaded config files  (default: ${COSY_TAG})"
    echo "  --default                     Use defaults for all unset options (non-interactive)"
    echo "  -h, --help                    Show this help message"
    exit 0
}

usage_kubernetes() {
    echo -e "${BOLD}COSY Installer ${COSY_TAG} - Kubernetes deployment${NC}"
    echo ""
    echo "Usage: $0 kubernetes [OPTIONS]"
    echo ""
    echo "Options:"
    echo "  --tls                         Enable TLS/HTTPS via Let's Encrypt"
    echo "  --tls-email <email>           Email for Let's Encrypt notifications (required with --tls)"
    echo "  --username <name>             Admin account username               (default: admin)"
    echo "  --domain   <domain>           Domain for CORS / ingress host       (default: ${DOMAIN_DEFAULT})"
    echo "  --footer-fullname <name>      Footer contact full name             (default: empty)"
    echo "  --footer-email    <email>     Footer contact email                 (default: empty)"
    echo "  --footer-phone    <phone>     Footer contact phone number          (default: empty)"
    echo "  --footer-street   <street>    Footer contact street address        (default: empty)"
    echo "  --footer-city     <city>      Footer contact city & zip code       (default: empty)"
    echo "  --backend-tag <tag>           Override the backend image tag       (default: ${BACKEND_TAG})"
    echo "  --frontend-tag <tag>          Override the frontend image tag      (default: ${FRONTEND_TAG})"
    echo "  --config-ref <git-ref>        Git ref for downloaded manifests     (default: ${COSY_TAG})"
    echo "  --default                     Use defaults for all unset options (non-interactive)"
    echo "  -h, --help                    Show this help message"
    exit 0
}

validate_port() {
    local port="$1"
    if ! [[ "$port" =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
        fatal "Invalid port number: ${port}\n\n  Port must be a number between 1 and 65535."
    fi
}

# Escape a value so it can be safely used as the replacement in sed 's|...|...|'
# (handles the delimiter `|`, the escape `\`, and the backreference `&`).
sed_escape_replacement() {
    printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'
}

# ── Parse subcommand (optional – prompted interactively if omitted) ────────────
case "${1-}" in
    docker)
        DEPLOY_METHOD="docker"; shift ;;
    kubernetes|k8s)
        DEPLOY_METHOD="kubernetes"; shift ;;
    -h|--help)
        usage ;;
    "")
        ;; # no subcommand – deployment method will be prompted interactively
    -*)
        fatal "Please provide a subcommand before any flags.\nRun '$0 --help' for usage information." ;;
    *)
        fatal "Unknown command: $1\nRun '$0 --help' for usage information." ;;
esac

# ── Parse flags for the selected command ─────────────────────────────────────
while [[ $# -gt 0 ]]; do
    case "$1" in
        # ── Docker-only flags ────────────────────────────────────────────────
        --path)
            [[ "$DEPLOY_METHOD" != "docker" ]] && fatal "--path is only supported for the 'docker' command.\nRun '$0 ${DEPLOY_METHOD} --help' for usage information."
            INSTALL_PATH="$2"; shift 2 ;;
        --port)
            [[ "$DEPLOY_METHOD" != "docker" ]] && fatal "--port is only supported for the 'docker' command.\nRun '$0 ${DEPLOY_METHOD} --help' for usage information."
            PORT="$2"; PORT_EXPLICITLY_SET=true; shift 2 ;;
        # ── Shared flags ─────────────────────────────────────────────────────
        --tls)
            ENABLE_TLS=true; shift ;;
        --tls-email)
            TLS_EMAIL="$2"; shift 2 ;;
        --username)
            ADMIN_USERNAME="$2"; shift 2 ;;
        --domain)
            DOMAIN="$2"; shift 2 ;;
        --footer-fullname)
            FOOTER_FULL_NAME="$2"; shift 2 ;;
        --footer-email)
            FOOTER_EMAIL="$2"; shift 2 ;;
        --footer-phone)
            FOOTER_PHONE="$2"; shift 2 ;;
        --footer-street)
            FOOTER_STREET="$2"; shift 2 ;;
        --footer-city)
            FOOTER_CITY="$2"; shift 2 ;;
        # ── Version override flags (shared) ──────────────────────────────────
        --backend-tag)
            BACKEND_TAG="$2"; shift 2 ;;
        --frontend-tag)
            FRONTEND_TAG="$2"; shift 2 ;;
        --config-ref)
            CONFIG_REF="$2"; shift 2 ;;
        --default)
            USE_DEFAULTS=true; shift ;;
        -h|--help)
            [[ "$DEPLOY_METHOD" == "docker" ]] && usage_docker || usage_kubernetes ;;
        *)
            fatal "Unknown option: $1\nRun '$0 ${DEPLOY_METHOD} --help' for usage information." ;;
    esac
done

# ── Resolve config source ref & URL prefix (after all overrides applied) ─────
# The ref used to fetch config/manifest files defaults to COSY_TAG but can be
# pointed at any git ref via --config-ref (or the CONFIG_REF env var).
CONFIG_REF="${CONFIG_REF:-$COSY_TAG}"
CONFIG_FILES_URL_PREFIX="https://raw.githubusercontent.com/Magenta-Mause/Cosy/${CONFIG_REF}/"

# ── Validate mutually exclusive flags ───────────────────────────────────────
if [[ "${ENABLE_TLS-}" == "true" && "${PORT_EXPLICITLY_SET-}" == "true" ]]; then
    fatal "--tls and --port cannot be used together.\n\n  TLS mode uses standard ports 80 and 443.\n  Remove --port to use TLS, or remove --tls to use a custom port."
fi

echo "                                                                                        @@                                                                "
echo "                                                                                        @%@                                                               "
echo "                                                                                         @%@                                                               "
echo "                                                                                          @@         @   @                                                "
echo "                                                                                          @@  @@@@@@@*%%%%@                                                "
echo "                 ####                                                                   @*#%%%%%%%%%%@*%%@                                                "
echo "                  +=++*                                                                 @*%%%%%%#%%%%%%@                                                  "
echo "                  *==++*#                                                               %@*%%%@@@@@@@@@@%@                                                 "
echo "                    #=***#   *=-===========*            **---=====+**                 **---===============++  *-=+*              *-=*                     "
echo "                      # # *----===========+*         **---==========+++*           *----==================++  *-==+-            *-==*                     "
echo "             #+==###   *=--=====++++++++++++      *=---====+++++++--===++**       *--==++++++++++++++++++*++   +===*           +-==++                     "
echo "          *#==+###++*#*--==++*+                   +-===+**########%**--==++      *-==+*                        *--==*         *-==+*                      "
echo "              ##+++##*=-===+*                    *-===+*############%%-===+*    *--=+*                          *-==+*       *-=+* #+##                   "
echo "                  ****-===+*                    *--===+##############%*-===+*   *-==+*                           *-==+*    +--=++  #=#**+                 "
echo "                     *-===*                     *-===+*###############%--==+*   *--=+*                            *-==+*   +==+*   #=+#+#                 "
echo "                     *-==+*                     *-==+**********@##%*@#%*-==+*    *-=++*                            +-==+**-==+*     #==+#                 "
echo "                     *-==+*                     *-==+*@@@@@@@@@%##%@##%*-==+*    *-==++*                           --=======+*        #+                  "
echo "                     *-==+*                     *-==+*%%%%%%%%%%##%%##%*-==+*     *--=============+*****            *-=====+*                             "
echo "                     *-==+*                     *-==+*+++++++++@##@#@#%*-==+*       **----=============+*            *-====*                              "
echo "                     *-==+*                     *-==+*################%*-==+*           ***********=---=+*            *-===*                              "
echo "                     *-==+*                     *-==+*@@@@@@@@@%##%@##%*-==+*                        *-==+*           *-===*                              "
echo "                     *-==+*                     *-==++#@@@@@@@@%##%@##%--==+*                         *-==++           +===*                              "
echo "                     *-===*                     *-===+*###############%-===+*                         *-==++           +===*                              "
echo "                     *-===+*                    *--===+##############%*-===+*                         *-==++           +===*                              "
echo "                      +--==+*                    *=-==+*###########%%*-===+*    *++*                 *=-=+*+           +===*                              "
echo "                       *--==+++*                  *--==+++*####%%%*----==+*     *-=+++*            **--=++*            +===*                              "
echo "                        *--================*       *---================++*      *---===================++*             +===*                              "
echo "                          *----===========+*         **---==========+++*      ##   *----=============++*               +===*                              "
echo "                              ++++++++*****               +++++****        *==+*#       ++++++******                   *+***                              "
echo "                                                                          #=+#++*#                                                                        "
echo "                                                                          #+#++*#                                                                         "
echo "                                                                          #*###                                                                           "

# ── License & liability notice (informational, non-blocking) ─────────────────
echo ""
echo -e "${BOLD}${YELLOW}── License & liability ──────────────────────────────────────────────${NC}"
warn "COSY is free/open-source software, MIT-licensed and provided \"AS IS\","
warn "WITHOUT WARRANTY OF ANY KIND."
warn "By running it you become the operator of your own instance and are"
warn "solely responsible for its operation, security, data protection/privacy"
warn "(e.g. GDPR) and legal compliance — not the COSY authors."
info "Full terms: see the LICENSE file (https://github.com/Magenta-Mause/Cosy/blob/${COSY_TAG}/LICENSE)."
echo ""

# ── Interactive prompts (if running in a terminal) ───────────────────────────
if [[ -t 0 ]] && [[ "${USE_DEFAULTS-}" != "true" ]]; then
    echo -e "${BOLD}${CYAN}"
    echo "  ╔═══════════════════════════════════════╗"
    echo "  ║        COSY Installer ${COSY_TAG}          ║"
    echo "  ╚═══════════════════════════════════════╝"
    echo -e "${NC}"

    # ── Deployment method ───────────────────────────────────────────────────
    if [[ -z "${DEPLOY_METHOD-}" ]]; then
      echo -e "${BOLD}Select deployment method:${NC}"
      echo "  1) Docker  (default)"
      echo "  2) Kubernetes"
      echo ""
      read -rp "Enter choice [default: 1]: " method_choice
      case "${method_choice:-1}" in
        1) DEPLOY_METHOD="docker" ;;
        2) DEPLOY_METHOD="kubernetes" ;;
        *) fatal "Invalid choice '${method_choice}'. Please enter 1 or 2." ;;
      esac
      echo ""
    fi
    info "Deployment method: ${DEPLOY_METHOD}"
    echo ""

    # ── Installation path (Docker only) ──────────────────────────────────────
    if [[ "$DEPLOY_METHOD" == "docker" && -z "${INSTALL_PATH-}" ]]; then
      read -rp "Installation path [default: ${INSTALL_PATH_DEFAULT}]: " input_path
      INSTALL_PATH="${input_path:-$INSTALL_PATH_DEFAULT}"
    fi

    # ── Admin username ───────────────────────────────────────────────────────
    if [[ -z "${ADMIN_USERNAME-}" ]]; then
      read -rp "Admin username [default: ${ADMIN_USERNAME_DEFAULT}]: " input_user
      ADMIN_USERNAME="${input_user:-$ADMIN_USERNAME_DEFAULT}"
    fi

    # ── TLS ──────────────────────────────────────────────────────────────────
    if [[ -z "${ENABLE_TLS-}" ]]; then
      read -rp "Enable TLS/HTTPS via Let's Encrypt? [y/N]: " input_tls
      case "${input_tls}" in
        [yY]|[yY][eE][sS]) ENABLE_TLS=true ;;
        *) ENABLE_TLS=false ;;
      esac
      if [[ "$ENABLE_TLS" == "true" && ( "${PORT_EXPLICITLY_SET-}" == "true" || ( -n "${PORT-}" && "$PORT" != "$PORT_DEFAULT" ) ) ]]; then
        fatal "TLS and a custom port cannot be used together.\n  TLS requires standard ports 80 and 443."
      fi
    fi

    # ── TLS email (for Let's Encrypt) ────────────────────────────────────────
    if [[ "${ENABLE_TLS-}" == "true" && -z "${TLS_EMAIL-}" ]]; then
      read -rp "Email for Let's Encrypt notifications: " input_tls_email
      [[ -z "$input_tls_email" ]] && fatal "An email address is required for Let's Encrypt certificate provisioning."
      TLS_EMAIL="$input_tls_email"
    fi

    # ── Port (Docker only, skipped when TLS is enabled) ──────────────────────
    if [[ "$DEPLOY_METHOD" == "docker" && "${ENABLE_TLS-}" != "true" && -z "${PORT-}" ]]; then
      read -rp "Port [default: ${PORT_DEFAULT}]: " input_port
      PORT="${input_port:-$PORT_DEFAULT}"
      validate_port "$PORT"
    fi

    # ── Domain ───────────────────────────────────────────────────────────────
    if [[ -z "${DOMAIN-}" ]]; then
      read -rp "Domain [default: ${DOMAIN_DEFAULT}]: " input_domain
      DOMAIN="${input_domain:-$DOMAIN_DEFAULT}"
    fi

    # ── Footer fields ────────────────────────────────────────────────────────
    if [[ -z "${FOOTER_FULL_NAME-}" ]]; then
      read -rp "Footer full name [default: empty]: " input_footer_fullname
      FOOTER_FULL_NAME="${input_footer_fullname:-}"
    fi

    if [[ -z "${FOOTER_EMAIL-}" ]]; then
      read -rp "Footer email [default: empty]: " input_footer_email
      FOOTER_EMAIL="${input_footer_email:-}"
    fi

    if [[ -z "${FOOTER_PHONE-}" ]]; then
      read -rp "Footer phone [default: empty]: " input_footer_phone
      FOOTER_PHONE="${input_footer_phone:-}"
    fi

    if [[ -z "${FOOTER_STREET-}" ]]; then
      read -rp "Footer street [default: empty]: " input_footer_street
      FOOTER_STREET="${input_footer_street:-}"
    fi

    if [[ -z "${FOOTER_CITY-}" ]]; then
      read -rp "Footer city & zip code [default: empty]: " input_footer_city
      FOOTER_CITY="${input_footer_city:-}"
    fi
fi

# ── Validate TLS email is set when TLS is enabled ────────────────────────────
if [[ "${ENABLE_TLS-}" == "true" && -z "${TLS_EMAIL-}" ]]; then
    fatal "TLS mode requires an email for Let's Encrypt notifications.\n  Pass it with: --tls-email <email>"
fi

# ── Apply defaults ───────────────────────────────────────────────────────────
DEPLOY_METHOD="${DEPLOY_METHOD:-docker}"
ENABLE_TLS="${ENABLE_TLS:-false}"
PORT="${PORT:-$PORT_DEFAULT}"
ADMIN_USERNAME="${ADMIN_USERNAME:-$ADMIN_USERNAME_DEFAULT}"
DOMAIN="${DOMAIN:-$DOMAIN_DEFAULT}"
FOOTER_FULL_NAME="${FOOTER_FULL_NAME:-}"
FOOTER_EMAIL="${FOOTER_EMAIL:-}"
FOOTER_PHONE="${FOOTER_PHONE:-}"
FOOTER_STREET="${FOOTER_STREET:-}"
FOOTER_CITY="${FOOTER_CITY:-}"

# Validate port (only for Docker)
[[ "$DEPLOY_METHOD" == "docker" ]] && validate_port "$PORT"

# Build CORS origin and access URL
if [[ "$ENABLE_TLS" == "true" ]]; then
    COSY_CORS_ORIGIN="https://${DOMAIN},http://${DOMAIN}"
    ACCESS_URL="https://${DOMAIN}"
elif [[ "$PORT" == "80" ]]; then
    COSY_CORS_ORIGIN="http://${DOMAIN},https://${DOMAIN}"
    ACCESS_URL="http://${DOMAIN}"
else
    COSY_CORS_ORIGIN="http://${DOMAIN}:${PORT},http://${DOMAIN},https://${DOMAIN}:${PORT},https://${DOMAIN}"
    ACCESS_URL="http://${DOMAIN}:${PORT}"
fi

# ─────────────────────────────────────────────────────────────────────────────
#  Shared helpers
# ─────────────────────────────────────────────────────────────────────────────
K8S_TEMP_DIR=""
setup_k8s_temp_dir() {
    K8S_TEMP_DIR=$(mktemp -d) || fatal "Could not create temporary directory for K8s manifests"
    trap "rm -rf '$K8S_TEMP_DIR' 2>/dev/null; exit" EXIT
    info "K8s manifests will be downloaded to: ${K8S_TEMP_DIR}"
}

generate_password() {
  local pw
  pw=$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 30) || true
  printf '%s' "$pw"
}

generate_jwt_secret() {
    if command -v openssl &>/dev/null; then
        openssl rand -base64 32
    elif command -v base64 &>/dev/null; then
        head -c 32 /dev/urandom | base64
    else
        fatal "Cannot generate JWT secret.\n\n  Install one of: openssl or coreutils (base64)."
    fi
}

generate_htpasswd() {
    local user="$1" pass="$2"
    if command -v htpasswd &>/dev/null; then
        htpasswd -nb "$user" "$pass" 2>/dev/null
    elif command -v openssl &>/dev/null; then
        local hash
        hash=$(openssl passwd -apr1 "$pass")
        echo "${user}:${hash}"
    else
        fatal "Cannot generate htpasswd.\n\n  Install one of: apache2-utils (htpasswd) or openssl."
    fi
}

# ─────────────────────────────────────────────────────────────────────────────
#  Generate credentials (shared by all deployment methods)
# ─────────────────────────────────────────────────────────────────────────────
POSTGRES_USER="cosy"
POSTGRES_PASSWORD="$(generate_password)"
LOKI_USER="loki-user"
LOKI_PASSWORD="$(generate_password)"
ADMIN_PASSWORD="$(generate_password)"
COSY_INFLUXDB_USERNAME="cosy"
COSY_INFLUXDB_PASSWORD="$(generate_password)"
COSY_INFLUXDB_ADMIN_TOKEN="$(generate_password)"
COSY_JWT_SECRET_KEY="$(generate_jwt_secret)"

# ─────────────────────────────────────────────────────────────────────────────
#  Normalize installation path (called during deployment)
# ─────────────────────────────────────────────────────────────────────────────
normalize_install_path() {
    INSTALL_PATH="${INSTALL_PATH:-$INSTALL_PATH_DEFAULT}"
    if [[ "${INSTALL_PATH}" = ~* ]]; then
        INSTALL_PATH="${INSTALL_PATH/#\~/$HOME}"
    elif [[ "$INSTALL_PATH" != /* ]]; then
        INSTALL_PATH="$PWD/$INSTALL_PATH"
    fi
    INSTALL_PATH="${INSTALL_PATH%/}"
    INSTALL_PATH="${INSTALL_PATH}/cosy"
}

setup_installation_directory() {
    info "Creating installation directory: ${INSTALL_PATH}"
    if ! mkdir -p "$INSTALL_PATH" 2>/dev/null; then
        fatal "Could not create directory '${INSTALL_PATH}'.\n\n  Make sure you have write permissions, or choose a different path:\n    $0 --path /some/other/path"
    fi
    success "Installation directory ready."
}


# ═══════════════════════════════════════════════════════════════════════════════
# ██████╗  ██████╗  ██████╗██╗  ██╗███████╗██████╗
# ██╔══██╗██╔═══██╗██╔════╝██║ ██╔╝██╔════╝██╔══██╗
# ██║  ██║██║   ██║██║     █████╔╝ █████╗  ██████╔╝
# ██║  ██║██║   ██║██║     ██╔═██╗ ██╔══╝  ██╔══██╗
# ██████╔╝╚██████╔╝╚██████╗██║  ██╗███████╗██║  ██║
# ╚═════╝  ╚═════╝  ╚═════╝╚═╝  ╚═╝╚══════╝╚═╝  ╚═╝
# ═══════════════════════════════════════════════════════════════════════════════

# ── Docker: Pre-flight checks ───────────────────────────────────────────────
check_docker_prerequisites() {
    if ! command -v docker &>/dev/null; then
        fatal "Docker is not installed or not in PATH.\n\n  To install Docker, follow the official guide:\n    https://docs.docker.com/engine/install/\n\n  After installation, make sure your user is in the 'docker' group:\n    sudo usermod -aG docker \$USER\n  Then log out and log back in."
    fi
    success "Docker found: $(docker --version)"

    if ! docker info &>/dev/null; then
        fatal "Docker daemon is not running.\n\n  Try starting it with:\n    sudo systemctl start docker\n\n  If the issue persists, check:\n    sudo systemctl status docker"
    fi
    success "Docker daemon is running."

    if docker compose version &>/dev/null; then
        COMPOSE_CMD="docker compose"
        success "Docker Compose (plugin) found: $(docker compose version --short 2>/dev/null || echo 'available')"
    elif command -v docker-compose &>/dev/null; then
        COMPOSE_CMD="docker-compose"
        success "Docker Compose (standalone) found: $(docker-compose --version)"
    else
        fatal "Docker Compose is not installed.\n\n  Make sure either the \`docker compose\` or \`docker-compose\` command is available."
    fi

    local port_check_cmd
    if command -v ss &>/dev/null; then
        port_check_cmd="ss -tlnp"
    elif command -v netstat &>/dev/null; then
        port_check_cmd="netstat -tlnp"
    else
        fatal "Neither 'ss' nor 'netstat' is installed, but one is required to check port availability.\n  Install iproute2 (provides 'ss') or net-tools (provides 'netstat')."
    fi

    if [[ "$ENABLE_TLS" == "true" ]]; then
        for check_port in 80 443; do
            if $port_check_cmd 2>/dev/null | grep -q ":${check_port} "; then
                fatal "Port ${check_port} is already in use.\n\n  TLS mode requires both ports 80 and 443 to be available."
            fi
            success "Port ${check_port} is available."
        done
    else
        if $port_check_cmd 2>/dev/null | grep -q ":${PORT} "; then
            fatal "Port ${PORT} is already in use.\n\n  Either stop the service using that port or choose a different port:\n    $0 --port <port>"
        fi
        success "Port ${PORT} is available."
    fi
}

# ── Docker: Write htpasswd file ─────────────────────────────────────────────
write_docker_htpasswd() {
    local htpasswd_dir="${INSTALL_PATH}/config"
    local htpasswd_path="${htpasswd_dir}/htpasswd"
    mkdir -p "$htpasswd_dir"

    local htpasswd_line
    htpasswd_line=$(generate_htpasswd "$LOKI_USER" "$LOKI_PASSWORD")
    echo "$htpasswd_line" > "$htpasswd_path"
    chmod 644 "$htpasswd_path"
    success "htpasswd created at ${htpasswd_path}."
}

# ── Docker: Download configuration files ────────────────────────────────────
download_docker_configs() {
    info "Downloading configuration files..."
    local config_dir="${INSTALL_PATH}/config"
    mkdir -p "$config_dir"

    local -a files=("loki-config.yaml" "loki-nginx.conf" "docker-compose.yml")

    if [[ "$ENABLE_TLS" == "true" ]]; then
        files+=("Caddyfile")
    else
        files+=("nginx.conf")
    fi

    for f in "${files[@]}"; do
        curl -fL -o "${config_dir}/${f}" "${CONFIG_FILES_URL_PREFIX}/config/docker/${f}" 2>/dev/null \
            || fatal "Failed to download ${f} from ${CONFIG_FILES_URL_PREFIX}/config/docker/${f}\n\n  Check your internet connection and try again."
        success "${f} downloaded."
    done

    if [[ "$ENABLE_TLS" == "true" ]]; then
        local domain_esc tls_email_esc
        domain_esc=$(sed_escape_replacement "$DOMAIN")
        tls_email_esc=$(sed_escape_replacement "$TLS_EMAIL")
        sed -i "s|DOMAIN_PLACEHOLDER|${domain_esc}|g" "${config_dir}/Caddyfile"
        sed -i "s|EMAIL_PLACEHOLDER|${tls_email_esc}|g" "${config_dir}/Caddyfile"
        success "Caddyfile configured."
    fi

    success "All configuration files downloaded."
}

# ── Docker: Write .env file for docker-compose ──────────────────────────────
write_docker_env_file() {
    info "Creating .env file for docker-compose..."
    local env_file="${INSTALL_PATH}/config/.env"

    local host_uid docker_gid volume_dir compose_profile custom_metrics_base_url
    host_uid=$(id -u)
    docker_gid=$(getent group docker | cut -d: -f3)
    volume_dir="${INSTALL_PATH}/volumes"
    if [[ "$ENABLE_TLS" == "true" ]]; then
        compose_profile="tls"
        custom_metrics_base_url="https://${DOMAIN}"
    else
        compose_profile="no-tls"
        custom_metrics_base_url="http://host.docker.internal:${PORT}"
    fi

    cat > "$env_file" <<EOF
# COSY Installer ${COSY_TAG}
# Generated on $(date -u +"%Y-%m-%dT%H:%M:%SZ")

# Deployment configuration
COSY_TAG=${COSY_TAG}
HOST_UID=${host_uid}
DOCKER_GID=${docker_gid}
COMPOSE_PROFILES=${compose_profile}

# Image tags
BACKEND_IMAGE_TAG=${BACKEND_TAG}
FRONTEND_IMAGE_TAG=${FRONTEND_TAG}

# COSY configuration
ADMIN_USERNAME=${ADMIN_USERNAME}
ADMIN_PASSWORD=${ADMIN_PASSWORD}
PORT=${PORT}
DOMAIN=${DOMAIN}
COSY_CORS_ALLOWED_ORIGINS=${COSY_CORS_ORIGIN}
COSY_SECURITY_COOKIE_SECURE=${ENABLE_TLS}
COSY_CUSTOM_METRICS_BASE_URL=${custom_metrics_base_url}
VOLUME_DIRECTORY=${volume_dir}

# PostgreSQL credentials
POSTGRES_USER=${POSTGRES_USER}
POSTGRES_PASSWORD=${POSTGRES_PASSWORD}

# Loki credentials
LOKI_USER=${LOKI_USER}
LOKI_PASSWORD=${LOKI_PASSWORD}

# InfluxDB credentials
COSY_INFLUXDB_USERNAME=${COSY_INFLUXDB_USERNAME}
COSY_INFLUXDB_PASSWORD=${COSY_INFLUXDB_PASSWORD}
COSY_INFLUXDB_ADMIN_TOKEN=${COSY_INFLUXDB_ADMIN_TOKEN}
COSY_INFLUXDB_ORG=${INFLUXDB_ORG}
COSY_INFLUXDB_BUCKET=${INFLUXDB_BUCKET}

# JWT secret
COSY_JWT_SECRET_KEY=${COSY_JWT_SECRET_KEY}

# Footer configuration
FOOTER_FULL_NAME=${FOOTER_FULL_NAME}
FOOTER_EMAIL=${FOOTER_EMAIL}
FOOTER_PHONE=${FOOTER_PHONE}
FOOTER_STREET=${FOOTER_STREET}
FOOTER_CITY=${FOOTER_CITY}
EOF

    chmod 600 "$env_file"
    success ".env file created at ${env_file}"
}

# ── Docker: Write credentials.txt ───────────────────────────────────────────
# Persist the admin login (and access URL) so the operator can retrieve it
# after the one-time summary scrolls away. Mirrors the .env file's 600 perms.
write_docker_credentials_file() {
    info "Saving credentials file..."
    local creds_file="${INSTALL_PATH}/credentials.txt"

    cat > "$creds_file" <<EOF
# COSY Installer ${COSY_TAG}
# Generated on $(date -u +"%Y-%m-%dT%H:%M:%SZ")
#
# Keep this file safe - it contains the COSY admin login.

Username:   ${ADMIN_USERNAME}
Password:   ${ADMIN_PASSWORD}
Access URL: ${ACCESS_URL}
EOF

    chmod 600 "$creds_file"
    success "Credentials saved at ${creds_file}"
}

# ── Docker: Start services ──────────────────────────────────────────────────
start_docker_services() {
    info "Starting COSY services..."
    echo ""
    cd "$INSTALL_PATH"

    local log_dir="${INSTALL_PATH}/logs"
    mkdir -p "$log_dir"
    local log_path="${log_dir}/compose-up.log"
    local env_file="${INSTALL_PATH}/config/.env"

    info "Starting containers with ${COMPOSE_CMD} (output shown below)"
    if ! $COMPOSE_CMD -f "${INSTALL_PATH}/config/docker-compose.yml" --env-file "$env_file" up -d 2>&1 | tee "$log_path"; then
        echo ""
        fatal "Failed to start COSY services.\n\n  Log saved to: ${log_path}\n\n  Troubleshooting steps:\n    1. Check the logs:  cd ${INSTALL_PATH}/config && ${COMPOSE_CMD} logs\n    2. Ensure Docker has enough resources (RAM, disk space)\n    3. Verify your internet connection"
    fi
}

# ── Docker: Wait for health ─────────────────────────────────────────────────
wait_for_docker_health() {
    info "Waiting for services to become ready..."
    local max_retries=60 interval=3 retries=0

    # When TLS is enabled, probe the HTTPS endpoint directly using the
    # configured domain name so Caddy can route via SNI/host matching. Use
    # real DNS resolution so a misconfigured domain surfaces here rather
    # than being masked. Keep -k to tolerate not-yet-trusted certs during
    # provisioning.
    local health_url fallback_url
    local -a curl_opts
    if [[ "$ENABLE_TLS" == "true" ]]; then
        health_url="https://${DOMAIN}${BACKEND_HEALTH_PATH}"
        fallback_url="https://${DOMAIN}"
        curl_opts=(-sfk)
    else
        health_url="http://127.0.0.1:${PORT}${BACKEND_HEALTH_PATH}"
        fallback_url="http://127.0.0.1:${PORT}"
        curl_opts=(-sf)
    fi

    while [[ $retries -lt $max_retries ]]; do
        if curl "${curl_opts[@]}" "$health_url" &>/dev/null || \
           curl "${curl_opts[@]}" "$fallback_url" &>/dev/null; then
            break
        fi
        retries=$((retries + 1))
        if [[ $((retries % 10)) -eq 0 ]]; then
            info "Still waiting... (${retries}/${max_retries})"
        fi
        sleep "$interval"
    done

    if [[ $retries -ge $max_retries ]]; then
        fatal "Services did not become ready within $((max_retries * interval)) seconds."
    fi
}

# ── Docker: Install systemd service ─────────────────────────────────────────
install_systemd_service() {
    if ! command -v systemctl &>/dev/null; then
        warn "systemd is not available on this system. Skipping autostart setup."
        warn "You will need to start COSY manually after each reboot."
        return 0
    fi

    info "Installing systemd service for COSY autostart..."

    local service_file="/etc/systemd/system/cosy.service"
    local compose_file="${INSTALL_PATH}/config/docker-compose.yml"
    local env_file="${INSTALL_PATH}/config/.env"

    # Resolve the full binary path(s) for the ExecStart / ExecStop commands
    local exec_start exec_stop
    if [[ "$COMPOSE_CMD" == "docker compose" ]]; then
        local docker_bin
        docker_bin=$(command -v docker)
        exec_start="${docker_bin} compose -f ${compose_file} --env-file ${env_file} up -d"
        exec_stop="${docker_bin} compose -f ${compose_file} --env-file ${env_file} down"
    else
        local compose_bin
        compose_bin=$(command -v docker-compose)
        exec_start="${compose_bin} -f ${compose_file} --env-file ${env_file} up -d"
        exec_stop="${compose_bin} -f ${compose_file} --env-file ${env_file} down"
    fi

    cat > "$service_file" <<EOF
[Unit]
Description=COSY Application (Docker Compose)
Documentation=https://github.com/Magenta-Mause/Cosy
Requires=docker.service
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=${INSTALL_PATH}/config
ExecStart=${exec_start}
ExecStop=${exec_stop}
TimeoutStartSec=300

[Install]
WantedBy=multi-user.target
EOF

    chmod 644 "$service_file"
    systemctl daemon-reload
    systemctl enable cosy.service
    success "systemd service installed and enabled at ${service_file}"
    success "COSY will start automatically on the next server boot."
}

# ── Docker: Main deployment function ────────────────────────────────────────
deploy_docker() {
    normalize_install_path
    setup_installation_directory
    check_docker_prerequisites
    write_docker_htpasswd
    download_docker_configs

    mkdir -p "${INSTALL_PATH}/volumes"
    success "Volume directory created."

    write_docker_env_file
    write_docker_credentials_file
    start_docker_services
    wait_for_docker_health
    install_systemd_service
}


# ═══════════════════════════════════════════════════════════════════════════════
# ██╗  ██╗ █████╗ ███████╗
# ██║ ██╔╝██╔══██╗██╔════╝
# █████╔╝ ╚█████╔╝███████╗
# ██╔═██╗ ██╔══██╗╚════██║
# ██║  ██╗╚█████╔╝███████║
# ╚═╝  ╚═╝ ╚════╝ ╚══════╝
# ═══════════════════════════════════════════════════════════════════════════════

# ── K8s: Download manifests ────────────────────────────────────────────────
download_k8s_manifests() {
    info "Downloading K8s manifests..."

    local -A manifest_files=(
        [postgres]="pvc.yaml service.yaml statefulset.yaml"
        [loki]="configmap.yaml pvc.yaml deployment.yaml service.yaml"
        [loki-nginx]="configmap.yaml deployment.yaml service.yaml"
        [influxdb]="pvc-data.yaml pvc-config.yaml deployment.yaml service.yaml"
        [backend]="deployment.yaml service.yaml"
        [frontend]="deployment.yaml service.yaml"
        [ingress]="frontend.yaml backend.yaml"
    )

    for subdir in "${!manifest_files[@]}"; do
        mkdir -p "${K8S_TEMP_DIR}/${subdir}"
        for file in ${manifest_files[$subdir]}; do
            curl -fL -o "${K8S_TEMP_DIR}/${subdir}/${file}" "${CONFIG_FILES_URL_PREFIX}/config/k8s/${subdir}/${file}" 2>/dev/null \
                || fatal "Failed to download ${subdir}/${file}\n\n  Check your internet connection and try again."
            success "  ${subdir}/${file} downloaded."
        done
    done

    if [[ "$ENABLE_TLS" == "true" ]]; then
        mkdir -p "${K8S_TEMP_DIR}/cert-manager"
        curl -fL -o "${K8S_TEMP_DIR}/cert-manager/cluster-issuer.yaml" "${CONFIG_FILES_URL_PREFIX}/config/k8s/cert-manager/cluster-issuer.yaml" 2>/dev/null \
            || fatal "Failed to download cert-manager/cluster-issuer.yaml\n\n  Check your internet connection and try again."
        success "  cert-manager/cluster-issuer.yaml downloaded."
    fi

    success "All K8s manifests downloaded."
}

# ── K8s: Pre-flight checks ──────────────────────────────────────────────────
check_k8s_prerequisites() {
    if ! command -v kubectl &>/dev/null; then
        fatal "kubectl is not installed or not in PATH.\n\n  To install kubectl, follow the official guide:\n    https://kubernetes.io/docs/tasks/tools/"
    fi
    success "kubectl found: $(kubectl version --client 2>/dev/null | head -1)"

    # If running under sudo, try to reuse the original user's kubeconfig
    if [[ -n "${SUDO_USER-}" && -z "${KUBECONFIG-}" ]]; then
      original_home=$(getent passwd "$SUDO_USER" | cut -d: -f6 || true)
      if [[ -n "$original_home" && -f "$original_home/.kube/config" ]]; then
        export KUBECONFIG="$original_home/.kube/config"
        info "Using KUBECONFIG from ${original_home}/.kube/config (SUDO_USER=${SUDO_USER})"
      fi
    fi

    if ! kubectl get nodes &>/dev/null; then
      fatal "Cannot connect to a Kubernetes cluster.\n\n  Make sure your kubeconfig is set up correctly:\n    kubectl cluster-info"
    fi
    success "Kubernetes cluster is reachable."

    # ── cert-manager check (TLS only) ──────────────────────────────────────
    if [[ "$ENABLE_TLS" == "true" ]]; then
        if kubectl get crd certificates.cert-manager.io &>/dev/null; then
            success "cert-manager is installed."
        else
            warn "cert-manager is not installed in this cluster."
            warn "cert-manager is required for automatic TLS certificate provisioning."
            echo ""
            if [[ -t 0 && "${USE_DEFAULTS-}" != "true" ]]; then
                read -rp "Install cert-manager now? [Y/n]: " install_cm
                case "${install_cm}" in
                    [nN]|[nN][oO])
                        fatal "Cannot enable TLS without cert-manager.\n  Install it manually: https://cert-manager.io/docs/installation/" ;;
                esac
            fi

            local cert_manager_version="v1.17.1"
            info "Installing cert-manager ${cert_manager_version}..."
            kubectl apply -f "https://github.com/cert-manager/cert-manager/releases/download/${cert_manager_version}/cert-manager.yaml"
            info "Waiting for cert-manager to be ready..."
            kubectl wait --for=condition=Available deployment/cert-manager -n cert-manager --timeout=120s
            kubectl wait --for=condition=Available deployment/cert-manager-webhook -n cert-manager --timeout=120s
            kubectl wait --for=condition=Available deployment/cert-manager-cainjector -n cert-manager --timeout=120s
            success "cert-manager installed successfully."
        fi
    fi
}

# ── K8s: Create namespace ───────────────────────────────────────────────────
create_k8s_namespace() {
    info "Creating namespace '${K8S_NAMESPACE}'..."
    kubectl create namespace "$K8S_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -
    success "Namespace '${K8S_NAMESPACE}' ready."
}

# ── K8s: Create secrets ─────────────────────────────────────────────────────
create_k8s_secrets() {
    info "Creating Kubernetes secrets in namespace '${K8S_NAMESPACE}'..."

    # PostgreSQL credentials
    kubectl create secret generic cosy-postgresql-credentials \
        --namespace="$K8S_NAMESPACE" \
        --from-literal=postgresql-username="$POSTGRES_USER" \
        --from-literal=postgresql-password="$POSTGRES_PASSWORD" \
        --dry-run=client -o yaml | kubectl apply -f -
    success "Secret 'cosy-postgresql-credentials' created."

    # Loki credentials (used by the backend to authenticate with the loki nginx proxy)
    kubectl create secret generic cosy-loki-credentials \
        --namespace="$K8S_NAMESPACE" \
        --from-literal=user="$LOKI_USER" \
        --from-literal=password="$LOKI_PASSWORD" \
        --dry-run=client -o yaml | kubectl apply -f -
    success "Secret 'cosy-loki-credentials' created."

    # Loki htpasswd (mounted as a file by the nginx auth proxy)
    local htpasswd_line
    htpasswd_line=$(generate_htpasswd "$LOKI_USER" "$LOKI_PASSWORD")
    kubectl create secret generic loki-htpasswd \
        --namespace="$K8S_NAMESPACE" \
        --from-literal=htpasswd="$htpasswd_line" \
        --dry-run=client -o yaml | kubectl apply -f -
    success "Secret 'loki-htpasswd' created."

    # InfluxDB secrets
    kubectl create secret generic cosy-influxdb-secrets \
        --namespace="$K8S_NAMESPACE" \
        --from-literal=DOCKER_INFLUXDB_INIT_PASSWORD="$COSY_INFLUXDB_PASSWORD" \
        --from-literal=DOCKER_INFLUXDB_INIT_ADMIN_TOKEN="$COSY_INFLUXDB_ADMIN_TOKEN" \
        --dry-run=client -o yaml | kubectl apply -f -
    success "Secret 'cosy-influxdb-secrets' created."

    # Application secrets (admin credentials)
    kubectl create secret generic cosy-app-secrets \
        --namespace="$K8S_NAMESPACE" \
        --from-literal=admin-username="$ADMIN_USERNAME" \
        --from-literal=admin-password="$ADMIN_PASSWORD" \
        --from-literal=jwt-secret-key="$COSY_JWT_SECRET_KEY" \
        --dry-run=client -o yaml | kubectl apply -f -
    success "Secret 'cosy-app-secrets' created."

    # Installation metadata (installed COSY version)
    kubectl create secret generic cosy-install-metadata \
        --namespace="$K8S_NAMESPACE" \
        --from-literal=cosy-tag="$COSY_TAG" \
        --dry-run=client -o yaml | kubectl apply -f -
    success "Secret 'cosy-install-metadata' created."
}

# ── K8s: PostgreSQL (StatefulSet + Service + PVC) ────────────────────────────
apply_k8s_postgres() {
    info "Deploying PostgreSQL..."
    kubectl apply -n "$K8S_NAMESPACE" -f "${K8S_TEMP_DIR}/postgres/"
    info "PostgreSQL deployed."
}

# ── K8s: Loki (Deployment + Service + PVC + ConfigMap) ───────────────────────
apply_k8s_loki() {
    info "Deploying Loki..."
    kubectl apply -n "$K8S_NAMESPACE" -f "${K8S_TEMP_DIR}/loki/"
    info "Loki deployed."
}

# ── K8s: Loki nginx auth proxy (Deployment + Service + ConfigMap) ────────────
apply_k8s_loki_nginx_proxy() {
    info "Deploying Loki nginx auth proxy..."
    kubectl apply -n "$K8S_NAMESPACE" -f "${K8S_TEMP_DIR}/loki-nginx/"
    info "Loki nginx auth proxy deployed."
}

# ── K8s: InfluxDB (Deployment + Service + PVCs) ─────────────────────────────
apply_k8s_influxdb() {
    info "Deploying InfluxDB..."
    local manifest_dir="${K8S_TEMP_DIR}/influxdb"
    # Replace placeholders with actual values in all files
    find "$manifest_dir" -name "*.yaml" -type f -exec sed -i "s/INFLUXDB_BUCKET_PLACEHOLDER/${INFLUXDB_BUCKET}/g" {} \;
    find "$manifest_dir" -name "*.yaml" -type f -exec sed -i "s/INFLUXDB_ORG_PLACEHOLDER/${INFLUXDB_ORG}/g" {} \;
    find "$manifest_dir" -name "*.yaml" -type f -exec sed -i "s/COSY_INFLUXDB_USERNAME_PLACEHOLDER/${COSY_INFLUXDB_USERNAME}/g" {} \;
    kubectl apply -n "$K8S_NAMESPACE" -f "$manifest_dir/"
    info "InfluxDB deployed."
}

# ── K8s: Backend (Deployment + Service) ──────────────────────────────────────
apply_k8s_backend() {
    info "Deploying backend..."
    local manifest_dir="${K8S_TEMP_DIR}/backend"
    # Replace placeholders with actual values in all files
    find "$manifest_dir" -name "*.yaml" -type f -exec sed -i "s|BACKEND_TAG_PLACEHOLDER|${BACKEND_TAG}|g" {} \;
    find "$manifest_dir" -name "*.yaml" -type f -exec sed -i "s|INFLUXDB_ORG_PLACEHOLDER|${INFLUXDB_ORG}|g" {} \;
    find "$manifest_dir" -name "*.yaml" -type f -exec sed -i "s|INFLUXDB_BUCKET_PLACEHOLDER|${INFLUXDB_BUCKET}|g" {} \;
    find "$manifest_dir" -name "*.yaml" -type f -exec sed -i "s|COSY_CORS_ORIGIN_PLACEHOLDER|${COSY_CORS_ORIGIN}|g" {} \;
    find "$manifest_dir" -name "*.yaml" -type f -exec sed -i "s|COOKIE_SECURE_PLACEHOLDER|${ENABLE_TLS}|g" {} \;
    find "$manifest_dir" -name "*.yaml" -type f -exec sed -i "s|FOOTER_FULL_NAME_PLACEHOLDER|${FOOTER_FULL_NAME}|g" {} \;
    find "$manifest_dir" -name "*.yaml" -type f -exec sed -i "s|FOOTER_EMAIL_PLACEHOLDER|${FOOTER_EMAIL}|g" {} \;
    find "$manifest_dir" -name "*.yaml" -type f -exec sed -i "s|FOOTER_PHONE_PLACEHOLDER|${FOOTER_PHONE}|g" {} \;
    find "$manifest_dir" -name "*.yaml" -type f -exec sed -i "s|FOOTER_STREET_PLACEHOLDER|${FOOTER_STREET}|g" {} \;
    find "$manifest_dir" -name "*.yaml" -type f -exec sed -i "s|FOOTER_CITY_PLACEHOLDER|${FOOTER_CITY}|g" {} \;
    kubectl apply -n "$K8S_NAMESPACE" -f "$manifest_dir/"
    info "Backend deployed."
}

# ── K8s: Frontend (Deployment + Service) ─────────────────────────────────────
apply_k8s_frontend() {
    info "Deploying frontend..."
    local manifest_dir="${K8S_TEMP_DIR}/frontend"
    # Replace placeholders with actual values in all files
    find "$manifest_dir" -name "*.yaml" -type f -exec sed -i "s|FRONTEND_TAG_PLACEHOLDER|${FRONTEND_TAG}|g" {} \;
    kubectl apply -n "$K8S_NAMESPACE" -f "$manifest_dir/"
    info "Frontend deployed."
}

# ── K8s: Ingresses (dynamically generated with the configured domain) ────────
apply_k8s_ingresses() {
    info "Creating ingresses for domain '${DOMAIN}'..."
    local manifest_dir="${K8S_TEMP_DIR}/ingress"
    local domain_esc
    domain_esc=$(sed_escape_replacement "$DOMAIN")
    find "$manifest_dir" -name "*.yaml" -type f -exec sed -i "s|DOMAIN_PLACEHOLDER|${domain_esc}|g" {} \;

    # TLS-only blocks in the ingress manifests are delimited by
    # `# TLS_*_START` / `# TLS_*_END` marker comments. With TLS enabled we
    # strip only the marker lines; without TLS we drop the markers and
    # everything between them.
    local tls_sed
    if [[ "$ENABLE_TLS" == "true" ]]; then
        tls_sed='/# TLS_[A-Z_]*_\(START\|END\)/d'
    else
        tls_sed='/# TLS_[A-Z_]*_START/,/# TLS_[A-Z_]*_END/d'
    fi
    find "$manifest_dir" -name "*.yaml" -type f -exec sed -i "$tls_sed" {} \;

    kubectl apply -n "$K8S_NAMESPACE" -f "$manifest_dir/"
    info "Ingresses created for '${DOMAIN}'."
}

# ── K8s: Wait for all workloads to become ready ─────────────────────────────
wait_for_k8s_ready() {
    info "Waiting for all pods to become ready..."

    local -a deployments=("cosy-backend" "cosy-frontend" "cosy-loki" "cosy-loki-nginx" "cosy-influxdb")
    for name in "${deployments[@]}"; do
        info "  Waiting for deployment/${name}..."
        if ! kubectl rollout status deployment/"$name" -n "$K8S_NAMESPACE" --timeout=300s 2>/dev/null; then
            warn "Deployment '${name}' did not become ready within timeout."
        fi
    done

    info "  Waiting for statefulset/cosy-postgres..."
    if ! kubectl rollout status statefulset/cosy-postgres -n "$K8S_NAMESPACE" --timeout=180s 2>/dev/null; then
        warn "StatefulSet 'cosy-postgres' did not become ready within timeout."
    fi

    success "All Kubernetes resources deployed."
}

# ── K8s: cert-manager ClusterIssuer (TLS only) ─────────────────────────────
apply_k8s_cert_manager() {
    if [[ "$ENABLE_TLS" != "true" ]]; then
        return 0
    fi
    info "Applying cert-manager ClusterIssuer..."

    # Refuse to overwrite a pre-existing ClusterIssuer of the same name that
    # was not created by this installer — it may belong to another tenant or
    # workload on the cluster and overwriting it (including the ACME email)
    # could be disruptive cluster-wide.
    local issuer_name="cosy-letsencrypt"
    if kubectl get clusterissuer "$issuer_name" &>/dev/null; then
        local managed_by
        managed_by=$(kubectl get clusterissuer "$issuer_name" \
            -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}' 2>/dev/null || true)
        if [[ "$managed_by" != "cosy" ]]; then
            fatal "ClusterIssuer '${issuer_name}' already exists and is not managed by cosy (label 'app.kubernetes.io/managed-by=cosy' missing).\n\n  Refusing to overwrite it to avoid breaking another workload on this cluster.\n  Either rename/remove the existing ClusterIssuer, or rerun with TLS disabled."
        fi
    fi

    local tls_email_esc
    tls_email_esc=$(sed_escape_replacement "$TLS_EMAIL")
    sed -i "s|EMAIL_PLACEHOLDER|${tls_email_esc}|g" "${K8S_TEMP_DIR}/cert-manager/cluster-issuer.yaml"
    kubectl apply -f "${K8S_TEMP_DIR}/cert-manager/"
    success "ClusterIssuer '${issuer_name}' created."
}

# ── K8s: Main deployment function ────────────────────────────────────────────
deploy_kubernetes() {
    check_k8s_prerequisites
    setup_k8s_temp_dir
    create_k8s_namespace
    create_k8s_secrets
    download_k8s_manifests

    info "Applying Kubernetes manifests..."
    apply_k8s_postgres
    apply_k8s_loki
    apply_k8s_loki_nginx_proxy
    apply_k8s_influxdb
    apply_k8s_backend
    apply_k8s_frontend
    apply_k8s_cert_manager
    apply_k8s_ingresses
    wait_for_k8s_ready
}

# ═══════════════════════════════════════════════════════════════════════════════
#  Dispatch & Summary
# ═══════════════════════════════════════════════════════════════════════════════

case "$DEPLOY_METHOD" in
    docker)     deploy_docker ;;
    kubernetes) deploy_kubernetes ;;
esac

# ─────────────────────────────────────────────────────────────────────────────
#  Success summary
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo -e "${GREEN}${BOLD}╔═══════════════════════════════════════════════════════════╗${NC}"
echo -e "${GREEN}${BOLD}║          COSY installation completed successfully!        ║${NC}"
echo -e "${GREEN}${BOLD}╚═══════════════════════════════════════════════════════════╝${NC}"
echo ""
if [[ "$DEPLOY_METHOD" == "docker" ]]; then
    echo -e "  ${BOLD}Installation path:${NC}  ${INSTALL_PATH}"
fi
echo -e "  ${BOLD}Deployment method:${NC}  ${DEPLOY_METHOD}"
if [[ "$DEPLOY_METHOD" == "kubernetes" ]]; then
    echo -e "  ${BOLD}Namespace:${NC}          ${K8S_NAMESPACE}"
fi
echo ""
echo -e "  ${CYAN}${BOLD}── Login Credentials ──────────────────────────────────${NC}"
echo -e "  ${BOLD}Username:${NC}           ${ADMIN_USERNAME}"
echo -e "  ${BOLD}Password:${NC}           ${ADMIN_PASSWORD}"
echo ""
echo -e "  ${CYAN}${BOLD}── Access URL ────────────────────────────────────────${NC}"
echo -e "  ${BOLD}COSY:${NC}               ${GREEN}${ACCESS_URL}${NC}"
echo ""
echo -e "  ${YELLOW}⚠  Please save the password above - it will not be shown again.${NC}"
if [[ "$DEPLOY_METHOD" == "docker" ]]; then
    echo -e "  ${YELLOW}   Credentials are also saved at: ${INSTALL_PATH}/credentials.txt${NC}"
fi
echo ""
if [[ "$DEPLOY_METHOD" == "docker" ]]; then
    echo -e "  ${BOLD}Useful commands:${NC}"
    echo -e "    Stop COSY:         sudo systemctl stop cosy"
    echo -e "    Start COSY:        sudo systemctl start cosy"
    echo -e "    Status:            sudo systemctl status cosy"
    echo -e "    View logs:         journalctl -u cosy"
    echo -e "    View service logs: journalctl CONTAINER_NAME=cosy-backend -f"
    echo -e "       -> to see the logs of other services look into the README."
    echo -e "    Restart:           sudo systemctl restart cosy"
else
    echo -e "  ${BOLD}Useful commands:${NC}"
    echo -e "    Get pods:     kubectl get pods -n ${K8S_NAMESPACE}"
    echo -e "    View logs:    kubectl logs -n ${K8S_NAMESPACE} deployment/cosy-backend"
    echo -e "    Restart:      kubectl rollout restart -n ${K8S_NAMESPACE} deployment/cosy-backend"
    echo -e "    Uninstall:    kubectl delete namespace ${K8S_NAMESPACE}"
fi
