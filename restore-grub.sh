#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# restore-grub.sh — Полное восстановление Arch Linux (fstab + UKI + GRUB UEFI)
# Ноутбук HONOR (dual-boot с Windows) | Запуск из Live-USB (archiso)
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
    uuid="$(blkid -s UUID -o value "$dev" 2>/dev/null || true)"
    partuuid="$(blkid -s PARTUUID -o value "$dev" 2>/dev/null || true)"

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
log "Этап 1/5: Проверка прав, утилит и режима UEFI"

if [[ "${EUID}" -ne 0 ]]; then
  err "Запустите скрипт от имени root."
  exit 1
fi

if ! command -v arch-chroot >/dev/null 2>&1; then
  err "Команда arch-chroot не найдена. Запускайте скрипт из archiso."
  exit 1
fi

if [[ ! -d /sys/firmware/efi/efivars ]] || ! compgen -G "/sys/firmware/efi/efivars/*" >/dev/null; then
  err "Не найден или пуст /sys/firmware/efi/efivars. Загрузка НЕ в режиме UEFI!"
  exit 1
fi
ok "Режим UEFI подтверждён."

# --- ЭТАП 2. Монтирование корня, /home и починка UUID в /etc/fstab ---
log "Этап 2/5: Монтирование корня, /home и проверка /etc/fstab"

safe_mount "$ROOT_DEV" "$MNT_DIR"
safe_mount "$HOME_DEV" "$MNT_DIR/home"

EFI_MNT="$(detect_efi_mountpoint "$MNT_DIR/etc/fstab" "$EFI_DEV")"
TARGET_EFI_MNT="${MNT_DIR}${EFI_MNT}"
ok "Точка монтирования EFI: $EFI_MNT (-> $TARGET_EFI_MNT)"

REAL_EFI_UUID="$(blkid -s UUID -o value "$EFI_DEV" 2>/dev/null || true)"
if [[ -z "$REAL_EFI_UUID" ]]; then
  err "Не удалось получить UUID раздела $EFI_DEV!"
  exit 1
fi
ok "Реальный UUID $EFI_DEV: $REAL_EFI_UUID"

if [[ -f "$MNT_DIR/etc/fstab" ]]; then
  current_efi_spec="$(awk -v mp="$EFI_MNT" '
    /^[[:space:]]*#/ || NF < 4 { next }
    $2 == mp { print $1; exit }
  ' "$MNT_DIR/etc/fstab" || true)"

  if [[ -n "$current_efi_spec" && "$current_efi_spec" != "UUID=$REAL_EFI_UUID" ]]; then
    warn "В /mnt/etc/fstab для $EFI_MNT было '$current_efi_spec', а реально 'UUID=$REAL_EFI_UUID'. Исправляем..."
    cp -a "$MNT_DIR/etc/fstab" "$MNT_DIR/etc/fstab.bak"
    awk -v mp="$EFI_MNT" -v new_spec="UUID=$REAL_EFI_UUID" '
      /^[[:space:]]*#/ || NF < 4 { print; next }
      $2 == mp { $1 = new_spec }
      { print }
    ' "$MNT_DIR/etc/fstab.bak" > "$MNT_DIR/etc/fstab.tmp"
    mv -f "$MNT_DIR/etc/fstab.tmp" "$MNT_DIR/etc/fstab"
    ok "UUID в /mnt/etc/fstab исправлен (бэкап: /mnt/etc/fstab.bak)."
  elif [[ -n "$current_efi_spec" ]]; then
    ok "UUID для $EFI_MNT в /mnt/etc/fstab совпадает с $EFI_DEV."
  else
    warn "В /mnt/etc/fstab нет строки для $EFI_MNT — добавляем..."
    cp -a "$MNT_DIR/etc/fstab" "$MNT_DIR/etc/fstab.bak"
    printf 'UUID=%s\t%s\tvfat\trw,relatime,fmask=0077,dmask=0077,codepage=437,iocharset=ascii,shortname=mixed,utf8,errors=remount-ro\t0 2\n' \
      "$REAL_EFI_UUID" "$EFI_MNT" >> "$MNT_DIR/etc/fstab"
    ok "Строка для $EFI_MNT добавлена в /mnt/etc/fstab."
  fi
else
  warn "Файл $MNT_DIR/etc/fstab не найден."
fi

# --- ЭТАП 3. Монтирование EFI (с очисткой лишних точек) ---
log "Этап 3/5: Монтирование EFI-раздела в $TARGET_EFI_MNT"

for alt_mp in "$MNT_DIR/boot/efi" "$MNT_DIR/efi" "$MNT_DIR/boot"; do
  if [[ "$alt_mp" != "$TARGET_EFI_MNT" ]] && mountpoint -q "$alt_mp"; then
    warn "Отмонтируем лишнюю точку $alt_mp..."
    if ! umount "$alt_mp"; then
      err "Не удалось отмонтировать $alt_mp."
      exit 1
    fi
    ok "Отмонтировано: $alt_mp"
  fi
done

while IFS= read -r existing_mp; do
  if [[ -n "$existing_mp" && "$existing_mp" != "$TARGET_EFI_MNT" ]]; then
    warn "$EFI_DEV был смонтирован в $existing_mp — отмонтируем..."
    if ! umount "$existing_mp"; then
      err "Не удалось отмонтировать $existing_mp."
      exit 1
    fi
    ok "Отмонтировано: $existing_mp"
  fi
done < <(findmnt -rn -o TARGET "$EFI_DEV" 2>/dev/null || true)

safe_mount "$EFI_DEV" "$TARGET_EFI_MNT" "vfat"

log "Текущая схема монтирования и актуальный /mnt/etc/fstab:"
findmnt -R "$MNT_DIR"
grep -E 'boot|efi|home|[[:space:]]/[[:space:]]' "$MNT_DIR/etc/fstab" || true

# --- ЭТАП 4. Пересборка ядра/UKI и восстановление GRUB внутри arch-chroot ---
log "Этап 4/5: Пересборка образов и установка GRUB внутри arch-chroot"

arch-chroot "$MNT_DIR" /usr/bin/env EFI_MNT="$EFI_MNT" bash -euo pipefail <<'EOF'
log()  { printf '\n\033[1;34m[CHROOT INFO]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[CHROOT OK]\033[0m   %s\n' "$*"; }
warn() { printf '\033[1;33m[CHROOT WARN]\033[0m %s\n' "$*"; }
err()  { printf '\033[1;31m[CHROOT ERR]\033[0m  %s\n' "$*" >&2; }

log "Свободное место на /boot:"
df -h /boot

# 1. Создаём /boot/EFI/Linux и проверяем права на запись
if ! mkdir -p /boot/EFI/Linux; then
  err "Не удалось создать /boot/EFI/Linux!"
  exit 1
fi
if [[ ! -w /boot/EFI/Linux ]]; then
  err "Каталог /boot/EFI/Linux недоступен для записи!"
  exit 1
fi
ok "Каталог /boot/EFI/Linux создан и доступен для записи."

# 2. Проверяем наличие пакета linux и нужных утилит
missing_pkgs=()
for pkg in linux grub efibootmgr os-prober dosfstools; do
  if ! pacman -Qi "$pkg" >/dev/null 2>&1; then
    missing_pkgs+=("$pkg")
  fi
done
if (( ${#missing_pkgs[@]} > 0 )); then
  log "Устанавливаем недостающие пакеты: ${missing_pkgs[*]}"
  pacman -Sy --noconfirm --needed "${missing_pkgs[@]}"
fi

if [[ ! -f /boot/vmlinuz-linux ]]; then
  warn "Отсутствует /boot/vmlinuz-linux — переустанавливаем пакет linux..."
  if ! pacman -S --noconfirm linux; then
    pacman -Sy --noconfirm linux
  fi
fi
ok "Ядро /boot/vmlinuz-linux и пакеты GRUB/dosfstools в наличии."

# 3. Всегда начисто пересобираем образы через mkinitcpio -P
if grep -qE '^[[:space:]]*(default|fallback)_uki=' /etc/mkinitcpio.d/linux.preset 2>/dev/null; then
  rm -f /boot/EFI/Linux/arch-linux.efi /boot/EFI/Linux/arch-linux-fallback.efi
fi
log "Пересборка загрузочных образов (mkinitcpio -P)..."
mkinitcpio -P
ok "mkinitcpio -P выполнен успешно."
ls -lh /boot/vmlinuz-linux /boot/initramfs-linux*.img /boot/EFI/Linux/*.efi 2>/dev/null || true

# 4. Один запуск grub-install --removable
log "Установка GRUB: grub-install --target=x86_64-efi --efi-directory=$EFI_MNT --bootloader-id=GRUB --removable"
grub-install --target=x86_64-efi --efi-directory="$EFI_MNT" --bootloader-id=GRUB --removable
ok "grub-install выполнен."

log "Текущие записи UEFI (efibootmgr -v):"
efibootmgr -v || warn "Не удалось вывести записи efibootmgr."

# 5. Синхронизация BOOTX64.EFI и EFI/GRUB/grubx64.efi
GRUB_EFI="$EFI_MNT/EFI/GRUB/grubx64.efi"
FALLBACK_EFI="$EFI_MNT/EFI/BOOT/BOOTX64.EFI"

if [[ -f "$FALLBACK_EFI" ]]; then
  mkdir -p "$EFI_MNT/EFI/GRUB"
  if [[ ! -f "$GRUB_EFI" ]] || ! cmp -s "$FALLBACK_EFI" "$GRUB_EFI"; then
    cp -f "$FALLBACK_EFI" "$GRUB_EFI"
    ok "Обновлён $GRUB_EFI из свежего $FALLBACK_EFI."
  else
    ok "$GRUB_EFI и $FALLBACK_EFI актуальны и идентичны."
  fi
elif [[ -f "$GRUB_EFI" ]]; then
  mkdir -p "$EFI_MNT/EFI/BOOT"
  cp -f "$GRUB_EFI" "$FALLBACK_EFI"
  ok "Скопирован $GRUB_EFI -> $FALLBACK_EFI."
else
  err "Не найден ни $FALLBACK_EFI, ни $GRUB_EFI!"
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
  ok "GRUB_DISABLE_OS_PROBER=false активен."
else
  warn "В /etc/default/grub не активен GRUB_DISABLE_OS_PROBER=false."
fi

mkdir -p /boot/grub
log "Сборка /boot/grub/grub.cfg..."
grub-mkconfig -o /boot/grub/grub.cfg

if [[ -s /boot/grub/grub.cfg ]] && (grep -q 'menuentry ' /boot/grub/grub.cfg || grep -qE '^\s*uki\b' /boot/grub/grub.cfg); then
  ok "Файл /boot/grub/grub.cfg успешно создан."
else
  err "Файл /boot/grub/grub.cfg пуст или не содержит пунктов загрузки!"
  exit 1
fi

if [[ -x /etc/grub.d/15_uki ]]; then
  if [[ -f /boot/grub/x86_64-efi/blsuki.mod ]]; then
    ok "Модуль /boot/grub/x86_64-efi/blsuki.mod для UKI на месте."
  else
    err "Не найден модуль /boot/grub/x86_64-efi/blsuki.mod!"
    exit 1
  fi
fi
EOF

# --- ЭТАП 5. Итоги и подсказки (без автоперезагрузки) ---
log "Этап 5/5: Готово! Все ошибки исправлены, образы и GRUB пересобраны."
echo "Использованная схема: $ROOT_DEV -> $MNT_DIR | $HOME_DEV -> $MNT_DIR/home | $EFI_DEV -> $TARGET_EFI_MNT"
echo
echo "Дальнейшие действия:"
echo "  1. Размонтируйте и перезагрузитесь вручную (вытащите Live-USB при старте):"
echo "       umount -R /mnt && reboot"
echo "  2. В BIOS ноутбука HONOR (F2) убедитесь, что Secure Boot отключён."
echo
echo "Запасной вариант (если прошивка HONOR проигнорирует запись NVRAM и сразу запустит Windows):"
echo "  Откройте cmd/PowerShell в Windows ОТ ИМЕНИ АДМИНИСТРАТОРА и выполните:"
echo "    bcdedit /set {bootmgr} path \\EFI\\GRUB\\grubx64.efi"
