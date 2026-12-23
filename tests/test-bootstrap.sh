#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
BOOTSTRAP="${ROOT}/bootstrap.sh"
PASS=0
FAIL=0
TMP="$(mktemp -d)"
MOCK_PID=""
trap '[[ -z "$MOCK_PID" ]] || kill "$MOCK_PID" 2>/dev/null || true; rm -rf "$TMP"' EXIT
# Keep the tests away from the real license key and its saved copy.
unset ATRIUM_LICENSE_KEY
export HOME="$TMP/home" XDG_CONFIG_HOME="$TMP/home/.config"
mkdir -p "$HOME"

pass() { printf 'PASS: %s\n' "$1"; PASS=$((PASS + 1)); }
fail() { printf 'FAIL: %s\n' "$1"; FAIL=$((FAIL + 1)); }
# Static contract tests retained as quick guardrails.
test_syntax() {
    bash -n "$BOOTSTRAP" && bash -n "${ROOT}/tests/test-bootstrap.sh" && pass 'Bash syntax validation' || fail 'Bash syntax validation'
}
test_help_and_arguments() {
    local out="${TMP}/help" status=0
    bash "$BOOTSTRAP" --help >"$out" && grep -Fq 'ATRIUM_LICENSE_KEY' "$out" && grep -Fq -- '--with-cloudflare' "$out" && pass 'help describes the license key and Cloudflare option' || fail 'help describes the license key and Cloudflare option'
    bash "$BOOTSTRAP" --unknown >/dev/null 2>&1 && status=0 || status=$?
    [[ $status -ne 0 ]] && pass 'unknown arguments rejected' || fail 'unknown arguments rejected'
    bash "$BOOTSTRAP" --version ../main >/dev/null 2>&1 && status=0 || status=$?
    [[ $status -ne 0 ]] && pass 'unsafe release tags rejected' || fail 'unsafe release tags rejected'
    if bash "$BOOTSTRAP" --help | grep -q -- '--license-key'; then fail 'no option exposes the license key'; else pass 'no option exposes the license key'; fi
}

test_no_host_docker_changes() {
    if grep -Eq 'docker-ce|usermod|groupadd|sg docker|download\.docker\.com' "$BOOTSTRAP"; then
        fail 'bootstrap does not install Docker or change Docker group membership'
    else
        pass 'bootstrap does not install Docker or change Docker group membership'
    fi
}

make_archive() { # OUTPUT ROOT_NAME [VERSION]
    local work; work="$(mktemp -d "$TMP/archive.XXXXXX")"
    mkdir -p "$work/$2/scripts"
    printf '%s\n' "${3:-${2#atrium-code-}}" > "$work/$2/VERSION"
    printf 'License text\n' > "$work/$2/LICENSE"
    printf '#!/bin/sh\nexit "${INSTALL_EXIT:-0}"\n' > "$work/$2/scripts/install.sh"
    [[ -z "${ADD_LINK:-}" ]] || ln -s /etc/passwd "$work/$2/link"
    [[ -z "${ADD_STRAY:-}" ]] || { printf x > "$work/stray"; }
    tar -czf "$1" -C "$work" "$2" $([[ -z "${ADD_STRAY:-}" ]] || printf stray)
    (cd "$(dirname "$1")" && sha256sum "$(basename "$1")" > "$(basename "$1").sha256")
}
try_extract() { # ARCHIVE DESTINATION
    bash -c 'source "$1"; parse_arguments --archive "$2" --destination "$3"; extract_archive; BOOTSTRAP_SUCCESS=true' _ "$BOOTSTRAP" "$1" "$2" >"$TMP/extract.out" 2>&1
}
expect_rejected() { # DESCRIPTION ARCHIVE MESSAGE
    local destination="$TMP/rejected"
    if try_extract "$2" "$destination" || [[ -e "$destination" ]] || ! grep -Fq "$3" "$TMP/extract.out" ||
       compgen -G "$TMP/.atrium-code-extract.*" >/dev/null; then
        fail "$1"; sed 's/^/    /' "$TMP/extract.out"
    else
        pass "$1"
    fi
}

test_archive_install() {
    local dir="$TMP/customer downloads"
    mkdir -p "$dir"
    # A browser may rename the download; only the digest and contents matter.
    make_archive "$dir/atrium (1).tar.gz" atrium-code-2.4.0
    if try_extract "$dir/atrium (1).tar.gz" "$TMP/purchased" && [[ -x "$TMP/purchased/scripts/install.sh" && "$(cat "$TMP/purchased/VERSION")" == 2.4.0 ]]; then
        pass 'purchased archive is verified and extracted'
    else fail 'purchased archive is verified and extracted'; cat "$TMP/extract.out"; fi

    cp "$dir/atrium (1).tar.gz" "$dir/bad.tar.gz"; printf '%064d  bad.tar.gz\n' 0 > "$dir/bad.tar.gz.sha256"
    expect_rejected 'archive with a wrong checksum rejected' "$dir/bad.tar.gz" 'does not match its checksum'
    make_archive "$dir/other.tar.gz" other-product-1.0.0
    expect_rejected 'unrelated archive rejected' "$dir/other.tar.gz" 'not a stable Atrium Code release archive'
    make_archive "$dir/mismatch.tar.gz" atrium-code-2.4.0 9.9.9
    expect_rejected 'archive with inconsistent version rejected' "$dir/mismatch.tar.gz" 'does not match its contents'
    ADD_LINK=1 make_archive "$dir/link.tar.gz" atrium-code-2.4.0
    expect_rejected 'archive containing links rejected' "$dir/link.tar.gz" 'links or special files'
    ADD_STRAY=1 make_archive "$dir/stray.tar.gz" atrium-code-2.4.0
    expect_rejected 'archive with files outside its root rejected' "$dir/stray.tar.gz" 'unexpected paths'

    rm "$dir/other.tar.gz.sha256"
    if try_extract "$dir/other.tar.gz" "$TMP/rejected"; then fail 'missing checksum rejected'; else pass 'missing checksum rejected'; fi
    if bash "$BOOTSTRAP" --archive "$dir/bad.tar.gz" --version v1.0.0 >/dev/null 2>&1; then fail 'archive and version options conflict'; else pass 'archive and version options conflict'; fi
}

# Runs main() with a terminal-free confirm and an application installer whose
# result is controlled, to check the complete customer path.
run_main() { # DESTINATION ACCEPT INSTALL_EXIT
    bash -c '
      set -Eeuo pipefail
      source "$1"
      ACCEPT="$4"; INSTALL_RESULT="$5"
      require_supported_host() { :; }
      install_base_tools() { :; }
      keygen_client() { echo KEYGEN_USED; exit 91; }
      confirm() { case "$1" in *accept*) [[ "$ACCEPT" == yes ]] ;; Display*) return 1 ;; *) return 0 ;; esac; }
      run_application_installer() { mkdir -p "$DESTINATION/data/secrets"; return "$INSTALL_RESULT"; }
      main --archive "$2" --destination "$3"
    ' _ "$BOOTSTRAP" "$TMP/customer downloads/atrium (1).tar.gz" "$1" "$2" "$3" >"$TMP/main.out" 2>&1
}
test_customer_flow() {
    if run_main "$TMP/flow-ok" yes 0 && ! grep -q KEYGEN_USED "$TMP/main.out"; then pass 'archive installation completes without a license key'; else fail 'archive installation completes without a license key'; cat "$TMP/main.out"; fi
    if run_main "$TMP/flow-declined" no 0 || [[ -e "$TMP/flow-declined" ]]; then fail 'declining the license installs nothing'; else pass 'declining the license installs nothing'; fi
    if run_main "$TMP/flow-failed" yes 1 || [[ ! -d "$TMP/flow-failed/data/secrets" ]]; then fail 'failed application install keeps configuration and secrets'; else pass 'failed application install keeps configuration and secrets'; fi
}

start_mock() {
    local number
    mkdir -p "$TMP/files" "$TMP/logs"
    for number in 1.9.0 1.10.0; do make_archive "$TMP/files/atrium-code-$number.tar.gz" "atrium-code-$number"; done
    make_archive "$TMP/files/atrium-code-1.2.0.tar.gz" atrium-code-1.2.0
    printf '%064d  atrium-code-1.2.0.tar.gz\n' 0 > "$TMP/files/atrium-code-1.2.0.tar.gz.sha256"
    # A file whose contents are a different version than its name.
    make_archive "$TMP/files/atrium-code-1.3.0.tar.gz" atrium-code-1.9.0
    python3 "$ROOT/tests/mock_keygen.py" "$TMP/port" "$TMP/files" "$TMP/logs" >"$TMP/mock.out" 2>&1 &
    MOCK_PID=$!
    for _ in {1..100}; do [[ -s "$TMP/port" ]] && return; sleep 0.1; done
    cat "$TMP/mock.out"; return 1
}

# Writes the bootstrap with a local API address and without host changes. It is
# otherwise unmodified, so it can be piped into Bash like the published one.
make_test_bootstrap() {
    {
        sed '/^if \[\[ -z "${BASH_SOURCE/,$d' "$BOOTSTRAP"
        printf 'KEYGEN_API=http://127.0.0.1:%s\n' "$(cat "$TMP/port")"
        printf 'require_supported_host() { :; }\ninstall_base_tools() { :; }\n'
        printf 'if [[ -z "${BASH_SOURCE[0]:-}" ]]; then main "$@"; fi\n'
    } > "$TMP/piped.sh"
}

# Downloads without a terminal and checks that no temporary files remain.
licensed_download() { # NAME KEY [ARGUMENTS...]
    local name="$1" key="$2" status=0; shift 2
    mkdir -p "$TMP/tmp-$name"
    TMPDIR="$TMP/tmp-$name" XDG_CONFIG_HOME="$TMP/config-$name" ATRIUM_LICENSE_KEY="$key" setsid --wait bash -c '
      source "$1"; shift
      parse_arguments "$@"; select_licensed_release; download_release; extract_archive
      BOOTSTRAP_SUCCESS=true
    ' _ "$TMP/piped.sh" --destination "$TMP/out-$name" "$@" >"$TMP/$name.out" 2>&1 </dev/null || status=$?
    [[ -z "$(ls -A "$TMP/tmp-$name")" ]] || { echo 'temporary files left' >> "$TMP/$name.out"; return 98; }
    return "$status"
}
expect_licensed() { # DESCRIPTION NAME VERSION [ARGUMENTS...]
    local description="$1" name="$2" version="$3"; shift 3
    if licensed_download "$name" VALID-KEY "$@" && [[ "$(cat "$TMP/out-$name/VERSION")" == "$version" ]]; then
        pass "$description"
    else fail "$description"; cat "$TMP/$name.out"; fi
}
expect_refused() { # DESCRIPTION NAME KEY MESSAGE [ARGUMENTS...]
    local description="$1" name="$2" key="$3" message="$4" status=0; shift 4
    licensed_download "$name" "$key" "$@" || status=$?
    if [[ $status -ne 0 && $status -ne 98 && ! -e "$TMP/out-$name" ]] && grep -Fq "$message" "$TMP/$name.out"; then
        pass "$description"
    else fail "$description"; cat "$TMP/$name.out"; fi
}

test_licensed_download() {
    local saved="$TMP/config-latest/atrium-code/license-key"
    expect_licensed 'newest stable version is chosen by number' latest 1.10.0
    if [[ "$(cat "$saved")" == VALID-KEY && "$(stat -c %a "$saved")" == 600 && "$(stat -c %a "${saved%/*}")" == 700 ]]; then
        pass 'accepted license key is saved with owner-only permissions'
    else fail 'accepted license key is saved with owner-only permissions'; fi
    expect_licensed 'specific version is installed' specific 1.9.0 --version v1.9.0

    mkdir -p "$TMP/config-reuse/atrium-code"; cp "$saved" "$TMP/config-reuse/atrium-code/"
    if licensed_download reuse '' && [[ -d "$TMP/out-reuse" ]]; then pass 'saved license key is reused'; else fail 'saved license key is reused'; cat "$TMP/reuse.out"; fi

    expect_refused 'invalid license key rejected' invalid WRONG-KEY 'license key is not valid'
    expect_refused 'malformed license key rejected' malformed $'caf\xc3\xa9' 'invalid characters'
    if [[ -e "$TMP/config-invalid" ]]; then fail 'rejected license key is not saved'; else pass 'rejected license key is not saved'; fi
    expect_refused 'suspended license explained as plain text' suspended SUSPENDED-KEY 'License is [31msuspended'
    expect_refused 'missing license key without a terminal explained' missing '' 'Run the bootstrap from a terminal'
    expect_refused 'unavailable version rejected' unavailable VALID-KEY 'not included in this license' --version v7.0.0
    expect_refused 'draft release rejected' draft VALID-KEY 'not included in this license' --version v3.0.0
    expect_refused 'download with a wrong checksum rejected' checksum VALID-KEY 'does not match its checksum' --version v1.2.0
    expect_refused 'download containing another version rejected' renamed VALID-KEY 'contains v1.9.0 instead of v1.3.0' --version v1.3.0

    mkdir -p "$TMP/config-link/atrium-code"; printf 'untouched\n' > "$TMP/target"
    ln -s "$TMP/target" "$TMP/config-link/atrium-code/license-key"
    expect_refused 'symbolic link for the saved key refused' link VALID-KEY 'symbolic link'
    [[ "$(cat "$TMP/target")" == untouched ]] && pass 'symbolic link target not changed' || fail 'symbolic link target not changed'
}

# The published command: the script is piped into Bash and the customer answers
# at the terminal. The first key is mistyped and the second contains a space.
test_piped_installation() {
    local status=0 command="cat '$TMP/piped.sh' | TMPDIR='$TMP/tmp-piped' bash -s -- --destination '$TMP/out-piped'"
    mkdir -p "$TMP/tmp-piped" "$TMP/work"
    mkdir -p "$TMP/work/atrium-code-1.10.0/scripts"
    printf '1.10.0\n' > "$TMP/work/atrium-code-1.10.0/VERSION"
    printf 'LICENSE-TEXT\n' > "$TMP/work/atrium-code-1.10.0/LICENSE"
    cat > "$TMP/work/atrium-code-1.10.0/scripts/install.sh" <<'SH'
#!/bin/bash
[[ -z "$(env | grep -E '[V]ALID-KEY|ATRIUM_LICENSE_KEY')" ]] || { echo KEY-IN-ENVIRONMENT; exit 5; }
read -r -p 'Application question: ' answer
printf 'application received %s\n' "$answer"
SH
    tar -czf "$TMP/files/atrium-code-1.10.0.tar.gz" -C "$TMP/work" atrium-code-1.10.0
    (cd "$TMP/files" && sha256sum atrium-code-1.10.0.tar.gz > atrium-code-1.10.0.tar.gz.sha256)
    python3 "$ROOT/tests/terminal.py" "$command" 'Continue with' y 'license key (hidden' MISTYPED-KEY \
        'license key (hidden' ' VALID-KEY ' 'Display the license' y 'Do you accept' y 'now?' y \
        'Application question:' hello >"$TMP/piped.out" 2>&1 || status=$?
    if [[ $status -eq 0 ]] && grep -q 'application received hello' "$TMP/piped.out" && grep -q LICENSE-TEXT "$TMP/piped.out" &&
       [[ "$(cat "$XDG_CONFIG_HOME/atrium-code/license-key")" == VALID-KEY && -z "$(ls -A "$TMP/tmp-piped")" ]]; then
        pass 'piped command asks for the key again after a mistake and completes'
    else fail 'piped command asks for the key again after a mistake and completes'; cat "$TMP/piped.out"; fi
}

test_key_is_never_exposed() {
    if grep -RE 'VALID-KEY|MISTYPED-KEY|SUSPENDED-KEY|WRONG-KEY' "$TMP"/*.out "$TMP"/out-*; then
        fail 'license key absent from output and installation directory'
    else pass 'license key absent from output and installation directory'; fi
    if [[ -e "$TMP/logs/storage-used" && ! -e "$TMP/logs/credential-leaked" ]]; then
        pass 'license key not sent to the file host'
    else fail 'license key not sent to the file host'; fi
    if grep -Eq '(prod|admin|user)-[0-9a-f]{16}|github_pat_|ghp_' "$BOOTSTRAP"; then fail 'no secret token embedded'; else pass 'no secret token embedded'; fi
}

test_cleanup() {
    local destination status=0
    destination="${TMP}/incomplete-files"
    mkdir -p "$destination"
    status=0
    bash -c 'source "$1"; DESTINATION="$2"; DESTINATION_CREATED=true; BOOTSTRAP_SUCCESS=false; cleanup' _ "$BOOTSTRAP" "$destination" >/dev/null 2>&1 || status=$?
    [[ ! -e "$destination" ]] && pass 'incomplete installation cleanup removes only marked destination' || fail 'incomplete installation cleanup removes only marked destination'

    destination="${TMP}/failed-application-install"
    mkdir -p "$destination/data/config" "$destination/data/secrets" "$destination/scripts"
    printf 'ATRIUM_DEPLOYMENT_MODE=public\n' > "$destination/data/config/runtime.env"
    printf 'persistent-secret\n' > "$destination/data/secrets/code_server_password"
    printf '#!/usr/bin/env bash\n' > "$destination/scripts/diagnostics.sh"
    status=0
    bash -c 'source "$1"; DESTINATION="$2"; DESTINATION_CREATED=true; APPLICATION_INSTALL_STARTED=true; BOOTSTRAP_SUCCESS=false; cleanup' _ "$BOOTSTRAP" "$destination" >/dev/null 2>&1 || status=$?
    [[ $status -eq 0 && -f "$destination/data/config/runtime.env" && -f "$destination/data/secrets/code_server_password" && -f "$destination/scripts/diagnostics.sh" ]] &&
        pass 'failed application installation preserves application, runtime configuration, and secrets for recovery' ||
        fail 'failed application installation preserves application, runtime configuration, and secrets for recovery'
}

test_existing_destination() {
    local out="${TMP}/destination.out" status=0
    bash "$BOOTSTRAP" --destination "$TMP" --help >"$out" 2>&1 || true
    # The host preflight is intentionally not invoked for help. Exercise parse + guard directly.
    bash -c 'source "$1"; DESTINATION="$2"; [[ -e "$DESTINATION" ]] && fail "Destination already exists: $DESTINATION"' _ "$BOOTSTRAP" "$TMP" >/dev/null 2>&1 && status=0 || status=$?
    [[ $status -ne 0 ]] && pass 'existing destination guard rejects overwrite' || fail 'existing destination guard rejects overwrite'
}

test_syntax
test_help_and_arguments
test_no_host_docker_changes
test_archive_install
test_customer_flow
start_mock
make_test_bootstrap
test_licensed_download
test_piped_installation
test_key_is_never_exposed
test_cleanup
test_existing_destination

printf '\nResults: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
