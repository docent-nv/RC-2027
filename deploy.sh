#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'HELP'
РЧ-2027 · общий стенд модулей Б и Д

  bash deploy.sh -n 1 -vmbr Internet -st local-lvm
  bash deploy.sh -n 1-10 -vmbr Internet -st local-lvm -si
  bash deploy.sh --check          # проверить локальные исходные образы
  bash deploy.sh --print-config   # вывести профиль без доступа к Proxmox

RC27_IMG_DIR       каталог исходных образов, по умолчанию /root/rc27/images
RC27_ISO_STORAGE   файловое хранилище PVE с поддержкой ISO, по умолчанию local
RC27_REF           ветка, тег или коммит GitHub для загрузки, по умолчанию main

При запуске из клона используются соседние файлы репозитория.
Для просмотра параметров ASDaC см. bash PVE-ASDaC-BASH.sh --help.
HELP
}

fail() { printf 'Ошибка: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null || fail "требуется команда $1"; }

case ${1:-} in
    -h|--help) usage; exit 0 ;;
    --check|--print-config)
        (( $# == 1 )) || fail "режим $1 запускается без дополнительных аргументов"
        ;;
esac
for arg in "$@"; do
    case $arg in
        --dry-run) fail 'для просмотра профиля используйте --print-config' ;;
        -iso|--iso-storage) fail 'укажите ISO-хранилище в RC27_ISO_STORAGE' ;;
    esac
done

image_dir=${RC27_IMG_DIR:-/root/rc27/images}
image_dir=${image_dir%/}
iso_storage=${RC27_ISO_STORAGE:-local}
[[ $image_dir =~ ^(/[a-zA-Z0-9._-]+)+$ ]] || fail 'RC27_IMG_DIR должен быть абсолютным путём без пробелов'
[[ $iso_storage =~ ^[a-zA-Z][a-zA-Z0-9._-]*$ ]] || fail 'некорректное имя ISO-хранилища'
iso_source="$image_dir/addons.iso"
iso_volume="$iso_storage:iso/rc27-addons.iso"

check_iso() {
    [[ -f $1 && -r $1 && -s $1 ]] || fail "недоступен ISO $1"
    local kind
    kind=$(file -b -- "$1")
    [[ $kind == *'ISO 9660'* ]] || fail "$1 не определён как образ ISO 9660"
}

check_disks() {
    need qemu-img
    need python3
    local name limit path info
    while read -r name limit; do
        path="$image_dir/$name"
        [[ -f $path && -r $path && -s $path ]] || fail "недоступен диск $path"
        info=$(qemu-img info --output=json "$path") || fail "не удалось прочитать $path"
        python3 -c '
import json
import sys

image = json.load(sys.stdin)
limit = int(sys.argv[1]) * 1024**3
filename = sys.argv[2]
if image["format"] != "qcow2" or image.get("backing-filename"):
    sys.exit(f"{filename}: нужен самостоятельный образ QCOW2")
if not 0 < image["virtual-size"] <= limit:
    sys.exit(f"{filename}: виртуальный размер должен быть не больше {sys.argv[1]} ГиБ")
' "$limit" "$path" <<< "$info"
        printf 'Проверен %s\n' "$name"
    done <<'DISKS'
Alt-SRV_11.1.qcow2 40
Alt-WS_11.2.qcow2 40
EcoRouterOS.qcow2 6
NGFW.qcow2 150
Alt-PVE_11.1.qcow2 80
DISKS
}

if [[ ${1:-} == --check ]]; then
    check_disks
    check_iso "$iso_source"
    printf 'Проверены пять образов QCOW2 и addons.iso\n'
    exit 0
fi

if [[ ${1:-} != --print-config ]]; then
    (( EUID == 0 )) || fail 'запустите от root на узле Proxmox VE / Альт Виртуализации'
    for cmd in pvesh qm pvesm ovs-vsctl flock; do need "$cmd"; done
    ovs-vsctl --timeout=5 show >/dev/null || fail 'служба Open vSwitch недоступна'
    [[ $(cat /sys/module/kvm_intel/parameters/nested 2>/dev/null || :) == Y ||
       $(cat /sys/module/kvm_amd/parameters/nested 2>/dev/null || :) == 1 ||
       $(cat /sys/module/kvm_amd/parameters/nested 2>/dev/null || :) == Y ]] ||
        fail 'для NODE требуется вложенная виртуализация KVM'
    exec 9>/run/lock/rc27-deploy.lock
    flock -n 9 || fail 'на этом узле уже выполняется развёртывание RC-2027'
    check_disks
fi

src=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
work=$(mktemp -d)
iso_tmp=
cleanup() {
    if [[ -n $iso_tmp ]]; then rm -f -- "$iso_tmp"; fi
    rm -f -- "$work/rc27.conf" "$work/profile" "$work/PVE-ASDaC-BASH.sh"
    rmdir -- "$work"
}
trap cleanup EXIT

if [[ -f "$src/PVE-ASDaC-BASH.sh" && -f "$src/configs/rc27.conf" ]]; then
    engine="$src/PVE-ASDaC-BASH.sh"
    profile="$src/configs/rc27.conf"
else
    need curl
    ref=${RC27_REF:-main}
    [[ $ref =~ ^[a-zA-Z0-9._/-]+$ && $ref != -* && $ref != *..* ]] || fail 'некорректный RC27_REF'
    raw="https://raw.githubusercontent.com/docent-nv/RC-2027/$ref"
    curl --fail --silent --show-error --location --retry 3 "$raw/configs/rc27.conf" -o "$work/profile"
    profile="$work/profile"
    engine="$work/PVE-ASDaC-BASH.sh"
    if [[ ${1:-} != --print-config ]]; then
        curl --fail --silent --show-error --location --retry 3 "$raw/PVE-ASDaC-BASH.sh" -o "$engine"
    fi
fi
sed -e "s#/root/rc27/images/#$image_dir/#g" \
    -e "s#local:iso/rc27-addons.iso#$iso_volume#g" "$profile" > "$work/rc27.conf"

if [[ ${1:-} == --print-config ]]; then
    cat "$work/rc27.conf"
    exit 0
fi

iso_path=$(pvesm path "$iso_volume") || fail "хранилище $iso_storage не поддерживает $iso_volume"
[[ $iso_path == /* && -d ${iso_path%/*} ]] || fail "каталог ISO-хранилища недоступен: $iso_path"
if [[ -e $iso_path ]]; then
    check_iso "$iso_path"
    if [[ -e $iso_source ]]; then
        cmp -s -- "$iso_source" "$iso_path" || fail "ISO в хранилище отличается от $iso_source: $iso_path"
    fi
else
    check_iso "$iso_source"
    iso_tmp=$(mktemp -- "${iso_path%/*}/.rc27-addons.XXXXXXXX")
    cp -- "$iso_source" "$iso_tmp"
    chmod 0644 "$iso_tmp"
    ln -T -- "$iso_tmp" "$iso_path" || fail "не удалось разместить ISO по пути $iso_path"
    rm -- "$iso_tmp"
    iso_tmp=
fi

bash "$engine" -z -c "$work/rc27.conf" -iso "$iso_storage" "$@"
