#!/usr/bin/env bash
# shellcheck disable=SC1091

set -euo pipefail
shopt -s inherit_errexit
export LC_ALL=C.UTF-8

BIN_ROOT=""

readonly UPDATE_SELF_URL="https://raw.githubusercontent.com/orborbson/benchme/refs/heads/main/script/benchme.sh"
readonly UPDATE_DEB_URL="https://github.com/orborbson/benchme/releases/latest/download"

readonly PING_TOKEN="***benchme-ok***"
readonly SYSBENCH_VER_REQ="1.1.0-e0239da"
readonly ZIP_VER_REQ="26.06"
readonly PAD="///////////////"

readonly CPU_MULTI_TIME_DEFAULT=2
readonly CPU_MULTI_TIME_LONGER=5
readonly THREADS_DISK=1

readonly ZIP_SINGLE_TIME_EST=60
readonly ZIP_ALL_TIME_EST=75

ORIG_PWD="${PWD}"
LOG_FILE=""
HW_NAME=""
TEST_DIR=""

PLATFORM="linux"
THREADS_ALL=""
WAKELOCK=false
RUN_DISK=false
RUN_ZIP=false
CPU_MULTI_TIME="${CPU_MULTI_TIME_DEFAULT}"
SYSBENCH_VER=""
ZIP_VER=""

SHOW_BAR=true
PB_FD=""
PB_PID=""
declare -A PB_EST=()

# --- setup and arguments ---

setup_path() {
	if [[ -n "${TERMUX_VERSION:-}" ]]; then
		BIN_ROOT="${PREFIX:-}"
	fi
	export PATH="${BIN_ROOT}/opt/benchme/bin:${PATH}"
}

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

Usage: ${sc} <TEST> [MODIFIERS]

Tests:
  -q, --quick        Default test           (-s ${CPU_MULTI_TIME_DEFAULT})
  -f, --full         Full test              (-s ${CPU_MULTI_TIME_DEFAULT} -d -z)
  -l, --long         Longer full test       (-s ${CPU_MULTI_TIME_LONGER} -d -z)
  -d, --disk         Default + disk test    (-s ${CPU_MULTI_TIME_DEFAULT} -d)
  -z, --zip          Default + 7-zip test   (-s ${CPU_MULTI_TIME_DEFAULT} -z)

Modifiers:
  -s, --stress N     Override CPU stress: N min (0 = off)
  -n, --no-bar       Disable the progress bar

Update:
  --upd-self         Update script only (latest)
  --upd-deb          Update full .deb (overwrites script)
  --upd-all          Update full .deb + latest script

General:
  -h, --help         Display this help

Examples:
  ${sc} -d -z -s 3
  ${sc} -s 5 -f -n
  ${sc} --full -s 10

Environment:
  UPD_DEB=true       Same as --upd-deb
  
Examples:
  UPD_DEB=true ${sc}
EOF
	exit "${1:-0}"
}

parse_arg() {
	if (( ${#} == 0 )) || [[ "${1}" == "--" ]]; then
		usage 1
	fi

	local stress_val="" has_test=false
	while (( ${#} > 0 )); do
		case "${1}" in
			-h|--help) usage 0 ;;
			--upd-self) update_self; exit ${?} ;;
			--upd-deb) update_deb; exit ${?} ;;
			--upd-all) update_all; exit ${?} ;;
			--ping) ping_reply; exit 0 ;;
			-n|--no-bar) SHOW_BAR=false ;;
			-d|--disk) RUN_DISK=true; has_test=true ;;
			-z|--zip) RUN_ZIP=true; has_test=true ;;
			-f|--full) RUN_DISK=true; RUN_ZIP=true; CPU_MULTI_TIME="${CPU_MULTI_TIME_DEFAULT}"; has_test=true ;;
			-l|--long) RUN_DISK=true; RUN_ZIP=true; CPU_MULTI_TIME="${CPU_MULTI_TIME_LONGER}"; has_test=true ;;
			-q|--quick) CPU_MULTI_TIME="${CPU_MULTI_TIME_DEFAULT}"; has_test=true ;;
			-s|--stress)
				if (( ${#} < 2 )); then
					printf '%s\n' "<error> missing value for param '${1}'" >&2
					return 1
				fi
				if [[ ! "${2}" =~ ^[0-9]+$ ]]; then
					printf '%s\n' "<error> '${2}' is not a valid number for param '${1}'" >&2
					return 1
				fi
				stress_val=$(( 10#${2} ))
				shift 2
				continue
				;;
			--) shift; break ;;
			*) printf '%s\n' "<error> unknown arg '${1}'" >&2; return 1 ;;
		esac
		shift
	done

	if [[ "${has_test}" != "true" ]]; then
		printf '%s\n' "<error> missing test option (use -q, -f, -l, -d, -z)" >&2
		return 1
	fi

	if [[ -n "${stress_val}" ]]; then
		CPU_MULTI_TIME="${stress_val}"
	fi
}

# --- checks ---

cmd_check() {
	local -a miss=() cmd
	
	for cmd in "${@}"; do
		if ! command -v "${cmd}" &>/dev/null; then
			miss+=( "${cmd}" )
		fi
	done

	if (( ${#miss[@]} > 0 )); then
		printf '%s\n' "<error> missing cmd: ${miss[*]}" >&2
		exit 1
	fi
}

pkg_check() {
	local -a pkg=( df find findmnt gawk lscpu nproc paste sysbench tr )

	if [[ "${RUN_ZIP}" == "true" ]]; then 
		pkg+=( 7zr )
	fi
	
	if [[ "${PLATFORM}" == "termux" ]]; then 
		pkg+=( termux-wake-lock termux-wake-unlock timeout )
	fi
	
	cmd_check "${pkg[@]}"
}

check_log() {
	if touch "${LOG_FILE}" &>/dev/null; then
		rm -f -- "${LOG_FILE}" &>/dev/null || true
	else
		printf '%s\n' "<error> cannot write log to '${ORIG_PWD}'" >&2
		exit 1
	fi
}

check_errors() {
	local err_count
	err_count=$(gawk '/^<error>/ { n++ } END { print n + 0 }' "${LOG_FILE}")
	if (( err_count > 0 )); then
		local msg="<error> finished with ${err_count} error(s)"
		printf '%s\n' "${msg}" >> "${LOG_FILE}"
		printf '%s\n' "${msg}" >&2
		exit 1
	fi
}

# --- update ---

fetch_url() {
	local url="${1}" out_file="${2}" http_code="000" curl_rc=0

	http_code=$(curl -sL --compressed \
		--proto "=https" \
		--proto-redir "=https" \
		--connect-timeout 10 \
		--max-time 60 \
		--max-redirs 5 \
		-w "%{http_code}" \
		-o "${out_file}" \
		"${url}") || curl_rc=${?}

	if (( curl_rc != 0 )); then
		case "${curl_rc}" in
			6)  printf '%s\n' "<error> could not resolve host" >&2 ;;
			7)  printf '%s\n' "<error> server unreachable (connection failed)" >&2 ;;
			28) printf '%s\n' "<error> connection timed out" >&2 ;;
			35|51|60) printf '%s\n' "<error> SSL/TLS handshake or certificate error" >&2 ;;
			*)  printf '%s\n' "<error> download failed (curl exit code: ${curl_rc})" >&2 ;;
		esac
		return 1
	fi

	case "${http_code}" in
		200)
			return 0
			;;
		404)
			printf '%s\n' "<error> remote file not found (HTTP 404)" >&2
			return 1
			;;
		000)
			printf '%s\n' "<error> server unreachable (HTTP 000)" >&2
			return 1
			;;
		*)
			printf '%s\n' "<error> download failed (HTTP ${http_code})" >&2
			return 1
			;;
	esac
}

update_self() {
	if [[ -z ${UPDATE_SELF_URL:-} ]]; then
		printf '%s\n' "<warning> online script update is disabled (URL not set)" >&2
		return 1
	fi
	
	cmd_check cmp curl gawk mktemp readlink tr

	local target fn
	target=$(readlink -f -- "${BASH_SOURCE[0]}") || return 1
	fn="${target##*/}"

	if [[ ! -f "${target}" ]]; then
		printf '%s\n' "<error> '${fn}' is not a regular file" >&2
		return 1
	fi

	local tmp_dir
	if ! tmp_dir=$(mktemp -d -q); then
		printf '%s\n' "<error> create temp dir failed" >&2
		return 1
	fi

	local raw_file="${tmp_dir}/raw.sh"
	local tmp_file="${tmp_dir}/new.sh"
	
	trap '
		rm -rf -- "${tmp_dir:-}" &>/dev/null
		printf "\n" >&2
		trap - INT RETURN
		exit 130
	' INT
	
	trap '
		rm -rf -- "${tmp_dir:-}" &>/dev/null
		trap - INT RETURN
	' RETURN

	# shellcheck disable=SC2310
	if ! fetch_url "${UPDATE_SELF_URL}" "${raw_file}"; then
		return 1
	fi

	tr -d '\r' < "${raw_file}" > "${tmp_file}"

	if [[ ! -s "${tmp_file}" ]]; then
		printf '%s\n' "<error> downloaded file is empty" >&2
		return 1
	fi

	if ! gawk 'NR==1 { exit !($0 ~ /^#!\/usr\/bin\/(env )?bash$/) }' "${tmp_file}"; then
		printf '%s\n' "<error> not a bash script" >&2
		return 1
	fi

	if ! bash -n "${tmp_file}" 2>/dev/null; then
		printf '%s\n' "<error> bash syntax check failed" >&2
		return 1
	fi

	local reply
	if ! reply=$(bash "${tmp_file}" --ping 2>/dev/null); then
		printf '%s\n' "<error> ping check failed" >&2
		return 1
	fi
	if [[ "${reply}" != "${PING_TOKEN}" ]]; then
		printf '%s\n' "<error> unexpected ping reply" >&2
		return 1
	fi

	if cmp -s -- "${target}" "${tmp_file}"; then
		printf '%s\n' ">> '${fn}' is already up to date" >&2
		return 0
	fi

	local ans=""
	read -r -p ">> update '${fn}'? [y/n]: " ans
	if ! [[ "${ans}" =~ ^[yYtT]$ ]]; then
		printf '%s\n' ">> update cancelled" >&2
		return 0
	fi

	local target_dir="${target%/*}"
	target_dir="${target_dir:-/}"
	local -a su=()
	if [[ "${PLATFORM}" != "termux" ]] && (( EUID != 0 )) && ! [[ -w "${target}" && -w "${target_dir}" ]]; then
		cmd_check sudo
		su=("sudo")
		if ! "${su[@]}" -p "## SUDO password for '%p': " -v; then
			printf '%s\n' "<error> SUDO authentication failed" >&2
			return 1
		fi
	fi

	if ! "${su[@]}" chmod --reference="${target}" "${tmp_file}"; then
		printf '%s\n' "<error> chmod failed" >&2
		return 1
	fi

	if ! "${su[@]}" mv -f -- "${tmp_file}" "${target}"; then
		printf '%s\n' "<error> replace failed" >&2
		return 1
	fi

	printf '%s\n' ">> updated '${fn}'" >&2
}

update_deb() {
	if [[ -z ${UPDATE_DEB_URL:-} ]]; then
		printf '%s\n' "<warning> online deb update is disabled (URL not set)" >&2
		return 1
	fi

	cmd_check apt-get curl dpkg dpkg-query env mktemp

	local -a su=("sudo")

	if [[ "${PLATFORM}" == "termux" ]]; then
		su=()
		if [[ "$(dpkg-query -W -f='${Status}' root-repo 2>/dev/null || true)" != "install ok installed" ]]; then
			printf '%s\n' ">> installing 'root-repo' ..." >&2
			if ! apt-get update -qq >/dev/null ||
				! env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq root-repo >/dev/null ||
				! apt-get update -qq >/dev/null
			then
				printf '%s\n' "<error> 'root-repo' install failed" >&2
				return 1
			fi
		fi
	elif (( EUID == 0 )); then
		su=()
	else
		cmd_check sudo
	fi

	if (( ${#su[@]} > 0 )) && ! "${su[@]}" -p "## SUDO password for '%p': " -v; then
		printf '%s\n' "<error> SUDO authentication failed" >&2
		return 1
	fi

	local tmp_dir
	if ! tmp_dir=$(mktemp -q -d); then
		printf '%s\n' "<error> create temp dir failed" >&2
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

	local arch deb deb_path
	arch=$(dpkg --print-architecture)
	deb="benchme_${PLATFORM}_${arch}.deb"
	deb_path="${tmp_dir}/${deb}"

	printf '%s\n' ">> downloading '${deb}' ..." >&2
	
	# shellcheck disable=SC2310
	if ! fetch_url "${UPDATE_DEB_URL%/}/${deb}" "${deb_path}"; then
		return 1
	fi

	if [[ ! -s "${deb_path}" ]]; then
		printf '%s\n' "<error> downloaded package is empty" >&2
		return 1
	fi

	chmod a+rX -- "${tmp_dir}" "${deb_path}" 2>/dev/null || true

	printf '%s\n' ">> installing ..." >&2
	if ! "${su[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y \
		-qq --reinstall --allow-downgrades -- "${deb_path}" >/dev/null
	then
		printf '%s\n' "<error> package install failed" >&2
		return 1
	fi
	printf '%s\n' ">> installation done" >&2
}

update_all() {
	update_deb
	update_self
}

# --- system info ---

get_hw_name() {
	local hw_name=""

	if [[ -r /boot/dietpi/.hw_model ]]; then
		hw_name=$(. /boot/dietpi/.hw_model 2>/dev/null || true; printf '%s\n' "${G_HW_MODEL_NAME:-}")
	elif [[ "${PLATFORM}" == "termux" ]] && command -v getprop &>/dev/null; then
		hw_name=$(getprop ro.product.model 2>/dev/null || true)
		[[ -z "${hw_name}" ]] && hw_name=$(getprop ro.vendor.product.model 2>/dev/null || true)
	elif [[ -r /proc/device-tree/model ]]; then
		hw_name=$(tr -d '\0' < /proc/device-tree/model 2>/dev/null || true)
	else
		hw_name=$(lscpu 2>/dev/null | gawk -F':[[:space:]]+' '!found && tolower($1)~/model name/{print $2; found=1}' || true)
	fi

	HW_NAME="${hw_name:-Unknown-device}"
}

set_globals() {
	get_hw_name
	
	local safe_hw	
	safe_hw=$(gawk -v s="${HW_NAME}" 'BEGIN {
		s = tolower(s)
		gsub(/[^[:alnum:].-]+/, "_", s)
		gsub(/^_+|_+$/, "", s)
		print (s ? s : "unknown-device")
	}')
	
	LOG_FILE="${ORIG_PWD}/log.${safe_hw}.${PLATFORM}.$(date +%Y%m%d_%H%M%S).txt"
	THREADS_ALL=$(nproc --all)
	
	if [[ "${RUN_DISK}" == "true" ]] && ! TEST_DIR=$(mktemp -q -d -p "${ORIG_PWD}" .benchme.XXXXXX); then
		printf '%s\n' "<error> create temp dir for disk test failed" >&2
		exit 1
	fi

	local rc=0
	SYSBENCH_VER="$(sysbench --version 2>/dev/null | 
		gawk '!found && tolower($1)~/^sysbench/{print $2; found=1}')" || 
		rc=${?}

	if (( rc != 0 )); then
		printf '%s\n' "<error> sysbench (code: ${rc})" >&2
		exit 1
	fi
	
	if [[ "${SYSBENCH_VER}" != "${SYSBENCH_VER_REQ}" ]]; then
		printf '%s\n' "<error> sysbench version '${SYSBENCH_VER_REQ}' required (found: '${SYSBENCH_VER:-n/a}')" >&2
		exit 1
	fi
	
	rc=0
	if [[ "${RUN_ZIP}" == "true" ]]; then
		ZIP_VER="$(7zr --help 2>/dev/null | 
		gawk '!found && tolower($1)~/^7-zip/{print $3; found=1}')" || 
		rc=${?}
		
		if (( rc != 0 )); then
			printf '%s\n' "<error> 7zr (code: ${rc})" >&2
			exit 1
		fi
		
		if [[ "${ZIP_VER}" != "${ZIP_VER_REQ}" ]]; then
			printf '%s\n' "<error> 7zr version '${ZIP_VER_REQ}' required (found: '${ZIP_VER:-n/a}')" >&2
			exit 1
		fi
	fi
}

sys_info() {
	local os_name="" kern_s kern_r kern_m dpkg_arch

	progress_step "SYSTEM INFO"

	kern_s=$(uname -s 2>/dev/null) || kern_s="?"
	kern_r=$(uname -r 2>/dev/null) || kern_r="?"
	kern_m=$(uname -m 2>/dev/null) || kern_m="?"
	dpkg_arch=$(dpkg --print-architecture 2>/dev/null) || dpkg_arch="n/a"

	if [[ -r /boot/dietpi/.version ]]; then
		os_name=$(
			. /boot/dietpi/.version 2>/dev/null || true
			. /etc/os-release 2>/dev/null || true
			printf '%s\n' "DietPi v${G_DIETPI_VERSION_CORE:-?}.${G_DIETPI_VERSION_SUB:-?}.${G_DIETPI_VERSION_RC:-?} (${VERSION_CODENAME:-Linux})"
		)
	elif [[ "${PLATFORM}" == "termux" ]]; then
		local android_ver
		android_ver=$(getprop ro.build.version.release 2>/dev/null) || android_ver="?"
		os_name="Android ${android_ver} (Termux ${TERMUX_VERSION:-?})"
	elif [[ -r /etc/os-release ]]; then
		os_name=$(. /etc/os-release 2>/dev/null || true; printf '%s\n' "${PRETTY_NAME:-${NAME:-Linux}}")
	else
		os_name="${kern_s} ${kern_r}"
	fi

	printf '%s\n' "# PKG: sysbench ${SYSBENCH_VER}${ZIP_VER:+ | 7-zip ${ZIP_VER}}"
	printf '%s\n' "# SYS: ${HW_NAME} | ${os_name:-Linux}"
	printf '%s\n' "# KERNEL: ${kern_r} (${kern_m}) | DPKG: ${dpkg_arch}"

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


	local mnt fstype dev slave=""
	mnt=$(findmnt -no TARGET -T "${ORIG_PWD}" 2>/dev/null || true)
	fstype=$(findmnt -no FSTYPE -T "${ORIG_PWD}" 2>/dev/null || true)
	dev=$(df -Ph "${ORIG_PWD}" 2>/dev/null | gawk 'NR==2 {print $1}' || true)

	if [[ "${dev##*/}" == dm-* && -d "/sys/block/${dev##*/}/slaves" ]]; then
		slave=$(find "/sys/block/${dev##*/}/slaves" -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null | paste -sd, - || true)
	fi

	df -Ph "${ORIG_PWD}" 2>/dev/null | gawk -v m="${mnt}" -v f="${fstype}" -v s="${slave}" '
		NR==2 {
			disk = $1 (s ? " (" s ")" : "") (f ? " | FS: " f : "")
			printf "# DISK: %s\n# SPACE: %siB total | %siB used (%s) | %siB free\n# MOUNT: %s\n", disk, $2, $3, $5, $4, (m ? m : $6)
		}
	' || true
}

# --- progress bar ---

progress_plan() {
	PB_EST=(
		["SYSTEM INFO"]=1
		["CPU: SINGLE-CORE"]=36
		["RAM: RANDOM READ"]=10
		["RAM: RANDOM WRITE"]=10
		["RAM: SEQ READ"]=10
		["RAM: SEQ WRITE"]=10
	)
	if [[ "${RUN_DISK}" == "true" ]]; then
		PB_EST["DISK: PREPARING FILES"]=5
		PB_EST["DISK: RANDOM R/W"]=11
		PB_EST["DISK: SEQ READ"]=11
		PB_EST["DISK: SEQ REWRITE"]=11
	fi
	if (( CPU_MULTI_TIME > 0 )); then
		PB_EST["CPU: ALL-CORE & STRESS"]=$(( CPU_MULTI_TIME * 60 + 6 ))
	fi
	if [[ "${RUN_ZIP}" == "true" ]]; then
		PB_EST["7-ZIP: SINGLE-CORE"]=${ZIP_SINGLE_TIME_EST}
		PB_EST["7-ZIP: ALL-CORE"]=${ZIP_ALL_TIME_EST}
	fi
}

progress_step() {
	[[ -n "${PB_FD}" ]] || return 0
	printf '%s|%s\n' "${1}" "${PB_EST[${1}]:-1}" >&"${PB_FD}"
}

progress_render() {
	set +e
	local total_ms="${1}" tests="${2}" num=0 tag="" rows=0 cols=0 resized=0
	local title="" est="" line="" prev="" t="" now=0
	local start=0 est_ms=0 done_ms=0 shown=0 target=0 el=0 over=0
	local width=0 eighths=0 full=0 rest=0 pct=0 bar="" info=""
	local blocks="" shades=""
	local -a part=( "" "▏" "▎" "▍" "▌" "▋" "▊" "▉" )
	printf -v blocks '%60s' ''; shades="${blocks// /░}"; blocks="${blocks// /█}"

	exec {out}>/dev/tty || exit 0

	area_set() {
		read -r rows cols < <(stty size </dev/tty 2>/dev/null || true)
		(( rows > 0 )) || rows=24
		(( cols > 0 )) || cols=80
		printf '\n\n\0337\033[1;%dr\0338\033[2A' $(( rows - 2 )) >&"${out}"
		prev=""
	}
	area_reset() {
		printf '\0337\033[r\033[%d;1H\033[2K\033[%d;1H\033[2K\0338' \
			$(( rows - 1 )) "${rows}" >&"${out}"
	}
	draw_bar() {
		width=$(( cols - 6 ))
		(( width > 50 )) && width=50
		(( width < 10 )) && width=10
		pct=$(( shown * 100 / total_ms ))
		eighths=$(( pct * width * 8 / 100 ))
		full=$(( eighths / 8 ))
		rest=$(( eighths % 8 ))
		bar="${blocks:0:full}${part[rest]}"
		bar+="${shades:0:width - full - (rest > 0 ? 1 : 0)}"
		printf -v info ' %3d%%' "${pct}"
		line="${tag}${title}"
		line="${line:0:cols - 1}"

		if [[ "${line}${bar}${info}" != "${prev}" ]]; then
			prev="${line}${bar}${info}"
			printf '\0337\033[%d;1H\033[2K%s\033[%d;1H\033[2K%s%s\0338' \
				$(( rows - 1 )) "${line}" "${rows}" "${bar}" "${info}" >&"${out}"
		fi
	}

	trap area_reset EXIT
	trap 'exit 0' TERM HUP
	trap 'resized=1' WINCH
	area_set

	while :; do
		line=""
		if read -r -t 1 -u "${PB_FD}" line; then
			[[ "${line}" == "QUIT" ]] && break
		fi
		if (( resized )); then resized=0; area_reset; area_set; fi

		t="${EPOCHREALTIME}"
		now=$(( ${t%[.,]*} * 1000 + 10#${t#*[.,]} / 1000 ))

		if [[ "${line}" == *"|"* ]]; then
			(( done_ms += est_ms ))
			IFS='|' read -r title est <<< "${line}"
			est_ms=$(( est * 1000 ))
			start=${now}
			case "${title}" in
				"SYSTEM INFO"|"DISK: PREPARING FILES") tag="" ;;
				*) (( num++ )); tag="[${num}/${tests}] " ;;
			esac
		fi
		[[ -n "${title}" ]] || continue

		el=$(( now - start ))
		if (( el * 10 <= est_ms * 9 )); then
			target=$(( done_ms + el ))
		else
			over=$(( el - est_ms * 9 / 10 ))
			target=$(( done_ms + est_ms * 9 / 10 + est_ms * over / (10 * (over + est_ms)) ))
		fi

		(( target > shown )) && shown=$(( shown + (target - shown + 1) / 2 ))
		(( shown > total_ms )) && shown=${total_ms}

		draw_bar
	done

	shown=${total_ms}
	title="DONE"
	tag=""
	draw_bar
	sleep 2
}

progress_start() {
	[[ "${SHOW_BAR}" == "true" && -t 1 && "${TERM:-dumb}" != "dumb" ]] || return 0
	[[ -n "${EPOCHREALTIME:-}" ]] || return 0
	command -v stty &>/dev/null && command -v mkfifo &>/dev/null || return 0

	local dir key total=0 tests=0
	progress_plan
	for key in "${!PB_EST[@]}"; do
		(( total += PB_EST["${key}"] ))
		case "${key}" in
			"SYSTEM INFO"|"DISK: PREPARING FILES") ;;
			*) (( tests += 1 )) ;;
		esac
	done

	dir=$(mktemp -d -q) || return 0
	if mkfifo "${dir}/pb" 2>/dev/null; then
		exec {PB_FD}<>"${dir}/pb"
		progress_render "$(( total * 1000 ))" "${tests}" &
		PB_PID=${!}
	fi
	rm -rf -- "${dir}"
}

progress_stop() {
	[[ -n "${PB_PID}" ]] || return 0
	printf 'QUIT\n' >&"${PB_FD}"
	wait "${PB_PID}" 2>/dev/null || true
	exec {PB_FD}>&-
	PB_FD=""
	PB_PID=""
}

# --- tests ---

header() {
	progress_step "${1:-???}"
	printf '\n\n%s %s %s\n\n' "${PAD}" "${1:-???}" "${PAD}"
}

bench() {
	if ! sysbench "${@}" |
		gawk '/^[Rr]unning/ { start=1 }
		      start || /^(FATAL|ERROR):/ { print }'
	then
		printf '%s\n' "<error> test failed" >&2
		return 1
	fi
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
	local t="${CPU_MULTI_TIME}"
	if (( t == 0 )); then return 0; else t="$(( t * 60 + 1 ))"; fi
	header "CPU: ALL-CORE & STRESS"
	bench cpu \
		--cpu-max-prime=10000 \
		--threads="${THREADS_ALL}" \
		--report-interval=5 \
		--time="${t}" \
		--warmup-time=5 \
		run
}

ramf() {
	bench memory \
		--memory-block-size="${3}" \
		--memory-total-size=100T \
		--memory-scope=local \
		--memory-access-mode="${1}" \
		--threads="${THREADS_ALL}" \
		--time=10 \
		--memory-oper="${2}" \
		run
}

ram_test() {
	local seq_blk="32M" rnd_blk="16M"
	header "RAM: RANDOM READ"; ramf rnd read  "${rnd_blk}"
	header "RAM: RANDOM WRITE"; ramf rnd write "${rnd_blk}"
	header "RAM: SEQ READ"; ramf seq read  "${seq_blk}"
	header "RAM: SEQ WRITE"; ramf seq write "${seq_blk}"
}

disk_test() {
	if [[ "${RUN_DISK}" != "true" ]]; then return 0; fi
	local time_rnd=10 time_seq=10 sizef=512 file_num=8 avail_kb need_kb

	avail_kb=$(df -Pk "${ORIG_PWD}" 2>/dev/null | gawk 'NR==2 {print $4}' || printf '0\n')
	need_kb=$(( sizef * 1024 + 32 * 1024 ))

	if (( avail_kb < need_kb )); then
		printf '%s\n' "<error> insufficient disk space (need $(( need_kb / 1024 )) MiB free)" >&2
		return 0
	fi

	set +e
	(
		set -e
		if ! cd "${TEST_DIR}" &>/dev/null; then
			printf '%s\n' "<error> directory not accessible '${TEST_DIR}'" >&2
			exit 1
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
			printf '%s\n' ">> O_DIRECT not supported, using buffered I/O with fsync-end=on" >&2
		fi
		rm -f -- test_file.* &>/dev/null || true

		sizef="${sizef}M"
		header "DISK: PREPARING FILES"
		if ! sysbench fileio \
			--file-total-size="${sizef}" \
			--file-num="${file_num}" \
			prepare &>/dev/null
		then
			printf '%s\n' "<error> fileio prepare failed" >&2
			exit 1
		fi
		printf '%s\n' "Done (${sizef}iB in ${file_num} files)"

		header "DISK: RANDOM R/W"
		bench fileio \
			--file-total-size="${sizef}" \
			--file-num="${file_num}" \
			--file-test-mode=rndrw \
			--file-block-size=4K \
			--threads="${THREADS_DISK}" \
			"${direct_flag[@]}" \
			--file-fsync-freq=0 \
			--file-fsync-end="${fsync_end}" \
			--time="${time_rnd}" \
			--events=0 \
			run

		header "DISK: SEQ READ"
		bench fileio \
			--file-total-size="${sizef}" \
			--file-num="${file_num}" \
			--file-test-mode=seqrd \
			--file-block-size=1M \
			--threads="${THREADS_DISK}" \
			"${direct_flag[@]}" \
			--file-fsync-freq=0 \
			--file-fsync-end="${fsync_end}" \
			--time="${time_seq}" \
			--events=0 \
			run

		header "DISK: SEQ REWRITE"
		bench fileio \
			--file-total-size="${sizef}" \
			--file-num="${file_num}" \
			--file-test-mode=seqrewr \
			--file-block-size=1M \
			--threads="${THREADS_DISK}" \
			"${direct_flag[@]}" \
			--file-fsync-freq=0 \
			--file-fsync-end="${fsync_end}" \
			--time="${time_seq}" \
			--events=0 \
			run
	)
	set -e
}

cpu_warmup() {
	sysbench cpu \
		--cpu-max-prime=10000 \
		--threads="${1:-1}" \
		--time=5 \
		run &>/dev/null || true
}

zip_test() {
	if [[ "${RUN_ZIP}" != "true" ]]; then return 0; fi

	local mode threads label flag
	for mode in "1:SINGLE-CORE:-mmt1" "${THREADS_ALL}:ALL-CORE:-mmt=on"; do
		IFS=: read -r threads label flag <<< "${mode}"
		header "7-ZIP: ${label}"
		cpu_warmup "${threads}"
		7zr b 2 -md20 "${flag}" |
			gawk 'tolower($0)~/^1t cpu freq/{s=1} s{print}' ||
			printf '%s\n' "<error> 7-zip test failed" >&2
	done
}

sysbench_test() {
	sys_info
	cpu_single_test
	ram_test
	disk_test
	cpu_multi_test
}

summary() {
	local out
	out=$(gawk -v p="${PAD}" -v cmt="${CPU_MULTI_TIME}" -v ta="${THREADS_ALL}" -v td="${THREADS_DISK}" -v rd="${RUN_DISK}" '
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
		if ((cmt + 0) > 0) {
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
	' "${LOG_FILE}")

	printf '\n\n%s SYSBENCH SUMMARY %s\n\n%s\n' "${PAD}" "${PAD}" "${out}"
}

run_tests() {
	progress_start
	( sysbench_test ) > "${LOG_FILE}" 2>&1
	local sum_out
	sum_out=$(summary)
	printf '%s\n' "${sum_out}" >> "${LOG_FILE}"
	( zip_test ) >> "${LOG_FILE}" 2>&1
	printf '>> test done, log file:\n%s\n' "${LOG_FILE}"
}

# --- wake lock and cleanup ---

wake_lock() {
	if [[ "${PLATFORM}" == "termux" ]] && timeout 10s termux-wake-lock &>/dev/null; then
		WAKELOCK=true
	fi
}

wake_unlock() {
	if [[ "${PLATFORM}" == "termux" ]] && [[ "${WAKELOCK}" == "true" ]]; then
		local i
		for (( i=0; i<3; i++ )); do
			timeout 6s termux-wake-unlock &>/dev/null || true
		done
		WAKELOCK=false
	fi
}

setup_traps() {
	trap 'exit 130' INT
	trap 'exit 143' TERM
	trap 'exit 129' HUP
	trap cleanup EXIT
}

cleanup() {
	local exit_code=${?}
	trap '' INT TERM HUP
	set +e
	progress_stop
	
	if [[ -n "${TEST_DIR}" && -d "${TEST_DIR}" ]]; then
		rm -rf -- "${TEST_DIR}" &>/dev/null || true
	fi
	
	wake_unlock
	printf '\n' >&2
	exit "${exit_code}"
}

get_env() {
	if [[ "${UPD_DEB:-}" == "true" ]]; then
		update_deb
		exit ${?}
	fi
}

# --- main ---

main() {
	setup_path
	get_platform
	get_env
	parse_arg "${@}"
	pkg_check
	set_globals
	check_log
	setup_traps
	wake_lock
	run_tests
	check_errors
}

# --- ping ---

ping_reply() {
	printf '%s\n' "${PING_TOKEN}"
}

# --- run script ---

main "${@}"
