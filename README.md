# Atrium Code Installer

Public bootstrap installer for the private application repository [`plexosoft/atrium-code`](https://github.com/plexosoft/atrium-code).

The bootstrap is designed for a clean Ubuntu or Debian server running systemd on AMD64 or ARM64.

## One-command installation

```bash
curl -fsSL https://raw.githubusercontent.com/plexosoft/atrium-code-installer/main/bootstrap.sh | bash
```

The installer validates the host, requests confirmation, authenticates to GitHub, retrieves the latest published stable release from the private application repository, verifies the exact Git tag and commit, checks Docker, and launches the application installer.

## Requirements

- Ubuntu or Debian on AMD64 or ARM64
- A real Linux host with systemd
- A non-root user with `sudo`
- Network access to GitHub and the official package repositories
- Authorization to read `plexosoft/atrium-code`

GitHub Codespaces, containers, and non-systemd environments are not supported installation targets.

## Private repository access

The application repository is private. The user must provide their own fine-grained GitHub personal access token with:

- Repository access limited to `plexosoft/atrium-code`
- Contents: Read-only
- Metadata: Read-only (GitHub's required repository metadata permission)

The bootstrap prompts for the token without terminal echo. Alternatively, set `GH_TOKEN` in the environment before launching it. The token is not written to the checkout, shell configuration, or command line, and is cleared before the application installer starts.

Never embed a maintainer's personal token in this public repository.

## Options

Install the latest stable release:

```bash
./bootstrap.sh
```

Install a specific stable release:

```bash
./bootstrap.sh --version v0.1.0
```

Choose a destination:

```bash
./bootstrap.sh --destination "$HOME/apps/atrium-code"
```

Install Atrium Code and then configure Cloudflare Tunnel on the host:

```bash
./bootstrap.sh --with-cloudflare
```

Cloudflare installation requires a supported systemd host and is performed by the private application's Cloudflare installer. The tunnel token is entered during that step and stored by the host installer, not in this repository.

## What the bootstrap does

1. Validates distribution, architecture, systemd, privileges, and destination.
2. Requests confirmation before making host changes.
3. Installs missing base utilities and GitHub CLI from official repositories.
4. Requests a user-owned GitHub token and verifies private repository access.
5. Resolves and validates a published stable release.
6. Installs Docker Engine and Compose only when missing, after confirmation.
7. Refuses to remove conflicting Docker packages or overwrite an existing destination.
8. Clones over HTTPS, fetches the exact release tag, checks out its commit detached, and verifies the checked-out tag.
9. Removes temporary keyring files and cleans up incomplete checkouts if cloning or release verification fails. If the application installer starts and then fails, preserves the checkout, runtime configuration, and secrets so the administrator can run the documented recovery commands.
10. Clears the GitHub token from the process environment before launching the application installer.
11. Runs `scripts/install.sh`, optionally passing `--with-cloudflare`.

If Docker is already present, the bootstrap checks for the Compose plugin without replacing the existing Docker distribution. If Docker exists but Compose is missing, it stops and asks the administrator to resolve that installation rather than attempting an automatic migration.

Docker group membership grants root-equivalent control of the host. The bootstrap explains this and requests confirmation before adding the current user to that group.

## Release integrity

The bootstrap validates the release metadata and checks that the fetched Git tag resolves to a valid Git commit and that the checkout is exactly at the selected tag. Git object hashing and HTTPS protect transport and object integrity. This implementation does not claim cryptographic publisher identity verification for unsigned tags. For stronger publisher authentication, publish signed tags and add explicit signature verification before production distribution.

## Tests

```bash
bash -n bootstrap.sh tests/test-bootstrap.sh
bash tests/test-bootstrap.sh
```

The current suite contains 22 checks covering argument validation, terminal prompts, private repository separation, token cleanup, failure cleanup, recovery preservation, and protection of existing Docker installations. These are static and shell-level checks, not a full end-to-end installation on a clean server.

## Security

- Do not commit tokens, credentials, or private release artifacts.
- Keep this repository public and the application repository private.
- Never put a maintainer token in the bootstrap.
- Review changes to `bootstrap.sh` before merging.
- Publish application releases only after the private repository CI suite passes.
