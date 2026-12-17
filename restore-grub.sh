arch-chroot /mnt bash -c '
  sed -n "/15_uki/,/20_linux_xen/p" /boot/grub/grub.cfg
  ls -lh /boot/grub/x86_64-efi/uki.mod
  grep -E "GRUB_TIMEOUT|GRUB_DEFAULT" /etc/default/grub
  rm -f /boot/EFI/Linux/arch-linux.efi && mkinitcpio -P
  ls -lh /boot/EFI/Linux/
'
