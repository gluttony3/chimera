# chimera

Автоматичний встановник Chimera Linux (GNOME, systemd-boot, UEFI) для Lenovo IdeaPad.

## Швидкий старт — одна команда

Відкрий термінал на LiveUSB (Chimera live) і встав цю одну команду:

```sh
sh -c 'command -v git      >/dev/null 2>&1 || apk add git; \
       command -v sfdisk   >/dev/null 2>&1 || apk add util-linux; \
       command -v mkfs.vfat >/dev/null 2>&1 || apk add dosfstools; \
       command -v mkfs.ext4 >/dev/null 2>&1 || apk add e2fsprogs; \
       command -v genfstab >/dev/null 2>&1 || apk add util-linux; \
       rm -rf /tmp/chimera && \
       git clone https://github.com/gluttony3/chimera /tmp/chimera && \
       cd /tmp/chimera && sh install.sh'
```

Що робить команда:

1. Перевіряє наявність `git`, `sfdisk`, `mkfs.vfat`, `mkfs.ext4`, `genfstab` і встановлює
   відсутні пакети через `apk` (LiveUSB може їх не мати).
2. Клонує репозиторій у `/tmp/chimera`.
3. Запускає `install.sh` від імені root.

Якщо ти не root — спершу підніми привілеї:

```sh
doas sh -c 'command -v git >/dev/null 2>&1 || apk add git; rm -rf /tmp/chimera && git clone https://github.com/gluttony3/chimera /tmp/chimera && cd /tmp/chimera && sh install.sh'
```

## Перед запуском

Відкрий `install.sh` і перевір змінні у блоці «НАЛАШТУВАННЯ»:

| Змінна      | Опис                                          |
|-------------|-----------------------------------------------|
| `DISK`      | Цільовий диск (**дані буде знищено!**)        |
| `HOSTNAME`  | Ім'я машини                                  |
| `USERNAME`  | Ім'я користувача                             |
| `USER_PASS` | Пароль користувача                            |
| `ROOT_PASS` | Пароль root                                   |
| `TIMEZONE`  | Часовий пояс                                 |

## Вимоги

- Завантаження в режимі **UEFI** (скрипт перевіряє `/sys/firmware/efi/efivars`).
- Права root.
- Увага: скрипт **стирає весь вказаний диск** (5 секунд на скасування, Ctrl+C).

## Після встановлення

```sh
reboot
```
