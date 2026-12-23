# Atrium Code Installer

Installs Atrium Code on a clean Ubuntu or Debian server running systemd.

## Install

Run this command on the server as a regular user with `sudo`:

```bash
curl -fsSL https://raw.githubusercontent.com/plexosoft/atrium-code-installer/v1.1.0/bootstrap.sh | bash
```

The installer asks for the license key you received with your purchase, downloads
the latest release included in your license, checks it, asks you to accept the
license terms, and starts the guided setup. You do not need a GitHub account.

## Your license key

The key is not displayed while you type or paste it. After it is accepted, it is
saved in `~/.config/atrium-code/license-key`, readable only by your user, so that
upgrades can use it. It is sent only to our license service, Keygen
(`api.keygen.sh`). Treat it like a password.

To provide the key without a prompt, set `ATRIUM_LICENSE_KEY`. To replace a saved
key, set that variable once or delete the file. The rest of the installation still
needs a terminal.

## Requirements

- Ubuntu or Debian on AMD64 or ARM64, running systemd
- Hardware virtualization with access to `/dev/kvm`
- A regular user with `sudo`
- Internet access to GitHub, `api.keygen.sh` and its download servers, and system
  package repositories

Containers, GitHub Codespaces, and non-systemd environments are not supported.
Docker is not required on the server, and the installer does not install or
change it. Atrium Code runs Docker inside its own virtual machine.

## Options

| Option | Purpose |
|---|---|
| `--version TAG` | Install a specific release, for example `v3.0.0` |
| `--archive FILE` | Install a release archive you already downloaded |
| `--checksum FILE` | Checksum file, if it is not `FILE.sha256` next to the archive |
| `--destination PATH` | Installation directory (default `~/atrium-code`) |
| `--with-cloudflare` | Also set up Cloudflare Tunnel |

To use an option, add it after `bash -s --`:

```bash
curl -fsSL https://raw.githubusercontent.com/plexosoft/atrium-code-installer/v1.1.0/bootstrap.sh | bash -s -- --with-cloudflare
```

## Servers without access to the license service

Copy `atrium-code-VERSION.tar.gz` and `atrium-code-VERSION.tar.gz.sha256` to the
server, and add `--archive "$HOME/atrium-code-VERSION.tar.gz"` as shown above. No
license key is asked for. Contact support if you need these files.

The server still needs Internet access for system packages and development tools.

## If installation fails

If the installer stops before setup begins, it removes the files it extracted.
If it stops during setup, it keeps the installation directory, because that may
contain the configuration and password of a virtual machine that already exists.
Fix the reported problem and run the command it displays to continue.

## Integrity

Releases are downloaded over HTTPS and compared with their SHA-256 checksum. The
checksum detects a damaged or incomplete download. It does not prove who
published an archive, so use `--archive` only with files we sent you.

## Tests

```bash
bash tests/test-bootstrap.sh
```

These tests use a simulated license service and mocked system commands. They do not replace a full installation
on a clean server.

## License

See [LICENSE](LICENSE). Atrium Code is licensed separately under the terms
included in each release.
