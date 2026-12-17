arch-chroot /mnt bash -c '
  cat /etc/grub.d/15_uki
  echo "--- 40_custom ---"
  cat /etc/grub.d/40_custom
  echo "--- mkinitcpio ---"
  mkinitcpio -P
  ls -lh /boot/EFI/Linux/
'
