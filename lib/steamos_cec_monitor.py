"""Shared helpers for raw cec-ctl monitoring and CEC backend selection."""

from __future__ import annotations

import asyncio
import logging
import os
import pwd
import re
import time
from collections.abc import AsyncIterator
from dataclasses import dataclass
from typing import Any


CEC_BUS = "com.steampowered.CecDaemon1"
CEC_UNIT = "cecd.service"
MONITOR_COMMAND = (
    "sudo",
    "-n",
    "/var/lib/steamos-cec-toolkit/steamos-cec-debug-monitor",
    "continuous",
)
MONITOR_RETRY_SECONDS = 10

MONITOR_HEADER_RE = re.compile(
    r"(Received from|Transmitted by)\b.*\((\d+) to (\d+)\):"
)
STATE_CHANGE_RE = re.compile(
    r"Event: State Change: PA: ([0-9a-fA-F.]+), LA mask: (0x[0-9a-fA-F]+)"
)
HEX_BYTE_RE = re.compile(r"^0x[0-9a-fA-F]{1,2}$")
TX_ERROR_MARKERS = (
    "Not Acknowledged",
    "NACK",
    "Arbitration Lost",
    "Low Drive",
    "Tx, Error",
)


def resolve_user_home(username: str) -> str:
    env_home = os.environ.get("HOME", "")
    try:
        entry = pwd.getpwnam(username)
    except KeyError:
        if env_home and os.getuid() != 0:
            return env_home
        return f"/home/{username}"
    if os.getuid() == entry.pw_uid and env_home:
        return env_home
    return entry.pw_dir


def parse_physical_address(text: str) -> tuple[int, int] | None:
    parts = text.strip().split(".")
    if len(parts) != 4:
        return None
    try:
        nibbles = [int(part, 16) for part in parts]
    except ValueError:
        return None
    if any(nibble < 0 or nibble > 15 for nibble in nibbles):
        return None
    if nibbles == [15, 15, 15, 15]:
        return None
    return ((nibbles[0] << 4) | nibbles[1], (nibbles[2] << 4) | nibbles[3])


async def _run_command(timeout: float, *args: str) -> tuple[int, str]:
    process: asyncio.subprocess.Process | None = None
    try:
        process = await asyncio.create_subprocess_exec(
            *args,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.STDOUT,
        )
        stdout, _ = await asyncio.wait_for(process.communicate(), timeout=timeout)
        return process.returncode or 0, stdout.decode(errors="replace").strip()
    except asyncio.TimeoutError:
        if process is not None:
            process.kill()
            await process.wait()
        return 124, "timeout"
    except OSError as error:
        return -1, str(error)


def parse_state_change(line: str) -> tuple[int | None, tuple[int, int] | None] | None:
    """Return (logical address, physical address) from a cec-ctl state change event."""
    match = STATE_CHANGE_RE.search(line)
    if match is None:
        return None
    mask = int(match.group(2), 16)
    logical = next((la for la in range(15) if mask & (1 << la)), None)
    return logical, parse_physical_address(match.group(1))


async def _bus_has_name(
    bus_name: str,
    message_bus_cls: Any,
    message_cls: Any,
) -> bool:
    bus = None
    try:
        bus = await message_bus_cls().connect()
        for member in ("ListNames", "ListActivatableNames"):
            msg = message_cls(
                destination="org.freedesktop.DBus",
                path="/org/freedesktop/DBus",
                interface="org.freedesktop.DBus",
                member=member,
            )
            reply = await bus.call(msg)
            names = reply.body[0] if getattr(reply, "body", None) else ()
            if bus_name in names:
                return True
        return False
    except Exception:
        return False
    finally:
        if bus is not None:
            try:
                bus.disconnect()
            except Exception:
                pass


async def select_cec_backend(
    has_dbus_next: bool,
    bus_name: str = CEC_BUS,
    unit_name: str = CEC_UNIT,
) -> str:
    if not has_dbus_next:
        return "raw"

    try:
        from dbus_next import Message
        from dbus_next.aio import MessageBus
    except ImportError:
        return "raw"

    if await _bus_has_name(bus_name, MessageBus, Message):
        return "cecd"

    returncode, _ = await _run_command(5.0, "systemctl", "--user", "cat", unit_name)
    if returncode == 0:
        return "cecd"

    return "raw"


@dataclass(frozen=True)
class CecFrame:
    direction: str
    source: int
    destination: int
    opcode: int
    operands: tuple[int, ...]
    tx_ok: bool = True


class CecMonitorParser:
    def __init__(self) -> None:
        self._direction: str | None = None
        self._source: int | None = None
        self._destination: int | None = None
        self._tx_ok: bool = True

    def _reset(self) -> None:
        self._direction = None
        self._source = None
        self._destination = None
        self._tx_ok = True

    def feed(self, line: str) -> CecFrame | None:
        header = MONITOR_HEADER_RE.search(line)
        if header:
            self._direction = "rx" if header.group(1) == "Received from" else "tx"
            self._source = int(header.group(2), 10)
            self._destination = int(header.group(3), 10)
            self._tx_ok = True
            if self._direction == "tx" and any(marker in line for marker in TX_ERROR_MARKERS):
                self._tx_ok = False
            return None

        stripped = line.lstrip()
        if "Event:" in stripped:
            self._reset()
            return None

        if self._direction is None or self._source is None or self._destination is None:
            return None

        if self._direction == "tx" and any(marker in line for marker in TX_ERROR_MARKERS):
            self._tx_ok = False

        if not stripped.startswith("Raw:"):
            return None

        direction = self._direction
        source = self._source
        destination = self._destination
        tx_ok = self._tx_ok
        self._reset()

        raw_text = stripped[len("Raw:"):].split("(", 1)[0].strip()
        if not raw_text:
            return None

        tokens = raw_text.split()
        raw_bytes: list[int] = []
        for token in tokens:
            if not HEX_BYTE_RE.fullmatch(token):
                return None
            raw_bytes.append(int(token, 16))

        # raw_bytes[0] is the initiator/destination header byte; ignore poll frames.
        if len(raw_bytes) < 2:
            return None

        return CecFrame(
            direction=direction,
            source=source,
            destination=destination,
            opcode=raw_bytes[1],
            operands=tuple(raw_bytes[2:]),
            tx_ok=tx_ok,
        )


def is_tv_standby_frame(
    frame: CecFrame,
    tv_la: int,
    own_la: int | None,
    standby_opcode: int = 0x36,
) -> bool:
    if frame.direction != "rx":
        return False
    if frame.source != tv_la or frame.opcode != standby_opcode:
        return False
    destinations = {15}
    if own_la is not None:
        destinations.add(own_la)
    return frame.destination in destinations


def active_source_from_frame(
    frame: CecFrame,
    own_physical: tuple[int, int] | None,
    own_la: int | None = None,
) -> bool | None:
    if frame.direction == "tx" and not frame.tx_ok:
        return None

    if frame.opcode == 0x82:
        if own_physical is None or len(frame.operands) < 2:
            return None
        return frame.operands[0:2] == own_physical

    if frame.opcode == 0x80:
        if own_physical is None or len(frame.operands) < 4:
            return None
        return frame.operands[2:4] == own_physical

    if frame.opcode == 0x86:
        if len(frame.operands) >= 2:
            if own_physical is None:
                return None
            return frame.operands[0:2] == own_physical
        if frame.destination != 15 and own_la is not None:
            return frame.destination == own_la
        return None

    return None


async def raw_monitor_frames(
    cec_device: str,
    log: logging.Logger,
    physical_fallback: str = "",
) -> AsyncIterator[tuple[CecFrame, int | None, tuple[int, int] | None]]:
    """Yield (frame, own logical address, own physical address) from cec-ctl, forever.

    cec-ctl reports the adapter's addresses when monitoring starts and again on
    every change, so they stay correct when the TV or adapter appears later.
    """
    warned_missing = False
    while True:
        if not os.path.exists(cec_device):
            if not warned_missing:
                log.warning("No CEC device at %s; waiting", cec_device)
                warned_missing = True
            await asyncio.sleep(MONITOR_RETRY_SECONDS)
            continue
        warned_missing = False

        own_la: int | None = None
        own_physical = parse_physical_address(physical_fallback)
        parser = CecMonitorParser()
        started = time.monotonic()
        log.info("cecd is unavailable; monitoring %s with cec-ctl", cec_device)
        # The monitor runs as root, so it cannot be signalled from here. It
        # stops when its stdin closes, including when this process dies.
        process = await asyncio.create_subprocess_exec(
            *MONITOR_COMMAND,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL,
        )
        assert process.stdin is not None and process.stdout is not None
        try:
            while line_bytes := await process.stdout.readline():
                line = line_bytes.decode(errors="replace").rstrip("\n")
                addresses = parse_state_change(line)
                if addresses is not None:
                    own_la = addresses[0]
                    own_physical = addresses[1] or parse_physical_address(physical_fallback)
                    log.info("CEC adapter addresses: %s", line.split("State Change: ", 1)[1])
                frame = parser.feed(line)
                if frame is not None:
                    yield frame, own_la, own_physical
        finally:
            process.stdin.close()
        await process.wait()
        if time.monotonic() - started < 2.0:
            log.warning("cec-ctl monitor exited immediately; retrying")
            await asyncio.sleep(MONITOR_RETRY_SECONDS)
