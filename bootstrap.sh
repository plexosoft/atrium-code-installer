#!/usr/bin/env bash
# Secure bootstrap for the private Atrium Code application repository.
set -Eeuo pipefail
IFS=$'\n\t'
umask 077

readonly REPOSITORY="plexosoft/atrium-code"
readonly INSTALLER_REPOSITORY="plexosoft/atrium-code-installer"
readonly GH_KEYRING_URL="https://cli.github.com/packages/githubcli-archive-keyring.gpg"
readonly GH_KEYRING_SHA256="6084d5d7bd8e288441e0e94fc6275570895da18e6751f70f057485dc2d1a811b"
readonly GH_REPO_URL="https://cli.github.com/packages"
readonly DOCKER_GPG_URL="https://download.docker.com/linux/${OS_ID:-ubuntu}/gpg"

INSTALL_USER="$(id -un)"
GITHUB_CREDENTIAL_DIR="${XDG_CONFIG_HOME:-${HOME}/.config}/atrium-code"
GITHUB_CREDENTIAL_FILE="${GITHUB_CREDENTIAL_DIR}/github-token"
RELEASE_VERSION=""
DESTINATION="${ATRIUM_CODE_DESTINATION:-${HOME}/atrium-code}"
WITH_CLOUDFLARE=false
DOCKER_GROUP_ACTIVE=0
GH_TOKEN_WAS_SUPPLIED=false
BOOTSTRAP_TMP=""
CLONE_CREATED=false
APPLICATION_INSTALL_STARTED=false
BOOTSTRAP_SUCCESS=false

cleanup() {
    local status=$?
    if [[ -n "$BOOTSTRAP_TMP" && -d "$BOOTSTRAP_TMP" ]]; then
        rm -rf -- "$BOOTSTRAP_TMP"
    fi
    if [[ "$CLONE_CREATED" == true && "$BOOTSTRAP_SUCCESS" != true && -n "$DESTINATION" ]]; then
        if [[ "$APPLICATION_INSTALL_STARTED" == true ]]; then
            warn "Application installation did not complete. Preserving the checkout and runtime configuration at ${DESTINATION} for recovery."
        else
            warn "Bootstrap did not complete before application installation. Removing the incomplete checkout at ${DESTINATION}."
            rm -rf -- "$DESTINATION"
        fi
    fi
    return "$status"
}
trap cleanup EXIT

log() { printf '[Atrium Code bootstrap] %s\n' "$*"; }
warn() { printf '[Atrium Code bootstrap] WARNING: %s\n' "$*" >&2; }
fail() { printf '[Atrium Code bootstrap] ERROR: %s\n' "$*" >&2; exit 1; }
command_exists() { command -v "$1" >/dev/null 2>&1; }

usage() {
    cat <<'USAGE'
Atrium Code secure installer

Usage:
  bootstrap.sh [options]

Options:
  --version TAG       Install a specific published stable release.
                      Defaults to the latest published stable release.
  --destination PATH  Installation directory (default: ~/atrium-code).
  --with-cloudflare   Also install Cloudflare Tunnel on this systemd host.
  --help              Show this help.

Environment:
  GH_TOKEN             Fine-grained GitHub token. If omitted, the bootstrap
                       prompts securely. Required for the private source repo.
  ATRIUM_CODE_DESTINATION
                       Alternative installation directory.

The GitHub token needs read-only Contents access to plexosoft/atrium-code.
The installer stores the verified token in the user's private Atrium Code
configuration directory (mode 0700, token file mode 0600) so upgrades can reuse
it. It never stores the token in the application checkout or runtime configuration.
USAGE
}

parse_arguments() {
    while (($#)); do
        case "$1" in
            --version)
                (($# >= 2)) || fail "--version requires a release tag."
                RELEASE_VERSION="$2"
                shift 2
                ;;
            --version=*)
                RELEASE_VERSION="${1#*=}"
                shift
                ;;
            --destination)
                (($# >= 2)) || fail "--destination requires a path."
                DESTINATION="$2"
                shift 2
                ;;
            --destination=*)
                DESTINATION="${1#*=}"
                shift
                ;;
            --with-cloudflare)
                WITH_CLOUDFLARE=true
                shift
                ;;
            --help|-h)
                usage
                exit 0
                ;;
            *)
                fail "Unknown argument: $1. Use --help for usage."
                ;;
        esac
    done

    [[ -n "$DESTINATION" ]] || fail "Installation destination cannot be empty."
    [[ "$DESTINATION" == /* ]] || DESTINATION="${PWD}/${DESTINATION}"
    if [[ -n "$RELEASE_VERSION" ]]; then
        validate_release_tag_format "$RELEASE_VERSION"
    fi
}

validate_release_tag_format() {
    local tag="$1"
    [[ "$tag" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] ||
        fail "Invalid stable release tag format: ${tag}. Expected vMAJOR.MINOR.PATCH."
}

confirm() {
    local prompt="$1" reply
    [[ -r /dev/tty ]] || fail "Interactive confirmation is required. Run the bootstrap from a terminal."
    read -r -p "$prompt [y/N] " reply </dev/tty
    [[ "$reply" =~ ^([yY]|[yY][eE][sS])$ ]]
}

require_supported_host() {
    [[ "$(uname -s)" == Linux ]] || fail "Atrium Code installation requires Linux."
    [[ -r /etc/os-release ]] || fail "Cannot identify this operating system."
    # shellcheck disable=SC1091
    . /etc/os-release
    OS_ID="${ID:-unknown}"
    OS_VERSION="${VERSION_ID:-unknown}"
    OS_CODENAME="${VERSION_CODENAME:-}"

    case "$OS_ID" in
        ubuntu|debian) ;;
        *) fail "Automatic host setup supports Ubuntu and Debian. Detected: ${PRETTY_NAME:-$OS_ID}." ;;
    esac

    command_exists apt-get || fail "apt-get is unavailable."
    command_exists dpkg || fail "dpkg is unavailable."
    command_exists sudo || fail "sudo is required for host package installation."
    [[ "${EUID:-$(id -u)}" -ne 0 ]] || fail "Do not run this bootstrap as root. Run it as your normal user."

    case "$(uname -m)" in
        x86_64|aarch64) ;;
        *) fail "Unsupported CPU architecture: $(uname -m). Supported: x86_64 and aarch64." ;;
    esac

    if [[ -n "${CODESPACES:-}" || -n "${CODESPACE_NAME:-}" ||
          -n "${GITHUB_CODESPACES:-}" ]]; then
        fail "GitHub Codespaces is not a supported installation target. Run this bootstrap directly on your Linux server."
    fi

    if [[ -e /.dockerenv ]] ||
       grep -qaE '(docker|containerd|kubepods|podman|lxc)' /proc/1/cgroup 2>/dev/null; then
        fail "Container environments are not supported. Run this bootstrap directly on the Linux host."
    fi

    command_exists systemctl || fail "systemctl is required."
    [[ -d /run/systemd/system ]] || fail "A running systemd host is required."
    [[ -r /proc/1/comm ]] || fail "Cannot inspect the host init process."
    local init_process
    IFS= read -r init_process < /proc/1/comm || true
    [[ "$init_process" == systemd ]] || fail "PID 1 is '${init_process:-unknown}', not systemd."
    systemctl show-environment >/dev/null 2>&1 || fail "Cannot communicate with the systemd manager."

    [[ ! -e "$DESTINATION" && ! -L "$DESTINATION" ]] ||
        fail "Destination already exists: $DESTINATION. Nothing was overwritten."

    log "Host validation passed: ${PRETTY_NAME:-$OS_ID} ($(uname -m)), systemd."
}

install_base_tools() {
    local missing=() package
    for package in ca-certificates curl git gnupg; do
        dpkg-query -W -f='${Status}' "$package" 2>/dev/null | grep -q 'install ok installed' || missing+=("$package")
    done
    ((${#missing[@]} == 0)) && { log "Base tools are already installed."; return; }

    log "Missing base packages: ${missing[*]}"
    confirm "Install required base packages using APT?" || fail "Installation cancelled."
    sudo apt-get update
    sudo apt-get install -y ca-certificates curl git gnupg
}

install_github_cli() {
    command_exists gh && { log "GitHub CLI is already installed: $(gh --version | head -n 1)"; return; }

    log "GitHub CLI is required to authenticate to the private Atrium Code repository."
    confirm "Install GitHub CLI from its official APT repository?" || fail "Installation cancelled."

    local tmp keyring_tmp arch
    tmp="$(mktemp -d)"
    BOOTSTRAP_TMP="$tmp"
    keyring_tmp="${tmp}/githubcli-archive-keyring.gpg"
    curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 \
        "$GH_KEYRING_URL" --output "$keyring_tmp" ||
        fail "Could not download the GitHub CLI APT keyring."
    printf '%s  %s\n' "$GH_KEYRING_SHA256" "$keyring_tmp" |
        sha256sum --check --status ||
        fail "GitHub CLI APT keyring checksum mismatch. Refusing installation."

    arch="$(dpkg --print-architecture)"
    sudo install -d -m 0755 /etc/apt/keyrings
    sudo install -m 0644 "$keyring_tmp" /etc/apt/keyrings/githubcli-archive-keyring.gpg
    printf 'deb [arch=%s signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] %s stable main\n' \
        "$arch" "$GH_REPO_URL" |
        sudo tee /etc/apt/sources.list.d/github-cli.list >/dev/null
    sudo chmod 0644 /etc/apt/sources.list.d/github-cli.list
    sudo apt-get update
    sudo apt-get install -y gh
    rm -rf -- "$tmp"
    BOOTSTRAP_TMP=""
    command_exists gh || fail "GitHub CLI installation did not provide the gh command."
    log "Installed $(gh --version | head -n 1)."
}

authenticate_github() {
    log "GitHub authorization is required to download private source code."
    if [[ -z "${GH_TOKEN:-}" ]]; then
        [[ -r /dev/tty ]] || fail "Provide GH_TOKEN or run this bootstrap from a terminal."
        printf 'Create a fine-grained personal access token for %s.\n' "$REPOSITORY" >/dev/tty
        printf 'Required permission: Contents, Read-only. Repository metadata is also required.\n' >/dev/tty
        local entered_token
        read -rsp "GitHub fine-grained token: " entered_token </dev/tty
        printf '\n' >/dev/tty
        [[ -n "$entered_token" ]] || fail "No GitHub token supplied."
        export GH_TOKEN="$entered_token"
        unset entered_token
        GH_TOKEN_WAS_SUPPLIED=true
    else
        log "Using the GitHub token supplied through GH_TOKEN."
    fi

    gh auth status --hostname github.com >/dev/null 2>&1 ||
        fail "GitHub token validation failed. Check its validity, repository access and organization approval."
}

verify_repository_access() {
    local identity
    log "Verifying access to ${REPOSITORY}..."
    identity="$(gh repo view "$REPOSITORY" --json nameWithOwner --jq .nameWithOwner 2>/dev/null)" ||
        fail "The authenticated account cannot access ${REPOSITORY}. No application source was downloaded."
    [[ "$identity" == "$REPOSITORY" ]] ||
        fail "GitHub returned an unexpected repository identity: ${identity}."
}

persist_github_auth() {
    [[ -n "${GH_TOKEN:-}" ]] || fail "Cannot persist an empty GitHub credential."
    [[ ! -L "$GITHUB_CREDENTIAL_DIR" ]] ||
        fail "Refusing symbolic-link GitHub credential directory: ${GITHUB_CREDENTIAL_DIR}"
    mkdir -p -- "$GITHUB_CREDENTIAL_DIR"
    chmod 700 "$GITHUB_CREDENTIAL_DIR"
    [[ ! -L "$GITHUB_CREDENTIAL_FILE" ]] ||
        fail "Refusing symbolic-link GitHub credential file: ${GITHUB_CREDENTIAL_FILE}"
    local temporary
    temporary="$(mktemp "${GITHUB_CREDENTIAL_DIR}/.github-token.XXXXXX")"
    if ! printf '%s' "$GH_TOKEN" > "$temporary"; then
        rm -f -- "$temporary"
        fail "Could not write the GitHub credential."
    fi
    chmod 600 "$temporary"
    mv -f -- "$temporary" "$GITHUB_CREDENTIAL_FILE"
    chmod 700 "$GITHUB_CREDENTIAL_DIR"
    log "Saved GitHub authorization securely for future Atrium Code upgrades."
}

select_release() {
    local release_data tag draft prerelease
    if [[ -n "$RELEASE_VERSION" ]]; then
        release_data="$(gh api "repos/${REPOSITORY}/releases/tags/${RELEASE_VERSION}" \
            --jq '[.tag_name, (.draft | tostring), (.prerelease | tostring)] | @tsv' 2>/dev/null)" ||
            fail "Release ${RELEASE_VERSION} was not found or is inaccessible."
        IFS=$'\t' read -r tag draft prerelease <<< "$release_data"
        [[ "$tag" == "$RELEASE_VERSION" ]] || fail "GitHub returned a different tag."
    else
        tag="$(gh api "repos/${REPOSITORY}/releases/latest" --jq .tag_name 2>/dev/null)" ||
            fail "No published stable release exists for ${REPOSITORY}."
        [[ -n "$tag" ]] || fail "GitHub returned an empty release tag."
        release_data="$(gh api "repos/${REPOSITORY}/releases/tags/${tag}" \
            --jq '[.tag_name, (.draft | tostring), (.prerelease | tostring)] | @tsv' 2>/dev/null)" ||
            fail "Could not validate the latest release metadata."
        IFS=$'\t' read -r tag draft prerelease <<< "$release_data"
    fi

    validate_release_tag_format "$tag"
    [[ "$draft" == false ]] || fail "Release ${tag} is a draft."
    [[ "$prerelease" == false ]] || fail "Release ${tag} is a prerelease."
    printf '%s\n' "$tag"
}

install_docker() {
    if command_exists docker; then
        if docker compose version >/dev/null 2>&1 || sudo docker compose version >/dev/null 2>&1; then
            log "Docker CLI and Compose are already installed."
        else
            fail "Docker is already installed, but the Compose plugin is unavailable. The bootstrap will not replace or migrate an existing Docker installation. Install the Docker Compose plugin for your existing Docker distribution, then rerun this installer."
        fi
    else
        local conflicts=() package
        for package in docker.io docker-compose docker-compose-v2 docker-doc podman-docker containerd runc; do
            if dpkg-query -W -f='${Status}' "$package" 2>/dev/null | grep -q 'install ok installed'; then
                conflicts+=("$package")
            fi
        done
        ((${#conflicts[@]} == 0)) ||
            fail "Potentially conflicting packages are installed: ${conflicts[*]}. Review Docker migration guidance. Nothing will be removed automatically."

        local distro_repo="$OS_ID"
        local codename="$OS_CODENAME"
        [[ -n "$codename" ]] || fail "Cannot determine the distribution codename."
        local arch tmp
        arch="$(dpkg --print-architecture)"
        log "Docker Engine and Compose are missing."
        log "The installer will configure Docker's official ${OS_ID} APT repository."
        confirm "Install Docker Engine and Docker Compose?" || fail "Installation cancelled."

        tmp="$(mktemp -d)"
        BOOTSTRAP_TMP="$tmp"
        curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 \
            "https://download.docker.com/linux/${distro_repo}/gpg" --output "${tmp}/docker.asc" ||
            fail "Could not download Docker's official signing key."
        sudo install -m 0755 -d /etc/apt/keyrings
        sudo install -m 0644 "${tmp}/docker.asc" /etc/apt/keyrings/docker.asc
        sudo chmod a+r /etc/apt/keyrings/docker.asc
        printf 'Types: deb\nURIs: https://download.docker.com/linux/%s\nSuites: %s\nComponents: stable\nArchitectures: %s\nSigned-By: /etc/apt/keyrings/docker.asc\n' \
            "$distro_repo" "$codename" "$arch" |
            sudo tee /etc/apt/sources.list.d/docker.sources >/dev/null
        sudo chmod 0644 /etc/apt/sources.list.d/docker.sources
        sudo apt-get update
        local candidate
        candidate="$(apt-cache policy docker-ce | sed -n 's/^[[:space:]]*Candidate: //p')"
        [[ -n "$candidate" && "$candidate" != "(none)" ]] ||
            fail "Docker has no installable package candidate for ${OS_ID}/${codename}/${arch}."
        sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
        sudo systemctl enable --now docker
        rm -rf -- "$tmp"
        BOOTSTRAP_TMP=""
    fi

    getent group docker >/dev/null || sudo groupadd docker
    if id -nG | tr ' ' '\n' | grep -qx docker; then
        DOCKER_GROUP_ACTIVE=1
    else
        log "The current user needs Docker group access."
        log "Membership in the docker group grants root-equivalent control of this host."
        confirm "Add ${INSTALL_USER} to the docker group?" || fail "Docker group configuration cancelled."
        sudo usermod -aG docker "$INSTALL_USER"
        DOCKER_GROUP_ACTIVE=0
        log "Docker group membership will take effect at the next login. This session will use sg docker."
    fi

    if [[ "$DOCKER_GROUP_ACTIVE" -eq 1 ]]; then
        docker version >/dev/null 2>&1 || fail "Docker daemon is not responding."
        docker compose version >/dev/null 2>&1 || fail "Docker Compose plugin is unavailable."
    else
        sudo docker version >/dev/null 2>&1 || fail "Docker daemon is not responding."
        sudo docker compose version >/dev/null 2>&1 || fail "Docker Compose plugin is unavailable."
    fi
}

clone_release() {
    local tag="$1"
    mkdir -p "$(dirname "$DESTINATION")"
    [[ ! -e "$DESTINATION" && ! -L "$DESTINATION" ]] ||
        fail "Destination appeared during installation: $DESTINATION. Refusing to overwrite it."
    log "Downloading private release ${tag} over authenticated HTTPS..."

    CLONE_CREATED=true
    git -c credential.helper= -c 'credential.helper=!gh auth git-credential' \
        clone --no-checkout "https://github.com/${REPOSITORY}.git" "$DESTINATION" ||
        fail "Could not clone the private Atrium Code repository."

    [[ -d "$DESTINATION/.git" ]] || fail "Git clone did not create a valid checkout."
    git -c credential.helper= -c 'credential.helper=!gh auth git-credential' \
        -C "$DESTINATION" fetch --force origin \
        "refs/tags/${tag}:refs/tags/${tag}" ||
        fail "Could not fetch release tag ${tag}."

    local commit checked_out_tag
    commit="$(git -C "$DESTINATION" rev-parse "${tag}^{commit}")" ||
        fail "Could not resolve release tag ${tag}."
    [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || fail "Release tag resolved to an invalid Git commit."
    git -C "$DESTINATION" checkout --detach "$commit" ||
        fail "Could not check out release commit."
    checked_out_tag="$(git -C "$DESTINATION" describe --tags --exact-match HEAD 2>/dev/null)" ||
        fail "Checkout is not positioned at an exact release tag."
    [[ "$checked_out_tag" == "$tag" ]] || fail "Checked out tag does not match the selected release."

    [[ -f "$DESTINATION/scripts/install.sh" && -r "$DESTINATION/scripts/install.sh" ]] ||
        fail "The selected release does not contain a readable scripts/install.sh."
    chmod u+x "$DESTINATION"/scripts/*.sh 2>/dev/null || true
    [[ -x "$DESTINATION/scripts/install.sh" ]] ||
        fail "Could not make scripts/install.sh executable."

    log "Verified release ${tag} at commit ${commit}."
}

run_application_installer() {
    local installer_args=()
    [[ "$WITH_CLOUDFLARE" == true ]] && installer_args+=(--with-cloudflare)

    [[ -r /dev/tty ]] ||
        fail "An interactive terminal is required to configure Atrium Code."

    unset GH_TOKEN || true

    log "Starting the Atrium Code application installer."

    if [[ "$DOCKER_GROUP_ACTIVE" -eq 1 ]]; then
        (
            cd "$DESTINATION"
            ./scripts/install.sh "${installer_args[@]}"
        ) </dev/tty
    else
        local quoted_destination quoted_args=""
        printf -v quoted_destination '%q' "$DESTINATION"

        local arg
        for arg in "${installer_args[@]}"; do
            printf -v arg '%q' "$arg"
            quoted_args+=" ${arg}"
        done

        sg docker -c \
            "cd ${quoted_destination} && exec ./scripts/install.sh${quoted_args}" \
            </dev/tty
    fi
}

main() {
    parse_arguments "$@"
    require_supported_host

    log "Atrium Code will be installed into: ${DESTINATION}"
    log "Application source is private. GitHub authorization is required."
    confirm "Continue with Atrium Code installation?" || fail "Installation cancelled."

    install_base_tools
    install_github_cli
    authenticate_github
    verify_repository_access
    persist_github_auth

    local release_tag
    release_tag="$(select_release)"
    log "Selected stable release: ${release_tag}"

    install_docker
    clone_release "$release_tag"
    unset GH_TOKEN || true

    if confirm "Install Atrium Code ${release_tag} now?"; then
        APPLICATION_INSTALL_STARTED=true
        run_application_installer
        log "Atrium Code installation workflow completed."
    else
        log "Source checkout is ready. To install later, run: cd '${DESTINATION}' && ./scripts/install.sh"
        [[ "$WITH_CLOUDFLARE" == false ]] ||
            log "Cloudflare was requested but not installed because application installation was skipped."
    fi
    BOOTSTRAP_SUCCESS=true
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]:-}" == "$0" ]]; then
    main "$@"
fi
