# benchme
Simple sysbench and 7-zip benchmark script for Debian-based Linux (amd64/arm64) and Termux (arm/aarch64). Requires Bash.

## Install (online)
```bash
SU=$([[ -n $TERMUX_VERSION ]] || (( EUID == 0 )) || echo sudo); [[ -z $SU ]] || sudo -v && $SU apt-get update && $SU apt-get install -y curl && curl -fsSL "https://raw.githubusercontent.com/orborbson/benchme/refs/heads/master/script/benchme.sh" | $SU bash -s -- --upd-deb
```

## Uninstall
```bash
SU=$([[ -n $TERMUX_VERSION ]] || (( EUID == 0 )) || echo sudo); [[ -z "$SU" ]] || sudo -v && $SU apt-get purge -y benchme
```

## Show help
```bash
benchme --help
```
