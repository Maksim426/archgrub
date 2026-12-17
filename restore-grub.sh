#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Восстановление загрузчика GRUB (UEFI) для Arch Linux в dual-boot с Windows
# Диск: nvme0n1 | EFI: p1 | /home: p4 | Корень /: p8
# Запуск: из Live-USB (archiso) от имени root
# ==============================================================================

EFI_DEV="/dev/nvme0n1p1"
HOME_DEV="/dev/nvme0n1p4"
ROOT_DEV="/dev/nvme0n1p8"
MNT_DIR="/mnt"

log()  { printf '\n\033[1;34m[INFO]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[OK]\033[0m   %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m[ERR]\033[0m  %s\n' "$*" >&2; }

# --- 1. Проверка окружения и UEFI ---
log "1/4. Проверка прав, утилит и режима UEFI"

if [[ "${EUID}" -ne 0 ]]; then
  err "Запустите скрипт от имени root."
  exit 1
fi

if ! command -v arch-chroot >/dev/null 2>&1; then
  err "Команда arch-chroot не найдена. Запустите скрипт из archiso."
  exit 1
fi

if [[ ! -d /sys/firmware/efi/efivars ]] || ! compgen -G "/sys/firmware/efi/efivars/*" >/dev/null; then
  err "Переменные UEFI не найдены. Система загружена НЕ в режиме UEFI."
  exit 1
fi
ok "Режим UEFI подтверждён."

# --- 2. Безопасное монтирование без форматирования ---
log "2/4. Проверка и монтирование разделов"

safe_mount() {
  local dev="$1"
  local target="$2"
  local expected_fs="${3:-}"

  if [[ ! -b "$dev" ]]; then
    err "Устройство $dev не найдено."
    exit 1
  fi

  local actual_fs
  actual_fs="$(lsblk -no FSTYPE "$dev" 2>/dev/null | head -n1 || true)"

  if [[ -n "$expected_fs" && "$actual_fs" != "$expected_fs" ]]; then
    err "У $dev ФС '${actual_fs:-unknown}', ожидалась '$expected_fs'."
    exit 1
  fi

  mkdir -p "$target"

  if mountpoint -q "$target"; then
    local current_src
    current_src="$(findmnt -n -o SOURCE --mountpoint "$target" 2>/dev/null || true)"
    current_src="${current_src%%\[*}"
    if [[ "$current_src" == "$dev" ]]; then
      ok "$dev уже смонтирован в $target (${actual_fs:-unknown})."
    else
      err "В $target уже смонтировано другое устройство: '${current_src:-unknown}'."
      exit 1
    fi
  else
    mount "$dev" "$target"
    ok "Смонтировано: $dev -> $target (${actual_fs:-unknown})."
  fi
}

safe_mount "$ROOT_DEV" "$MNT_DIR"
safe_mount "$HOME_DEV" "$MNT_DIR/home"
safe_mount "$EFI_DEV"  "$MNT_DIR/boot/efi" "vfat"

findmnt -R "$MNT_DIR"

if [[ -f "$MNT_DIR/etc/fstab" ]]; then
  log "Точки монтирования в /mnt/etc/fstab:"
  grep -E 'boot|efi|home|[[:space:]]/[[:space:]]' "$MNT_DIR/etc/fstab" || true
fi

# --- 3. Действия внутри arch-chroot ---
log "3/4. Проверка ядра, установка GRUB и обновление grub.cfg внутри arch-chroot"

arch-chroot "$MNT_DIR" /usr/bin/env bash -euo pipefail <<'EOF'
log()  { printf '\n\033[1;34m[CHROOT]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[CHROOT OK]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[CHROOT WARN]\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m[CHROOT ERR]\033[0m %s\n' "$*" >&2; }

df -h /boot /boot/efi || true

if [[ ! -f /boot/vmlinuz-linux || ! -f /boot/initramfs-linux.img ]]; then
  warn "В /boot не хватает vmlinuz-linux или initramfs-linux.img. Переустанавливаем ядро linux..."
  pacman -Sy --noconfirm linux
  mkinitcpio -P
fi
ok "Ядро и initramfs на месте."
ls -lh /boot/vmlinuz-linux /boot/initramfs-linux*.img || true

missing=()
for pkg in grub efibootmgr os-prober; do
  if ! pacman -Qi "$pkg" >/dev/null 2>&1; then
    missing+=("$pkg")
  fi
done

if (( ${#missing[@]} > 0 )); then
  log "Устанавливаем пакеты: ${missing[*]}"
  pacman -Sy --noconfirm --needed "${missing[@]}"
fi
ok "Пакеты grub, efibootmgr и os-prober доступны."

log "Устанавливаем GRUB (--bootloader-id=GRUB --removable)..."
grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=GRUB --removable

# Дополнительно кладём копию в стандартный путь \EFI\BOOT\BOOTX64.EFI
if [[ -f /boot/efi/EFI/GRUB/grubx64.efi ]]; then
  mkdir -p /boot/efi/EFI/BOOT
  cp -f /boot/efi/EFI/GRUB/grubx64.efi /boot/efi/EFI/BOOT/BOOTX64.EFI
  ok "Скопирован /boot/efi/EFI/BOOT/BOOTX64.EFI"
fi

ls -lh /boot/efi/EFI/GRUB/grubx64.efi /boot/efi/EFI/BOOT/BOOTX64.EFI 2>/dev/null || true

log "Текущие записи UEFI (efibootmgr -v):"
efibootmgr -v || true

if [[ ! -f /etc/default/grub ]]; then
  err "Не найден /etc/default/grub."
  exit 1
fi

if ! grep -qE '^[[:space:]]*GRUB_DISABLE_OS_PROBER=false' /etc/default/grub; then
  warn "В /etc/default/grub не включён GRUB_DISABLE_OS_PROBER=false (Windows может не попасть в меню)."
fi

log "Генерируем /boot/grub/grub.cfg..."
grub-mkconfig -o /boot/grub/grub.cfg

if [[ ! -s /boot/grub/grub.cfg ]] || ! grep -q 'menuentry ' /boot/grub/grub.cfg; then
  err "Конфиг /boot/grub/grub.cfg пуст или не содержит пунктов menuentry."
  exit 1
fi

ok "Конфиг /boot/grub/grub.cfg собран."
grep -E "^menuentry '" /boot/grub/grub.cfg || true
EOF

# --- 4. Завершение и перезагрузка ---
log "4/4. Готово."
echo "Перед перезагрузкой проверь в BIOS (F2):"
echo "  - Secure Boot: Disabled"
echo "  - Fast Boot: Disabled"
echo "  - В Boot Order пункт GRUB выше Windows Boot Manager"
echo

read -r -p "Размонтировать $MNT_DIR и перезагрузить ноутбук сейчас? [y/N]: " ans
case "${ans:-N}" in
  [yY]|[yY][eE][sS])
    umount -R "$MNT_DIR"
    ok "Разделы размонтированы. Перезагружаемся..."
    reboot
    ;;
  *)
    ok "Перезагрузка отложена. Для выхода вручную выполни:"
    echo "  umount -R $MNT_DIR && reboot"
    ;;
esac

# Запасной вариант из Windows (cmd/PowerShell от администратора), если прошивка
# HONOR всё равно игнорирует GRUB:
#   bcdedit /set {bootmgr} path \EFI\GRUB\grubx64.efi
