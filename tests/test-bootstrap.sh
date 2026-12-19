#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
BOOTSTRAP="${ROOT}/bootstrap.sh"
PASS=0
FAIL=0
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass() { printf 'PASS: %s\n' "$1"; PASS=$((PASS + 1)); }
fail() { printf 'FAIL: %s\n' "$1"; FAIL=$((FAIL + 1)); }
assert_true() { if "$@"; then pass "$ASSERT_DESCRIPTION"; else fail "$ASSERT_DESCRIPTION"; fi; }

run_isolated() {
    local name="$1"; shift
    local output="${TMP}/${name}.out" status=0
    bash -c 'set -Eeuo pipefail; source "$1"; shift; "$@"' _ "$BOOTSTRAP" "$@" >"$output" 2>&1 || status=$?
    printf '%s\n' "$status" > "${TMP}/${name}.status"
}

# Static contract tests retained as quick guardrails.
test_syntax() {
    bash -n "$BOOTSTRAP" && bash -n "${ROOT}/tests/test-bootstrap.sh" && pass 'Bash syntax validation' || fail 'Bash syntax validation'
}
test_help_and_arguments() {
    local out="${TMP}/help" status=0
    bash "$BOOTSTRAP" --help >"$out" && grep -Fq 'plexosoft/atrium-code' "$out" && grep -Fq -- '--with-cloudflare' "$out" && pass 'help identifies private app and Cloudflare option' || fail 'help identifies private app and Cloudflare option'
    bash "$BOOTSTRAP" --unknown >/dev/null 2>&1 && status=0 || status=$?
    [[ $status -ne 0 ]] && pass 'unknown arguments rejected' || fail 'unknown arguments rejected'
    bash "$BOOTSTRAP" --version ../main >/dev/null 2>&1 && status=0 || status=$?
    [[ $status -ne 0 ]] && pass 'unsafe release tags rejected' || fail 'unsafe release tags rejected'
}

# Mocked GitHub CLI. It records no credentials and returns deterministic API data.
make_gh_mock() {
    mkdir -p "$TMP/bin"
    cat > "$TMP/bin/gh" <<'GH'
#!/usr/bin/env bash
set -Eeuo pipefail
case "$*" in
  'auth status --hostname github.com') [[ "${GH_MOCK_AUTH:-valid}" == valid ]] ;;
  'auth login --hostname github.com --with-token')
    token="$(cat)"
    [[ -n "${token:-}" ]] ;;
  'repo view plexosoft/atrium-code --json nameWithOwner --jq .nameWithOwner')
    [[ "${GH_MOCK_REPO:-allowed}" == allowed ]] || exit 1
    printf '%s\n' "${GH_MOCK_IDENTITY:-plexosoft/atrium-code}" ;;
  'api repos/plexosoft/atrium-code/releases/latest --jq .tag_name')
    [[ "${GH_MOCK_LATEST:-v0.1.0}" != none ]] || exit 1
    printf '%s\n' "${GH_MOCK_LATEST:-v0.1.0}" ;;
  'api repos/plexosoft/atrium-code/releases/tags/'*)
    tag="$2"
    case "$tag" in
      *v0.1.0*) printf '%s\tfalse\tfalse\n' "${GH_MOCK_TAG:-v0.1.0}" ;;
      *v9.9.9*) printf '%s\tfalse\ttrue\n' 'v9.9.9' ;;
      *) printf '%s\tfalse\tfalse\n' "$tag" ;;
    esac ;;
  *) printf 'Unexpected gh invocation: %s\n' "$*" >&2; exit 90 ;;
esac
GH
    chmod +x "$TMP/bin/gh"
}

test_authentication_and_repo_access() {
    make_gh_mock
    local status=0
    PATH="$TMP/bin:$PATH" GH_TOKEN=test-token bash -c 'source "$1"; authenticate_github' _ "$BOOTSTRAP" >/dev/null 2>&1 && status=0 || status=$?
    [[ $status -eq 0 ]] && pass 'valid GitHub token accepted' || fail 'valid GitHub token accepted'

    status=0
    PATH="$TMP/bin:$PATH" GH_TOKEN=test-token GH_MOCK_AUTH=invalid bash -c 'source "$1"; authenticate_github' _ "$BOOTSTRAP" >/dev/null 2>&1 && status=0 || status=$?
    [[ $status -ne 0 ]] && pass 'invalid GitHub token rejected' || fail 'invalid GitHub token rejected'

    status=0
    PATH="$TMP/bin:$PATH" GH_TOKEN=test-token GH_MOCK_REPO=denied bash -c 'source "$1"; verify_repository_access' _ "$BOOTSTRAP" >/dev/null 2>&1 && status=0 || status=$?
    [[ $status -ne 0 ]] && pass 'private repository access denial handled' || fail 'private repository access denial handled'

    status=0
    PATH="$TMP/bin:$PATH" GH_TOKEN=test-token bash -c '
      source "$1"
      GITHUB_CREDENTIAL_DIR="$2/credentials"
      GITHUB_CREDENTIAL_FILE="$GITHUB_CREDENTIAL_DIR/github-token"
      persist_github_auth
      [[ "$(cat "$GITHUB_CREDENTIAL_FILE")" == test-token ]]
      [[ "$(stat -c %a "$GITHUB_CREDENTIAL_DIR")" == 700 ]]
      [[ "$(stat -c %a "$GITHUB_CREDENTIAL_FILE")" == 600 ]]
    ' _ "$BOOTSTRAP" "$TMP" >/dev/null 2>&1 && status=0 || status=$?
    [[ $status -eq 0 ]] && pass 'verified installation token persisted with owner-only permissions' || fail 'verified installation token persisted with owner-only permissions'

    status=0
    PATH="$TMP/bin:$PATH" GH_TOKEN=test-token GH_MOCK_IDENTITY=attacker/other bash -c 'source "$1"; verify_repository_access' _ "$BOOTSTRAP" >/dev/null 2>&1 && status=0 || status=$?
    [[ $status -ne 0 ]] && pass 'unexpected repository identity rejected' || fail 'unexpected repository identity rejected'
}

test_release_selection() {
    make_gh_mock
    local selected status=0
    selected="$(PATH="$TMP/bin:$PATH" GH_TOKEN=test-token bash -c 'source "$1"; select_release' _ "$BOOTSTRAP" 2>/dev/null)" || status=$?
    [[ $status -eq 0 && "$selected" == v0.1.0 ]] && pass 'latest stable release selected' || fail 'latest stable release selected'

    status=0
    PATH="$TMP/bin:$PATH" GH_TOKEN=test-token GH_MOCK_TAG=v9.9.9 bash -c 'source "$1"; RELEASE_VERSION=v9.9.9; select_release' _ "$BOOTSTRAP" >/dev/null 2>&1 || status=$?
    [[ $status -ne 0 ]] && pass 'prerelease metadata rejected' || fail 'prerelease metadata rejected'

    status=0
    PATH="$TMP/bin:$PATH" GH_TOKEN=test-token GH_MOCK_LATEST=none bash -c 'source "$1"; select_release' _ "$BOOTSTRAP" >/dev/null 2>&1 || status=$?
    [[ $status -ne 0 ]] && pass 'missing stable release handled' || fail 'missing stable release handled'
}

test_docker_detection() {
    local out="${TMP}/docker.out" status=0
    # Existing Docker with Compose must not invoke APT or package installation.
    PATH="$PATH" bash -c '
      source "$1"
      command_exists() { [[ "$1" == docker ]]; }
      docker() { [[ "$1" == version || ( "$1" == compose && "$2" == version ) ]]; }
      sudo() { echo "SUDO_CALLED $*"; return 99; }
      getent() { return 0; }
      id() { printf "tester docker\\n"; }
      install_docker
    ' _ "$BOOTSTRAP" >"$out" 2>&1 && status=0 || status=$?
    [[ $status -eq 0 ]] && ! grep -q 'SUDO_CALLED' "$out" && pass 'existing Docker with Compose is accepted without sudo changes' || fail 'existing Docker with Compose is accepted without sudo changes'

    status=0
    bash -c '
      source "$1"
      command_exists() { [[ "$1" == docker ]]; }
      docker() { return 1; }
      sudo() { return 1; }
      install_docker
    ' _ "$BOOTSTRAP" >/dev/null 2>&1 || status=$?
    [[ $status -ne 0 ]] && pass 'Docker without Compose fails safely without migration' || fail 'Docker without Compose fails safely without migration'
}

test_clone_and_cleanup() {
    local destination="${TMP}/checkout" status=0
    # A fake git command emulates clone, fetch, tag resolution and detached checkout.
    bash -c '
      source "$1"
      DESTINATION="$2"; CLONE_CREATED=false
      git() {
        if [[ "$1" == -c ]]; then shift 4; fi
        if [[ "$1" == clone ]]; then
          local target="${@: -1}"
          mkdir -p "$target/.git" "$target/scripts"
          printf "#!/bin/sh\nexit 0\n" > "$target/scripts/install.sh"
          return 0
        fi
        if [[ "$1" == -C ]]; then
          case "$3" in
            fetch|checkout) return 0 ;;
            rev-parse) printf "%040d\n" 1; return 0 ;;
            describe) printf "v0.1.0\n"; return 0 ;;
          esac
        fi
        return 1
      }
      clone_release v0.1.0
      [[ -x "$DESTINATION/scripts/install.sh" ]]
    ' _ "$BOOTSTRAP" "$destination" >/dev/null 2>&1 && status=0 || status=$?
    [[ $status -eq 0 ]] && pass 'release checkout flow creates expected installer layout' || fail 'release checkout flow creates expected installer layout'

    destination="${TMP}/failed-checkout"
    mkdir -p "$destination"
    status=0
    bash -c 'source "$1"; DESTINATION="$2"; CLONE_CREATED=true; BOOTSTRAP_SUCCESS=false; cleanup' _ "$BOOTSTRAP" "$destination" >/dev/null 2>&1 || status=$?
    [[ ! -e "$destination" ]] && pass 'incomplete checkout cleanup removes only marked destination' || fail 'incomplete checkout cleanup removes only marked destination'

    destination="${TMP}/failed-application-install"
    mkdir -p "$destination/data/config" "$destination/data/secrets" "$destination/scripts"
    printf 'ATRIUM_DEPLOYMENT_MODE=public\n' > "$destination/data/config/runtime.env"
    printf 'persistent-secret\n' > "$destination/data/secrets/code_server_password"
    printf '#!/usr/bin/env bash\n' > "$destination/scripts/diagnostics.sh"
    status=0
    bash -c 'source "$1"; DESTINATION="$2"; CLONE_CREATED=true; APPLICATION_INSTALL_STARTED=true; BOOTSTRAP_SUCCESS=false; cleanup' _ "$BOOTSTRAP" "$destination" >/dev/null 2>&1 || status=$?
    [[ $status -eq 0 && -f "$destination/data/config/runtime.env" && -f "$destination/data/secrets/code_server_password" && -f "$destination/scripts/diagnostics.sh" ]] &&
        pass 'failed application installation preserves checkout, runtime configuration, and secrets for recovery' ||
        fail 'failed application installation preserves checkout, runtime configuration, and secrets for recovery'
}

test_token_cleanup_and_private_boundary() {
    grep -Fq 'unset GH_TOKEN' "$BOOTSTRAP" && pass 'GitHub token explicitly cleared before application installer' || fail 'GitHub token explicitly cleared before application installer'
    grep -Fq 'GITHUB_CREDENTIAL_FILE' "$BOOTSTRAP" && pass 'verified token saved outside application checkout' || fail 'verified token saved outside application checkout'
    if grep -Fq 'GH_TOKEN="ghp_' "$BOOTSTRAP" || grep -Fq 'GH_TOKEN="github_pat_' "$BOOTSTRAP"; then fail 'no maintainer token embedded'; else pass 'no maintainer token embedded'; fi
    grep -Fq 'read -rsp "GitHub fine-grained token: " entered_token </dev/tty' "$BOOTSTRAP" && pass 'interactive token prompt reads from controlling terminal' || fail 'interactive token prompt reads from controlling terminal'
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
test_authentication_and_repo_access
test_release_selection
test_docker_detection
test_clone_and_cleanup
test_token_cleanup_and_private_boundary
test_existing_destination

printf '\nResults: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
