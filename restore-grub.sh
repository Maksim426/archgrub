arch-chroot /mnt bash -c 'ls -la /etc/grub.d/; echo "---"; grep -vE "^\s*#|^\s*$" /etc/mkinitcpio.d/linux.preset; echo "---"; grep -n "menuentry" /boot/grub/grub.cfg'
