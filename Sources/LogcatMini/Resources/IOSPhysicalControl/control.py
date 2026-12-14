"""USB iPhone mirror helper. The Mac client owns one stdin/stdout JSON session."""
import base64
import contextlib
import fcntl
import hashlib
import http.client
import json
import math
import os
from pathlib import Path
import plistlib
import queue
import random
import re
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import uuid


ARCHIVE = "webdriveragent-17.1.7.tgz"
DIGEST = "9bd1f604d75fc3d95b48f56c7e008ea244f9f8e0483ec1650fb99ea80a60ebe7"
WRITE_LOCK = threading.Lock()


def emit(event, **fields):
    with WRITE_LOCK:
        print(json.dumps(dict(event=event, **fields), separators=(",", ":")), flush=True)


def read_exact(stream, length):
    data = stream.read(length)
    if len(data) != length:
        raise ConnectionError("USB 连接已断开。")
    return data


def mux_request(sock, message):
    body = plistlib.dumps(dict(message, ClientVersionString="Logcat Mini", ProgName="LogcatMini"))
    sock.sendall(struct.pack("<4I", len(body) + 16, 1, 8, 1) + body)
    def receive(length):
        data = bytearray()
        while len(data) < length:
            block = sock.recv(length - len(data))
            if not block:
                raise ConnectionError("usbmuxd 连接已关闭。")
            data.extend(block)
        return data
    length, version, kind, tag = struct.unpack("<4I", receive(16))
    if not (16 <= length <= 4_000_000 and (version, kind, tag) == (1, 8, 1)):
        raise ConnectionError("usbmuxd 返回了无效的响应。")
    return plistlib.loads(receive(length - 16))


def mux_socket():
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        sock.settimeout(6)
        sock.connect("/var/run/usbmuxd")
        return sock
    except BaseException:
        sock.close()
        raise


def usb_id(udid):
    with mux_socket() as sock:
        devices = mux_request(sock, {"MessageType": "ListDevices"})["DeviceList"]
    for item in devices:
        props = item["Properties"]
        if props.get("ConnectionType") == "USB" and props.get("SerialNumber", "").lower() == udid.lower():
            return item["DeviceID"]
    raise RuntimeError("所选 iPhone 未通过 USB 连接。请解锁手机并信任这台 Mac。")


@contextlib.contextmanager
def usb_http(device_id, port, timeout=15):
    with mux_socket() as sock:
        reply = mux_request(sock, {"MessageType": "Connect", "DeviceID": device_id, "PortNumber": socket.htons(port)})
        if reply.get("Number") != 0:
            raise ConnectionError("手机控制服务尚未就绪，或 USB 已断开。")
        sock.settimeout(timeout)
        connection = http.client.HTTPConnection("localhost", port, timeout=timeout)
        connection.sock = sock
        try:
            yield connection
        finally:
            connection.close()


class DeviceControl:
    def __init__(self, device_id, port):
        self.device_id = device_id
        self.port = port
        self.session = ""
        self.contact = None

    def request(self, path, payload=None, timeout=20):
        with usb_http(self.device_id, self.port, timeout) as http:
            http.request("GET" if payload is None else "POST", path,
                         body=None if payload is None else json.dumps(payload),
                         headers={"Content-Type": "application/json"})
            response = http.getresponse()
            result = json.loads(response.read())
            value = result.get("value")
            if response.status != 200 or isinstance(value, dict) and value.get("error"):
                raise ValueError((value.get("message") if isinstance(value, dict) else str(value)) or response.reason)
            return result

    def ready(self, token):
        return self.request("/status", timeout=2)["value"]["build"].get("upgradedAt") == token

    def start(self):
        result = self.request("/session", {"capabilities": {"alwaysMatch": {"waitForIdleTimeout": 0}}}, timeout=50)
        self.session = "/session/" + result["value"]["sessionId"]

    def gesture(self, command):
        phase = command["phase"]
        point = (command["x"], command["y"])
        if phase == 0:
            self.contact = (point, time.monotonic(), command.get("aspect"))
        elif phase == 2 and self.contact is not None:
            start, began, aspect = self.contact
            self.contact = None
            duration = min(10, time.monotonic() - began)
            size = self.request(self.session + "/window/size")["value"]
            width, height = size["width"], size["height"]
            if aspect and abs(math.log(aspect / (width / height))) > 0.12:
                raise ValueError("设备方向已改变，请在画面刷新后重试。")
            def position(pair):
                return {axis: min(extent - 1, max(0, round(n * extent)))
                        for n, extent, axis in zip(pair, (width, height), ("x", "y"))}
            first, last = position(start), position(point)
            if math.hypot(last["x"] - first["x"], last["y"] - first["y"]) < 4:
                if duration >= 0.45:
                    self.request(self.session + "/wda/touchAndHold", dict(first, duration=duration))
                else:
                    self.request(self.session + "/wda/tap", first)
            else:
                actions = [dict(type="pointerMove", duration=0, **first), dict(type="pointerDown", button=0),
                           dict(type="pointerMove", duration=round(max(0.12, duration) * 1000), **last),
                           dict(type="pointerUp", button=0)]
                self.request(self.session + "/actions", {"actions": [
                    {"type": "pointer", "id": "finger", "parameters": {"pointerType": "touch"}, "actions": actions}]})

    def dispatch(self, cmd):
        kind = cmd["type"]
        if kind == "touch":
            self.gesture(cmd)
        elif kind == "release":
            self.contact = None
        elif kind == "text":
            text = cmd["text"]
            self.request(self.session + "/wda/keys", {"value": [text]}, timeout=20 + len(text) / 30)
        elif kind == "shortcut":
            editing = {40: "\n", 42: "\b", 43: "\t"}
            if not cmd["modifiers"] and cmd["usage"] in editing:
                self.request(self.session + "/wda/keys", {"value": [editing[cmd["usage"]]]})
                return
            named = {40: "Return", 41: "Escape", 42: "Delete", 43: "Tab", 74: "Home", 76: "ForwardDelete",
                     77: "End", 79: "RightArrow", 80: "LeftArrow", 81: "DownArrow", 82: "UpArrow"}
            usage = cmd["usage"]
            key = "XCUIKeyboardKey" + named[usage] if usage in named else chr(ord("a") + usage - 4)
            flags = sum({227: 1 << 4, 225: 1 << 1}.get(code, 0) for code in cmd["modifiers"])
            self.request(self.session + "/wda/element/0/keyboardInput", {"keys": [{"key": key, "modifierFlags": flags}]})


def stream_frames(device_id, port, stop, commands):
    try:
        with usb_http(device_id, port) as connection:
            connection.request("GET", "/")
            response = connection.getresponse()
            if response.status != 200:
                raise ConnectionError("无法读取 iPhone 画面。")
            while not stop.is_set():
                boundary = response.readline(256)
                if not boundary:
                    raise ConnectionError("iPhone 画面连接已结束。")
                if not boundary.startswith(b"--BoundaryString"):
                    continue
                headers = http.client.parse_headers(response)
                length = int(headers["Content-Length"])
                if not 1 <= length <= 16_000_000:
                    raise ValueError("iPhone 图像长度无效。")
                frame = read_exact(response, length)
                emit("frame", jpeg=base64.b64encode(frame).decode("ascii"))
    except Exception as exc:
        if not stop.is_set():
            commands.put({"type": "failure", "reason": str(exc)})


def prepare(cache, team):
    source = cache / "source"
    project = source / "WebDriverAgent.xcodeproj"
    if project.is_dir():
        return project
    archive = Path(__file__).with_name(ARCHIVE)
    if hashlib.sha256(archive.read_bytes()).hexdigest() != DIGEST:
        raise RuntimeError("真机控制组件校验失败，请重新构建 Logcat Mini。")
    with tempfile.TemporaryDirectory(dir=cache) as tmp:
        subprocess.run(["/usr/bin/tar", "-xzf", str(archive), "-C", tmp], check=True)
        unpacked = Path(tmp) / "package"
        pbx = unpacked / project.name / "project.pbxproj"
        pbx.write_text(pbx.read_text().replace("= com.facebook.WebDriverAgentRunner;",
                                               "= com.logcatmini.control.t" + team.lower() + ";"))
        unpacked.rename(source)
    return project


def read_commands(commands, stop):
    try:
        for line in os.fdopen(os.dup(sys.stdin.fileno()), "rb"):
            cmd = json.loads(line)
            if cmd["type"] == "quit":
                break
            commands.put(cmd)
    finally:
        stop.set()


def stop_runner(child, stop):
    # EOF also arrives if the Mac app exits unexpectedly while a WDA command is pending.
    stop.wait()
    if child.poll() is None:
        with contextlib.suppress(ProcessLookupError):
            os.killpg(child.pid, signal.SIGINT)
        try:
            child.wait(timeout=3)
        except subprocess.TimeoutExpired:
            with contextlib.suppress(ProcessLookupError):
                os.killpg(child.pid, signal.SIGKILL)
            child.wait()


def run(udid, team):
    if not re.fullmatch(r"[A-Za-z0-9-]{8,64}", udid) or not re.fullmatch(r"[A-Z0-9]{10}", team):
        raise ValueError("请选择有效的设备和 10 位 Apple 签名团队。")
    device_id = usb_id(udid)
    cache = Path.home() / "Library/Caches/com.songran.LogcatMini/PhoneControl" / ARCHIVE / team / udid
    cache.mkdir(parents=True, exist_ok=True)
    stop = threading.Event()
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, lambda *_: stop.set())
    commands = queue.Queue()
    threading.Thread(target=read_commands, args=(commands, stop), daemon=True).start()
    with (cache / "session.lock").open("w") as lock, tempfile.TemporaryFile() as log, tempfile.TemporaryDirectory() as results:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RuntimeError("该 iPhone 的控制会话仍在运行，请稍后重试。") from None
        project = prepare(cache, team)
        if stop.is_set():
            return
        port, video_port = random.SystemRandom().sample(range(18000, 30000), 2)
        token = str(uuid.uuid4())
        device = DeviceControl(device_id, port)
        args = ["/usr/bin/xcodebuild", "-project", str(project), "-scheme", "WebDriverAgentRunner",
                "-destination", "id=" + udid, "-derivedDataPath", str(cache / "build"), "-quiet",
                "-allowProvisioningUpdates", "-allowProvisioningDeviceRegistration", "-parallel-testing-enabled", "NO",
                "-test-timeouts-enabled", "NO", "-resultBundlePath", str(Path(results) / "Control.xcresult"), "CODE_SIGN_STYLE=Automatic", "DEVELOPMENT_TEAM=" + team,
                "GCC_TREAT_WARNINGS_AS_ERRORS=NO", "USE_IP=127.0.0.1", "USE_PORT=" + str(port),
                "MJPEG_SERVER_PORT=" + str(video_port), "UPGRADE_TIMESTAMP=" + token, "test"]
        child = subprocess.Popen(args, stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True)
        cleanup = threading.Thread(target=stop_runner, args=(child, stop), daemon=True)
        cleanup.start()
        try:
            deadline = time.monotonic() + 180
            while not stop.is_set():
                if child.poll() is not None or time.monotonic() > deadline:
                    log.seek(max(0, os.fstat(log.fileno()).st_size - 12000))
                    lines = log.read().decode(errors="replace").splitlines()
                    errors = [s for s in lines if any(v in s.lower() for v in ("error:", "failed", "provision", "locked"))]
                    raise RuntimeError("控制助手未能启动。请解锁手机，检查开发者模式和 Xcode 团队签名。\n" +
                                       "\n".join((errors or lines)[-4:])[-900:])
                try:
                    if device.ready(token):
                        break
                except (OSError, http.client.HTTPException):
                    pass
                stop.wait(0.35)
            if stop.is_set():
                return
            device.start()
            emit("ready")
            threading.Thread(target=stream_frames, args=(device_id, video_port, stop, commands), daemon=True).start()
            while not stop.is_set():
                if child.poll() is not None:
                    raise ConnectionError("真机控制助手已退出，请重新启用控制。")
                try:
                    cmd = commands.get(timeout=0.2)
                except queue.Empty:
                    continue
                if cmd["type"] == "failure":
                    raise ConnectionError(cmd["reason"])
                try:
                    device.dispatch(cmd)
                except ValueError as exc:
                    emit("inputError", message=str(exc)[:400])
        finally:
            stop.set()
            cleanup.join()


if __name__ == "__main__":
    try:
        run(*sys.argv[1:])
    except Exception as error:
        emit("error", message=str(error))
        sys.exit(1)
