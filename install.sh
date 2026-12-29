#!/bin/sh
set -eu

# === НАЛАШТУВАННЯ (ЗМІНИ ЗА ПОТРЕБИ) ===
DISK="/dev/nvme0n1"
HOSTNAME="chimera-slim3"
USERNAME="user"
USER_PASS="1234"
ROOT_PASS="1234"
TIMEZONE="Europe/Kyiv"

# Перевірка прав root та режиму UEFI
[ "$(id -u)" -eq 0 ] || { echo "Помилка: запусти скрипт від root (doas sh install.sh)"; exit 1; }
[ -d /sys/firmware/efi/efivars ] || { echo "Помилка: система має бути завантажена в режимі UEFI!"; exit 1; }

echo ">>> УВАГА: Усі дані на $DISK буде знищено через 5 секунд (Ctrl+C для скасування)..."
sleep 5

# 1. Розмітка диска (GPT: 1G ESP у /boot + решта ext4 у /)
umount -R /mnt 2>/dev/null || true
wipefs -af "$DISK"
sfdisk "$DISK" <<EOF
label: gpt
name=esp, size=1G, type="EFI System"
name=root, type="Linux root (x86-64)"
EOF

case "$DISK" in
    *nvme*|*mmcblk*) PART_EFI="${DISK}p1"; PART_ROOT="${DISK}p2" ;;
    *)               PART_EFI="${DISK}1";  PART_ROOT="${DISK}2"  ;;
esac

mkfs.vfat -F32 -n EFI "$PART_EFI"
mkfs.ext4 -F -m 1 -L chimera "$PART_ROOT"

# 2. Монтування та розгортання базової системи
mkdir -p /mnt
mount -o noatime,commit=60 "$PART_ROOT" /mnt
mkdir -p /mnt/boot
mount "$PART_EFI" /mnt/boot
chmod 755 /mnt

chimera-bootstrap /mnt
genfstab -U /mnt > /mnt/etc/fstab

# Оптимізація fstab для зменшення зносу NVMe та перенесення /tmp у RAM
sed -i 's|defaults|noatime,commit=60|g' /mnt/etc/fstab
echo "tmpfs /tmp tmpfs defaults,nosuid,nodev,mode=1777 0 0" >> /mnt/etc/fstab

# 3. Налаштування системи всередині chroot
chimera-chroot /mnt /bin/sh -eu <<CHROOT
apk update
apk upgrade --available

# Розблокування user-репозиторію
apk add chimera-repo-user
apk update

# Встановлення ядра, мікрокоду AMD, завантажувача, GNOME, утиліт живлення, fwupd та софту
apk add \
    base-full \
    linux-stable \
    amd-ucode \
    systemd-boot \
    gnome \
    xdg-desktop-portal-gnome \
    power-profiles-daemon \
    nvme-cli \
    fwupd \
    fwupd-efi \
    fish \
    bash \
    flatpak \
    distrobox \
    podman

# Хостнейм та часовий пояс
echo "$HOSTNAME" > /etc/hostname
ln -sf "../usr/share/zoneinfo/$TIMEZONE" /etc/localtime

# Паролі та користувач (bash залишається в системі, fish ставиться за замовчуванням)
echo "root:$ROOT_PASS" | chpasswd
useradd -m -G wheel,plugdev,video,audio -s /usr/bin/fish "$USERNAME"
echo "$USERNAME:$USER_PASS" | chpasswd

# Налаштування doas для групи wheel
mkdir -p /etc/doas.d
echo "permit persist :wheel" > /etc/doas.d/wheel.conf

# GDM автологін одразу на робочий стіл GNOME
mkdir -p /etc/gdm
cat <<GDM > /etc/gdm/custom.conf
[daemon]
AutomaticLoginEnable=True
AutomaticLogin=$USERNAME
GDM

# Zram (50% від RAM зі стисненням zstd)
cat <<ZRAM > /etc/dinit-zram.conf
[zram0]
size = (/ ram 2)
algorithm = zstd
ZRAM

# Завантаження модулів Lenovo IdeaPad та AMD PMC для коректного керування живленням і сном
mkdir -p /etc/modules-load.d
printf "ideapad_laptop\namd_pmc\n" > /etc/modules-load.d/lenovo.conf

# Оптимізація пам'яті та зменшення кількості записів на NVMe
mkdir -p /etc/sysctl.d
cat <<SYSCTL > /etc/sysctl.d/99-nvme-tune.conf
vm.swappiness = 100
vm.vfs_cache_pressure = 50
vm.dirty_writeback_centisecs = 1500
SYSCTL

# Сервіс для активації тихого профілю power-saver при старті (турбо-буст CPU залишається увімкненим)
cat <<'QUIET' > /etc/dinit.d/lenovo-quiet
type = scripted
command = /bin/sh -c 'sleep 2; powerprofilesctl set power-saver 2>/dev/null || true'
depends-on = power-profiles-daemon
QUIET

# Вимкнення вбудованої клавіатури ноутбука через параметр ядра i8042.nokbd
mkdir -p /etc/default
cat <<SDBOOT > /etc/default/systemd-boot
KERNEL_CMDLINE="quiet splash i8042.nokbd"
SDBOOT

# Встановлення та генерація конфігурації systemd-boot
update-initramfs -c -k all
bootctl install --esp-path=/boot
gen-systemd-boot

# Підключення Flathub та встановлення Bazaar і DistroShelf
flatpak remote-add --if-not-exists flathub https://flathub.org
flatpak install -y --noninteractive flathub \
    io.github.kolunmi.Bazaar \
    com.ranfdev.DistroShelf

# Увімкнення системних сервісів dinit
dinitctl -o enable gdm
dinitctl -o enable networkmanager
dinitctl -o enable bluetoothd
dinitctl -o enable chronyd
dinitctl -o enable zram-device@zram0
dinitctl -o enable power-profiles-daemon
dinitctl -o enable lenovo-quiet
CHROOT

umount -R /mnt
echo ">>> Встановлення успішно завершено! Витягни флешку та виконай: reboot"
