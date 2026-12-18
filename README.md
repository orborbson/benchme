# benchme
A simple benchmark script for Linux (`amd64`/`arm64`) and Android Termux (`arm`/`aarch64`). Uses **sysbench** and **7-zip** (bundled in the `.deb` package). Requires Bash.

## Install online
```bash
SU=$([[ -n $TERMUX_VERSION ]] || (( EUID == 0 )) || echo sudo); $SU apt-get update && $SU apt-get install -y curl && curl -fsSL "https://raw.githubusercontent.com/orborbson/benchme/refs/heads/master/script/benchme.sh" | bash -s -- --upd-deb
```

## Install manually from downloaded .deb
```bash
# Linux
sudo apt update && sudo apt install -y ./benchme_*.deb

# Termux
apt update && apt install -y root-repo && apt install -y ./benchme_*.deb
```

## Uninstall
```bash
SU=$([[ -n $TERMUX_VERSION ]] || (( EUID == 0 )) || echo sudo); $SU apt-get purge -y benchme
```

## Usage
```bash
benchme --help
```
