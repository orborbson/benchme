# benchme
A simple benchmark script for Linux (`amd64`/`arm64`) and Android Termux (`arm`/`aarch64`). Uses **sysbench** and **7-zip** (bundled in the `.deb` package). Requires Bash.

## Install online
```bash
SU=$([[ -n "${TERMUX_VERSION:-}" ]] || (( EUID == 0 )) || printf sudo); $SU apt-get update && $SU apt-get install -y curl && curl -fsSL -- "https://raw.githubusercontent.com/orborbson/benchme/refs/heads/main/script/benchme.sh" | UPD_DEB=true bash
```

## Install manually via script
```bash
# Download the script
curl -fsSLO -- "https://raw.githubusercontent.com/orborbson/benchme/refs/heads/main/script/benchme.sh"


# Install the latest .deb package

# Linux
sudo bash -- ./benchme.sh --upd-deb

# Termux
bash -- ./benchme.sh --upd-deb
```

## Install manually from .deb
```bash
# Linux
sudo apt update && sudo apt install -y ./benchme*.deb

# Termux
apt-get update && apt-get install -y root-repo && apt-get update && apt-get install -y ./benchme*.deb
```

## Uninstall
```bash
SU=$([[ -n "${TERMUX_VERSION:-}" ]] || (( EUID == 0 )) || printf sudo); $SU apt-get purge -y benchme
```

## Usage
```bash
benchme --help
```

## Sample benchmarks

[orborbson/benchme_logs](https://github.com/orborbson/benchme_logs)
