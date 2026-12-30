#!/bin/sh
set -eu

# === НАСТРОЙКИ (ИЗМЕНИ ПРИ НЕОБХОДИМОСТИ) ===
DISK="/dev/nvme0n1"
HOSTNAME="chimera-slim3"
USERNAME="user"
USER_PASS="1234"
ROOT_PASS="1234"
TIMEZONE="Europe/Kyiv"

# Проверка прав root и режима UEFI
[ "$(id -u)" -eq 0 ] || { echo "Ошибка: запусти скрипт от root (doas sh install.sh)"; exit 1; }
[ -d /sys/firmware/efi/efivars ] || { echo "Ошибка: система должна быть загружена в режиме UEFI!"; exit 1; }

echo ">>> ВНИМАНИЕ: Все данные на $DISK будут уничтожены через 5 секунд (Ctrl+C для отмены)..."
sleep 5

# 1. Разметка диска (GPT: 1G ESP в /boot + остальное ext4 в /)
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

# 2. Монтирование и развертывание базовой системы
mkdir -p /mnt
mount -o noatime,commit=60 "$PART_ROOT" /mnt
mkdir -p /mnt/boot
mount "$PART_EFI" /mnt/boot
chmod 755 /mnt

chimera-bootstrap /mnt
genfstab -U /mnt > /mnt/etc/fstab

# Оптимизация fstab для уменьшения износа NVMe и перенос /tmp в RAM (совместимо с FreeBSD sed)
sed 's|defaults|noatime,commit=60|g' /mnt/etc/fstab > /mnt/etc/fstab.tmp && mv /mnt/etc/fstab.tmp /mnt/etc/fstab
echo "tmpfs /tmp tmpfs defaults,nosuid,nodev,mode=1777 0 0" >> /mnt/etc/fstab

# 3. Передача паролей в chroot через файл.
#    ВАЖЛИВО: heredoc нижче НЕКВОТОВАНИЙ (<<CHROOT), тому зовнішня оболонка розгортає
#    змінні всередині нього. Якщо передавати паролі як $ROOT_PASS прямо в chroot-коді,
#    символи $, ` і \ у паролі з'їдаються або виконуються як команди — і в систему
#    записується ЗОВСІМ ІНШИЙ пароль. Тому паролі пишемо у файл у НОВІЙ системі
#    (змінні розгортаються один раз, вміст файлу вже не інтерпретується).
mkdir -p /mnt/tmp
umask 077
printf 'root:%s\n%s:%s\n' "$ROOT_PASS" "$USERNAME" "$USER_PASS" > /mnt/tmp/.chimera-passwd
umask 022

# 4. Настройка системы внутри chroot (с флагом --interactive=no для apk3)
chimera-chroot /mnt /bin/sh -eu <<CHROOT
apk update
apk upgrade --interactive=no --available

# Разблокировка user-репозитория
apk add --interactive=no chimera-repo-user
apk update

# Установка ядра, микрокода AMD, загрузчика, GNOME, утилит питания, fwupd и софта
apk add --interactive=no \
    base-full \
    linux-stable \
    ucode-amd \
    systemd-boot \
    gnome \
    xdg-desktop-portal-gnome \
    power-profiles-daemon \
    nvme-cli \
    fwupd \
    fwupd-efi \
    fish-shell \
    bash \
    flatpak \
    distrobox \
    podman

# Хостнейм и часовой пояс
echo "$HOSTNAME" > /etc/hostname
ln -sf "../usr/share/zoneinfo/$TIMEZONE" /etc/localtime

# Пароли и пользователь (bash остаётся в системе, fish ставится по умолчанию)
# Паролі беремо з файлу /tmp/.chimera-passwd (створений ДО входу в chroot), а не з змінних,
# щоб символи доллар, апостроф і обратний слеш у паролі не змінювалися при розгортанні
# цього heredoc'а зовнішньою оболонкою.
useradd -m -G wheel,plugdev,video,audio -s /usr/bin/fish "$USERNAME"
chpasswd < /tmp/.chimera-passwd
rm -f /tmp/.chimera-passwd

# Перевірка паролів: виконується з ОКРЕМОГО файла (квотований heredoc), бо основний
# heredoc неквотований і розгорнув би змінні всередині нього зовнішньою оболонкою.
# Якщо пароль не застосувався — падаємо одразу, а не після 20 хвилин встановлення.
cat > /tmp/.verify-passwd.sh <<'VERIFY'
for acc in root "__USERNAME__"; do
    status=\$(passwd -S "\$acc" 2>/dev/null || echo "немає акаунта")
    echo "\$status" | grep -q ' P ' || {
        echo "ПОМИЛКА: пароль для '\$acc' не застосувався! Статус: \$status"
        exit 1
    }
done
echo ">>> Паролі для root і __USERNAME__ успішно застосовано."
VERIFY
sed -i "s|__USERNAME__|$USERNAME|g" /tmp/.verify-passwd.sh
sh /tmp/.verify-passwd.sh
rm -f /tmp/.verify-passwd.sh

# Настройка doas для группы wheel
mkdir -p /etc/doas.d
echo "permit persist :wheel" > /etc/doas.d/wheel.conf

# Настройка subuid/subgid для rootless Podman и Distrobox
echo "$USERNAME:100000:65536" > /etc/subuid
echo "$USERNAME:100000:65536" > /etc/subgid

# Конфиг Distrobox: открывать /bin/bash внутри контейнеров (чтобы не падать из-за отсутствия fish)
mkdir -p "/home/$USERNAME/.config/distrobox"
echo 'container_shell_default="/bin/bash"' > "/home/$USERNAME/.config/distrobox/distrobox.conf"
chown -R "$USERNAME:$USERNAME" "/home/$USERNAME/.config"

# GDM автологин сразу на рабочий стол GNOME
mkdir -p /etc/gdm
cat <<GDM > /etc/gdm/custom.conf
[daemon]
AutomaticLoginEnable=True
AutomaticLogin=$USERNAME
GDM

# Zram (50% от RAM со сжатием zstd)
cat <<ZRAM > /etc/dinit-zram.conf
[zram0]
size = (/ ram 2)
algorithm = zstd
ZRAM

# Загрузка модулей Lenovo IdeaPad и AMD PMC для корректного управления питанием и сном
mkdir -p /etc/modules-load.d
printf "ideapad_laptop\namd_pmc\n" > /etc/modules-load.d/lenovo.conf

# Оптимизация памяти и уменьшение количества записей на NVMe
mkdir -p /etc/sysctl.d
cat <<SYSCTL > /etc/sysctl.d/99-nvme-tune.conf
vm.swappiness = 100
vm.vfs_cache_pressure = 50
vm.dirty_writeback_centisecs = 1500
SYSCTL

# Сервис для активации тихого профиля power-saver при старте (турбо-буст CPU остаётся включённым)
cat <<'QUIET' > /etc/dinit.d/lenovo-quiet
type = scripted
command = /bin/sh -c 'sleep 2; powerprofilesctl set power-saver 2>/dev/null || true'
depends-on = power-profiles-daemon
QUIET

# Настройка командной строки ядра.
# ВАЖЛИВО: gen-systemd-boot СОРСИТЬ цей файл як shell-скрипт і читає змінні
# SD_BOOT_CMDLINE / SD_BOOT_CMDLINE_DEFAULT. Старе ім'я KERNEL_CMDLINE воно
# ніколи не читало, тому параметри не потрапляли у завантаження взагалі.
#
# splash потрібен лише якщо встановлено plymouth (без нього це марний параметр).
mkdir -p /etc/default
cat <<SDBOOT > /etc/default/systemd-boot
if command -v plymouth >/dev/null 2>&1; then
    SD_BOOT_CMDLINE_DEFAULT="quiet splash"
else
    SD_BOOT_CMDLINE_DEFAULT="quiet"
fi

# Вимкнення вбудованої клавіатури ноутбука (Lenovo IdeaPad).
# ЗАЛИШЕНО ВИМКНЕНИМ навмисно: зараз вбудована клавіатура працює, і якщо її
# вимкнути без зовнішньої клавіатури — не зможеш увійти. Розкоментуй, якщо
# вбудована клавіатура зламана і є зовнішня:
# SD_BOOT_CMDLINE="i8042.nokbd"
SDBOOT

# Установка и генерация конфигурации systemd-boot
update-initramfs -c -k all
bootctl install --esp-path=/boot
gen-systemd-boot

# Подключение Flathub, установка Bazaar и DistroShelf, доступ к темам GTK
# ВАЖЛИВО: URL должен указывать на .flatpakrepo (там GPG-ключ), а не на сайт flathub.org
flatpak remote-delete --force flathub 2>/dev/null || true
flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
flatpak update --noninteractive || true
flatpak install -y --noninteractive flathub io.github.kolunmi.Bazaar com.ranfdev.DistroShelf
flatpak override --filesystem=xdg-config/gtk-3.0:ro --filesystem=xdg-config/gtk-4.0:ro

# Включение системных сервисов dinit
dinitctl -o enable gdm
dinitctl -o enable networkmanager
dinitctl -o enable bluetoothd
dinitctl -o enable chronyd
dinitctl -o enable zram-device@zram0
dinitctl -o enable power-profiles-daemon
dinitctl -o enable lenovo-quiet
CHROOT

umount -R /mnt
echo ">>> Установка успешно завершена! Извлеки флешку и выполни: reboot"
