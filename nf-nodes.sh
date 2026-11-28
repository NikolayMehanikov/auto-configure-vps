#!/usr/bin/env bash
set -Eeuo pipefail

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PYTHONUTF8=1

if ! command -v python3 >/dev/null 2>&1; then
    if [[ "$#" -gt 0 ]]; then
        printf '%s\n' 'Для служебных режимов требуется установленный python3.' >&2
        exit 1
    fi

    if [[ "$EUID" -ne 0 ]] || ! command -v apt-get >/dev/null 2>&1; then
        printf '%s\n' 'Нужен python3. Запусти скрипт от root на Debian или Ubuntu.' >&2
        exit 1
    fi

    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends python3
fi

if ! python3 -c '
import sys
sys.exit(sys.version_info < (3, 9))
'; then
    printf '%s\n' 'Нужен Python 3.9+: используй Debian 11+ или Ubuntu 22.04+.' >&2
    exit 1
fi

nocta_python_source=$(mktemp)
trap 'rm -f -- "$nocta_python_source"' EXIT

cat > "$nocta_python_source" <<'NOCTA_PYTHON'
import base64
import datetime
import glob
import json
import os
import pathlib
import re
import secrets
import shlex
import shutil
import signal
import socket
import stat
import string
import subprocess
import sys
import tempfile
import time

VERSION = "1.1"
STATE_DIR = pathlib.Path("/var/lib/nocta-node-setup")
STATE_FILE = STATE_DIR / "state.json"
BACKUP_DIR = pathlib.Path("/var/backups/nocta-node-setup")
INSTALLED_SCRIPT = pathlib.Path("/usr/local/sbin/nocta-node-setup")
SSH_MAIN = pathlib.Path("/etc/ssh/sshd_config")
SSH_MANAGED = pathlib.Path("/etc/ssh/nocta-node.conf")
SSH_SOCKET_CONFIG = pathlib.Path(
    "/etc/systemd/system/ssh.socket.d/99-nocta-listen.conf"
)
FAIL2BAN_CONFIG = pathlib.Path("/etc/fail2ban/jail.d/99-zz-nocta-node.local")
NETWORK_CONFIG = pathlib.Path("/etc/sysctl.d/99-zz-nocta-media-node.conf")
MODULES_CONFIG = pathlib.Path("/etc/modules-load.d/nocta-media-node.conf")
SERVICE_FILE = pathlib.Path("/etc/systemd/system/nocta-node-network.service")
TIMER_FILE = pathlib.Path("/etc/systemd/system/nocta-node-network.timer")
ROLE_CONTAINERS = {
    "storage": {"node-agent", "node-agent-caddy", "node-agent-nginx-vod"},
    "edge": {"edge-agent", "edge-caddy", "edge-nginx"},
}
NETWORK_KEYS = (
    "net.core.default_qdisc",
    "net.ipv4.tcp_congestion_control",
    "net.core.rmem_max",
    "net.core.wmem_max",
    "net.ipv4.tcp_rmem",
    "net.ipv4.tcp_wmem",
    "net.core.somaxconn",
    "net.ipv4.tcp_max_syn_backlog",
    "net.core.netdev_max_backlog",
    "net.ipv4.tcp_moderate_rcvbuf",
    "net.ipv4.tcp_mtu_probing",
    "net.ipv4.tcp_slow_start_after_idle",
)
COLOR = sys.stdout.isatty() and "NO_COLOR" not in os.environ
QUIET = False


class SetupError(Exception):
    pass


def styled(text, code):
    if COLOR:
        return f"\033[{code}m{text}\033[0m"
    return text


def message(text, kind="info"):
    if QUIET and kind != "error":
        return
    symbol, color = {
        "info": ("●", "36"),
        "ok": ("✔", "32"),
        "warn": ("▲", "33"),
        "error": ("✘", "31"),
    }[kind]
    print(f"  {styled(symbol, color)} {text}", flush=True)


def step(number, title):
    filled = number * 24 // 6
    bar = "━" * filled + "─" * (24 - filled)
    print(f"\n{styled(f'[{number}/6] {title}', '1;35')}  {styled(bar, '36')}")


def banner():
    print(styled("\n  ╭──────────────────────────────────────────────────╮", "1;36"))
    print(
        styled(f"  │   NOCTA · STORAGE / EDGE                  v{VERSION}   │", "1;36")
    )
    print(styled("  ╰──────────────────────────────────────────────────╯", "1;36"))
    print(f"  Хост: {socket.gethostname()} · {time.strftime('%Y-%m-%d %H:%M:%S')}\n")


def run(arguments, check=True, timeout=30, input_text=None):
    environment = os.environ.copy()
    environment.update({"LC_ALL": "C", "DEBIAN_FRONTEND": "noninteractive"})
    try:
        result = subprocess.run(
            [str(argument) for argument in arguments],
            input=input_text,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            env=environment,
            timeout=timeout,
            check=False,
        )
    except subprocess.TimeoutExpired as error:
        raise SetupError(f"Истекло время выполнения: {arguments[0]}") from error
    if check and result.returncode:
        detail = (result.stderr or result.stdout).strip()[-2500:]
        raise SetupError(f"{arguments[0]}: {detail or 'команда завершилась с ошибкой'}")
    return result


def install_packages():
    packages = [
        "openssh-server",
        "fail2ban",
        "python3-systemd",
        "iproute2",
        "procps",
        "kmod",
        "util-linux",
        "nftables",
        "ca-certificates",
        "logrotate",
    ]
    for command in (
        ["apt-get", "update"],
        ["apt-get", "install", "-y", "--no-install-recommends", *packages],
    ):
        with tempfile.TemporaryFile(mode="w+", encoding="utf-8") as output:
            environment = os.environ.copy()
            environment.update({"LC_ALL": "C", "DEBIAN_FRONTEND": "noninteractive"})
            process = subprocess.Popen(
                command, stdout=output, stderr=output, env=environment
            )
            frames = "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏"
            count = 0
            try:
                while process.poll() is None:
                    if sys.stdout.isatty():
                        print(
                            f"\r  {styled(frames[count % len(frames)], '36')} "
                            f"{' '.join(command[:2])}…",
                            end="",
                            flush=True,
                        )
                    count += 1
                    time.sleep(0.15)
            except BaseException:
                process.wait()
                raise
            finally:
                if sys.stdout.isatty():
                    print("\r\033[2K", end="", flush=True)
            if process.returncode:
                output.seek(0)
                raise SetupError(output.read()[-4000:])
        message(f"{' '.join(command[:2])}: выполнено", "ok")


def atomic_write(path, content, mode=0o600):
    path = pathlib.Path(path)
    if path.is_symlink():
        path = path.resolve(strict=True)
    path.parent.mkdir(parents=True, exist_ok=True)
    old = path.stat() if path.exists() else None
    descriptor, temporary = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    try:
        with os.fdopen(descriptor, "wb") as output:
            output.write(content)
            output.flush()
            os.fsync(output.fileno())
        os.chmod(temporary, stat.S_IMODE(old.st_mode) if old else mode)
        if old and hasattr(os, "chown"):
            os.chown(temporary, old.st_uid, old.st_gid)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def install_runtime(source):
    content = source.read_bytes()
    if content.startswith(b"#!"):
        content = content.partition(b"\n")[2]
    atomic_write(INSTALLED_SCRIPT, b"#!/usr/bin/python3\n" + content, 0o700)
    os.chmod(INSTALLED_SCRIPT, 0o700)


def save_json(path, value):
    atomic_write(
        path, (json.dumps(value, ensure_ascii=False, indent=2) + "\n").encode()
    )


def load_state():
    if not STATE_FILE.exists():
        return {}
    return json.loads(STATE_FILE.read_text(encoding="utf-8"))


def snapshot_files(paths):
    snapshot = {}
    for item in paths:
        path = pathlib.Path(item).resolve()
        if path.exists():
            metadata = path.stat()
            snapshot[str(path)] = {
                "content": base64.b64encode(path.read_bytes()).decode("ascii"),
                "mode": stat.S_IMODE(metadata.st_mode),
                "uid": metadata.st_uid,
                "gid": metadata.st_gid,
            }
        else:
            snapshot[str(path)] = None
    return snapshot


def restore_files(snapshot):
    for name, item in snapshot.items():
        path = pathlib.Path(name)
        if item is None:
            path.unlink(missing_ok=True)
            continue
        atomic_write(path, base64.b64decode(item["content"]), item["mode"])
        os.chmod(path, item["mode"])
        if hasattr(os, "chown"):
            os.chown(path, item["uid"], item["gid"])


def save_backup(snapshot):
    name = (
        datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
        + f"-{os.getpid()}-{secrets.token_hex(3)}"
    )
    directory = BACKUP_DIR / name
    directory.mkdir(parents=True, mode=0o700)
    destination = directory / "files.json"
    save_json(destination, snapshot)
    return str(destination)


def normalize_port(value):
    value = str(value).strip()
    if not re.fullmatch(r"[0-9]{1,10}", value):
        raise ValueError("Порт должен быть целым числом от 1 до 65535")
    port = int(value, 10)
    if not 1 <= port <= 65535:
        raise ValueError("Порт должен быть от 1 до 65535")
    return str(port)


def network_plan(memory_mib, current):
    if memory_mib < 2048:
        cap = 8 * 1024 * 1024
        backlog = 4096
    elif memory_mib < 8192:
        cap = 32 * 1024 * 1024
        backlog = 8192
    else:
        cap = 64 * 1024 * 1024
        backlog = 16384
    result = {}
    fixed = {
        "net.core.default_qdisc": "fq",
        "net.ipv4.tcp_congestion_control": "bbr",
        "net.ipv4.tcp_moderate_rcvbuf": "1",
        "net.ipv4.tcp_slow_start_after_idle": "0",
    }
    minimum = {
        "net.core.rmem_max": cap,
        "net.core.wmem_max": cap,
        "net.core.somaxconn": min(backlog, 8192),
        "net.ipv4.tcp_max_syn_backlog": min(backlog, 8192),
        "net.core.netdev_max_backlog": backlog,
        "net.ipv4.tcp_mtu_probing": 1,
    }
    for key, value in fixed.items():
        if key in current:
            result[key] = value
    for key, value in minimum.items():
        if key in current:
            result[key] = str(max(int(current[key]), value))
    for key in ("net.ipv4.tcp_rmem", "net.ipv4.tcp_wmem"):
        if key in current:
            values = [int(value) for value in current[key].split()]
            if len(values) != 3:
                raise SetupError(f"Неожиданное значение {key}: {current[key]}")
            values[2] = max(values[2], cap)
            result[key] = " ".join(str(value) for value in values)
    return result


def read_sysctls(prefix=()):
    result = {}
    for key in NETWORK_KEYS:
        response = run([*prefix, "sysctl", "-n", key], check=False)
        if response.returncode == 0:
            result[key] = " ".join(response.stdout.split())
    return result


def apply_sysctls(plan, prefix=()):
    before = read_sysctls(prefix)
    changed = []
    try:
        for key, value in plan.items():
            if key not in before or before[key] == value:
                continue
            run([*prefix, "sysctl", "-q", "-w", f"{key}={value}"])
            changed.append(key)
        after = read_sysctls(prefix)
        for key, value in plan.items():
            if key in before and after.get(key) != value:
                raise SetupError(f"Не применился параметр {key}")
    except BaseException:
        for key in reversed(changed):
            run([*prefix, "sysctl", "-q", "-w", f"{key}={before[key]}"], check=False)
        raise
    return len(changed)


def qdisc_commands(interface, entries):
    root = next((entry for entry in entries if entry.get("root")), None)
    if not root:
        return []
    stock = {"pfifo_fast", "pfifo", "bfifo", "fq_codel"}
    if root["kind"] in stock:
        return [["tc", "qdisc", "replace", "dev", interface, "root", "fq"]]
    if root["kind"] != "mq":
        return []
    leaves = [entry for entry in entries if entry.get("parent")]
    if any(entry["kind"] not in stock | {"fq"} for entry in leaves):
        return []
    if root.get("handle") in {"0:", "0:0"}:
        if not any(entry["kind"] in stock for entry in leaves):
            return []
        return [
            ["tc", "qdisc", "replace", "dev", interface, "root", "handle", "1:", "mq"]
        ]
    commands = []
    for entry in leaves:
        if entry["kind"] in stock:
            commands.append(
                [
                    "tc",
                    "qdisc",
                    "replace",
                    "dev",
                    interface,
                    "parent",
                    entry["parent"],
                    "fq",
                ]
            )
    return commands


def apply_qdiscs():
    routes = json.loads(run(["ip", "-j", "route", "show", "default"]).stdout)
    routes += json.loads(run(["ip", "-j", "-6", "route", "show", "default"]).stdout)
    interfaces = {route["dev"] for route in routes if "dev" in route}
    for interface in pathlib.Path("/sys/class/net").iterdir():
        if (interface / "device").exists():
            state = (interface / "operstate").read_text().strip()
            if state in {"up", "unknown"}:
                interfaces.add(interface.name)
    changed = 0
    for interface in sorted(interfaces):
        if re.match(r"^(lo$|veth|docker|br-|tun|tap|wg|tailscale)", interface):
            continue
        entries = json.loads(
            run(["tc", "-j", "qdisc", "show", "dev", interface]).stdout
        )
        commands = qdisc_commands(interface, entries)
        for command in commands:
            run(command)
            changed += 1
        root = next((entry for entry in entries if entry.get("root")), {})
        if not commands and root.get("kind") not in {"fq", "mq"}:
            message(
                f"{interface}: сохранён qdisc {root.get('kind', 'неизвестен')}", "warn"
            )
    return changed


def container_namespaces(role):
    if not shutil.which("docker"):
        return []
    listing = run(["docker", "ps", "--format", "{{.Names}}"], check=False, timeout=15)
    if listing.returncode:
        message(
            "Docker недоступен: контейнеры будут настроены таймером после запуска",
            "warn",
        )
        return []
    names = sorted(set(listing.stdout.splitlines()) & ROLE_CONTAINERS[role])
    if not names:
        return []
    response = run(["docker", "inspect", *names], check=False, timeout=15)
    if response.returncode:
        message("Список контейнеров изменился; повторная проверка через минуту", "warn")
        return []
    return [
        (item["Name"].lstrip("/"), item["State"]["Pid"])
        for item in json.loads(response.stdout)
        if item["State"].get("Running") and item["State"].get("Pid", 0) > 0
    ]


def apply_container_network(role, ram):
    seen = {os.stat("/proc/self/ns/net").st_ino}
    changed = 0
    for name, pid in container_namespaces(role):
        try:
            descriptor = os.open(f"/proc/{pid}/ns/net", os.O_RDONLY)
        except FileNotFoundError:
            continue
        try:
            inode = os.fstat(descriptor).st_ino
            if inode in seen:
                continue
            current_pid = run(
                ["docker", "inspect", "--format", "{{.State.Pid}}", name],
                check=False,
                timeout=15,
            )
            if current_pid.returncode or current_pid.stdout.strip() != str(pid):
                continue
            seen.add(inode)
            prefix = ["nsenter", f"--net=/proc/{os.getpid()}/fd/{descriptor}", "--"]
            current = read_sysctls(prefix)
            if "net.ipv4.tcp_congestion_control" not in current:
                raise SetupError(f"Не удалось прочитать настройки контейнера {name}")
            changed += apply_sysctls(network_plan(ram, current), prefix)
            message(f"{name}: BBR и TCP-параметры проверены", "ok")
        finally:
            os.close(descriptor)
    return changed


def memory_mib():
    content = pathlib.Path("/proc/meminfo").read_text()
    match = re.search(r"^MemTotal:\s+(\d+)\s+kB", content, re.MULTILINE)
    if not match:
        raise SetupError("Не удалось определить объём RAM")
    return int(match.group(1)) // 1024


def apply_network(state):
    if state.get("role") not in ROLE_CONTAINERS or not state.get("network"):
        raise SetupError("Сначала запусти интерактивную настройку ноды")
    changed = apply_sysctls(state["network"])
    changed += apply_qdiscs()
    changed += apply_container_network(state["role"], memory_mib())
    return changed


def configure_network(state):
    modules = []
    for module in ("tcp_bbr", "sch_fq"):
        if run(["modprobe", module], check=False).returncode == 0:
            modules.append(module)
    available = run(
        ["sysctl", "-n", "net.ipv4.tcp_available_congestion_control"]
    ).stdout.split()
    if "bbr" not in available:
        raise SetupError(
            "Ядро не предоставляет BBR. Нужен штатный kernel/modules с CONFIG_TCP_CONG_BBR. "
            "Стороннее ядро и перезагрузка автоматически не выполняются."
        )
    current = read_sysctls()
    plan = network_plan(memory_mib(), current)
    content = "".join(f"{key} = {value}\n" for key, value in plan.items()).encode()
    service = (
        "[Unit]\nDescription=Nocta media node network settings\n"
        "After=network-online.target\nWants=network-online.target\n\n"
        "[Service]\nType=oneshot\n"
        "ExecStart=/usr/local/sbin/nocta-node-setup --apply-network\n"
        "TimeoutStartSec=120\nUMask=0077\n"
    )
    timer = (
        "[Unit]\nDescription=Apply Nocta network settings to new containers\n\n"
        "[Timer]\nOnBootSec=30s\nOnUnitInactiveSec=60s\nAccuracySec=5s\n\n"
        "[Install]\nWantedBy=timers.target\n"
    )
    backup = snapshot_files([NETWORK_CONFIG, MODULES_CONFIG, SERVICE_FILE, TIMER_FILE])
    save_backup(backup)
    previous = state.get("network")
    state["network"] = plan
    try:
        apply_network(state)
        atomic_write(NETWORK_CONFIG, content, 0o644)
        atomic_write(MODULES_CONFIG, ("\n".join(modules) + "\n").encode(), 0o644)
        atomic_write(SERVICE_FILE, service.encode(), 0o644)
        atomic_write(TIMER_FILE, timer.encode(), 0o644)
        save_json(STATE_FILE, state)
        run(["systemctl", "daemon-reload"])
        run(["systemctl", "enable", "--now", "nocta-node-network.timer"])
    except BaseException:
        restore_files(backup)
        apply_sysctls(current)
        if previous is None:
            state.pop("network", None)
        else:
            state["network"] = previous
        save_json(STATE_FILE, state)
        run(["systemctl", "daemon-reload"], check=False)
        raise
    message(
        f"RAM: {memory_mib()} МиБ · BBR + fq · настроено сохранение после перезапуска",
        "ok",
    )


def config_tokens(line):
    normalized = re.sub(r"^(\s*[^\s=#]+)\s*=\s*", r"\1 ", line)
    return shlex.split(normalized, comments=True)


def listen_address_without_port(value):
    if value.startswith("["):
        match = re.fullmatch(r"\[([^]]+)\](?::[0-9]+)?", value)
        if match:
            return match.group(1)
    if value.count(":") == 1 and value.rsplit(":", 1)[1].isdigit():
        return value.rsplit(":", 1)[0]
    return value


def ssh_file_plan(main, managed, ports, password_auth):
    main = pathlib.Path(main).resolve()
    managed = pathlib.Path(managed).resolve()
    edits = {}
    active = set()

    def visit(path, global_scope):
        path = path.resolve(strict=True)
        if path in active:
            raise SetupError(f"Циклический Include в SSH: {path}")
        active.add(path)
        output = []
        for line in path.read_text(encoding="utf-8").splitlines(keepends=True):
            tokens = config_tokens(line)
            if not tokens:
                output.append(line)
                continue
            key = tokens[0].lower()
            if key == "match":
                global_scope = False
            if key == "include":
                patterns = []
                for pattern in tokens[1:]:
                    target = pathlib.Path(pattern)
                    if not target.is_absolute():
                        target = main.parent / target
                    if target.resolve() == managed:
                        continue
                    patterns.append(pattern)
                    for filename in sorted(glob.glob(str(target))):
                        included = pathlib.Path(filename)
                        if included.resolve() == managed:
                            raise SetupError(
                                f"Include {pattern} захватывает служебный файл SSH"
                            )
                        global_scope = visit(included, global_scope)
                if patterns == tokens[1:]:
                    output.append(line)
                elif patterns:
                    output.append(
                        "Include "
                        + " ".join(shlex.quote(item) for item in patterns)
                        + "\n"
                    )
                continue
            if global_scope and key == "port":
                continue
            if global_scope and key == "listenaddress" and len(tokens) >= 2:
                tokens[1] = listen_address_without_port(tokens[1])
                output.append(" ".join(tokens) + "\n")
                continue
            output.append(line)
        active.remove(path)
        content = "".join(output).encode()
        if path in edits and edits[path] != content:
            raise SetupError(
                f"Файл SSH подключён одновременно внутри и вне Match: {path}"
            )
        edits[path] = content
        return global_scope

    visit(main, True)
    edits[main] = f'Include "{managed.as_posix()}"\n'.encode() + edits[main]
    settings = [f"Port {normalize_port(port)}" for port in dict.fromkeys(ports)]
    if password_auth:
        settings += [
            "PermitRootLogin yes",
            "PasswordAuthentication yes",
            "PubkeyAuthentication yes",
        ]
    elif managed.exists():
        for line in managed.read_text(encoding="utf-8").splitlines():
            tokens = config_tokens(line)
            if tokens and tokens[0].lower() != "port":
                settings.append(line)
    edits[managed] = ("\n".join(settings) + "\n").encode()
    return edits


def ssh_values(connection=None):
    command = ["/usr/sbin/sshd", "-T"]
    if connection:
        command += ["-C", connection]
    values = {}
    for line in run(command).stdout.splitlines():
        key, _, value = line.partition(" ")
        values.setdefault(key, []).append(value)
    return values


def ssh_connection():
    parts = os.environ.get("SSH_CONNECTION", "").split()
    if len(parts) != 4:
        return None
    return parts


def service_loaded(name):
    response = run(
        ["systemctl", "show", name, "--property=LoadState", "--value"], check=False
    )
    return response.returncode == 0 and response.stdout.strip() == "loaded"


def service_active(name):
    return run(["systemctl", "is-active", "--quiet", name], check=False).returncode == 0


def ssh_service_details():
    service = "ssh.service" if service_loaded("ssh.service") else "sshd.service"
    if not service_loaded(service):
        raise SetupError("Не найдена systemd-служба OpenSSH")
    socket_mode = service_active("ssh.socket")
    enabled = run(["systemctl", "is-enabled", "ssh.socket"], check=False)
    socket_mode = socket_mode or enabled.stdout.strip() in {
        "enabled",
        "enabled-runtime",
    }
    accept = False
    if socket_mode:
        value = run(
            ["systemctl", "show", "ssh.socket", "--property=Accept", "--value"]
        ).stdout.strip()
        accept = value == "yes"
    if socket_mode and not accept:
        kill_mode = run(
            ["systemctl", "show", service, "--property=KillMode", "--value"]
        ).stdout.strip()
        if kill_mode != "process":
            raise SetupError(
                f"{service}: KillMode={kill_mode}. Нельзя перезапустить master SSH "
                "с сохранением открытой сессии; сначала настрой KillMode=process."
            )
    return {"service": service, "socket": socket_mode, "accept": accept}


def socket_configuration(addresses):
    if not addresses:
        raise SetupError("sshd не вернул адреса прослушивания")
    lines = ["[Socket]", "ListenStream="]
    for address in dict.fromkeys(addresses):
        if " " in address or "%" in address:
            raise SetupError(
                f"Неподдерживаемый ListenAddress для socket activation: {address}"
            )
        lines.append(f"ListenStream={address}")
    lines.append("BindIPv6Only=ipv6-only")
    return ("\n".join(lines) + "\n").encode()


def restart_ssh(details):
    run(["/usr/sbin/sshd", "-t"])
    if details["socket"]:
        run(["systemctl", "daemon-reload"])
        if not details.get("accept"):
            run(["systemctl", "stop", details["service"]])
        run(["systemctl", "stop", "ssh.socket"])
        run(["systemctl", "start", "ssh.socket"])
        if not details.get("accept"):
            run(["systemctl", "start", details["service"]])
    else:
        run(["systemctl", "reload", details["service"]])


def port_listeners(port):
    response = run(["ss", "-H", "-ltnp", f"sport = :{normalize_port(port)}"])
    return response.stdout.strip().splitlines()


def verify_ssh_listeners(ports):
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        if all(
            any('"sshd"' in row or '"systemd"' in row for row in port_listeners(port))
            for port in ports
        ):
            return
        time.sleep(0.3)
    raise SetupError("Новый SSH-порт не начал слушать; возвращаю прежние настройки")


def fail2ban_configuration(ports):
    content = (
        "[sshd]\nenabled = true\nbackend = systemd\n"
        f"port = {','.join(dict.fromkeys(ports))}\n"
        "banaction = nftables-multiport\nmaxretry = 7\nfindtime = 10m\nbantime = 30m\n"
    )
    return content.encode()


def activate_fail2ban():
    run(["fail2ban-client", "-t"], timeout=30)
    run(["systemctl", "enable", "fail2ban.service"])
    if service_active("fail2ban.service"):
        run(["fail2ban-client", "reload", "--restart", "sshd"])
    else:
        run(["systemctl", "start", "fail2ban.service"])
    run(["fail2ban-client", "status", "sshd"])


def configure_firewall(role, port):
    ports = [port, "80", "443"]
    if role == "storage":
        ports.append("7445")
    if shutil.which("ufw"):
        status_text = run(["ufw", "status"], check=False).stdout
        if "Status: active" in status_text:
            for value in dict.fromkeys(ports):
                run(["ufw", "allow", f"{value}/tcp"])
            message("UFW: разрешены SSH и служебные TCP-порты ноды", "ok")
    if shutil.which("firewall-cmd") and service_active("firewalld.service"):
        zones = run(["firewall-cmd", "--get-active-zones"]).stdout.splitlines()
        names = [line.strip() for line in zones if line and not line[0].isspace()]
        if len(names) > 1:
            message(
                "Firewalld: несколько активных зон; разреши новый SSH-порт в нужной зоне",
                "warn",
            )
        else:
            zone = (
                names[0]
                if names
                else run(["firewall-cmd", "--get-default-zone"]).stdout.strip()
            )
            for value in dict.fromkeys(ports):
                run(["firewall-cmd", f"--zone={zone}", f"--add-port={value}/tcp"])
                run(
                    [
                        "firewall-cmd",
                        "--permanent",
                        f"--zone={zone}",
                        f"--add-port={value}/tcp",
                    ]
                )
            message(f"Firewalld: порты разрешены в зоне {zone}", "ok")
    message(
        "Внешний firewall хостера: разреши новый SSH-порт; старый пока остаётся доступен"
    )


def write_ssh_plan(edits, details):
    for path, content in edits.items():
        atomic_write(path, content)
    run(["/usr/sbin/sshd", "-t"])
    if details["socket"]:
        values = ssh_values()
        atomic_write(
            SSH_SOCKET_CONFIG,
            socket_configuration(values.get("listenaddress", [])),
            0o644,
        )


def verify_root_auth(port):
    connection = ssh_connection()
    if connection:
        address, _, local, _ = connection
        condition = (
            f"user=root,addr={address},host={address},laddr={local},lport={port}"
        )
    else:
        condition = (
            f"user=root,addr=127.0.0.1,host=localhost,laddr=127.0.0.1,lport={port}"
        )
    values = ssh_values(condition)
    if values.get("permitrootlogin") != ["yes"] or values.get(
        "passwordauthentication"
    ) != ["yes"]:
        raise SetupError(
            "Правило Match в SSH запрещает root/пароль. Уточни его перед настройкой"
        )
    methods = values.get("authenticationmethods", ["any"])
    if methods not in (["any"], ["password"]):
        message(
            "AuthenticationMethods требует дополнительных факторов; правило сохранено",
            "warn",
        )


def rollback_pending(state):
    pending = state.get("ssh_pending")
    if not pending:
        raise SetupError("Нет незавершённой смены SSH-порта")
    snapshot = json.loads(pathlib.Path(pending["backup"]).read_text(encoding="utf-8"))
    restore_files(snapshot)
    restart_ssh(pending["details"])
    verify_ssh_listeners(pending["old_ports"])
    if service_active("fail2ban.service"):
        run(["fail2ban-client", "reload"], timeout=30)
    state.pop("ssh_pending")
    save_json(STATE_FILE, state)
    message("Настройки SSH восстановлены. Пароль root не откатывается", "ok")


def stage_ssh(state, port, password_auth, password):
    values = ssh_values()
    old_ports = list(dict.fromkeys(values.get("port", ["22"])))
    connection = ssh_connection()
    if connection and normalize_port(connection[3]) not in old_ports:
        raise SetupError(
            "Порт текущей SSH-сессии отличается от sshd_config. Проверь ExecStart / NAT"
        )
    listeners = port_listeners(port)
    if listeners and port not in old_ports:
        raise SetupError(f"Порт {port} занят другим слушателем")
    details = ssh_service_details()
    ports = list(dict.fromkeys([*old_ports, port]))
    edits = ssh_file_plan(SSH_MAIN, SSH_MANAGED, ports, password_auth)
    edits[FAIL2BAN_CONFIG] = fail2ban_configuration(ports)
    paths = [*edits, SSH_SOCKET_CONFIG] if details["socket"] else list(edits)
    pending = {
        "port": port,
        "old_ports": old_ports,
        "password_auth": password_auth,
        "details": details,
        "backup": save_backup(snapshot_files(paths)),
    }
    state["ssh_pending"] = pending
    save_json(STATE_FILE, state)
    try:
        write_ssh_plan(edits, details)
        if password_auth:
            verify_root_auth(port)
        run(["fail2ban-client", "-t"])
        restart_ssh(details)
        verify_ssh_listeners(ports)
        activate_fail2ban()
        if password:
            run(["chpasswd"], input_text=f"root:{password}\n")
            message("Пароль root изменён", "ok")
    except BaseException as error:
        message(
            "Не удалось закончить настройку SSH. Восстанавливаю конфигурацию", "warn"
        )
        try:
            rollback_pending(state)
        except (SetupError, OSError, ValueError, KeyboardInterrupt) as rollback_error:
            raise SetupError(
                f"Ошибка: {error}\nОткат не завершился: {rollback_error}\n"
                f"Резервная копия: {pending['backup']}. Не закрывай эту сессию."
            ) from error
        raise
    message(f"SSH слушает порты: {', '.join(ports)}. Fail2ban включён", "ok")


def confirm_ssh(state):
    pending = state.get("ssh_pending")
    if not pending:
        message("Незавершённой смены SSH-порта нет", "ok")
        return
    connection = ssh_connection()
    if not connection or normalize_port(connection[3]) != pending["port"]:
        raise SetupError(
            f"Открой НОВОЕ SSH-соединение на порт {pending['port']} и выполни "
            "nocta-node-setup --confirm-ssh именно в нём"
        )
    edits = ssh_file_plan(
        SSH_MAIN, SSH_MANAGED, [pending["port"]], pending["password_auth"]
    )
    edits[FAIL2BAN_CONFIG] = fail2ban_configuration([pending["port"]])
    paths = [*edits, SSH_SOCKET_CONFIG] if pending["details"]["socket"] else list(edits)
    before = snapshot_files(paths)
    try:
        write_ssh_plan(edits, pending["details"])
        run(["fail2ban-client", "-t"])
        restart_ssh(pending["details"])
        verify_ssh_listeners([pending["port"]])
        activate_fail2ban()
        for port in pending["old_ports"]:
            if port != pending["port"] and any(
                '"sshd"' in row or '"systemd"' in row for row in port_listeners(port)
            ):
                raise SetupError(
                    f"Старый порт {port} всё ещё слушает sshd; проверь запуск службы"
                )
    except BaseException:
        restore_files(before)
        restart_ssh(pending["details"])
        activate_fail2ban()
        raise
    state["ssh_port"] = pending["port"]
    state.pop("ssh_pending")
    save_json(STATE_FILE, state)
    message(
        f"Вход через {pending['port']} подтверждён. Старые SSH-слушатели закрыты", "ok"
    )
    message(
        "Существующие firewall-правила сохранены; правила старого порта можно удалить отдельно"
    )


def choose(prompt, options, default):
    while True:
        answer = input(f"  {prompt} [{default}]: ").strip() or default
        if answer in options:
            return answer
        message("Допустимые варианты: " + ", ".join(sorted(options)), "warn")


def generate_root_password():
    alphabet = string.ascii_letters + string.digits
    length = 20 + secrets.randbelow(4)
    while True:
        password = "".join(secrets.choice(alphabet) for _ in range(length))
        if (
            any(char.islower() for char in password)
            and any(char.isupper() for char in password)
            and any(char.isdigit() for char in password)
        ):
            return password


def prepare_root_password():
    password = generate_root_password()
    with open("/dev/tty", "w", encoding="utf-8") as terminal:
        terminal.write(f"\n  Новый пароль root: {password}\n")
        terminal.flush()
    input("  Сохрани пароль в менеджере паролей и нажми Enter: ")
    return password


def check_platform():
    if sys.platform != "linux" or os.geteuid() != 0:
        raise SetupError("Запусти скрипт от root на сервере Debian или Ubuntu")
    values = {}
    for line in pathlib.Path("/etc/os-release").read_text().splitlines():
        key, separator, value = line.partition("=")
        if separator:
            values[key] = value.strip('"')
    if values.get("ID") not in {"debian", "ubuntu"}:
        raise SetupError("Этот установщик рассчитан на Debian и Ubuntu")
    if not pathlib.Path("/run/systemd/system").exists():
        raise SetupError(
            "Нужна загруженная ОС с systemd; контейнер/chroot не поддерживается"
        )
    return values


def show_check(state):
    message(f"Роль: {state.get('role', 'ещё не выбрана')} · RAM: {memory_mib()} МиБ")
    if shutil.which("sysctl"):
        for key, value in read_sysctls().items():
            print(f"  {key} = {value}")
    if pathlib.Path("/usr/sbin/sshd").exists():
        run(["/usr/sbin/sshd", "-t"])
        message("Конфигурация SSH синтаксически корректна", "ok")
        message("Порты SSH в конфигурации: " + ", ".join(ssh_values().get("port", [])))
        print(run(["ss", "-H", "-ltnp"]).stdout.strip())
    if shutil.which("fail2ban-client"):
        result = run(["fail2ban-client", "status", "sshd"], check=False)
        print((result.stdout or result.stderr).strip())
    if state.get("ssh_pending"):
        message(
            f"Ожидается подтверждение входа на порт {state['ssh_pending']['port']}",
            "warn",
        )
    message(
        "Таймер сети: "
        + ("активен" if service_active("nocta-node-network.timer") else "не активен")
    )
    if state.get("role") in ROLE_CONTAINERS:
        for name, pid in container_namespaces(state["role"]):
            response = run(
                [
                    "nsenter",
                    "-t",
                    str(pid),
                    "-n",
                    "sysctl",
                    "-n",
                    "net.ipv4.tcp_congestion_control",
                ],
                check=False,
            )
            message(
                f"{name}: TCP = {response.stdout.strip() or 'не удалось проверить'}"
            )


def interactive_setup(state, source):
    if state.get("ssh_pending"):
        raise SetupError(
            "Предыдущая смена SSH-порта ещё не подтверждена. "
            "Используй --confirm-ssh из новой сессии или --rollback-ssh"
        )
    print("  Тип ноды: 1 — storage · 2 — edge")
    default = "2" if state.get("role") == "edge" else "1"
    choice = choose("Выбор", {"1", "2"}, default)
    role = {"1": "storage", "2": "edge"}[choice]
    reserved = {"80", "443", "7445"} if role == "storage" else {"80", "443"}
    while True:
        try:
            port = normalize_port(input("  Новый порт SSH: "))
            if port in reserved:
                raise ValueError("Этот порт нужен сервисам выбранной ноды")
            break
        except ValueError as error:
            message(str(error), "warn")
    password = prepare_root_password()
    password_auth = (
        choose(
            "Вход root по паролю? 1 — разрешить, 2 — сохранить правила SSH",
            {"1", "2"},
            "1",
        )
        == "1"
    )
    print(f"\n  План: {role} · SSH {port} · BBR + fq · Fail2ban")
    message(
        "Контейнеры, домены, диски и регистрацию в парсере настраивает существующий деплой"
    )
    if choose("Применить настройки? 1 — да, 2 — отмена", {"1", "2"}, "1") == "2":
        return
    step(1, "Пакеты")
    install_packages()
    step(2, "Резервные копии и служебный файл")
    install_runtime(source)
    state["role"] = role
    state["version"] = VERSION
    save_json(STATE_FILE, state)
    message(f"Команда обслуживания: {INSTALLED_SCRIPT}", "ok")
    step(3, "Сеть хоста и контейнеров")
    configure_network(state)
    step(4, "Firewall")
    configure_firewall(role, port)
    step(5, "SSH, пароль root и Fail2ban")
    stage_ssh(state, port, password_auth, password)
    password = None
    step(6, "Проверка")
    run(["/usr/sbin/sshd", "-t"])
    run(["fail2ban-client", "status", "sshd"])
    message(
        "BBR настроен. Уже открытые TCP-соединения используют прежний алгоритм до переподключения"
    )
    print(
        styled("\n  Настройка применена. Осталось подтвердить новый SSH-вход.", "1;32")
    )
    print(f"  Открой отдельное соединение WindTerm: root, порт {port}.")
    print("  В новой сессии выполни:\n\n    nocta-node-setup --confirm-ssh\n")
    print("  Проверка: nocta-node-setup --check")
    print("  Откат SSH: nocta-node-setup --rollback-ssh")
    print(f"  Резервные копии: {BACKUP_DIR}\n")


def interrupted(signum, frame):
    raise KeyboardInterrupt


def main():
    global QUIET
    os.environ["PATH"] = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    arguments = sys.argv[1:]
    modes = {"--check", "--confirm-ssh", "--rollback-ssh", "--apply-network", "--help"}
    if len(arguments) > 1 or (arguments and arguments[0] not in modes):
        raise SetupError("Неизвестные аргументы. Используй --help")
    mode = arguments[0] if arguments else ""
    if mode == "--help":
        print(
            "Nocta storage/edge setup (Debian/Ubuntu, systemd)\n"
            "Без аргументов: интерактивная настройка\n"
            "--check: состояние без изменений\n"
            "--confirm-ssh: закрыть старые порты после входа через новый\n"
            "--rollback-ssh: вернуть настройки SSH до незавершённой смены\n"
            "--apply-network: применить сохранённую сеть, используется таймером\n"
        )
        return
    QUIET = mode == "--apply-network"
    check_platform()
    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGINT, interrupted)
    if mode != "--apply-network":
        banner()
    if mode == "--check":
        show_check(load_state())
        return
    import fcntl

    STATE_DIR.mkdir(parents=True, exist_ok=True, mode=0o700)
    with (STATE_DIR / "lock").open("w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            if mode == "--apply-network":
                return
            raise SetupError("Другой запуск настройки ещё работает. Повтори позже")
        state = load_state()
        if mode == "--apply-network":
            apply_network(state)
        elif mode == "--confirm-ssh":
            confirm_ssh(state)
        elif mode == "--rollback-ssh":
            rollback_pending(state)
        else:
            with open("/dev/tty", "r", encoding="utf-8") as terminal:
                previous_stdin = sys.stdin
                try:
                    sys.stdin = terminal
                    interactive_setup(state, pathlib.Path(__file__).resolve())
                finally:
                    sys.stdin = previous_stdin


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        message("Выполнение прервано. Проверь состояние командой --check", "error")
        sys.exit(130)
    except (SetupError, OSError, ValueError) as error:
        message(str(error), "error")
        sys.exit(1)
NOCTA_PYTHON

python3 "$nocta_python_source" "$@"
