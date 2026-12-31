#!/usr/bin/env python3
import asyncio
import inspect
import json
import logging
import os
import socket
import time
from typing import Any, Dict, List

import aiohttp
from aiohttp import web
from pyvesync import VeSync

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
)
log = logging.getLogger("vesync-bridge")

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
SECRETS_PATH = os.path.join(BASE_DIR, "vesync_secrets.json")

BRIDGE_ID = "wajo357-vesync-bridge"
HTTP_PORT = 5068
UDP_PORT = 5069
CMD_HOLD_SECONDS = 8.0
OFFLINE_THRESHOLD = 6

cmd_semaphore = asyncio.Semaphore(3)
client_session: aiohttp.ClientSession | None = None
manager: VeSync | None = None
device_objects: Dict[str, Any] = {}
device_cache: Dict[str, Dict[str, Any]] = {}
last_cmd_ts: Dict[str, float] = {}
fail_count = 0
bridge_online = False
start_time = time.time()

def load_secrets() -> Dict[str, Any]:
    if not os.path.exists(SECRETS_PATH):
        raise FileNotFoundError(f"Missing {SECRETS_PATH}. Run install.sh first.")
    with open(SECRETS_PATH, "r", encoding="utf-8") as f:
        return json.load(f)

async def maybe_await(val: Any) -> Any:
    if inspect.isawaitable(val):
        return await val
    return val

def extract_humidifier_state(dev: Any) -> Dict[str, Any]:
    cid = str(getattr(dev, "cid", None) or getattr(dev, "uuid", None) or id(dev))
    name = str(getattr(dev, "device_name", None) or "Levoit Humidifier")
    model = str(getattr(dev, "device_type", None) or "Levoit")
    details = getattr(dev, "details", {}) or {}
    config = getattr(dev, "config", {}) or {}
    state_obj = getattr(dev, "state", None)

    status_str = str(getattr(state_obj, "device_status", None) or getattr(dev, "device_status", "off")).lower()
    is_on = status_str == "on"

    humidity = (
        getattr(state_obj, "humidity", None)
        or (details.get("humidity") if isinstance(details, dict) else getattr(details, "humidity", None))
        or getattr(dev, "humidity", 45)
    )
    try:
        humidity = int(humidity)
    except Exception:
        humidity = 45

    mist_level = (
        getattr(state_obj, "mist_virtual_level", None)
        or getattr(state_obj, "mist_level", None)
        or (details.get("mist_virtual_level") if isinstance(details, dict) else getattr(details, "mist_virtual_level", None))
        or getattr(dev, "mist_level", 1)
    )
    try:
        mist_level = max(1, min(9, int(mist_level)))
    except Exception:
        mist_level = 1

    target_hum = (
        getattr(state_obj, "auto_target_humidity", None)
        or (config.get("auto_target_humidity") if isinstance(config, dict) else getattr(config, "auto_target_humidity", None))
        or (details.get("target_humidity") if isinstance(details, dict) else getattr(details, "target_humidity", None))
        or 50
    )
    try:
        target_hum = max(30, min(80, int(target_hum)))
    except Exception:
        target_hum = 50

    raw_mode = str(
        getattr(state_obj, "mode", None)
        or (details.get("mode") if isinstance(details, dict) else getattr(details, "mode", None))
        or getattr(dev, "mode", "manual")
    ).lower()
    mode = raw_mode if raw_mode in ("manual", "auto", "sleep") else "manual"

    water_lacks = bool(
        getattr(state_obj, "water_lacks", False)
        or (details.get("water_lacks", False) if isinstance(details, dict) else getattr(details, "water_lacks", False))
    )
    conn_status = str(getattr(state_obj, "connection_status", None) or getattr(dev, "connection_status", "online")).lower() != "offline"

    return {
        "id": cid,
        "name": name,
        "model": model,
        "switch": "on" if is_on else "off",
        "humidity": humidity,
        "mistLevel": mist_level,
        "targetHumidity": target_hum,
        "mode": mode,
        "waterSensor": "dry" if water_lacks else "wet",
        "online": conn_status,
        "updated_at": time.time(),
    }

async def async_sync_devices(secrets: Dict[str, Any]) -> List[Dict[str, Any]]:
    global manager, client_session
    if client_session is None or client_session.closed:
        client_session = aiohttp.ClientSession()

    if manager is None:
        tz = secrets.get("time_zone", "America/New_York")
        cc = secrets.get("country_code", "US")
        m = VeSync(secrets["email"], secrets["password"], country_code=cc, session=client_session, time_zone=tz)
        await m.__aenter__()
        if not await m.login():
            raise RuntimeError("VeSync login failed — verify email/password in vesync_secrets.json")
        await m.get_devices()
        manager = m

    await manager.update()

    candidates: List[Any] = list(getattr(manager.devices, "humidifiers", []) or [])

    seen_ids = set()
    results: List[Dict[str, Any]] = []
    for dev in candidates:
        cid = str(getattr(dev, "cid", None) or getattr(dev, "uuid", None) or id(dev))
        if cid in seen_ids:
            continue
        seen_ids.add(cid)

        dtype = str(getattr(dev, "device_type", "")).lower()
        has_hum = (
            hasattr(dev, "set_mist_level")
            or hasattr(dev, "set_humidity")
            or any(k in dtype for k in ("200s", "300s", "600s", "oasis", "humid"))
        )
        if not has_hum:
            continue
        try:
            await maybe_await(dev.update())
        except Exception:
            pass
        state = extract_humidifier_state(dev)
        device_objects[state["id"]] = dev
        results.append(state)
    return results

async def poll_loop(secrets: Dict[str, Any]) -> None:
    global fail_count, bridge_online
    while True:
        try:
            items = await async_sync_devices(secrets)
            now = time.time()
            for item in items:
                did = item["id"]
                prev = device_cache.get(did)
                if prev and (now - last_cmd_ts.get(did, 0.0)) < CMD_HOLD_SECONDS:
                    item["switch"] = prev["switch"]
                    item["mistLevel"] = prev["mistLevel"]
                    item["targetHumidity"] = prev["targetHumidity"]
                    item["mode"] = prev["mode"]
                device_cache[did] = item
            bridge_online = True
            fail_count = 0
            log.info("VeSync synced %d humidifier(s).", len(items))
        except Exception as exc:
            fail_count += 1
            log.warning("VeSync sync error (fail_count=%d/%d): %s", fail_count, OFFLINE_THRESHOLD, exc)
            if fail_count >= OFFLINE_THRESHOLD:
                bridge_online = False
                for item in device_cache.values():
                    item["online"] = False
        await asyncio.sleep(30.0)

async def execute_vesync_command(device_id: str, command: str, value: Any) -> None:
    async with cmd_semaphore:
        dev = device_objects.get(device_id)
        if not dev:
            return
        for attempt in range(2):
            try:
                if command == "on":
                    await maybe_await(dev.turn_on())
                elif command == "off":
                    await maybe_await(dev.turn_off())
                elif command == "setMistLevel":
                    lvl = max(1, min(9, int(value)))
                    if hasattr(dev, "set_mist_level"):
                        await maybe_await(dev.set_mist_level(lvl))
                elif command == "setTargetHumidity":
                    hum = max(30, min(80, int(value)))
                    if hasattr(dev, "set_humidity"):
                        await maybe_await(dev.set_humidity(hum))
                elif command == "setMode":
                    mode = str(value).lower()
                    if hasattr(dev, "set_humidity_mode"):
                        await maybe_await(dev.set_humidity_mode(mode))
                    elif hasattr(dev, "set_mode"):
                        await maybe_await(dev.set_mode(mode))
                return
            except Exception as exc:
                log.warning("VeSync cmd %s on %s attempt %d failed: %s", command, device_id, attempt + 1, exc)
                await asyncio.sleep(0.5)

async def handle_health(request: web.Request) -> web.Response:
    return web.json_response({"status": "ok" if bridge_online else "degraded", "bridge_id": BRIDGE_ID, "vesync_connected": bridge_online, "device_count": len(device_cache), "uptime_sec": int(time.time() - start_time)})

async def handle_devices(request: web.Request) -> web.Response:
    return web.json_response({"bridge_id": BRIDGE_ID, "online": bridge_online, "devices": list(device_cache.values())})

async def handle_command(request: web.Request) -> web.Response:
    payload = await request.json()
    device_id = str(payload.get("device_id", ""))
    command = str(payload.get("command", ""))
    value = payload.get("value")
    if not device_id or not command:
        return web.json_response({"ok": False, "error": "Missing device_id or command"}, status=400)
    last_cmd_ts[device_id] = time.time()
    cached = device_cache.get(device_id)
    if cached:
        if command == "on":
            cached["switch"] = "on"
        elif command == "off":
            cached["switch"] = "off"
        elif command == "setMistLevel" and value is not None:
            cached["mistLevel"] = max(1, min(9, int(value)))
            cached["mode"] = "manual"
        elif command == "setTargetHumidity" and value is not None:
            cached["targetHumidity"] = max(30, min(80, int(value)))
        elif command == "setMode" and value is not None:
            cached["mode"] = str(value).lower()
    asyncio.create_task(execute_vesync_command(device_id, command, value))
    return web.json_response({"ok": True, "device_id": device_id, "command": command})

class UdpDiscoveryProtocol(asyncio.DatagramProtocol):
    def __init__(self, http_port: int):
        self.http_port = http_port
        self.transport = None
    def connection_made(self, transport):
        self.transport = transport
    def datagram_received(self, data: bytes, addr):
        msg = data.decode("utf-8", errors="ignore").strip()
        if "DISCOVER_VESYNC_BRIDGE" in msg or "M-SEARCH" in msg:
            reply = json.dumps({"service": "vesync-bridge", "bridge_id": BRIDGE_ID, "http_port": self.http_port}).encode("utf-8")
            self.transport.sendto(reply, addr)

async def main() -> None:
    secrets = load_secrets()
    http_port = int(secrets.get("http_port", HTTP_PORT))
    udp_port = int(secrets.get("udp_port", UDP_PORT))
    loop = asyncio.get_running_loop()
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
    sock.bind(("0.0.0.0", udp_port))
    await loop.create_datagram_endpoint(lambda: UdpDiscoveryProtocol(http_port), sock=sock)
    asyncio.create_task(poll_loop(secrets))
    app = web.Application()
    app.router.add_get("/health", handle_health)
    app.router.add_get("/api/devices", handle_devices)
    app.router.add_post("/api/command", handle_command)
    runner = web.AppRunner(app)
    await runner.setup()
    site = web.TCPSite(runner, "0.0.0.0", http_port)
    await site.start()
    log.info("HTTP bridge API listening on :%d", http_port)
    await asyncio.Event().wait()

if __name__ == "__main__":
    asyncio.run(main())
