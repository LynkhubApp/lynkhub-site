#!/bin/sh
""":"
umask 077
if ! command -v apk >/dev/null || [ ! -f /etc/alpine-release ]; then
    echo 'Откройте iSH Shell на iPhone и вставьте команду туда.'
    exit 1
fi
printf '\n\033[1mУстановка Lynk Hub с iPhone\033[0m\n\n'
echo '• Если нужно, установлю инструменты внутри iSH. Они останутся в приложении.'
if [ -n "$1" ]; then
    echo '• Подключусь к указанному экрану машины.'
else
    echo '• Поищу экран машины в режиме модема iPhone.'
fi
echo '• Перед установкой покажу экран и спрошу разрешение.'
printf '\n\033[1mПродолжить? [y/N] \033[0m'
read -r answer || exit 0
case "$answer" in
    y|Y|yes|д|Д|да|Да) ;;
    *) echo 'Запуск отменён.'; exit 0 ;;
esac
if ! command -v python3 >/dev/null || ! command -v openssl >/dev/null || [ ! -s /etc/ssl/certs/ca-certificates.crt ]; then
    echo 'Подготавливаю инструменты. Это может занять несколько минут.'
    echo 'Оставьте iSH открытым и не блокируйте iPhone.'
    prepare_tools() {
        apk add --no-cache python3 openssl ca-certificates && return 0
        # The iSH snapshot repository may be offline. Use the same signed Alpine branch.
        branch=$(cut -d. -f1,2 /etc/alpine-release)
        case "$branch" in
            3.[0-9][0-9]) ;;
            *) return 1 ;;
        esac
        apk --repositories-file /dev/null -X "https://dl-cdn.alpinelinux.org/alpine/v$branch/main" \
            --no-cache add python3 openssl ca-certificates
    }
    until prepare_tools >/dev/null 2>&1; do
        echo 'Не удалось подготовить инструменты. Проверьте интернет на iPhone.'
        printf 'Попробовать ещё раз? [y/N] '
        read -r answer || exit 1
        case "$answer" in y|Y|yes|д|Д|да|Да) ;; *) exit 1 ;; esac
    done
fi
echo 'Инструменты готовы. Запускаю установщик…'
exec python3 -I -u "$0" "$@"
":"""
import base64
import hashlib
import http.client
import ipaddress
import json
import os
import re
import select
import socket
import struct
import subprocess
import sys
import tempfile
import time
import urllib.request
from contextlib import closing

PACKAGE = "dev.varakin.lynkhub"
MIRROR = "https://reports.lynkhub.ru:8443/dl"
REPO = "LynkhubApp/lynk-hub-releases"
PORTS = (5555, 5556)
MAX_APK = 150_000_000
HEADER = struct.Struct("<4s5I")
PRIVATE = tuple(map(ipaddress.ip_network, ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")))
HOTSPOT = ipaddress.ip_network("172.20.10.0/28")


class Stop(Exception):
    pass


def bold(text):
    return "\033[1m" + text + "\033[0m" if sys.stdout.isatty() and "NO_COLOR" not in os.environ else text


def confirm(text):
    return input(bold(text + " [y/N] ")).strip().lower() in ("y", "yes", "д", "да")


def endpoint(value):
    host, sep, port = value.strip().partition(":")
    try:
        addr = ipaddress.IPv4Address(host)
    except ValueError:
        return None
    if str(addr) != host or not any(addr in net for net in PRIVATE):
        return None
    if sep and port not in ("5555", "5556"):
        return None
    return host, (int(port),) if sep else PORTS


def manual():
    print("\nНапример, 192.168.1.25")
    while True:
        value = input(bold("Введите IP-адрес экрана машины") + " (Ввод для отмены) ").strip()
        if not value:
            return None
        target = endpoint(value)
        if target:
            return target
        print("Проверьте адрес. Введите четыре числа через точки, порт можно не указывать.")


def packet(tag, a=0, b=0, data=b""):
    return HEADER.pack(tag, a, b, len(data), sum(data) & 0xffffffff,
                       int.from_bytes(tag, "little") ^ 0xffffffff) + data


HELLO = packet(b"CNXN", 0x01000000, 1024 * 1024, b"host::\0")


def receive(sock):
    def read(size):
        buf = bytearray()
        while len(buf) < size:
            part = sock.recv(size - len(buf))
            if not part:
                raise ConnectionError
            buf.extend(part)
        return bytes(buf)
    tag, a, b, size, check, magic = HEADER.unpack(read(HEADER.size))
    if magic != (int.from_bytes(tag, "little") ^ 0xffffffff) or size > 1024 * 1024:
        raise ConnectionError
    data = read(size)
    if (sum(data) & 0xffffffff) != check:
        raise ConnectionError
    return tag, a, b, data


def discover():
    # Only look for the vehicle on the iPhone's own Personal Hotspot.
    router = str(HOTSPOT[1])
    pending = {}
    found = set()
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as local:
            local.bind((router, 0))
        for host in list(HOTSPOT.hosts())[1:]:
            for port in PORTS:
                sock = socket.socket()
                pending[sock] = (str(host), port)
                sock.setblocking(False)
                sock.connect_ex(pending[sock])
        end = time.monotonic() + 3
        while pending and time.monotonic() < end:
            ready = select.select([], list(pending), [], max(0, end - time.monotonic()))[1]
            for sock in ready:
                host, _ = pending.pop(sock)
                with sock:
                    try:
                        sock.settimeout(1.5)
                        sock.getpeername()
                        sock.sendall(HELLO)
                        if receive(sock)[0] in (b"AUTH", b"CNXN"):
                            found.add(host)
                    except OSError:
                        pass
    except OSError:
        pass
    finally:
        for sock in pending:
            sock.close()
    return sorted(found)


def find_target():
    while True:
        print("\nИщу экран машины. Если iPhone запросит доступ к локальной сети, разрешите его.")
        hosts = discover()
        if len(hosts) == 1:
            print("Найден адрес экрана машины — " + hosts[0])
            return endpoint(hosts[0])
        if hosts:
            print("Выберите адрес экрана машины.")
            for i, host in enumerate(hosts, 1):
                print(f"{i}. {host}")
            choice = input("Номер или Ввод для ручного ввода IP ")
            if choice in [str(i) for i in range(1, len(hosts) + 1)]:
                return endpoint(hosts[int(choice) - 1])
            return manual()
        print("Экран не найден. Проверьте подключение к режиму модема и отладку по сети.")
        choice = input(bold("1 — повторить поиск, 2 — ввести IP, Ввод — отменить "))
        if choice == "2":
            return manual()
        if not choice or choice == "0":
            return None


class Identity:
    def __init__(self, path):
        self.path = path
        self.public = None

    def openssl(self, *args, data=b""):
        try:
            return subprocess.run(["openssl", *args], input=data, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, check=True, timeout=150).stdout
        except (OSError, subprocess.SubprocessError) as error:
            raise Stop("Не удалось подготовить ключ подключения в iSH.") from error

    def prepare(self):
        if self.public:
            return
        print("Готовлю временный ключ подключения…")
        self.openssl("genrsa", "-out", self.path, "2048")
        raw = self.openssl("rsa", "-in", self.path, "-noout", "-modulus")
        n = int(raw.strip().split(b"=")[-1], 16)
        # Android's RSAPublicKey structure, little endian, 64 words.
        pub = struct.pack("<II256s256sI", 64, -pow(n, -1, 1 << 32) & 0xffffffff,
                          n.to_bytes(256, "little"), pow(2, 4096, n).to_bytes(256, "little"), 65537)
        self.public = base64.b64encode(pub) + b" LynkHub@iPhone\0"

    def sign(self, token):
        if len(token) != 20:
            raise ConnectionError
        return self.openssl("pkeyutl", "-sign", "-inkey", self.path,
                            "-pkeyopt", "digest:sha1", data=token)


def authorize(sock, key):
    sock.settimeout(10)
    sock.sendall(HELLO)
    tag, a, b, data = receive(sock)
    if tag == b"AUTH" and a == 1:
        sock.sendall(packet(b"AUTH", 2, data=key.sign(data)))
        tag, a, b, data = receive(sock)
        if tag == b"AUTH" and a == 1:
            print(bold("На водительском экране машины нажмите «Разрешить»."))
            sock.settimeout(90)
            sock.sendall(packet(b"AUTH", 3, data=key.public))
            tag, a, b, data = receive(sock)
    if tag != b"CNXN" or b < 4096:
        raise ConnectionError
    return min(b, 65536)


class Screen:
    def __init__(self, sock, chunk, address):
        self.sock, self.chunk, self.address = sock, chunk, address
        self.stream = 0

    def run(self, service, apk=None):
        self.stream += 1
        local = self.stream
        remote = None
        out = bytearray()
        sending = apk is not None
        self.sock.settimeout(180 if sending else 25)
        self.sock.sendall(packet(b"OPEN", local, data=service.encode("ascii") + b"\0"))
        while True:
            tag, peer, dest, data = receive(self.sock)
            if dest != local or (remote is not None and peer != remote):
                raise ConnectionError
            if tag == b"OKAY":
                remote = peer
                if sending:
                    part = apk.read(self.chunk)
                    if part:
                        self.sock.sendall(packet(b"WRTE", local, remote, part))
                    else:
                        sending = False
                        print("Устанавливаю Lynk Hub…")
            elif tag == b"WRTE" and remote:
                if len(out) + len(data) > 1024 * 1024:
                    raise ConnectionError
                out.extend(data)
                self.sock.sendall(packet(b"OKAY", local, remote))
            elif tag == b"CLSE" and remote:
                self.sock.sendall(packet(b"CLSE", local, remote))
                return out.decode("utf-8", "replace").strip()
            else:
                raise ConnectionError

    def shell(self, command):
        return self.run("shell:" + command)

    def verify_screen(self):
        if self.shell("getprop ro.product.model") != "L946" or self.shell("getprop ro.vendor.dhu") != "1":
            raise Stop("Это не водительский экран L946. Установка на него недоступна.")
        profile = self.shell("am get-current-user")
        if not re.fullmatch(r"0|[1-9][0-9]{0,5}", profile):
            raise Stop("Не удалось проверить активный профиль на экране машины.")
        return profile

    def current(self):
        text = self.shell("dumpsys package " + PACKAGE)
        match = re.search(r"(?m)^\s*versionCode=([0-9]{1,9})\b", text)
        if match:
            return int(match[1])
        if text and "Unable to find package" not in text and "Unknown package" not in text:
            raise Stop("Не удалось определить установленную версию Lynk Hub.")
        return 0

    def matches(self, profile, digest):
        path = self.shell(f"pm path --user {profile} {PACKAGE}")
        if not re.fullmatch(r"package:/[a-zA-Z0-9_./~+=-]+\.apk", path):
            return False
        return self.shell("sha256sum " + path[8:]).startswith(digest + " ")


def metadata(url):
    with urllib.request.urlopen(url, timeout=30) as response:
        return json.loads(response.read(2_000_000))


def release():
    for github in (False, True):
        try:
            if github:
                obj = metadata(f"https://api.github.com/repos/{REPO}/releases/latest")
                name = obj["tag_name"].lstrip("v")
                version = re.match(r"versionCode:\s*(\d+)\b", obj["body"]).group(1)
                asset = next(a for a in obj["assets"] if a["name"] == "LynkHub.apk")
                url = f"https://github.com/{REPO}/releases/download/v{name}/LynkHub.apk"
                digest = asset["digest"].split("sha256:")[1]
                if url != asset["browser_download_url"]:
                    continue
            else:
                obj = metadata(MIRROR + "/latest.json")["hub"]
                name, version, digest = obj["versionName"], obj["versionCode"], obj["sha256"]
                url = MIRROR + "/LynkHub.apk"
                if url != obj["url"]:
                    continue
            if (re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9.-]+)?", name)
                    and re.fullmatch(r"[1-9][0-9]{0,8}", str(version))
                    and re.fullmatch(r"[a-f0-9]{64}", digest)):
                return name, int(version), url, digest
        except (OSError, http.client.HTTPException, ValueError, LookupError, TypeError, AttributeError, StopIteration):
            continue
    raise Stop("Не удалось узнать версию Lynk Hub. Проверьте интернет на iPhone.")


def download(url, digest, path):
    check = hashlib.sha256()
    size = 0
    try:
        with urllib.request.urlopen(url, timeout=60) as response, open(path, "wb") as file:
            while True:
                chunk = response.read(65536)
                if not chunk:
                    break
                size += len(chunk)
                if size > MAX_APK:
                    raise Stop("Размер файла Lynk Hub превышает допустимый.")
                file.write(chunk)
                check.update(chunk)
    except (OSError, http.client.HTTPException) as error:
        raise Stop("Не удалось скачать Lynk Hub. Проверьте интернет и свободное место на iPhone.") from error
    if not size or check.hexdigest() != digest:
        raise Stop("Файл Lynk Hub не прошёл проверку. Установка отменена.")
    return size


def install(screen, folder):
    profile = screen.verify_screen()
    current = screen.current()
    print("Проверяю версию Lynk Hub…")
    name, version, url, digest = release()
    if current > version:
        raise Stop("На экране машины уже стоит более новая версия Lynk Hub. Она сохранена.")
    if current == version and screen.matches(profile, digest):
        print(bold(f"Lynk Hub {name} уже установлен."))
        return
    print(bold("\nПроверьте экран перед установкой"))
    print(f"Экран машины — L946 ({screen.address})")
    print(f"Версия Lynk Hub — {name}")
    question = ("Обновить Lynk Hub на этом экране?" if current and current < version
                else "Установить Lynk Hub на этот экран?")
    if not confirm(question):
        print("Установка отменена.")
        return
    print("Скачиваю и проверяю Lynk Hub…")
    path = os.path.join(folder, "LynkHub.apk")
    size = download(url, digest, path)
    if screen.verify_screen() != profile or screen.current() != current:
        raise Stop("На экране сменился профиль или версия приложения. Запустите установку заново.")
    print("Передаю Lynk Hub на экран машины…")
    with open(path, "rb") as file:
        result = screen.run(f"exec:cmd package install -S {size} -r --user {profile}", file)
    if "Success" not in result.splitlines():
        raise Stop("Экран машины не подтвердил установку Lynk Hub.")
    print("Проверяю установленное приложение…")
    if (screen.verify_screen() != profile or screen.current() != version
            or not screen.matches(profile, digest)):
        raise Stop("Не удалось подтвердить версию или целостность Lynk Hub на экране машины.")
    started = screen.shell(f"am start --user {profile} -n {PACKAGE}/.MainActivity")
    if "Starting: Intent" in started and "Error" not in started:
        print(bold(f"\nLynk Hub {name} установлен и запущен."))
    else:
        print(bold(f"\nLynk Hub {name} установлен. Откройте его на экране машины."))


def connect(target, key):
    host, ports = target
    for port in ports:
        print(f"Подключаюсь к экрану машины — {host}:{port}…")
        try:
            sock = socket.create_connection((host, port), timeout=5)
        except OSError:
            continue
        try:
            chunk = authorize(sock, key)
            return Screen(sock, chunk, f"{host}:{port}")
        except OSError:
            sock.close()
        except BaseException:
            sock.close()
            raise
    raise ConnectionError


def main(value):
    target = (endpoint(value) or manual()) if value else find_target()
    with tempfile.TemporaryDirectory(prefix="lynkhub-") as folder:
        key = Identity(os.path.join(folder, "key"))
        while target:
            key.prepare()
            try:
                screen = connect(target, key)
                with closing(screen.sock):
                    print("Соединение установлено.")
                    install(screen, folder)
                return
            except OSError:
                print("Нет связи с экраном машины. Проверьте Wi-Fi и разрешите подключение на экране.")
            except Stop as error:
                print(str(error))
            while True:
                answer = input(bold("1 — повторить, 2 — другой IP, 3 — поиск, Ввод — отменить ")).strip()
                if answer in ("", "0", "1", "2", "3"):
                    break
            if answer == "2":
                target = manual()
            elif answer == "3":
                target = find_target()
            elif answer != "1":
                break
    print("Работа завершена.")


if __name__ == "__main__":
    try:
        main(sys.argv[1] if len(sys.argv) > 1 else "")
    except (EOFError, KeyboardInterrupt):
        print("\nРабота остановлена.")
    except Stop as error:
        sys.exit(str(error))
    except Exception:
        sys.exit("Установщик остановился. Проверьте связь и запустите команду ещё раз.")
