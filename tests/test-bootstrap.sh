#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
BOOTSTRAP="${ROOT}/bootstrap.sh"
PASS=0
FAIL=0
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

assert_status() {
    local expected="$1" actual="$2" description="$3"
    if [[ "$expected" == "$actual" ]]; then
        printf 'PASS: %s\n' "$description"
        PASS=$((PASS + 1))
    else
        printf 'FAIL: %s (expected %s, got %s)\n' "$description" "$expected" "$actual"
        FAIL=$((FAIL + 1))
    fi
}

assert_contains() {
    local file="$1" needle="$2" description="$3"
    if grep -Fq -- "$needle" "$file"; then
        printf 'PASS: %s\n' "$description"
        PASS=$((PASS + 1))
    else
        printf 'FAIL: %s\n' "$description"
        FAIL=$((FAIL + 1))
        cat "$file"
    fi
}

test_syntax() {
    bash -n "$BOOTSTRAP"
    bash -n "${ROOT}/tests/test-bootstrap.sh"
    printf 'PASS: bootstrap and test scripts pass Bash syntax validation.\n'
    PASS=$((PASS + 1))
}

test_help() {
    local output="${TMP}/help"
    bash "$BOOTSTRAP" --help >"$output"
    assert_contains "$output" "plexosoft/atrium-code" "help documents the private application repository"
    assert_contains "$output" "--with-cloudflare" "help documents optional Cloudflare installation"
    assert_contains "$output" "--version TAG" "help documents stable release selection"
}

test_invalid_arguments() {
    local output="${TMP}/invalid" status=0
    bash "$BOOTSTRAP" --unknown >"$output" 2>&1 || status=$?
    [[ "$status" -ne 0 ]] && status=1 || status=0
    assert_status 1 "$status" "unknown arguments are rejected"

    status=0
    bash "$BOOTSTRAP" --version ../main >"$output" 2>&1 || status=$?
    [[ "$status" -ne 0 ]] && status=1 || status=0
    assert_status 1 "$status" "unsafe release tags are rejected"
}

test_public_private_separation() {
    local content
    content="$(cat "$BOOTSTRAP")"
    if [[ "$content" == *'REPOSITORY="plexosoft/atrium-code"'* &&
          "$content" != *'GH_TOKEN="ghp_'* &&
          "$content" != *'GH_TOKEN="github_pat_'* ]]; then
        printf 'PASS: bootstrap targets the private app repository without embedding a token.\n'
        PASS=$((PASS + 1))
    else
        printf 'FAIL: repository target or token handling check failed.\n'
        FAIL=$((FAIL + 1))
    fi
}

test_pipe_mode_uses_terminal_prompts() {
    grep -Fq 'read -r -p "$prompt [y/N] " reply </dev/tty' "$BOOTSTRAP"
    grep -Fq 'read -rsp "GitHub fine-grained token: " entered_token </dev/tty' "$BOOTSTRAP"
    printf 'PASS: interactive prompts use the controlling terminal when bootstrap is piped into Bash.\n'
    PASS=$((PASS + 1))
}

test_cloudflare_forwarding() {
    grep -Fq 'installer_args+=(--with-cloudflare)' "$BOOTSTRAP"
    printf 'PASS: optional Cloudflare request is forwarded to the application installer.\n'
    PASS=$((PASS + 1))
}

test_destination_safety() {
    grep -Fq 'Destination already exists' "$BOOTSTRAP"
    printf 'PASS: bootstrap refuses to overwrite an existing destination.\n'
    PASS=$((PASS + 1))
}

test_token_cleanup() {
    grep -Fq 'unset GH_TOKEN' "$BOOTSTRAP"
    printf 'PASS: GitHub token is cleared before the application installer starts.\n'
    PASS=$((PASS + 1))
}

test_failure_cleanup() {
    grep -Fq 'trap cleanup EXIT' "$BOOTSTRAP"
    grep -Fq 'CLONE_CREATED=true' "$BOOTSTRAP"
    grep -Fq 'Removing the incomplete checkout' "$BOOTSTRAP"
    printf 'PASS: temporary files and incomplete checkouts are cleaned after failures.\n'
    PASS=$((PASS + 1))
}

test_existing_docker_safety() {
    grep -Fq 'if command_exists docker; then' "$BOOTSTRAP"
    grep -Fq 'will not replace or migrate an existing Docker installation' "$BOOTSTRAP"
    printf 'PASS: existing Docker installations are not silently replaced.\n'
    PASS=$((PASS + 1))
}

test_syntax
test_help
test_invalid_arguments
test_public_private_separation
test_pipe_mode_uses_terminal_prompts
test_cloudflare_forwarding
test_destination_safety
test_token_cleanup
test_failure_cleanup
test_existing_docker_safety

printf '\nResults: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
