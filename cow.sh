#!/usr/bin/env bash
# Exherbo Guided Installer (x86_64) — TUI + CLI fallback
# Основан на официальной документации Exherbo Install Guide / Getting Started / Without systemd.
# ВНИМАНИЕ: Нацелен на чистую установку (полное стирание выбранного диска!).

set -euo pipefail

VERSION="0.9.2"
LOG="/var/log/exherbo-installer.log"
: >"$LOG"

# ---------- Утилиты и UI ----------
DIALOG_BIN="$(command -v dialog || true)"
USE_TUI=1
[[ -z "$DIALOG_BIN" ]] && USE_TUI=0

say() {
  if [[ $USE_TUI -eq 1 ]]; then
    "$DIALOG_BIN" --title "Exherbo Installer" --msgbox "$1" 12 76
  else
    echo -e "\n==> $1"
  fi
}
ask_menu() {
  local title="$1"; shift
  if [[ $USE_TUI -eq 1 ]]; then
    "$DIALOG_BIN" --title "$title" --no-cancel --menu "" 0 76 0 "$@"
  else
    echo "==> $title"
    local i=1; local keys=()
    while (( "$#" )); do
      echo " [$i] $1 - $2"; keys+=("$1"); shift 2; ((i++))
    done
    read -rp "Выберите пункт [1-$((${#keys[@]}))]: " n
    echo "${keys[$((n-1))]}"
  fi
}
ask_yesno() {
  local prompt="$1"
  if [[ $USE_TUI -eq 1 ]]; then
    if "$DIALOG_BIN" --title "Подтверждение" --yesno "$prompt" 10 72; then return 0; else return 1; fi
  else
    read -rp "$prompt [y/N]: " a; [[ "$a" =~ ^[Yy]$ ]]
  fi
}
ask_input() {
  local prompt="$1" def="${2:-}"
  if [[ $USE_TUI -eq 1 ]]; then
    "$DIALOG_BIN" --title "Ввод" --inputbox "$prompt" 10 72 "$def"
  else
    read -rp "$prompt (${def:+[$def]}): " a; echo "${a:-$def}"
  fi
}

# ---------- Проверки окружения ----------
require() { command -v "$1" >/dev/null 2>&1 || { echo "Нужен $1" | tee -a "$LOG"; exit 1; }; }
prereqs() {
  for x in lsblk curl sha256sum tar sed awk grep mount umount chroot blkid partprobe; do require "$x"; done
  for x in parted sgdisk mkfs.ext4 mkfs.vfat; do require "$x"; done
  # Опционально:
  command -v btrfs >/dev/null 2>&1 || true
  command -v cryptsetup >/dev/null 2>&1 || true
  command -v pvcreate >/dev/null 2>&1 || true
  command -v vgcreate >/dev/null 2>&1 || true
  command -v lvcreate >/dev/null 2>&1 || true
}

# ---------- Глобальные настройки ----------
ARCH_TARGET_DEFAULT="x86_64-pc-linux-gnu"  # glibc stage
INSTALL_ROOT="/mnt/exherbo"
ESP_MOUNT="$INSTALL_ROOT/boot"
BOOT_MODE="UEFI"  # auto-opred
KERNEL_FLAVOUR="defconfig"
FS="ext4"
USE_BTRFS=0
USE_LUKS=0
USE_LVM=0
USE_SYSTEMD=1
USE_OPENRC=0
USE_DRACUT=1
HOSTNAME="exherbo"
TIMEZONE="Europe/Moscow"
LOCALES=("en_US.UTF-8" "ru_RU.UTF-8")
USERNAME="user"
USERGROUPS="adm,disk,wheel,cdrom,audio,video,usb,users"
TARGET_STAGE="$ARCH_TARGET_DEFAULT"
DISK=""
ROOT_PART=""
ESP_PART=""
CRYPT_NAME="cryptroot"
VG_NAME="vg0"
LV_ROOT="lvroot"

# ---------- Вспомогательные ----------
detect_boot_mode() {
  if [[ -d /sys/firmware/efi ]]; then BOOT_MODE="UEFI"; else BOOT_MODE="BIOS"; fi
}
list_disks() {
  lsblk -dpno NAME,SIZE,TYPE | awk '$3=="disk"{print $1" "$2}'
}
wipe_confirm() {
  say "ВНИМАНИЕ: выбранный диск будет ПОЛНОСТЬЮ СТЁРТ."
  ask_yesno "Продолжить?" || exit 1
}
part_gpt_uefi_simple() {
  local disk="$1"
  # GPT: ESP 512MiB + ROOT остальное
  parted -s "$disk" mklabel gpt
  parted -s "$disk" mkpart ESP fat32 1MiB 513MiB
  parted -s "$disk" set 1 esp on
  parted -s "$disk" mkpart ROOT ext4 513MiB 100%
  partprobe "$disk"
  ESP_PART="${disk}1"
  ROOT_PART="${disk}2"
  mkfs.vfat -F32 "$ESP_PART"
}
part_mbr_bios_simple() {
  local disk="$1"
  parted -s "$disk" mklabel msdos
  parted -s "$disk" mkpart primary ext2 1MiB 513MiB
  parted -s "$disk" mkpart primary ext4 513MiB 100%
  partprobe "$disk"
  mkfs.ext2 "${disk}1"
  ESP_PART="${disk}1"
  ROOT_PART="${disk}2"
}
setup_luks_lvm_if_requested() {
  local dev="$1"
  if [[ $USE_LUKS -eq 1 ]]; then
    require cryptsetup
    say "Настройка LUKS2 на $dev"
    cryptsetup luksFormat --type luks2 "$dev"
    cryptsetup open "$dev" "$CRYPT_NAME"
    dev="/dev/mapper/$CRYPT_NAME"
  fi
  if [[ $USE_LVM -eq 1 ]]; then
    require pvcreate; require vgcreate; require lvcreate
    pvcreate "$dev"
    vgcreate "$VG_NAME" "$dev"
    lvcreate -l 100%FREE -n "$LV_ROOT" "$VG_NAME"
    ROOT_PART="/dev/$VG_NAME/$LV_ROOT"
  else
    ROOT_PART="$dev"
  fi
}

format_root_and_mount() {
  mkdir -p "$INSTALL_ROOT"
  if [[ $USE_BTRFS -eq 1 ]]; then
    require mkfs.btrfs
    mkfs.btrfs -L EXHROOT "$ROOT_PART"
    # подтома
    mkdir -p /mnt/.btrfs && mount "$ROOT_PART" /mnt/.btrfs
    btrfs subvolume create /mnt/.btrfs/__active
    btrfs subvolume create /mnt/.btrfs/__active/root
    btrfs subvolume create /mnt/.btrfs/__active/home
    umount /mnt/.btrfs
    mount -o subvol=__active/root "$ROOT_PART" "$INSTALL_ROOT"
    mkdir -p "$INSTALL_ROOT/home" "$INSTALL_ROOT/boot"
  else
    mkfs.ext4 -F "$ROOT_PART"
    mount "$ROOT_PART" "$INSTALL_ROOT"
    mkdir -p "$INSTALL_ROOT/boot"
  fi
  # монтируем ESP/BOOT
  mount "$ESP_PART" "$ESP_MOUNT"
}

gen_fstab() {
  local fstab="$INSTALL_ROOT/etc/fstab"
  mkdir -p "$(dirname "$fstab")"
  : > "$fstab"
  local root_uuid boot_uuid
  root_uuid="$(blkid -s UUID -o value "$ROOT_PART")"
  boot_uuid="$(blkid -s UUID -o value "$ESP_PART")"
  if [[ $USE_BTRFS -eq 1 ]]; then
    echo "UUID=$root_uuid  /      btrfs  subvol=__active/root,compress=zstd  0 0" >>"$fstab"
    echo "UUID=$root_uuid  /home  btrfs  subvol=__active/home,compress=zstd  0 0" >>"$fstab"
  else
    echo "UUID=$root_uuid  /      ext4   defaults  0 1" >>"$fstab"
  fi
  if [[ "$BOOT_MODE" == "UEFI" ]]; then
    echo "UUID=$boot_uuid  /boot  vfat   umask=0077  0 2" >>"$fstab"
  else
    # BIOS: /boot ext2/в нашем кейсе первая
    echo "UUID=$boot_uuid  /boot  ext2   defaults   0 2" >>"$fstab"
  fi
}

download_stage() {
  local base="https://stages.exherbo.org/${TARGET_STAGE}/"
  say "Поиск актуального stage на ${base}"
  # ищем имя tar.xz (страница генерируется JS, но индексы обычно отдаются как HTML/dir-list)
  local page tmpdir tarball sumfile
  tmpdir="$(mktemp -d)"; trap 'rm -rf "$tmpdir"' RETURN
  if ! page="$(curl -fsSL "$base")"; then
    echo "Не удалось открыть $base" | tee -a "$LOG"; exit 1
  fi
  tarball="$(printf '%s' "$page" | sed -n 's/.*href="\(exherbo-[^"]*\.tar\.xz\)".*/\1/p' | head -n1)"
  if [[ -z "$tarball" ]]; then
    # резерв: «current» (с/без -gcc-)
    tarball="exherbo-${TARGET_STAGE}-current.tar.xz"
  fi
  sumfile="${tarball}.sha256sum"
  ( cd "$INSTALL_ROOT" && \
    curl -fLO "${base}${tarball}" && \
    curl -fLO "${base}${sumfile}" && \
    sha256sum -c "$sumfile" )
}

extract_stage_and_bind() {
  ( cd "$INSTALL_ROOT" && tar xJpf exherbo-*.tar.xz )
  # bind mounts (важно: rbind для /dev)
  mount -o rbind /dev  "$INSTALL_ROOT/dev"
  mount -o rbind /sys  "$INSTALL_ROOT/sys"
  mount -t proc none   "$INSTALL_ROOT/proc"
  cp /etc/resolv.conf "$INSTALL_ROOT/etc/resolv.conf"
}

# Команды в chroot выполняем через here-doc
chroot_run() {
  local script="$1"
  chmod +x "$script"
  chroot "$INSTALL_ROOT" /bin/bash "/$(basename "$script")"
}

write_chroot_script() {
  local script="$INSTALL_ROOT/chroot-setup.sh"
  cat >"$script" <<"EOF"
#!/usr/bin/env bash
set -euo pipefail
exec 1>/chroot-setup.log 2>&1
source /etc/profile || true

# Параметры, которые мы передадим через env при вызове
: "${USE_SYSTEMD:=1}"
: "${USE_OPENRC:=0}"
: "${USE_DRACUT:=1}"
: "${BOOT_MODE:=UEFI}"
: "${HOSTNAME:=exherbo}"
: "${TIMEZONE:=Europe/Moscow}"
: "${LOCALE1:=en_US.UTF-8}"
: "${LOCALE2:=ru_RU.UTF-8}"
: "${USERNAME:=user}"
: "${USERGROUPS:=adm,disk,wheel,cdrom,audio,video,usb,users}"
: "${KERNEL_MODE:=defconfig}"
: "${ROOTMAPPER:=}"

echo "==> sync trees (cave sync)"
cave sync

# hostname / hosts
echo "$HOSTNAME" >/etc/hostname
cat >/etc/hosts <<H
127.0.0.1   $HOSTNAME.localdomain  $HOSTNAME  localhost
::1         localhost
H

# локали (glibc-стейджи по умолчанию имеют en_GB/en_US, добавим RU при необходимости)
if command -v localedef >/dev/null 2>&1; then
  [[ -n "$LOCALE1" ]] && localedef -i "${LOCALE1%.*}" -f "${LOCALE1#*.}" "$LOCALE1" || true
  [[ -n "$LOCALE2" ]] && localedef -i "${LOCALE2%.*}" -f "${LOCALE2#*.}" "$LOCALE2" || true
  echo "LANG=$LOCALE2" >/etc/env.d/99locale
fi
ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime

# systemd vs OpenRC
if [[ "$USE_OPENRC" -eq 1 ]]; then
  # выключаем systemd глобально и провайдера
  mkdir -p /etc/paludis
  {
    echo "*/\* providers: -systemd"
    echo "*/\* -systemd"
  } >>/etc/paludis/options.conf
  cave resolve --execute --preserve-world --skip-phase test sys-apps/eudev sys-apps/sysvinit sys-apps/openrc
else
  # systemd как по умолчанию в glibc stage; добиваемся наличия machine-id + efi-опции
  echo "sys-apps/systemd efi" >>/etc/paludis/options.conf || true
  cave resolve --execute --preserve-world --skip-phase test sys-apps/systemd
fi

# базовые утилиты и прошивки
cave resolve --execute --preserve-world --skip-phase test pciutils usbutils linux-headers || true
cave resolve --execute --preserve-world --skip-phase test firmware/linux-firmware || true

# СЕТЬ: по умолчанию предложим NetworkManager (desktop) или systemd-networkd (минимал)
if [[ "$USE_OPENRC" -eq 1 ]]; then
  cave resolve --execute --preserve-world --skip-phase test net-misc/netifrc
  rc-update add net.lo boot || true
else
  # проще всего networkd + resolved
  cave resolve --execute --preserve-world --skip-phase test sys-apps/systemd
  systemctl enable systemd-networkd.service systemd-resolved.service || true
fi

# Сборка ядра из исходников kernel.org
# (вдохновлено Install Guide: make nconfig; make; make modules_install; cp bzImage в /boot)
mkdir -p /usr/src
cd /usr/src
KVER=""
if [[ "$KERNEL_MODE" == "skip" ]]; then
  echo "Пропускаем сборку ядра (ожидается, что ядро уже в /boot)"
else
  curl -fLO https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.6.57.tar.xz || curl -fLO https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.6.tar.xz
  tar xJf linux-*.tar.xz
  cd linux-*
  if [[ "$KERNEL_MODE" == "nconfig" ]]; then
    make nconfig
  else
    make defconfig
  fi
  make -j"$(nproc)"
  make modules_install
  KVER="$(make -s kernelrelease)"
  # Устанавливаем ядро
  cp arch/x86/boot/bzImage "/boot/vmlinuz-$KVER"
fi

# initramfs для LUKS/Btrfs (если включено и доступен dracut)
if [[ "$USE_DRACUT" -eq 1 ]] && cave show sys-boot/dracut >/dev/null 2>&1; then
  cave resolve --execute --preserve-world --skip-phase test sys-boot/dracut || true
  if [[ -n "${KVER:-}" ]]; then
    dracut -f "/boot/initramfs-$KVER.img" "$KVER" || true
  fi
fi

# Загрузчик
if [[ "$BOOT_MODE" == "UEFI" ]]; then
  if [[ "$USE_OPENRC" -eq 0 ]]; then
    bootctl install || true
    # kernel-install cгенерирует запись, если vmlinuz-$KVER существует
    if [[ -n "${KVER:-}" ]] && command -v kernel-install >/dev/null 2>&1; then
      kernel-install add "$KVER" "/boot/vmlinuz-$KVER" || true
    fi
  else
    cave resolve --execute --preserve-world --skip-phase test sys-boot/grub
    grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=Exherbo
    grub-mkconfig -o /boot/grub/grub.cfg || true
  fi
else
  cave resolve --execute --preserve-world --skip-phase test sys-boot/grub
  grub-install /dev/DISK_PLACEHOLDER
  grub-mkconfig -o /boot/grub/grub.cfg || true
fi

# Пароль root и пользователь
echo "root:exherbo" | chpasswd
useradd -m -G "$USERGROUPS" "$USERNAME" || true
echo "$USERNAME:exherbo" | chpasswd

echo "Готово. Можно перезагружаться."
EOF
  echo "$script"
}

# ---------- Основной поток ----------
main() {
  prereqs
  detect_boot_mode
  say "Exherbo Guided Installer v$VERSION\nОбнаружен режим загрузки: $BOOT_MODE"

  # Выбор диска
  local disk_menu=()
  while read -r dev size; do disk_menu+=("$dev" "$size"); done < <(list_disks)
  [[ ${#disk_menu[@]} -gt 0 ]] || { echo "Диски не найдены"; exit 1; }
  DISK="$(ask_menu 'Выбор диска (ВСЁ БУДЕТ СТЁРТО)' "${disk_menu[@]}")"
  wipe_confirm

  # Настройки файловой системы / шифрования
  local fs_choice
  fs_choice="$(ask_menu 'Файловая система' ext4 "Стандартная и надёжная" btrfs "Современная, подтомы, сжатие")"
  if [[ "$fs_choice" == "btrfs" ]]; then USE_BTRFS=1; FS="btrfs"; else USE_BTRFS=0; FS="ext4"; fi
  if ask_yesno "Включить шифрование LUKS2 для корня?"; then USE_LUKS=1; fi
  if ask_yesno "Использовать LVM поверх (рекомендуется с LUKS)?"; then USE_LVM=1; fi

  # Разметка
  if [[ "$BOOT_MODE" == "UEFI" ]]; then part_gpt_uefi_simple "$DISK"; else part_mbr_bios_simple "$DISK"; fi
  # Шифр/LVM
  setup_luks_lvm_if_requested "${ROOT_PART}"

  # Форматирование/монтаж
  format_root_and_mount
  gen_fstab

  # Выбор таргета stage (glibc/musl)
  local stage_choice
  stage_choice="$(ask_menu 'Выбор стейджа' "$ARCH_TARGET_DEFAULT" "glibc (рекомендуется)" "x86_64-pc-linux-musl" "musl (экспериментально)")"
  TARGET_STAGE="$stage_choice"

  # Скачивание и распаковка stage
  download_stage
  extract_stage_and_bind

  # Выбор init-системы
  local init_choice
  init_choice="$(ask_menu 'Выбор init' systemd 'systemd (стандарт для glibc)' openrc 'OpenRC (без systemd)')"
  if [[ "$init_choice" == "openrc" ]]; then USE_SYSTEMD=0; USE_OPENRC=1; else USE_SYSTEMD=1; USE_OPENRC=0; fi

  # Сборка ядра: defconfig или nconfig
  local k_choice
  k_choice="$(ask_menu 'Сборка ядра' defconfig 'Авто defconfig' nconfig 'Ручная настройка' skip 'Пропустить (установите сами)')"
  KERNEL_FLAVOUR="$k_choice"

  # Hostname/Timezone/Locale/User
  HOSTNAME="$(ask_input 'Hostname' "$HOSTNAME")"
  TIMEZONE="$(ask_input 'Часовой пояс (Region/City)' "$TIMEZONE")"
  USERNAME="$(ask_input 'Имя пользователя' "$USERNAME")"

  # Формируем chroot-скрипт
  local chs; chs="$(write_chroot_script)"

  # Передаем переменные окружения и выполняем в chroot
  export USE_SYSTEMD USE_OPENRC USE_DRACUT BOOT_MODE HOSTNAME TIMEZONE USERNAME USERGROUPS
  export LOCALE1="${LOCALES[0]}" LOCALE2="${LOCALES[1]}"
  export KERNEL_MODE="$KERNEL_FLAVOUR"
  if [[ $USE_LUKS -eq 1 ]]; then
    export ROOTMAPPER="/dev/mapper/$CRYPT_NAME"
  fi

  # Подменим placeholder диска для grub в BIOS
  if [[ "$BOOT_MODE" == "BIOS" ]]; then
    sed -i "s|/dev/DISK_PLACEHOLDER|$DISK|g" "$chs"
  fi

  chroot_run "$chs"

  say "Установка завершена. Снимите live‑носитель и перезагрузитесь."
}

main "$@"
