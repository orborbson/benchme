#!/usr/bin/env bash
# shellcheck disable=SC1091

set -euo pipefail
export LC_ALL=C.UTF-8
readonly ORIG_PATH="$PATH"
export PATH="${PREFIX:-}/opt/benchme/bin:${PATH}"

readonly UPDATE_SELF_URL="https://raw.githubusercontent.com/orborbson/benchme/refs/heads/master/script/benchme.sh"
readonly UPDATE_DEB_URL="https://github.com/orborbson/benchme/releases/latest/download"

readonly PING_TOKEN="***benchme-ok***"
readonly SYSBENCH_VER_REQ="1.1.0-e0239da"
readonly ZIP_VER_REQ="26.06"
readonly PAD="///////////////"

ORIG_PWD="$PWD"
LOG_FILE=""
HW_NAME=""
TEST_DIR=""

PLATFORM="linux"
THREADS_ALL=""
THREADS_DISK=1
WAKELOCK=false
RUN_DISK=false
RUN_ZIP=false
SYS_BIN=false
CPU_MULTI_TIME=2
SYSBENCH_VER=""
ZIP_VER=""

get_platform() {
	if [[ -n "${TERMUX_VERSION:-}" ]]; then
		PLATFORM="termux"
	else
		PLATFORM="linux"
	fi
}

usage() {
	local sc="${BASH_SOURCE[0]##*/}"
	cat << EOF
A simple benchmark script.

Usage: ${sc} [OPTIONS]

Presets:
  -q, --quick        Default test           [-s 2]
  -f, --full         Full test              [-d -z -s 2]
  -l, --long         Longer full test       [-d -z -s 5]

Test options:
  -d, --disk         Default + disk test    [-d -s 2]
  -z, --zip          Default + 7-zip test   [-z -s 2]
  -s, --stress N     CPU-stress test (N minutes, 0 = off)

Runtime:
  --sys-bin          Use system binaries (skip bundled)

Update:
  --upd-me           Update script only (latest)
  --upd-deb          Update full .deb (overwrites script)

General:
  -h, --help         Display this help

Examples:
  ${sc} -d -z -s 5
  ${sc} --full -s 5
  ${sc} --full --sys-bin
  ${sc} --upd-me
EOF
	exit "${1:-0}"
}

fetch_url() {
	local url out_file allow_http http_code curl_rc
	url="$1"
	out_file="$2"
	allow_http="${3:-https}"
	http_code="000"
	curl_rc=0

	http_code=$(curl -sL --compressed \
		--proto "=${allow_http}" \
		--proto-redir "=${allow_http}" \
		--connect-timeout 10 \
		--max-time 60 \
		--max-redirs 5 \
		-w "%{http_code}" \
		-o "$out_file" \
		"$url") || curl_rc=$?

	if (( curl_rc != 0 )); then
		case "$curl_rc" in
			6)  echo "<error> could not resolve host" >&2 ;;
			7)  echo "<error> server unreachable (connection failed)" >&2 ;;
			28) echo "<error> connection timed out" >&2 ;;
			35|51|60) echo "<error> SSL/TLS handshake or certificate error" >&2 ;;
			*)  echo "<error> download failed (curl exit code: ${curl_rc})" >&2 ;;
		esac
		return 1
	fi

	case "$http_code" in
		200)
			return 0
			;;
		404)
			echo "<error> remote file not found (HTTP 404)" >&2
			return 1
			;;
		000)
			echo "<error> server unreachable (HTTP 000)" >&2
			return 1
			;;
		*)
			echo "<error> download failed (HTTP ${http_code})" >&2
			return 1
			;;
	esac
}

update_self() {
	if [[ -z ${UPDATE_SELF_URL:-} ]]; then
		echo "<warning> online script update is disabled (URL not set)" >&2
		return 1
	fi
	
	cmd_check cmp curl gawk mktemp readlink tr

	local target fn
	target=$(readlink -f -- "${BASH_SOURCE[0]}") || return 1
	fn="${target##*/}"

	if [[ ! -f "$target" ]]; then
		echo "<error> '${fn}' is not a regular file" >&2
		return 1
	fi

	local tmp_dir=""
	if ! tmp_dir=$(mktemp -d -q); then
		echo "<error> create temp dir failed" >&2
		return 1
	fi

	local raw_file="${tmp_dir}/raw.sh"
	local tmp_file="${tmp_dir}/new.sh"
	
	trap '
		rm -rf -- "${tmp_dir:-}" &>/dev/null
		echo "" >&2
		trap - INT RETURN
		exit 130
	' INT
	
	trap '
		rm -rf -- "${tmp_dir:-}" &>/dev/null
		trap - INT RETURN
	' RETURN

	if ! fetch_url "$UPDATE_SELF_URL" "$raw_file" "https"; then
		return 1
	fi

	tr -d '\r' < "$raw_file" > "$tmp_file"

	if [[ ! -s "$tmp_file" ]]; then
		echo "<error> downloaded file is empty" >&2
		return 1
	fi

	if ! gawk 'NR==1 { exit !($0 ~ /^#!\/usr\/bin\/(env )?bash$/) }' "$tmp_file"; then
		echo "<error> not a bash script" >&2
		return 1
	fi

	if ! bash -n "$tmp_file" 2>/dev/null; then
		echo "<error> bash syntax check failed" >&2
		return 1
	fi

	local reply=""
	if ! reply=$(bash "$tmp_file" --ping 2>/dev/null); then
		echo "<error> ping check failed" >&2
		return 1
	fi
	if [[ "$reply" != "$PING_TOKEN" ]]; then
		echo "<error> unexpected ping reply" >&2
		return 1
	fi

	if cmp -s -- "$target" "$tmp_file"; then
		echo ">> '${fn}' is already up to date" >&2
		return 0
	fi

	local ans=""
	read -r -p ">> update '${fn}'? [y/n]: " ans
	if ! [[ "$ans" =~ ^[yYtT]$ ]]; then
		echo ">> update cancelled" >&2
		return 0
	fi

	local target_dir="${target%/*}"
	target_dir="${target_dir:-/}"
	local -a su=()
	if [[ "$PLATFORM" != "termux" ]] && (( EUID != 0 )) && ! [[ -w "$target" && -w "$target_dir" ]]; then
		cmd_check sudo
		su=("sudo")
		if ! "${su[@]}" -p ">> sudo password for %p: " -v; then
			echo "<error> sudo authentication failed" >&2
			return 1
		fi
	fi

	if ! "${su[@]}" chmod --reference="$target" "$tmp_file"; then
		echo "<error> chmod failed" >&2
		return 1
	fi

	if ! "${su[@]}" mv -f -- "$tmp_file" "$target"; then
		echo "<error> replace failed" >&2
		return 1
	fi

	echo ">> updated '${fn}'" >&2
}

update_deb() {
	if [[ -z ${UPDATE_DEB_URL:-} ]]; then
		echo "<warning> online deb update is disabled (URL not set)" >&2
		return 1
	fi

	cmd_check apt-get curl dpkg dpkg-query env mktemp

	local -a su=("sudo")

	if [[ "$PLATFORM" == "termux" ]]; then
		su=()
		if [[ "$(dpkg-query -W -f='${Status}' root-repo 2>/dev/null || true)" != "install ok installed" ]]; then
			echo ">> installing 'root-repo' ..." >&2
			if ! apt-get update -qq >/dev/null \
				|| ! env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq root-repo >/dev/null \
				|| ! apt-get update -qq >/dev/null; then
				echo "<error> 'root-repo' install failed" >&2
				return 1
			fi
		fi
	elif (( EUID == 0 )); then
		su=()
	else
		cmd_check sudo
	fi

	if (( ${#su[@]} > 0 )) && ! "${su[@]}" -p ">> sudo password for %p: " -v; then
		echo "<error> sudo authentication failed" >&2
		return 1
	fi

	local tmp_dir=""
	if ! tmp_dir=$(mktemp -q -d); then
		echo "<error> create temp dir failed" >&2
		return 1
	fi

	trap '
		rm -rf -- "${tmp_dir:-}" &>/dev/null
		trap - INT RETURN
		exit 130
	' INT

	trap '
		rm -rf -- "${tmp_dir:-}" &>/dev/null
		trap - INT RETURN
	' RETURN

	local deb deb_path proto="https"
	deb="benchme_${PLATFORM}_$(dpkg --print-architecture).deb"
	deb_path="${tmp_dir}/${deb}"

	if [[ "$UPDATE_DEB_URL" == http://* ]]; then
		proto="http"
	fi

	echo ">> downloading '${deb}' ..." >&2
	if ! fetch_url "${UPDATE_DEB_URL%/}/${deb}" "$deb_path" "$proto"; then
		return 1
	fi

	if [[ ! -s "$deb_path" ]]; then
		echo "<error> downloaded package is empty" >&2
		return 1
	fi

	chmod a+rX -- "$tmp_dir" "$deb_path" 2>/dev/null || true

	echo ">> installing ..." >&2
	if ! "${su[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --reinstall --allow-downgrades -- "${deb_path}" >/dev/null; then
		echo "<error> package install failed" >&2
		return 1
	fi
	echo ">> installation done" >&2
}

parse_arg() {
	if (( $# == 0 )) || [[ "$1" == "--" ]]; then
		usage 1
	fi
	
	while (( $# > 0 )); do
		case "$1" in
			-h|--help) usage 0 ;;
			--sys-bin) SYS_BIN=true ;;
			--upd-me) update_self; exit $? ;;
			--upd-deb) update_deb; exit $? ;;
			--ping) ping_reply; exit 0 ;;
			-d|--disk) RUN_DISK=true ;;
			-z|--zip) RUN_ZIP=true ;;
			-f|--full) RUN_DISK=true; RUN_ZIP=true; CPU_MULTI_TIME=2 ;;
			-l|--long) RUN_DISK=true; RUN_ZIP=true; CPU_MULTI_TIME=5 ;;
			-q|--quick) RUN_DISK=false; RUN_ZIP=false; CPU_MULTI_TIME=2 ;;
			-s|--stress)
				if (( $# < 2 )); then
					echo "<error> missing value for param '$1'" >&2
					return 1
				fi
				if [[ ! "$2" =~ ^[0-9]+$ ]]; then
					echo "<error> '$2' is not a valid number for param '$1'" >&2
					return 1
				fi
				CPU_MULTI_TIME=$(( 10#$2 ))
				shift 2
				continue
				;;
			--) shift; break ;;
			*) echo "<error> unknown arg '$1'" >&2; return 1 ;;
		esac
		shift
	done
}

cmd_check() {
	local -a miss=() cmd
	
	for cmd in "$@"; do
		if ! command -v "$cmd" &>/dev/null; then
			miss+=( "$cmd" )
		fi
	done

	if (( ${#miss[@]} > 0 )); then
		echo "<error> missing cmd: ${miss[*]}" >&2
		exit 1
	fi
}

pkg_check() {
	local -a pkg=( df find findmnt gawk lscpu nproc paste script sysbench tee tr )

	if [[ "$RUN_ZIP" == "true" ]]; then 
		pkg+=( 7zr )
	fi
	
	if [[ "$PLATFORM" == "termux" ]]; then 
		pkg+=( termux-wake-lock termux-wake-unlock timeout )
	fi
	
	if [[ "$SYS_BIN" == "true" ]]; then
		export PATH="$ORIG_PATH"
	fi
	
	cmd_check "${pkg[@]}"
}

get_hw_name() {
	local hw_name=""

	if [[ -r /boot/dietpi/.hw_model ]]; then
		hw_name=$(. /boot/dietpi/.hw_model 2>/dev/null || true; echo "${G_HW_MODEL_NAME:-}")
	elif [[ "$PLATFORM" == "termux" ]] && command -v getprop &>/dev/null; then
		hw_name=$(getprop ro.product.model 2>/dev/null || true)
		[[ -z "$hw_name" ]] && hw_name=$(getprop ro.vendor.product.model 2>/dev/null || true)
	elif [[ -r /proc/device-tree/model ]]; then
		hw_name=$(tr -d '\0' < /proc/device-tree/model 2>/dev/null || true)
	else
		hw_name=$(lscpu 2>/dev/null | gawk -F':[[:space:]]+' 'tolower($1)~/model name/{print $2; exit}' || true)
	fi

	HW_NAME="${hw_name:-Unknown-device}"
}

set_globals() {
	get_hw_name
	local safe_hw
	safe_hw=$(gawk -v s="$HW_NAME" 'BEGIN {
		s = tolower(s)
		gsub(/[^[:alnum:].-]+/, "_", s)
		gsub(/^_+|_+$/, "", s)
		print (s ? s : "unknown-device")
	}')
	
	LOG_FILE="${ORIG_PWD}/log.${safe_hw}.${PLATFORM}.$(date +%Y%m%d_%H%M%S).txt"
	THREADS_ALL=$(nproc --all)
	
	if [[ "$RUN_DISK" == "true" ]] && ! TEST_DIR=$(mktemp -q -d -p "${ORIG_PWD}" .benchme.XXXXXX); then
		echo "<error> create temp dir for disk test failed" >&2
		exit 1
	fi

	local ret=0
	SYSBENCH_VER="$(sysbench --version 2>/dev/null \
		| gawk 'tolower($1)~/^sysbench/{ver=$2; exit} END{print(ver != "" ? ver : "n/a")}')" \
		|| ret=$?

	if (( ret != 0 )); then
		echo "<error> sysbench (code: ${ret})" >&2
		exit 1
	fi
	
	ret=0
	if [[ "$RUN_ZIP" == "true" ]]; then
		ZIP_VER="$(7zr --help 2>/dev/null \
		| gawk 'tolower($1)~/^7-zip/{ver=$3; exit} END{print(ver != "" ? ver : "n/a")}')" \
		|| ret=$?
		
		if (( ret != 0 )); then
			echo "<error> 7zr (code: ${ret})" >&2
			exit 1
		fi
	fi

	if [[ "$SYS_BIN" == "true" ]]; then
		return 0
	fi
	
	if [[ "$SYSBENCH_VER" != "$SYSBENCH_VER_REQ" ]]; then
		echo "<error> sysbench version '${SYSBENCH_VER_REQ}' required (found: '${SYSBENCH_VER:-n/a}')" >&2
		exit 1
	fi
	
	if [[ "$RUN_ZIP" == "true" ]] && [[ "$ZIP_VER" != "$ZIP_VER_REQ" ]]; then
		echo "<error> 7zr version '${ZIP_VER_REQ}' required (found: '${ZIP_VER:-n/a}')" >&2
		exit 1
	fi
}

sys_info() {
	local os_name=""

	if [[ -r /boot/dietpi/.version ]]; then
		os_name=$(
			. /boot/dietpi/.version 2>/dev/null || true
			. /etc/os-release 2>/dev/null || true
			echo "DietPi v${G_DIETPI_VERSION_CORE:-?}.${G_DIETPI_VERSION_SUB:-?}.${G_DIETPI_VERSION_RC:-?} (${VERSION_CODENAME:-Linux})"
		)
	elif [[ "$PLATFORM" == "termux" ]]; then
		os_name="Android $(getprop ro.build.version.release 2>/dev/null || echo "?") (Termux ${TERMUX_VERSION:-?})"
	elif [[ -r /etc/os-release ]]; then
		os_name=$(. /etc/os-release 2>/dev/null || true; echo "${PRETTY_NAME:-${NAME:-Linux}}")
	else
		os_name="$(uname -s) $(uname -r)"
	fi

	echo "# PKG: sysbench v${SYSBENCH_VER}${ZIP_VER:+ | 7-zip v$ZIP_VER}"
	echo "# SYS: ${HW_NAME} | ${os_name:-Linux}"
	echo "# KERNEL: $(uname -r) ($(uname -m)) | DPKG: $(dpkg --print-architecture 2>/dev/null || echo 'n/a')"

	gawk '
		BEGIN{has_avail=0}
		{key=tolower($1)}
		key=="memtotal:"{tot=$2/1024}
		key=="memavailable:"{avail=$2/1024;has_avail=1}
		key=="memfree:"{free=$2/1024}
		key=="buffers:"{buf=$2/1024}
		key=="cached:"{cached=$2/1024}
		key=="sreclaimable:"{srecl=$2/1024}
		key=="shmem:"{shmem=$2/1024}
		END{
			if(!has_avail)avail=free+buf+cached+srecl-shmem
			if(tot)printf "# RAM: %.0fMiB total | %.0fMiB free\n",tot,avail
		}
	' /proc/meminfo 2>/dev/null || true


	local mnt="" fstype="" dev="" slave=""
	mnt=$(findmnt -no TARGET -T "$ORIG_PWD" 2>/dev/null || true)
	fstype=$(findmnt -no FSTYPE -T "$ORIG_PWD" 2>/dev/null || true)
	dev=$(df -Ph "$ORIG_PWD" 2>/dev/null | gawk 'NR==2 {print $1; exit}' || true)

	if [[ "${dev##*/}" == dm-* && -d "/sys/block/${dev##*/}/slaves" ]]; then
		slave=$(find "/sys/block/${dev##*/}/slaves" -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null | paste -sd, - || true)
	fi

	df -Ph "$ORIG_PWD" 2>/dev/null | gawk -v m="$mnt" -v f="$fstype" -v s="$slave" '
		NR==2 {
			disk = $1 (s ? " (" s ")" : "") (f ? " | FS: " f : "")
			printf "# DISK: %s\n# SPACE: %siB total | %siB used (%s) | %siB free\n# MOUNT: %s\n", disk, $2, $3, $5, $4, (m ? m : $6)
			exit
		}
	' || true
}

header() {
	echo -e "\n\n${PAD} ${1:-???} ${PAD}\n"
}

bench() {
	sleep 1
	local cmd
	printf -v cmd '%q ' sysbench "$@"
	SHELL="$BASH" script -qefc "$cmd" /dev/null </dev/null |
		gawk '{ sub(/\r$/, "") }
		      /^[Rr]unning/ { start=1 }
		      start || /^(FATAL|ERROR):/ { print; fflush() }' ||
		echo ">> warning: test failed" >&2
}

cpu_single_test() {
	header "CPU: SINGLE-CORE"
	bench cpu \
		--cpu-max-prime=10000 \
		--threads=1 \
		--report-interval=5 \
		--time=31 \
		--warmup-time=5 \
		run
}

cpu_multi_test() {
	local t="${CPU_MULTI_TIME:-0}"
	if (( t == 0 )); then return 0; else t="$(( t * 60 + 1 ))"; fi
	header "CPU: ALL-CORE & STRESS"
	bench cpu \
		--cpu-max-prime=10000 \
		--threads="$THREADS_ALL" \
		--report-interval=5 \
		--time="$t" \
		--warmup-time=5 \
		run
}

ramf() {
	bench memory \
		--memory-block-size="$3" \
		--memory-total-size=100T \
		--memory-scope=local \
		--memory-access-mode="$1" \
		--threads="$THREADS_ALL" \
		--time=10 \
		--memory-oper="$2" \
		run
}

ram_test() {
	local seq_blk="32M" rnd_blk="16M"
	header "RAM: RANDOM READ"; ramf rnd read  "$rnd_blk"
	header "RAM: RANDOM WRITE"; ramf rnd write "$rnd_blk"
	header "RAM: SEQ READ"; ramf seq read  "$seq_blk"
	header "RAM: SEQ WRITE"; ramf seq write "$seq_blk"
}

disk_test() {
	if [[ "$RUN_DISK" != "true" ]]; then return 0; fi
	local time_rnd=10 time_seq=10 sizef=512 file_num=8 \
		avail_kb="" need_kb=""

	avail_kb=$(df -Pk "$ORIG_PWD" 2>/dev/null | gawk 'NR==2 {print $4; exit}' || echo 0)
	need_kb=$(( sizef * 1024 + 32 * 1024 ))

	if (( avail_kb < need_kb )); then
		echo "<error> insufficient disk space (need $(( need_kb / 1024 )) MiB free)" >&2
		return 0
	fi

	(
		if ! cd "$TEST_DIR" &>/dev/null; then
			echo "<error> directory not accessible '$TEST_DIR'" >&2
			exit 0
		fi

		local -a direct_flag=(--file-extra-flags=direct)
		local fsync_end="off"

		if ! sysbench fileio \
			--file-total-size=1M \
			--file-num=1 \
			--file-test-mode=seqwr \
			--file-extra-flags=direct \
			--events=1 \
			run &>/dev/null
		then
			direct_flag=()
			fsync_end="on"
			echo ">> O_DIRECT not supported, using buffered I/O with fsync-end=on" >&2
		fi
		rm -f -- test_file.* &>/dev/null || true

		sizef="${sizef}M"
		header "DISK: PREPARING FILES"
		if ! sysbench fileio \
			--file-total-size="$sizef" \
			--file-num="$file_num" \
			prepare &>/dev/null
		then
			echo "<error> fileio prepare failed" >&2
			exit 0
		fi
		echo "Done (${sizef}iB in ${file_num} files)"

		header "DISK: RANDOM R/W"
		bench fileio \
			--file-total-size="$sizef" \
			--file-num="$file_num" \
			--file-test-mode=rndrw \
			--file-block-size=4K \
			--threads="$THREADS_DISK" \
			"${direct_flag[@]}" \
			--file-fsync-freq=0 \
			--file-fsync-end="$fsync_end" \
			--time="$time_rnd" \
			--events=0 \
			run

		header "DISK: SEQ READ"
		bench fileio \
			--file-total-size="$sizef" \
			--file-num="$file_num" \
			--file-test-mode=seqrd \
			--file-block-size=1M \
			--threads="$THREADS_DISK" \
			"${direct_flag[@]}" \
			--file-fsync-freq=0 \
			--file-fsync-end="$fsync_end" \
			--time="$time_seq" \
			--events=0 \
			run

		header "DISK: SEQ REWRITE"
		bench fileio \
			--file-total-size="$sizef" \
			--file-num="$file_num" \
			--file-test-mode=seqrewr \
			--file-block-size=1M \
			--threads="$THREADS_DISK" \
			"${direct_flag[@]}" \
			--file-fsync-freq=0 \
			--file-fsync-end="$fsync_end" \
			--time="$time_seq" \
			--events=0 \
			run
	)
}

zip_test() {
	if [[ "$RUN_ZIP" != "true" ]]; then return 0; fi

	_run_zip() {
	header "7-ZIP: $1"
	sleep 1
	script -qefc "7zr b 2 -md20 ${2:-}" /dev/null </dev/null |
		gawk '{ sub(/\r$/, "") }
		      tolower($0) ~ /^1t cpu freq/ { start=1 }
		      start { print; fflush() }' ||
		echo ">> warning: 7-zip test failed" >&2
	}

	_run_zip "SINGLE-CORE" "-mmt1"
	_run_zip "ALL-CORE" "-mmt=on"
}

summary() {
	sleep 1
	header "SYSBENCH SUMMARY"

	gawk -v p="$PAD" -v cmt="$CPU_MULTI_TIME" -v ta="$THREADS_ALL" -v td="$THREADS_DISK" -v rd="$RUN_DISK" '
	function parse_disk(line, out, m) {
		if (match(line, /IOPS=([0-9.]+)[[:space:]]+([0-9.]+)[[:space:]]+([KMG]?iB\/s)/, m)) {
			out["val"] = m[2]
			out["unit"] = m[3]
			out["extra"] = sprintf("(%s IOPS)", m[1])
		}
	}

	function row(dev, mode, thr, val, unit, extra) {
		if (val == "") {
			printf "%-4s  %-11s  %4s : %9s\n", dev, mode, thr, "-"
			return
		}
		if (extra != "") {
			printf "%-4s  %-11s  %4s : %9s %-5s  %s\n", dev, mode, thr, val, unit, extra
			return
		}
		printf "%-4s  %-11s  %4s : %9s %-5s\n", dev, mode, thr, val, unit
	}

	index($0, p) == 1 {
		if ($0 ~ /CPU: SINGLE-CORE/) sec = "CPU_SINGLE"
		else if ($0 ~ /CPU: ALL-CORE/) sec = "CPU_MULTI"
		else if ($0 ~ /RAM: RANDOM READ/) sec = "RAM_RND_R"
		else if ($0 ~ /RAM: RANDOM WRITE/) sec = "RAM_RND_W"
		else if ($0 ~ /RAM: SEQ READ/) sec = "RAM_SEQ_R"
		else if ($0 ~ /RAM: SEQ WRITE/) sec = "RAM_SEQ_W"
		else if ($0 ~ /DISK: RANDOM/) sec = "DISK_RND"
		else if ($0 ~ /DISK: SEQ READ/) sec = "DISK_SEQ_R"
		else if ($0 ~ /DISK: SEQ REWRITE/) sec = "DISK_SEQ_W"
		else sec = ""
		next
	}

	NF == 0 || sec == "" { next }

	sec == "CPU_SINGLE" && /events per second:/ { cpu_single = $NF; next }
	sec == "CPU_MULTI" && /events per second:/ { cpu_multi = $NF; next }

	sec ~ /^RAM_/ && /transferred/ {
		if (match($0, /\(([0-9.]+) ([KMG]?iB)\/sec\)/, m)) {
			ram_val[sec] = m[1]
			ram_unit[sec] = m[2] "/s"
		}
		next
	}

	sec == "DISK_RND" && /^[[:space:]]*read:/ { parse_disk($0, disk_rnd_r); next }
	sec == "DISK_RND" && /^[[:space:]]*write:/ { parse_disk($0, disk_rnd_w); next }
	sec == "DISK_SEQ_R" && /^[[:space:]]*read:/ { parse_disk($0, disk_seq_r); next }
	sec == "DISK_SEQ_W" && /^[[:space:]]*write:/ { parse_disk($0, disk_seq_w); next }

	END {
		row("CPU", "single", "1T", cpu_single, "EPS")
		if (cmt > 0) {
			row("CPU", "all", ta "T", cpu_multi, "EPS")
		}
		row("RAM", "rnd read", ta "T", ram_val["RAM_RND_R"], ram_unit["RAM_RND_R"])
		row("RAM", "rnd write", ta "T", ram_val["RAM_RND_W"], ram_unit["RAM_RND_W"])
		row("RAM", "seq read", ta "T", ram_val["RAM_SEQ_R"], ram_unit["RAM_SEQ_R"])
		row("RAM", "seq write", ta "T", ram_val["RAM_SEQ_W"], ram_unit["RAM_SEQ_W"])
		if (rd == "true") {
			row("DISK", "rnd read", td "T", disk_rnd_r["val"], disk_rnd_r["unit"], disk_rnd_r["extra"])
			row("DISK", "rnd write", td "T", disk_rnd_w["val"], disk_rnd_w["unit"], disk_rnd_w["extra"])
			row("DISK", "seq read", td "T", disk_seq_r["val"], disk_seq_r["unit"], disk_seq_r["extra"])
			row("DISK", "seq rewrite", td "T", disk_seq_w["val"], disk_seq_w["unit"], disk_seq_w["extra"])
		}
	}
	' "$1"
}

wake_lock() {
	if [[ "$PLATFORM" == "termux" ]] && timeout 3s termux-wake-lock; then
		WAKELOCK=true
	fi &>/dev/null
}

wake_unlock() {
	if [[ "$PLATFORM" == "termux" ]] && [[ "$WAKELOCK" == "true" ]]; then
		local i
		for (( i=0; i<3; i++ )); do
			timeout 3s termux-wake-unlock || true
		done
		WAKELOCK=false
	fi &>/dev/null
}

check_log() {
	if touch "$LOG_FILE" &>/dev/null; then
		rm -f -- "$LOG_FILE" &>/dev/null || true
	else
		echo "<error> cannot write log to '$ORIG_PWD'" >&2
		exit 1
	fi
}

cleanup() {
	local exit_code=$?
	trap '' INT TERM HUP
	set +e
	
	if [[ -n "$TEST_DIR" && -d "$TEST_DIR" ]]; then
		rm -rf -- "$TEST_DIR" || true
	fi &>/dev/null
	
	wake_unlock
	echo "" >&2
	exit "$exit_code"
}

sysbench_test() {
	sys_info
	cpu_single_test
	ram_test
	disk_test
	cpu_multi_test
}

ping_reply() {
	echo "$PING_TOKEN"
}

get_platform
parse_arg "$@"
pkg_check
set_globals
check_log

trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
trap cleanup EXIT

wake_lock
sysbench_test 2>&1 | tee "$LOG_FILE"
summary "$LOG_FILE" | tee -a "$LOG_FILE"
zip_test 2>&1 | tee -a "$LOG_FILE"
