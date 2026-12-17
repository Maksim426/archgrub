arch-chroot /mnt bash -c '
  ls -la /etc/grub.d/
  echo "--- linux.preset ---"
  grep -vE "^\s*#|^\s*$" /etc/mkinitcpio.d/linux.preset
  echo "--- grub.cfg entries ---"
  grep -n "menuentry" /boot/grub/grub.cfg
'
