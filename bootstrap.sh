#!/usr/bin/env bash
# Secure bootstrap for Atrium Code. Downloads the release included in the
# customer's license, or installs an archive the customer already downloaded.
set -Eeuo pipefail
IFS=$'\n\t'
umask 077

# Public identifiers of the release service. Never add a Keygen token here.
KEYGEN_API="https://api.keygen.sh"
readonly KEYGEN_ACCOUNT="1ded5600-356d-4dad-b4bd-760264e32100"
readonly KEYGEN_PRODUCT="34eedf91-05ec-48d8-b5ab-43287512bed4"

# The application's scripts/upgrade.sh reads the same file.
LICENSE_KEY_DIR="${XDG_CONFIG_HOME:-${HOME}/.config}/atrium-code"
LICENSE_KEY_FILE="${LICENSE_KEY_DIR}/license-key"
# Hold the key in a variable that is not exported, so that no other program
# started by this script receives it.
unset LICENSE_KEY
LICENSE_KEY="${ATRIUM_LICENSE_KEY:-}"
unset ATRIUM_LICENSE_KEY
RELEASE_VERSION=""
ARCHIVE=""
CHECKSUM=""
DESTINATION="${ATRIUM_CODE_DESTINATION:-${HOME}/atrium-code}"
WITH_CLOUDFLARE=false
BOOTSTRAP_TMP=""
DOWNLOAD_TMP=""
EXPECTED_VERSION=""
DESTINATION_CREATED=false
APPLICATION_INSTALL_STARTED=false
BOOTSTRAP_SUCCESS=false

cleanup() {
    local status=$?
    if [[ -n "$BOOTSTRAP_TMP" && -d "$BOOTSTRAP_TMP" ]]; then
        rm -rf -- "$BOOTSTRAP_TMP"
    fi
    if [[ -n "$DOWNLOAD_TMP" && -d "$DOWNLOAD_TMP" ]]; then
        rm -rf -- "$DOWNLOAD_TMP"
    fi
    if [[ "$DESTINATION_CREATED" == true && "$BOOTSTRAP_SUCCESS" != true && -n "$DESTINATION" ]]; then
        if [[ "$APPLICATION_INSTALL_STARTED" == true ]]; then
            warn "Application installation did not complete. Preserving the application and its configuration at ${DESTINATION} for recovery."
            warn "Resolve the reported issue, then run: cd '${DESTINATION}' && ./scripts/install.sh"
        else
            warn "Bootstrap did not complete before application installation. Removing the files extracted to ${DESTINATION}."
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
# Opening the device is the only reliable check: it exists without a terminal too.
has_terminal() { { : </dev/tty; } 2>/dev/null; }

usage() {
    cat <<'USAGE'
Atrium Code secure installer

Usage:
  bootstrap.sh [options]

Asks for your license key, downloads the latest release included in your
license, verifies it, and starts the guided setup.

Options:
  --version TAG       Install a specific release, for example v3.0.0.
  --archive FILE      Install a release archive you already downloaded
                      (atrium-code-VERSION.tar.gz). No license key is needed.
  --checksum FILE     SHA-256 file for the archive (default: FILE.sha256).
  --destination PATH  Installation directory (default: ~/atrium-code).
  --with-cloudflare   Also install Cloudflare Tunnel on this systemd host.
  --help              Show this help.

Environment:
  ATRIUM_LICENSE_KEY  License key. Prompted for if omitted.
  ATRIUM_CODE_DESTINATION
                      Alternative installation directory.

The accepted license key is saved for upgrades in
~/.config/atrium-code/license-key, readable only by your user.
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
            --archive)
                (($# >= 2)) || fail "--archive requires a file."
                ARCHIVE="$2"
                shift 2
                ;;
            --archive=*)
                ARCHIVE="${1#*=}"
                shift
                ;;
            --checksum)
                (($# >= 2)) || fail "--checksum requires a file."
                CHECKSUM="$2"
                shift 2
                ;;
            --checksum=*)
                CHECKSUM="${1#*=}"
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
    if [[ -n "$ARCHIVE" ]]; then
        [[ -z "$RELEASE_VERSION" ]] || fail "--version cannot be combined with --archive; the archive determines the version."
        [[ -f "$ARCHIVE" && -r "$ARCHIVE" ]] || fail "Release archive not found: ${ARCHIVE}"
        [[ -n "$CHECKSUM" ]] || CHECKSUM="${ARCHIVE}.sha256"
        [[ -f "$CHECKSUM" && -r "$CHECKSUM" ]] ||
            fail "Checksum file not found: ${CHECKSUM}. Download the .sha256 file supplied with your release."
    elif [[ -n "$CHECKSUM" ]]; then
        fail "--checksum requires --archive."
    fi
}

validate_release_tag_format() {
    local tag="$1"
    [[ "$tag" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] ||
        fail "Invalid stable release tag format: ${tag}. Expected vMAJOR.MINOR.PATCH."
}

confirm() {
    local prompt="$1" reply
    has_terminal || fail "Interactive confirmation is required. Run the bootstrap from a terminal."
    read -r -p "$prompt [y/N] " reply </dev/tty
    [[ "$reply" =~ ^([yY]|[yY][eE][sS])$ ]]
}

require_supported_host() {
    [[ "$(uname -s)" == Linux ]] || fail "Atrium Code installation requires Linux."
    [[ -r /etc/os-release ]] || fail "Cannot identify this operating system."
    # shellcheck disable=SC1091
    . /etc/os-release
    OS_ID="${ID:-unknown}"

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
    local -a packages=(ca-certificates curl python3 tar gzip)
    for package in "${packages[@]}"; do
        dpkg-query -W -f='${Status}' "$package" 2>/dev/null | grep -q 'install ok installed' || missing+=("$package")
    done
    ((${#missing[@]} == 0)) && { log "Base tools are already installed."; return; }

    log "Missing base packages: ${missing[*]}"
    confirm "Install required base packages using APT?" || fail "Installation cancelled."
    sudo apt-get update
    sudo apt-get install -y "${missing[@]}"
}

# Prints the release client. It is passed to Python as an argument; the license
# key is passed through the environment and never appears in the process list.
keygen_client_source() {
    cat <<'PYTHON'
import http.client, json, os, re, sys, urllib.error, urllib.request
from urllib.parse import quote, urlencode, urljoin, urlsplit

STABLE = re.compile(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")
MAX_BYTES = 128 * 1024 * 1024
NETWORK_ERRORS = (urllib.error.URLError, http.client.HTTPException, OSError)


class ReleaseError(Exception):
    def __init__(self, message, status=1):
        super().__init__(message)
        self.status = status


class NoRedirect(urllib.request.HTTPRedirectHandler):
    # urllib would send the license key to the file host.
    def redirect_request(self, *args):
        return None


OPENER = urllib.request.build_opener(NoRedirect)


def checked_url(url):
    parts = urlsplit(url)
    if parts.scheme != "https" and not (parts.scheme == "http" and parts.hostname == "127.0.0.1"):
        raise ReleaseError("Refusing to use a release address that is not HTTPS.")
    return url


def call(path):
    request = urllib.request.Request(checked_url(BASE + path), headers={
        "Accept": "application/vnd.api+json",
        "Authorization": "License " + KEY,
        "User-Agent": "atrium-code",
    })
    try:
        with OPENER.open(request, timeout=60) as response:
            headers, body = response.headers, response.read()
    except urllib.error.HTTPError as exc:
        headers, body = exc.headers, exc.read()
        if exc.code >= 400:
            try:
                detail = str(json.loads(body)["errors"][0]["detail"])
            except (ValueError, KeyError, IndexError, TypeError):
                detail = "HTTP %d" % exc.code
            detail = "".join(ch for ch in detail if ch.isprintable())[:300]
            if exc.code == 401:
                raise ReleaseError("The license key is not valid: " + detail, 3)
            if exc.code == 403:
                raise ReleaseError("The license does not allow this download: " + detail, 3)
            raise ReleaseError("The release service refused the request: " + detail)
    except NETWORK_ERRORS:
        raise ReleaseError("Could not reach the release service. Check the network connection.")
    try:
        return headers, json.loads(body) if body else {}
    except ValueError:
        return headers, {}


def find_release(version):
    query = urlencode({"product": PRODUCT, "channel": "stable", "status": "PUBLISHED", "limit": 100})
    releases = {}
    for item in call("releases?" + query)[1].get("data") or []:
        attributes = item.get("attributes") or {}
        number = str(attributes.get("version") or "")
        if attributes.get("status") == "PUBLISHED" and STABLE.fullmatch(number):
            releases[number] = str(item["id"])
    if version and version not in releases:
        raise ReleaseError("Release v%s does not exist or is not included in this license." % version)
    if not releases:
        raise ReleaseError("No release is available for this license.")
    version = version or max(releases, key=lambda number: tuple(map(int, number.split("."))))
    return version, releases[version]


def download(release_id, name, target):
    headers, body = call("releases/%s/artifacts/%s" % (quote(release_id, safe=""), quote(name, safe="")))
    location = headers.get("Location") or ((body.get("data") or {}).get("links") or {}).get("redirect")
    if not location:
        raise ReleaseError("The release file is not available yet.")
    # This request goes to the file host and must not carry the license key.
    request = urllib.request.Request(checked_url(urljoin(BASE, location)), headers={"User-Agent": "atrium-code"})
    try:
        with OPENER.open(request, timeout=60) as response, open(target, "wb") as output:
            total = 0
            for chunk in iter(lambda: response.read(1024 * 1024), b""):
                total += len(chunk)
                if total > MAX_BYTES:
                    raise ReleaseError("The release file is larger than expected.")
                output.write(chunk)
    except NETWORK_ERRORS:
        raise ReleaseError("Could not download %s." % name)


KEY = os.environ.pop("ATRIUM_LICENSE_KEY", "")
API, ACCOUNT, PRODUCT, COMMAND, VERSION = sys.argv[1:6]
BASE = "%s/v1/accounts/%s/" % (API, quote(ACCOUNT, safe=""))
try:
    if not re.fullmatch(r"[\x21-\x7e]{1,4096}", KEY):
        raise ReleaseError("The license key contains invalid characters.", 3)
    number, identifier = find_release(VERSION)
    if COMMAND == "select":
        print(number)
    else:
        for suffix in ("", ".sha256"):
            filename = "atrium-code-%s.tar.gz%s" % (number, suffix)
            download(identifier, filename, os.path.join(sys.argv[6], filename))
except ReleaseError as exc:
    print("[Atrium Code bootstrap] ERROR: %s" % exc, file=sys.stderr)
    sys.exit(exc.status)
PYTHON
}

# Exit status 3 means that the license key was refused.
keygen_client() {
    ATRIUM_LICENSE_KEY="$LICENSE_KEY" python3 -I -c "$(keygen_client_source)" \
        "$KEYGEN_API" "$KEYGEN_ACCOUNT" "$KEYGEN_PRODUCT" "$@" </dev/null
}

refuse_license_key_links() {
    [[ ! -L "$LICENSE_KEY_DIR" && ! -L "$LICENSE_KEY_FILE" ]] ||
        fail "Refusing to use a symbolic link for the saved license key: ${LICENSE_KEY_FILE}"
}

save_license_key() {
    local temporary
    refuse_license_key_links
    mkdir -p -- "$LICENSE_KEY_DIR"
    chmod 700 "$LICENSE_KEY_DIR"
    temporary="$(mktemp "${LICENSE_KEY_DIR}/.license-key.XXXXXX")"
    if ! { printf '%s\n' "$LICENSE_KEY" > "$temporary" && chmod 600 "$temporary" &&
           mv -fT -- "$temporary" "$LICENSE_KEY_FILE"; }; then
        rm -f -- "$temporary"
        fail "Could not save the license key in ${LICENSE_KEY_DIR}."
    fi
    log "Saved the license key for future upgrades in ${LICENSE_KEY_FILE}."
}

# Finds a license key that the release service accepts and the release to
# install. Sets EXPECTED_VERSION.
select_licensed_release() {
    local status
    refuse_license_key_links
    if [[ -z "$LICENSE_KEY" && -f "$LICENSE_KEY_FILE" ]]; then
        log "Using the license key saved in ${LICENSE_KEY_FILE}."
        LICENSE_KEY="$(cat -- "$LICENSE_KEY_FILE")"
    fi
    LICENSE_KEY="${LICENSE_KEY//[[:space:]]/}"
    while true; do
        if [[ -n "$LICENSE_KEY" ]]; then
            log "Checking the license key..."
            status=0
            EXPECTED_VERSION="$(keygen_client select "${RELEASE_VERSION#v}")" || status=$?
            ((status != 0)) || break
            ((status == 3)) || fail "Could not find a release to install."
        fi
        has_terminal || fail "A valid license key is required. Run the bootstrap from a terminal, or set ATRIUM_LICENSE_KEY."
        printf 'Atrium Code license key (hidden while you type): ' >/dev/tty
        IFS= read -r -s LICENSE_KEY </dev/tty || fail "Could not read the license key."
        printf '\n' >/dev/tty
        LICENSE_KEY="${LICENSE_KEY//[[:space:]]/}"
    done
    [[ "$EXPECTED_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "The release service returned an invalid version."
    save_license_key
}

download_release() {
    log "Downloading Atrium Code v${EXPECTED_VERSION}..."
    DOWNLOAD_TMP="$(mktemp -d)"
    keygen_client fetch "$EXPECTED_VERSION" "$DOWNLOAD_TMP" || fail "Could not download the release."
    LICENSE_KEY=""
    ARCHIVE="${DOWNLOAD_TMP}/atrium-code-${EXPECTED_VERSION}.tar.gz"
    CHECKSUM="${ARCHIVE}.sha256"
}

extract_archive() {
    local expected actual entries listing root version parent
    IFS=$' \t' read -r expected _ < "$CHECKSUM" || true
    [[ "$expected" =~ ^[0-9a-fA-F]{64}$ ]] || fail "Checksum file does not contain a SHA-256 digest: ${CHECKSUM}"
    actual="$(sha256sum < "$ARCHIVE")"
    actual="${actual%% *}"
    [[ "$actual" == "${expected,,}" ]] ||
        fail "The release archive does not match its checksum. Download both files again."

    entries="$(tar -tzf "$ARCHIVE")" || fail "The release archive cannot be read."
    root="${entries%%/*}"
    [[ "$root" =~ ^atrium-code-(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] ||
        fail "This file is not a stable Atrium Code release archive."
    version="${root#atrium-code-}"
    [[ -z "$EXPECTED_VERSION" || "$version" == "$EXPECTED_VERSION" ]] ||
        fail "The download contains v${version} instead of v${EXPECTED_VERSION}."
    if grep -Evq "^${root//./\\.}/" <<< "$entries" || grep -Eq '(^|/)\.\.(/|$)' <<< "$entries"; then
        fail "The release archive contains unexpected paths."
    fi
    listing="$(tar -tvzf "$ARCHIVE")" || fail "The release archive cannot be read."
    if grep -Evq '^[-d]' <<< "$listing"; then
        fail "The release archive contains links or special files."
    fi

    [[ ! -e "$DESTINATION" && ! -L "$DESTINATION" ]] ||
        fail "Destination appeared during installation: $DESTINATION. Refusing to overwrite it."
    parent="$(dirname "$DESTINATION")"
    mkdir -p "$parent"
    # Extract beside the destination so publishing it is a single rename.
    BOOTSTRAP_TMP="$(mktemp -d "${parent}/.atrium-code-extract.XXXXXX")"
    tar -xzf "$ARCHIVE" -C "$BOOTSTRAP_TMP" --no-same-owner || fail "Could not extract the release archive."
    [[ "$(cat "${BOOTSTRAP_TMP}/${root}/VERSION" 2>/dev/null)" == "$version" ]] ||
        fail "The release archive version does not match its contents."
    [[ -f "${BOOTSTRAP_TMP}/${root}/scripts/install.sh" ]] ||
        fail "The release archive does not contain scripts/install.sh."
    chmod u+x "${BOOTSTRAP_TMP}/${root}"/scripts/*.sh
    mv -T -- "${BOOTSTRAP_TMP}/${root}" "$DESTINATION" || fail "Could not create ${DESTINATION}."
    DESTINATION_CREATED=true
    rm -rf -- "$BOOTSTRAP_TMP"
    BOOTSTRAP_TMP=""
    log "Verified release archive v${version}."
}

accept_license() {
    [[ -s "${DESTINATION}/LICENSE" ]] || fail "The release does not contain its license."
    log "Atrium Code is licensed under the terms in ${DESTINATION}/LICENSE."
    if confirm "Display the license now?"; then
        cat -- "${DESTINATION}/LICENSE" >/dev/tty
    fi
    confirm "Do you accept the license terms?" || fail "License terms were not accepted. Nothing was installed."
}

run_application_installer() {
    local installer_args=()
    [[ "$WITH_CLOUDFLARE" == true ]] && installer_args+=(--with-cloudflare)

    has_terminal ||
        fail "An interactive terminal is required to configure Atrium Code."

    log "Starting the Atrium Code application installer."

    (
        cd "$DESTINATION"
        ./scripts/install.sh "${installer_args[@]}"
    ) </dev/tty
}

main() {
    parse_arguments "$@"
    require_supported_host

    log "Atrium Code will be installed into: ${DESTINATION}"
    confirm "Continue with Atrium Code installation?" || fail "Installation cancelled."

    install_base_tools
    local release_tag
    if [[ -z "$ARCHIVE" ]]; then
        select_licensed_release
        download_release
    fi
    extract_archive
    if [[ -n "$DOWNLOAD_TMP" ]]; then
        rm -rf -- "$DOWNLOAD_TMP"
        DOWNLOAD_TMP=""
    fi
    release_tag="v$(cat "${DESTINATION}/VERSION")"
    accept_license

    if confirm "Install Atrium Code ${release_tag} now?"; then
        APPLICATION_INSTALL_STARTED=true
        run_application_installer
        log "Atrium Code installation workflow completed."
    else
        log "Atrium Code is ready in ${DESTINATION}. To install later, run: cd '${DESTINATION}' && ./scripts/install.sh"
        [[ "$WITH_CLOUDFLARE" == false ]] ||
            log "Cloudflare was requested but not installed because application installation was skipped."
    fi
    BOOTSTRAP_SUCCESS=true
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]:-}" == "$0" ]]; then
    main "$@"
fi
