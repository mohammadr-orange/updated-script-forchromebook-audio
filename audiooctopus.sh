#!/usr/bin/env bash
set -uo pipefail

# Chrome audio script by WeirdTreeThing (patched for Octopus/glk reliability)
# Uses some stuff from https://github.com/MrChromebox/scripts
# Code Error Fixed
FORCE_AVS_INSTALL=false
OVERRIDE_PLATFORM=
OVERRIDE_BRANCH=
PLATFORM=
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
declare -ag CODECS

RESET=$'\033[m'
BLUE=$'\033[36m'
YELLOW=$'\033[33m'
RED=$'\033[31m'
GREEN=$'\033[1;32m'

echo_status() { echo -e "${BLUE}$*${RESET}"; }
echo_warning() { echo -e "${YELLOW}$*${RESET}"; }
echo_error() { echo -e "${RED}$*${RESET}"; }
echo_info() { echo -e "${GREEN}$*${RESET}"; }

declare -gA ACPI_TO_CODEC_TABLE=(
  ["MX98357A"]="max98357a"
  ["MX98360A"]="max98360a"
  ["MX98373"]="max98373"
  ["MX98927"]="max98927"
  ["MX98390"]="max98390"
  ["10EC1011"]="rt1011"
  ["10EC1015"]="rt1015"
  ["RTL1015"]="rt1015p"
  ["10EC1019"]="rt1019"
  ["RTL1019"]="rt1019p"
  ["103C8C08"]="cs35l53"
  ["10E5682"]="rt5682"
  ["RTL5682"]="rt5682s"
  ["10EC5663"]="rt5663"
  ["10134242"]="cs42l42"
  ["DLGS7219"]="da7219"
  ["10158825"]="nau8825"
  ["193C9890"]="max98090"
  ["10EC5650"]="rt5650"
  ["RT5677CE"]="rt5677"
  ["10EC5514"]="rt5514"
  ["GOOG0013"]="CrosEC audio codec"
)

get_codecs() {
  echo_status "Detecting audio codecs"
  CODECS=()
  for codec in "${!ACPI_TO_CODEC_TABLE[@]}"; do
    if [ -d "/sys/bus/acpi/devices/${codec}:00" ]; then
      echo_info "Found ${ACPI_TO_CODEC_TABLE[$codec]}"
      CODECS+=("${ACPI_TO_CODEC_TABLE[$codec]}")
    fi
  done
}

get_platform() {
  if [ -n "$OVERRIDE_PLATFORM" ]; then
    echo_status "Using platform override: $OVERRIDE_PLATFORM"
    PLATFORM="$OVERRIDE_PLATFORM"
    return 0
  fi

  echo_status "Detecting platform"
  local sv pf pn id
  sv="$(tr '[:upper:]' '[:lower:]' < /sys/class/dmi/id/sys_vendor 2>/dev/null || true)"
  pf="$(tr '[:upper:]' '[:lower:]' < /sys/class/dmi/id/product_family 2>/dev/null || true)"
  pn="$(tr '[:upper:]' '[:lower:]' < /sys/class/dmi/id/product_name 2>/dev/null || true)"

  if [ "$pn" = "crosvm" ]; then
    echo_error "This script cannot run inside crostini vm."
    exit 1
  fi

  if [ "$sv" != "google" ] && [ "$pf" != "google" ] && [ ! -c "/dev/cros_ec" ]; then
    echo_error "Not a ChromeOS device (sys_vendor=$sv, product_family=$pf)."
    exit 1
  fi

  case "$pf" in
    "intel_strago") PLATFORM="bsw" ;;
    "google_glados") PLATFORM="skl" ;;
    "google_coral"|"google_reef") PLATFORM="apl" ;;
    "google_atlas"|"google_poppy"|"google_nami"|"google_nautilus"|"google_nocturne"|"google_rammus"|"google_soraka"|"google_eve"|"google_fizz"|"google_kalista"|"google_endeavour") PLATFORM="kbl" ;;
    "google_octopus") PLATFORM="glk" ;;
    "google_hatch"|"google_puff") PLATFORM="cml" ;;
    "google_dedede") PLATFORM="jsl" ;;
    "google_volteer") PLATFORM="tgl" ;;
    "google_brya"|"google_brask"|"google_brox"|"google_nissa"|"google_trulo") PLATFORM="adl" ;;
    "google_rex") PLATFORM="mtl" ;;
    "google_kahlee") PLATFORM="st" ;;
    "google_zork") PLATFORM="pco" ;;
    "google_guybrush") PLATFORM="czn" ;;
    "google_skyrim") PLATFORM="mdn" ;;
    "")
      case "$pn" in
        "cyan") PLATFORM="bsw" ;;
        "samus"|"buddy") PLATFORM="bdw" ;;
      esac
      if [ -z "$PLATFORM" ] && [ -r /sys/bus/pci/devices/0000:00:00.0/device ]; then
        id="$(cat /sys/bus/pci/devices/0000:00:00.0/device)"
        case "$id" in
          "0x0f00") PLATFORM="byt" ;;
          "0x4e22"|"0x4e12"|"0x4e26") PLATFORM="jsl" ;;
        esac
      fi
      ;;
    *)
      echo_error "Unknown platform/baseboard: $pf"
      exit 1
      ;;
  esac

  if [ -z "$PLATFORM" ]; then
    echo_error "Unable to detect platform."
    exit 1
  fi
  echo_info "Detected platform: $PLATFORM"
}

generic_sof_config() {
  local sv
  sv="$(tr '[:upper:]' '[:lower:]' < /sys/class/dmi/id/sys_vendor 2>/dev/null || true)"

  if [ -f "$SCRIPT_DIR/conf/sof/snd-sof.conf" ]; then
    if [ "$sv" != "google" ] || [ "$PLATFORM" = "glk" ]; then
      echo_status "Installing SOF modprobe config"
      cp "$SCRIPT_DIR/conf/sof/snd-sof.conf" /etc/modprobe.d/
    fi
  else
    echo_warning "conf/sof/snd-sof.conf not found; writing fallback DSP override"
    printf 'options snd-intel-dspconfig dsp_driver=3\n' > /etc/modprobe.d/snd-sof-octopus.conf
  fi

  if [ ! -d /lib/firmware/intel/sof ]; then
    echo_error "Missing /lib/firmware/intel/sof (install sof-firmware)."
    return 1
  fi

  if dmesg 2>/dev/null | grep -q "module: ROM, state: CSE_IPC_RESET_PHASE_1, waiting for: CSE_CSR"; then
    echo_error "Intel ME/CSE is disabled; SOF DSP cannot boot."
    return 1
  fi
}

symlink_tplg() {
  local path="$1" tplg1="$2" tplg2="$3" ext
  for ext in "" ".xz" ".zst"; do
    if [ -f "${path}/${tplg1}.tplg${ext}" ]; then
      ln -sf "${path}/${tplg1}.tplg${ext}" "${path}/${tplg2}.tplg${ext}"
      return 0
    fi
  done
}

install_downstream_tplg() {
  local tplg="$1" dest="$2"
  [ -f "$tplg" ] || return 0
  if [ -f "$dest" ]; then
    cp "$tplg" "$dest"
  elif [ -f "${dest}.xz" ]; then
    xz -c "$tplg" > "${dest}.xz"
  elif [ -f "${dest}.zst" ]; then
    zstd "$tplg" -o "${dest}.zst"
  fi
}

adl_sof_config() {
  local tplg
  local tplgs=(
    "cs35l41" "max98357a-rt5682-4ch" "max98357a-rt5682" "max98360a-cs42l42"
    "max98360a-da7219" "max98360a-nau8825" "max98360a-rt5682-2way"
    "max98360a-rt5682-4ch" "max98360a-rt5682" "max98373-nau8825"
    "max98390-rt5682" "max98390-ssp2-rt5682-ssp0" "nau8825"
    "rt1019-nau8825" "rt1019-rt5682" "rt5682" "rt711" "sdw-max98373-rt5682"
  )
  for tplg in "${tplgs[@]}"; do
    symlink_tplg "/lib/firmware/intel/sof-tplg" "sof-adl-${tplg}" "sof-rpl-${tplg}"
  done
  symlink_tplg "/lib/firmware/intel/sof-tplg" "sof-adl-max98360a-rt5682" "sof-adl-max98360a-cs42l42"
  install_downstream_tplg "$SCRIPT_DIR/blobs/adl/sof-adl-rt1019-rt5682.tplg" "/lib/firmware/intel/sof-tplg/sof-adl-rt1019-rt5682.tplg"
  [ -f "$SCRIPT_DIR/conf/sof/adl-sof.conf" ] && cp "$SCRIPT_DIR/conf/sof/adl-sof.conf" /etc/modprobe.d/
}

mtl_sof_config() {
  [ -f "$SCRIPT_DIR/conf/sof/snd-sof.conf" ] && cp "$SCRIPT_DIR/conf/sof/snd-sof.conf" /etc/modprobe.d/
  install_downstream_tplg "$SCRIPT_DIR/blobs/mtl/sof-mtl-rt5650.tplg" "/lib/firmware/intel/sof-ace-tplg/sof-mtl-rt5650.tplg"
  install_downstream_tplg "$SCRIPT_DIR/blobs/mtl/sof-mtl-rt1019-rt5682.tplg" "/lib/firmware/intel/sof-ace-tplg/sof-mtl-rt1019-rt5682.tplg"
}

mdn_config() {
  mkdir -p /lib/firmware/amd/sof/community /lib/firmware/amd/sof-tplg
  cp "$SCRIPT_DIR/blobs/mdn/fw/"* /lib/firmware/amd/sof/community/ 2>/dev/null || true
  cp "$SCRIPT_DIR/blobs/mdn/tplg/"* /lib/firmware/amd/sof-tplg/ 2>/dev/null || true
}

platform_config() {
  get_platform
  case "$PLATFORM" in
    "glk"|"cml"|"tgl"|"jsl") generic_sof_config ;;
    "adl") adl_sof_config && generic_sof_config ;;
    "mtl") mtl_sof_config && generic_sof_config ;;
    "mdn") mdn_config ;;
    *) echo_warning "Platform $PLATFORM uses its default handler; verify manually." ;;
  esac
}

install_ucm() {
  echo_status "Installing UCM configuration"
  local clone_args=(git clone --depth 1)
  if [ -n "$OVERRIDE_BRANCH" ]; then
    clone_args+=(-b "$OVERRIDE_BRANCH")
  fi
  clone_args+=(https://github.com/WeirdTreeThing/alsa-ucm-conf-cros /tmp/alsa-ucm-conf-cros)

  rm -rf /tmp/alsa-ucm-conf-cros
  if ! "${clone_args[@]}"; then
    echo_error "Failed to clone alsa-ucm-conf-cros."
    return 1
  fi

  mkdir -p /usr/share/alsa/ucm2 /usr/share/alsa/ucm2/conf.d
  cp -r /tmp/alsa-ucm-conf-cros/ucm2/* /usr/share/alsa/ucm2/
  cp -r /tmp/alsa-ucm-conf-cros/overrides/* /usr/share/alsa/ucm2/conf.d/
}

check_kernel_config() {
  local active_kernel config_file failed=false
  active_kernel="$(uname -r)"
  echo_status "Checking kernel config for ${active_kernel}"

  if [ -f "/boot/config-${active_kernel}" ]; then
    config_file="/boot/config-${active_kernel}"
  elif [ -r /proc/config.gz ]; then
    zcat /proc/config.gz > "/tmp/config-${active_kernel}"
    config_file="/tmp/config-${active_kernel}"
  elif [ -f "/boot/config" ]; then
    config_file="/boot/config"
  else
    echo_warning "Unable to read kernel config; skipping module check."
    return 0
  fi

  local module_configs=()
  case "$PLATFORM" in
    "glk") module_configs+=("SND_SOC_SOF_GEMINILAKE" "SND_SOC_INTEL_SOF_CS42L42_MACH" "SND_SOC_INTEL_SOF_RT5682_MACH" "SND_SOC_INTEL_SOF_DA7219_MACH") ;;
    "cml") module_configs+=("SND_SOC_SOF_COMETLAKE" "SND_SOC_INTEL_SOF_RT5682_MACH" "SND_SOC_INTEL_SOF_DA7219_MACH") ;;
    "tgl") module_configs+=("SND_SOC_SOF_TIGERLAKE" "SND_SOC_INTEL_SOF_RT5682_MACH") ;;
    "jsl") module_configs+=("SND_SOC_SOF_ICELAKE" "SND_SOC_INTEL_SOF_RT5682_MACH" "SND_SOC_INTEL_SOF_DA7219_MACH" "SND_SOC_INTEL_SOF_CS42L42_MACH") ;;
  esac

  local module
  for module in "${module_configs[@]}"; do
    if ! grep -qw "$module" "$config_file"; then
      echo_error "Kernel missing ${module}"
      failed=true
    fi
  done

  if ! "$failed"; then
    echo_info "Kernel config check passed"
  fi
}

install_fixes() {
  mkdir -p /etc/modprobe.d
  platform_config
  get_codecs
  install_ucm
  check_kernel_config

  if command -v wireplumber >/dev/null 2>&1 && compgen -G "$SCRIPT_DIR/conf/common/51-*.conf" >/dev/null; then
    echo_status "Installing WirePlumber config"
    mkdir -p /etc/wireplumber/wireplumber.conf.d
    cp "$SCRIPT_DIR"/conf/common/51-*.conf /etc/wireplumber/wireplumber.conf.d/
  fi

  if command -v alsactl >/dev/null 2>&1; then
    alsactl init >/dev/null 2>&1 || echo_warning "alsactl init returned non-zero (card may appear after reboot)."
  else
    echo_warning "alsactl not found."
  fi

  echo_info "Done. Reboot to test Octopus audio."
}

usage() {
  echo "Usage: $0 [-h] [-f] [-p platform] [-b branch]"
  exit 0
}

while getopts ":fhp:b:" flag; do
  case "$flag" in
    f) FORCE_AVS_INSTALL=true ;;
    p) OVERRIDE_PLATFORM="$OPTARG" ;;
    b) OVERRIDE_BRANCH="$OPTARG" ;;
    h|*) usage ;;
  esac
done

if [ "$(id -u)" -ne 0 ]; then
  if command -v sudo >/dev/null 2>&1; then
    exec sudo -E bash "$0" "$@"
  elif command -v doas >/dev/null 2>&1; then
    exec doas env PATH="$PATH" bash "$0" "$@"
  else
    echo_error "Run as root."
    exit 1
  fi
fi

install_fixes