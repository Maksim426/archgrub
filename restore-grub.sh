#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# restore-grub.sh — Восстановление GRUB (UEFI) для Arch Linux в dual-boot с Windows
# Ноутбук HONOR | Запуск из Live-USB (archiso)
# ==============================================================================

EFI_DEV="/dev/nvme0n1p1"
HOME_DEV="/dev/nvme0n1p4"
ROOT_DEV="/dev/nvme0n1p8"
MNT_DIR="/mnt"

log()  { printf '\n\033[1;34m[INFO]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[OK]\033[0m   %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m[ERR]\033[0m  %s\n' "$*" >&2; }

safe_mount() {
  local dev="$1"
  local target="$2"
  local expected_fs="${3:-}"

  if [[ ! -b "$dev" ]]; then
    err "Блочное устройство $dev не найдено!"
    exit 1
  fi

  local actual_fs
  actual_fs="$(lsblk -no FSTYPE "$dev" 2>/dev/null | head -n1 || true)"

  if [[ -n "$expected_fs" && "$actual_fs" != "$expected_fs" ]]; then
    err "На $dev обнаружена ФС '${actual_fs:-unknown}', ожидалась '$expected_fs'."
    exit 1
  fi

  if ! mkdir -p "$target"; then
    err "Не удалось создать каталог $target."
    exit 1
  fi

  if mountpoint -q "$target"; then
    local current_src
    current_src="$(findmnt -n -o SOURCE --mountpoint "$target" 2>/dev/null || true)"
    current_src="${current_src%%\[*}"

    if [[ "$current_src" == "$dev" ]]; then
      ok "$dev уже смонтирован в $target (ФС: ${actual_fs:-unknown})."
    else
      err "В $target уже смонтировано другое устройство: '${current_src:-unknown}' (ожидалось $dev)."
      exit 1
    fi
  else
    if ! mount "$dev" "$target"; then
      err "Не удалось смонтировать $dev в $target."
      exit 1
    fi
    ok "Смонтировано: $dev -> $target (ФС: ${actual_fs:-unknown})."
  fi
}

detect_efi_mountpoint() {
  local fstab="$1"
  local dev="$2"
  local uuid partuuid mnt=""

  if [[ -f "$fstab" ]]; then
    uuid="$(lsblk -no UUID "$dev" 2>/dev/null | head -n1 || true)"
    partuuid="$(lsblk -no PARTUUID "$dev" 2>/dev/null | head -n1 || true)"

    mnt="$(awk -v dev="$dev" -v uuid="$uuid" -v partuuid="$partuuid" '
      /^[[:space:]]*#/ || NF < 3 { next }
      {
        spec = $1; mp = $2; fstype = $3
        if (spec == dev ||
            (uuid != "" && (spec == "UUID=" uuid || spec == "UUID=\"" uuid "\"")) ||
            (partuuid != "" && (spec == "PARTUUID=" partuuid || spec == "PARTUUID=\"" partuuid "\"")) ||
            (fstype == "vfat" && (mp == "/boot" || mp == "/boot/efi" || mp == "/efi"))) {
          print mp
          exit
        }
      }
    ' "$fstab" || true)"
  fi

  mnt="${mnt%/}"
  if [[ "$mnt" == "/boot" || "$mnt" == "/boot/efi" || "$mnt" == "/efi" ]]; then
    echo "$mnt"
  else
    echo "/boot/efi"
  fi
}

# --- ЭТАП 1. Проверка среды и режима UEFI ---
log "Этап 1/4: Проверка прав, утилит и UEFI"

if [[ "${EUID}" -ne 0 ]]; then
  err "Запустите скрипт от имени root."
  exit 1
fi

if ! command -v arch-chroot >/dev/null 2>&1; then
  err "Команда arch-chroot не найдена. Скрипт предназначен для запуска из archiso."
  exit 1
fi

if [[ ! -d /sys/firmware/efi/efivars ]] || ! compgen -G "/sys/firmware/efi/efivars/*" >/dev/null; then
  err "Не найден или пуст /sys/firmware/efi/efivars. Система загружена НЕ в режиме UEFI!"
  exit 1
fi
ok "Режим UEFI подтверждён."

# --- ЭТАП 2. Монтирование корня, /home и определение точки монтирования EFI ---
log "Этап 2/4: Безопасное монтирование корня и /home"

safe_mount "$ROOT_DEV" "$MNT_DIR"
safe_mount "$HOME_DEV" "$MNT_DIR/home"

EFI_MNT="$(detect_efi_mountpoint "$MNT_DIR/etc/fstab" "$EFI_DEV")"
TARGET_EFI_MNT="${MNT_DIR}${EFI_MNT}"
ok "Целевая точка монтирования EFI (из /mnt/etc/fstab): $EFI_MNT (-> $TARGET_EFI_MNT)"

# Отмонтируем лишние/устаревшие точки монтирования EFI (в правильном порядке вложенности)
for alt_mp in "$MNT_DIR/boot/efi" "$MNT_DIR/efi" "$MNT_DIR/boot"; do
  if [[ "$alt_mp" != "$TARGET_EFI_MNT" ]] && mountpoint -q "$alt_mp"; then
    warn "Обнаружена лишняя точка монтирования $alt_mp — отмонтируем..."
    if ! umount "$alt_mp"; then
      err "Не удалось отмонтировать $alt_mp."
      exit 1
    fi
    ok "Отмонтировано: $alt_mp"
  fi
done

# Если сам EFI_DEV уже смонтирован куда-то ещё вне TARGET_EFI_MNT — отмонтируем
while IFS= read -r existing_mp; do
  if [[ -n "$existing_mp" && "$existing_mp" != "$TARGET_EFI_MNT" ]]; then
    warn "$EFI_DEV уже смонтирован в $existing_mp — отмонтируем..."
    if ! umount "$existing_mp"; then
      err "Не удалось отмонтировать $existing_mp."
      exit 1
    fi
    ok "Отмонтировано: $existing_mp"
  fi
done < <(findmnt -rn -o TARGET "$EFI_DEV" 2>/dev/null || true)

safe_mount "$EFI_DEV" "$TARGET_EFI_MNT" "vfat"

log "Текущая схема монтирования в $MNT_DIR:"
findmnt -R "$MNT_DIR"

if [[ -f "$MNT_DIR/etc/fstab" ]]; then
  log "Сверка записей в $MNT_DIR/etc/fstab:"
  grep -E 'boot|efi|home|[[:space:]]/[[:space:]]' "$MNT_DIR/etc/fstab" || true
fi

# --- ЭТАП 3. Восстановление ядра, initramfs/UKI и GRUB внутри arch-chroot ---
log "Этап 3/4: Работа внутри arch-chroot (EFI_MNT=$EFI_MNT)"

arch-chroot "$MNT_DIR" /usr/bin/env EFI_MNT="$EFI_MNT" bash -euo pipefail <<'EOF'
log()  { printf '\n\033[1;34m[CHROOT INFO]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[CHROOT OK]\033[0m   %s\n' "$*"; }
warn() { printf '\033[1;33m[CHROOT WARN]\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m[CHROOT ERR]\033[0m  %s\n' "$*" >&2; }

log "Свободное место на /boot и $EFI_MNT:"
if [[ "$EFI_MNT" == "/boot" ]]; then
  df -h /boot
else
  df -h /boot "$EFI_MNT"
fi

# 1. Создаём каталог для UKI (/boot/EFI/Linux) и проверяем запись ДО сборки ядра
if ! mkdir -p /boot/EFI/Linux; then
  err "Не удалось создать /boot/EFI/Linux!"
  exit 1
fi
if [[ ! -w /boot/EFI/Linux ]]; then
  err "Каталог /boot/EFI/Linux недоступен для записи!"
  exit 1
fi
ok "Каталог /boot/EFI/Linux создан и доступен для записи."

# 2. Проверяем ядро и образы initramfs/UKI
need_kernel_rebuild=0

if [[ ! -f /boot/vmlinuz-linux ]]; then
  warn "Отсутствует /boot/vmlinuz-linux."
  need_kernel_rebuild=1
fi

if [[ ! -f /boot/initramfs-linux.img && ! -f /boot/EFI/Linux/arch-linux.efi ]]; then
  warn "Отсутствуют /boot/initramfs-linux.img и /boot/EFI/Linux/arch-linux.efi."
  need_kernel_rebuild=1
elif grep -qE '^[[:space:]]*(default|fallback)_uki=' /etc/mkinitcpio.d/linux.preset 2>/dev/null && [[ ! -f /boot/EFI/Linux/arch-linux.efi ]]; then
  warn "В linux.preset включён UKI, но /boot/EFI/Linux/arch-linux.efi отсутствует."
  need_kernel_rebuild=1
fi

if [[ "$need_kernel_rebuild" -eq 1 ]]; then
  log "Переустанавливаем пакет linux и пересобираем mkinitcpio -P..."
  if ! pacman -S --noconfirm linux; then
    warn "Установка linux без обновления БД не удалась, пробуем pacman -Sy --noconfirm linux..."
    pacman -Sy --noconfirm linux
  fi
  mkinitcpio -P
  ok "Ядро linux и образы пересобраны."
else
  ok "Ядро /boot/vmlinuz-linux и загрузочный образ присутствуют."
fi

ls -lh /boot/vmlinuz-linux /boot/initramfs-linux*.img /boot/EFI/Linux/*.efi 2>/dev/null || true

# 3. Проверяем наличие пакетов GRUB
missing_pkgs=()
for pkg in grub efibootmgr os-prober; do
  if ! pacman -Qi "$pkg" >/dev/null 2>&1; then
    missing_pkgs+=("$pkg")
  fi
done

if (( ${#missing_pkgs[@]} > 0 )); then
  log "Устанавливаем недостающие пакеты: ${missing_pkgs[*]}"
  pacman -Sy --noconfirm --needed "${missing_pkgs[@]}"
fi
ok "Пакеты grub, efibootmgr и os-prober установлены."

# 4. Один чистый запуск grub-install --removable с найденным EFI_MNT
log "Установка GRUB: grub-install --target=x86_64-efi --efi-directory=$EFI_MNT --bootloader-id=GRUB --removable"
grub-install --target=x86_64-efi --efi-directory="$EFI_MNT" --bootloader-id=GRUB --removable
ok "grub-install выполнен."

log "Текущие записи UEFI (efibootmgr -v):"
efibootmgr -v || warn "Не удалось вывести записи efibootmgr."

# 5. Проверяем/копируем grubx64.efi -> BOOTX64.EFI при необходимости
GRUB_EFI="$EFI_MNT/EFI/GRUB/grubx64.efi"
FALLBACK_EFI="$EFI_MNT/EFI/BOOT/BOOTX64.EFI"

if [[ -f "$GRUB_EFI" ]]; then
  if [[ ! -f "$FALLBACK_EFI" ]] || ! cmp -s "$GRUB_EFI" "$FALLBACK_EFI"; then
    mkdir -p "$EFI_MNT/EFI/BOOT"
    cp -f "$GRUB_EFI" "$FALLBACK_EFI"
    ok "Скопирован $GRUB_EFI -> $FALLBACK_EFI."
  else
    ok "$FALLBACK_EFI уже идентичен $GRUB_EFI."
  fi
elif [[ -f "$FALLBACK_EFI" ]]; then
  ok "Резервный загрузчик $FALLBACK_EFI на месте."
else
  err "Не найден ни $GRUB_EFI, ни $FALLBACK_EFI!"
  exit 1
fi

ls -lh "$FALLBACK_EFI" "$GRUB_EFI" 2>/dev/null || true

# 6. Проверка /etc/default/grub и сборка /boot/grub/grub.cfg
if [[ ! -f /etc/default/grub ]]; then
  err "Файл /etc/default/grub не найден!"
  exit 1
fi
ok "Найден /etc/default/grub."

if grep -qE '^[[:space:]]*GRUB_DISABLE_OS_PROBER=false' /etc/default/grub; then
  ok "GRUB_DISABLE_OS_PROBER=false активен (Windows будет добавлена через os-prober)."
else
  warn "В /etc/default/grub не активна строка GRUB_DISABLE_OS_PROBER=false — Windows может не попасть в меню GRUB."
fi

mkdir -p /boot/grub
log "Сборка /boot/grub/grub.cfg..."
grub-mkconfig -o /boot/grub/grub.cfg

if [[ -s /boot/grub/grub.cfg ]] && grep -q 'menuentry ' /boot/grub/grub.cfg; then
  ok "Файл /boot/grub/grub.cfg успешно создан."
  log "Пункты меню в /boot/grub/grub.cfg:"
  grep -E "^menuentry '" /boot/grub/grub.cfg || true
else
  err "Файл /boot/grub/grub.cfg пуст или не содержит пунктов menuentry!"
  exit 1
fi
EOF

# --- ЭТАП 4. Итоги и подсказки (без автоперезагрузки) ---
log "Этап 4/4: Готово! Автоматическая перезагрузка отключена."
echo "Использованная схема: $ROOT_DEV -> $MNT_DIR | $HOME_DEV -> $MNT_DIR/home | $EFI_DEV -> $TARGET_EFI_MNT"
echo
echo "Дальнейшие действия:"
echo "  1. Проверьте вывод выше и при необходимости загляните в $MNT_DIR/boot/grub/grub.cfg."
echo "  2. Размонтируйте разделы и перезагрузитесь вручную:"
echo "       umount -R /mnt && reboot"
echo "  3. В BIOS ноутбука HONOR (F2) убедитесь, что Secure Boot отключён."
echo
echo "Запасной вариант (если прошивка HONOR проигнорирует запись NVRAM и сразу запустит Windows):"
echo "  Откройте cmd/PowerShell в Windows ОТ ИМЕНИ АДМИНИСТРАТОРА и выполните:"
echo "    bcdedit /set {bootmgr} path \\EFI\\GRUB\\grubx64.efi"
