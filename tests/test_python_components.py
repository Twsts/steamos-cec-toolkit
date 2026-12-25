from __future__ import annotations

import asyncio
import importlib.machinery
import importlib.util
import json
import os
import pwd
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock


ROOT = Path(__file__).resolve().parent.parent
FIXTURES = ROOT / "tests" / "fixtures"
sys.path.insert(0, str(ROOT / "lib"))

import steamos_cec_monitor as mon  # noqa: E402


def load_script(name: str, path: Path):
    loader = importlib.machinery.SourceFileLoader(name, str(path))
    spec = importlib.util.spec_from_loader(name, loader)
    assert spec is not None
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


class CecParserTests(unittest.TestCase):
    def test_tv_standby_broadcast_and_directed_and_tx_ignored(self) -> None:
        parser = mon.CecMonitorParser()
        sample = [
            "2026-01-01 12:00:00.000: Received from TV to all (0 to 15):",
            "\tSTANDBY (0x36)",
            "\tRaw: 0x0f 0x36",
            "2026-01-01 12:00:01.000: Received from TV to Playback Device 1 (0 to 4):",
            "\tSTANDBY (0x36)",
            "\tRaw: 0x04 0x36",
            "2026-01-01 12:00:02.000: Transmitted by Playback Device 1 to all (4 to 15):",
            "\tSTANDBY (0x36)",
            "\tRaw: 0x4f 0x36",
            "2026-01-01 12:00:03.000: Transmitted by TV to all (0 to 15):",
            "\tSTANDBY (0x36)",
            "\tRaw: 0x0f 0x36",
        ]
        frames = [f for line in sample if (f := parser.feed(line)) is not None]
        self.assertEqual(len(frames), 4)
        self.assertTrue(mon.is_tv_standby_frame(frames[0], tv_la=0, own_la=4))
        self.assertTrue(mon.is_tv_standby_frame(frames[1], tv_la=0, own_la=4))
        self.assertFalse(mon.is_tv_standby_frame(frames[2], tv_la=0, own_la=4))
        self.assertFalse(mon.is_tv_standby_frame(frames[3], tv_la=0, own_la=4))
        # Directed standby to a different device must not match.
        self.assertFalse(mon.is_tv_standby_frame(frames[1], tv_la=0, own_la=8))

    def test_polls_events_and_malformed_lines(self) -> None:
        parser = mon.CecMonitorParser()
        sample = [
            "Event: State Change: PA: 1.0.0.0, LA mask: 0x0010",
            "Received from TV to Playback Device 1 (0 to 4):",
            "\tRaw: 0x04",
            "Received from TV to all (0 to 15):",
            "\tRaw: 0x0f nothex",
            "Received from TV to all (0 to 15):",
            "\tRaw: 0x0f 0x1ff",
            "Received from TV to all (0 to 15):",
            "Event: State Change: PA: f.f.f.f, LA mask: 0x0000",
            "\tRaw: 0x0f 0x36",
            "Received from TV to all (0 to 15):",
            "\tRaw: 0x0f 0x36 (Standby)",
        ]
        frames = [f for line in sample if (f := parser.feed(line)) is not None]
        self.assertEqual(len(frames), 1)
        self.assertEqual(frames[0].opcode, 0x36)
        self.assertEqual(frames[0].operands, ())

    def test_active_source_routing_change_and_set_stream_path(self) -> None:
        parser = mon.CecMonitorParser()
        own_phys = mon.parse_physical_address("1.0.0.0")
        self.assertEqual(own_phys, (0x10, 0x00))
        self.assertIsNone(mon.parse_physical_address("f.f.f.f"))

        lines = [
            # Active Source: ours
            "Received from Playback Device 1 to all (4 to 15):",
            "\tRaw: 0x4f 0x82 0x10 0x00",
            # Active Source: other
            "Received from Playback Device 2 to all (8 to 15):",
            "\tRaw: 0x8f 0x82 0x20 0x00",
            # Failed TX Active Source: ours
            "Transmitted by Playback Device 1 to all (4 to 15):",
            "\tTx, Not Acknowledged (4), Max Retries",
            "\tRaw: 0x4f 0x82 0x10 0x00",
            # Routing Change: old=1.0.0.0 new=2.0.0.0 -> inactive
            "Received from TV to all (0 to 15):",
            "\tRaw: 0x0f 0x80 0x10 0x00 0x20 0x00",
            # Routing Change: old=2.0.0.0 new=1.0.0.0 -> active
            "Received from TV to all (0 to 15):",
            "\tRaw: 0x0f 0x80 0x20 0x00 0x10 0x00",
            # Set Stream Path: ours
            "Received from TV to all (0 to 15):",
            "\tRaw: 0x0f 0x86 0x10 0x00",
            # Set Stream Path: other
            "Received from TV to all (0 to 15):",
            "\tRaw: 0x0f 0x86 0x30 0x00",
        ]
        frames = [f for line in lines if (f := parser.feed(line)) is not None]
        results = [mon.active_source_from_frame(frame, own_phys, own_la=4) for frame in frames]
        self.assertEqual(results, [True, False, None, False, True, True, False])


class BackendSelectionTests(unittest.TestCase):
    def test_select_backend_without_dbus_next(self) -> None:
        self.assertEqual(asyncio.run(mon.select_cec_backend(False)), "raw")

    def test_select_backend_bus_present_and_activatable_and_unit(self) -> None:
        with mock.patch.object(mon, "_bus_has_name", new=mock.AsyncMock(return_value=True)), \
             mock.patch.dict(sys.modules, {
                 "dbus_next": types.SimpleNamespace(Message=object),
                 "dbus_next.aio": types.SimpleNamespace(MessageBus=object),
             }):
            self.assertEqual(asyncio.run(mon.select_cec_backend(True)), "cecd")

        # Bus absent, but cecd.service unit exists (boot ordering): still choose cecd.
        with mock.patch.object(mon, "_bus_has_name", new=mock.AsyncMock(return_value=False)), \
             mock.patch.object(mon, "_run_command", new=mock.AsyncMock(return_value=(0, "[Unit]"))), \
             mock.patch.dict(sys.modules, {
                 "dbus_next": types.SimpleNamespace(Message=object),
                 "dbus_next.aio": types.SimpleNamespace(MessageBus=object),
             }):
            self.assertEqual(asyncio.run(mon.select_cec_backend(True)), "cecd")

        # Both absent -> raw.
        with mock.patch.object(mon, "_bus_has_name", new=mock.AsyncMock(return_value=False)), \
             mock.patch.object(mon, "_run_command", new=mock.AsyncMock(return_value=(1, ""))), \
             mock.patch.dict(sys.modules, {
                 "dbus_next": types.SimpleNamespace(Message=object),
                 "dbus_next.aio": types.SimpleNamespace(MessageBus=object),
             }):
            self.assertEqual(asyncio.run(mon.select_cec_backend(True)), "raw")

    def test_tv_standby_does_not_fallback_when_cecd_fails(self) -> None:
        mod = load_script("tv_standby_test", ROOT / "bin" / "steamos-cec-tv-standby-suspend")
        raw_mock = mock.AsyncMock()
        with mock.patch.object(mod, "select_cec_backend", new=mock.AsyncMock(return_value="cecd")), \
             mock.patch.object(mod, "monitor_cecd", new=mock.AsyncMock(side_effect=RuntimeError("cecd crashed"))), \
             mock.patch.object(mod, "monitor_raw", new=raw_mock):
            with self.assertRaises(RuntimeError):
                asyncio.run(mod.main())
        raw_mock.assert_not_awaited()

    def test_input_away_initial_active_never_suspends_and_transitions(self) -> None:
        mod = load_script("input_away_test", ROOT / "bin" / "steamos-cec-input-away-suspend")
        scheduled: list[dict[str, object]] = []
        cancelled: list[dict[str, object]] = []

        class FakeStdout:
            def __init__(self, lines: list[bytes]) -> None:
                self._lines = list(lines)

            async def readline(self) -> bytes:
                if self._lines:
                    return self._lines.pop(0)
                return b""

        class FakeProc:
            def __init__(self, lines: list[bytes]) -> None:
                self.stdin = mock.Mock()
                self.stdout = FakeStdout(lines)
                self.returncode = 0

            def terminate(self) -> None:
                pass

            def kill(self) -> None:
                pass

            async def wait(self) -> int:
                return 0

        stream = [
            # Address unknown at first: traffic must be ignored, not treated as "away".
            b"\tInitial Event: State Change: PA: f.f.f.f, LA mask: 0x0000\n",
            b"Received from Playback Device 2 to all (8 to 15): ACTIVE_SOURCE (0x82):\n",
            b"\tRaw: 0x8f 0x82 0x20 0x00 (    )\n",
            b"Thu Dec 24 11:55:28.631350: Event: State Change: PA: 1.0.0.0, LA mask: 0x0010\n",
            b"Received from Playback Device 1 to all (4 to 15):\n",
            b"\tRaw: 0x4f 0x82 0x10 0x00\n",
            b"Received from Playback Device 2 to all (8 to 15):\n",
            b"\tRaw: 0x8f 0x82 0x20 0x00\n",
            b"Received from TV to all (0 to 15):\n",
            b"\tRaw: 0x0f 0x86 0x10 0x00\n",
        ]
        create_calls = 0

        async def fake_exec(*_args, **_kwargs):
            nonlocal create_calls
            create_calls += 1
            if create_calls > 1:
                raise asyncio.CancelledError()
            return FakeProc(stream)

        with tempfile.TemporaryDirectory() as tmp:
            fake_dev = Path(tmp) / "cec0"
            fake_dev.touch()
            with mock.patch.object(mod, "CEC_DEVICE", str(fake_dev)), \
                 mock.patch.object(mod, "schedule_suspend", side_effect=lambda s: scheduled.append(dict(s))), \
                 mock.patch.object(mod, "cancel_suspend", side_effect=lambda s: cancelled.append(dict(s))), \
                 mock.patch("asyncio.sleep", new=mock.AsyncMock()), \
                 mock.patch("asyncio.create_subprocess_exec", side_effect=fake_exec):
                with self.assertRaises(asyncio.CancelledError):
                    asyncio.run(mod.monitor_raw())

        self.assertEqual(len(scheduled), 1)
        self.assertFalse(scheduled[0]["active"])
        self.assertEqual(len(cancelled), 1)
        self.assertTrue(cancelled[0]["active"])


class GamescopeConnectorFallbackTests(unittest.TestCase):
    def test_connector_fallback(self) -> None:
        mod = load_script("gamescope_test", ROOT / "bin" / "steamos-cec-gamescope-recovery")
        with tempfile.TemporaryDirectory() as tmp:
            drm = Path(tmp)
            card0 = drm / "card0-DP-1" / "status"
            card1 = drm / "card1-DP-1" / "status"
            card1.parent.mkdir(parents=True)
            card1.write_text("connected\n", encoding="utf-8")

            # Missing card0-DP-1 falls back to card1-DP-1.
            self.assertEqual(mod.resolve_connector_status_path(card0), card1)

            # Two other cards with that connector: don't guess.
            card2 = drm / "card2-DP-1" / "status"
            card2.parent.mkdir(parents=True)
            card2.write_text("connected\n", encoding="utf-8")
            self.assertEqual(mod.resolve_connector_status_path(card0), card0)

            # Existing configured path is returned unchanged.
            card0.parent.mkdir(parents=True)
            card0.write_text("disconnected\n", encoding="utf-8")
            self.assertEqual(mod.resolve_connector_status_path(card0), card0)


class ToolkitctlTests(unittest.TestCase):
    def _load_toolkitctl(self, home: Path, config_path: Path, os_release: Path, uid: int):
        env = {
            "HOME": str(home),
            "STEAMOS_CEC_CONFIG": str(config_path),
            "STEAMOS_CEC_OS_RELEASE": str(os_release),
        }
        with mock.patch.dict(os.environ, env, clear=False), \
             mock.patch("pathlib.Path.home", return_value=home), \
             mock.patch("os.getuid", return_value=uid):
            return load_script(f"toolkitctl_{uid}_{os_release.name}", ROOT / "bin" / "steamos-cec-toolkitctl")

    def test_wireplumber_steamos_uid1000_byte_identical(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp) / "home"
            conf = Path(tmp) / "steamos-cec-toolkit.conf"
            conf.write_text("HDMI_ALSA_CARD_NAME=alsa_card.pci-0000_03_00.1\n", encoding="utf-8")
            os_release = FIXTURES / "os-release" / "steamos"
            mod = self._load_toolkitctl(home, conf, os_release, 1000)
            with mock.patch.dict(os.environ, {"STEAMOS_CEC_OS_RELEASE": str(os_release)}), \
                 mock.patch("os.getuid", return_value=1000):
                mod.write_external_volume_files()
            expected = (FIXTURES / "upstream-steamos-wireplumber-uid1000.conf").read_text(encoding="utf-8")
            actual = mod.WIREPLUMBER_CONFIG.read_text(encoding="utf-8")
            self.assertEqual(actual, expected)
            self.assertTrue(mod.CEC_SERVICE_OVERRIDE.exists())
            self.assertFalse(mod.GENERIC_EXTVOL_SOCKET_UNIT.exists())

    def test_wireplumber_and_extvol_steamos_uid1042_and_generic_uid1042(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            # SteamOS non-1000 uid
            home_s = Path(tmp) / "srv" / "steamos-user"
            conf_s = Path(tmp) / "steamos.conf"
            conf_s.write_text("HDMI_ALSA_CARD_NAME=alsa_card.pci-0000_03_00.1\n", encoding="utf-8")
            os_release_s = FIXTURES / "os-release" / "steamos"
            mod_s = self._load_toolkitctl(home_s, conf_s, os_release_s, 1042)
            with mock.patch.dict(os.environ, {"STEAMOS_CEC_OS_RELEASE": str(os_release_s)}), \
                 mock.patch("os.getuid", return_value=1042):
                mod_s.write_external_volume_files()
            self.assertIn(
                "unix:/run/user/1042/cec-audio-control/org.pipewire.ExternalVolume",
                mod_s.WIREPLUMBER_CONFIG.read_text(encoding="utf-8"),
            )

            # Generic non-1000 uid
            home_g = Path(tmp) / "srv" / "gamer"
            conf_g = Path(tmp) / "generic.conf"
            conf_g.write_text("HDMI_ALSA_CARD_NAME=alsa_card.pci-0000_0c_00.1\n", encoding="utf-8")
            os_release_g = FIXTURES / "os-release" / "fedora"
            mod_g = self._load_toolkitctl(home_g, conf_g, os_release_g, 1042)
            calls: list[list[str]] = []

            def fake_run(cmd: list[str], timeout: int = 8):
                calls.append(cmd)
                if cmd[:3] == ["varlinkctl", "call", "unix:/run/user/1042/steamos-cec-toolkit/org.pipewire.ExternalVolume"]:
                    return {"returncode": 0, "stdout": '{"writeVolumeRelative":true}', "ok": True}
                if cmd == ["systemctl", "--user", "cat", "cecd.service"]:
                    return {"returncode": 1, "stdout": "", "ok": False}
                if cmd == ["systemctl", "--user", "cat", "cec-audio-control.socket"]:
                    return {"returncode": 1, "stdout": "", "ok": False}
                return {"returncode": 0, "stdout": "active", "ok": True}

            with mock.patch.dict(os.environ, {"STEAMOS_CEC_OS_RELEASE": str(os_release_g)}), \
                 mock.patch("os.getuid", return_value=1042), \
                 mock.patch.object(mod_g, "run", side_effect=fake_run):
                mod_g.set_external_volume(True)
                self.assertIn(
                    "unix:/run/user/1042/steamos-cec-toolkit/org.pipewire.ExternalVolume",
                    mod_g.WIREPLUMBER_CONFIG.read_text(encoding="utf-8"),
                )
                self.assertTrue(mod_g.GENERIC_EXTVOL_SOCKET_UNIT.exists())
                self.assertTrue(mod_g.GENERIC_EXTVOL_SERVICE_UNIT.exists())
                self.assertFalse(mod_g.CEC_SERVICE_OVERRIDE.exists())
                state = mod_g.external_volume_state()
                self.assertTrue(state["enabled"])
                self.assertTrue(state["capabilities_ok"])
                self.assertEqual(state["socket"]["unit"], "steamos-cec-external-volume.socket")
                mod_g.restart_external_volume()
                mod_g.set_config({"EXTERNAL_VOLUME_ROUTE": "hdmi-output-1"})
                mod_g.set_external_volume(False)
                self.assertFalse(mod_g.WIREPLUMBER_CONFIG.exists())

            self.assertIn(["systemctl", "--user", "enable", "--now", "steamos-cec-external-volume.socket"], calls)
            self.assertIn(["systemctl", "--user", "disable", "--now", "steamos-cec-external-volume.socket"], calls)
            self.assertNotIn(["systemctl", "--user", "start", "steamos-cec-external-volume.service"], calls)

    def test_discover_audio_finds_hdmi_route_owner_without_side_effects(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp) / "home"
            conf = Path(tmp) / "conf"
            conf.write_text("", encoding="utf-8")
            mod = self._load_toolkitctl(home, conf, FIXTURES / "os-release" / "cachyos", 1042)
            mod.WIREPLUMBER_CONFIG.parent.mkdir(parents=True, exist_ok=True)
            mod.WIREPLUMBER_CONFIG.write_text("original-wp\n", encoding="utf-8")
            pw_objects = [
                {
                    "info": {
                        "props": {
                            "media.class": "Audio/Device",
                            "device.name": "alsa_card.pci-0000_0c_00.1",
                            "device.nick": "Navi 48",
                            "device.description": "Radeon Audio",
                        },
                        "params": {
                            "EnumRoute": [{"name": "hdmi-output-0", "available": "yes"}],
                        },
                    }
                },
                {
                    "info": {
                        "props": {
                            "media.class": "Audio/Device",
                            "device.name": "alsa_card.pci-0000_00_1f.3",
                            "device.nick": "Analog Audio",
                            "device.description": "Onboard Audio",
                        },
                    }
                },
            ]
            calls: list[list[str]] = []

            def fake_run(cmd: list[str], timeout: int = 8):
                calls.append(cmd)
                if cmd == ["pw-dump"]:
                    return {"returncode": 0, "stdout": json.dumps(pw_objects), "ok": True}
                return {"returncode": 0, "stdout": "", "ok": True}

            with mock.patch.object(mod, "run", side_effect=fake_run):
                result = mod.discover_audio()
            self.assertTrue(result["ok"])
            self.assertEqual([c["name"] for c in result["cards"]], ["alsa_card.pci-0000_0c_00.1"])
            self.assertEqual(result["routes"], ["hdmi-output-0"])
            # Must not rewrite WirePlumber config or restart audio.
            self.assertEqual(mod.WIREPLUMBER_CONFIG.read_text(encoding="utf-8"), "original-wp\n")
            self.assertEqual(calls, [["pw-dump"]])

    def test_wake_and_standby_steamos_vs_generic(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp) / "home"
            conf = Path(tmp) / "conf"
            conf.write_text("CEC_DEVICE=/dev/cec0\nCEC_PHYSICAL_ADDRESS=1.0.0.0\n", encoding="utf-8")

            # SteamOS with cecd: standby uses cecd only
            mod_s = self._load_toolkitctl(home, conf, FIXTURES / "os-release" / "steamos", 1000)
            s_calls: list[list[str]] = []

            def fake_s(cmd: list[str], timeout: int = 8):
                s_calls.append(cmd)
                return {"returncode": 0, "stdout": "", "ok": True}

            with mock.patch.object(mod_s, "cecd_available", return_value=True), \
                 mock.patch.object(mod_s, "run", side_effect=fake_s), \
                 mock.patch.object(mod_s, "status", return_value={"ok": True}):
                res = mod_s.standby_tv()
            self.assertTrue(res["action"]["ok"])
            self.assertEqual(len(s_calls), 1)
            self.assertEqual(s_calls[0][0], "busctl")

            # Generic without cecd: wake and standby succeed via raw cec-ctl
            mod_g = self._load_toolkitctl(home, conf, FIXTURES / "os-release" / "arch", 1042)
            g_calls: list[list[str]] = []

            def fake_g(cmd: list[str], timeout: int = 8):
                g_calls.append(cmd)
                if "-l" in cmd:
                    return {"returncode": 0, "stdout": "4\n", "ok": True}
                # Like the real cec-ctl: --raw-msg as a normal user sends
                # nothing, yet still exits 0.
                sent = "" if "--raw-msg" in cmd else tx_output
                if "15" in cmd:
                    sent = "\tSequence: 13 Tx Timestamp: 62015.265048s"
                return {"returncode": 0, "stdout": sent, "ok": True}

            tx_output = "\tSequence: 12 Tx Timestamp: 62014.550434s"
            with mock.patch.object(mod_g, "cecd_available", return_value=False), \
                 mock.patch.object(mod_g, "run", side_effect=fake_g), \
                 mock.patch.object(mod_g, "status", return_value={"ok": True}):
                wake_res = mod_g.wake_tv()
                standby_res = mod_g.standby_tv()
            self.assertTrue(wake_res["action"]["ok"])
            self.assertTrue(standby_res["action"]["ok"])
            self.assertFalse(any(c[0] == "busctl" for c in g_calls))
            self.assertTrue(any("--standby" in c for c in g_calls))
            self.assertFalse(any("--raw-msg" in c for c in g_calls))

            # TV does not acknowledge, but the ACTIVE_SOURCE broadcast still "succeeds".
            tx_output += "\n\tTx, Not Acknowledged (4), Max Retries"
            with mock.patch.object(mod_g, "cecd_available", return_value=False), \
                 mock.patch.object(mod_g, "run", side_effect=fake_g), \
                 mock.patch.object(mod_g, "status", return_value={"ok": True}):
                self.assertFalse(mod_g.wake_tv()["action"]["ok"])
                self.assertFalse(mod_g.standby_tv()["action"]["ok"])


class HomeAndDeckyTests(unittest.TestCase):
    def test_resolve_user_home_non_home_dir(self) -> None:
        entry = pwd.struct_passwd(("gamer", "x", 1042, 1042, "Gamer", "/srv/users/gamer", "/bin/bash"))
        with mock.patch("pwd.getpwnam", return_value=entry), \
             mock.patch("os.getuid", return_value=0):
            self.assertEqual(mon.resolve_user_home("gamer"), "/srv/users/gamer")

    def test_decky_resolves_configured_user_and_never_scans_home(self) -> None:
        fake_decky = types.SimpleNamespace(
            logger=types.SimpleNamespace(info=lambda *a, **k: None),
            DECKY_USER="other",
            DECKY_USER_HOME="/home/other",
        )
        with tempfile.TemporaryDirectory() as tmp:
            conf = Path(tmp) / "steamos-cec-toolkit.conf"
            conf.write_text("STEAMOS_CEC_USER=gamer\n", encoding="utf-8")
            gamer_entry = pwd.struct_passwd(("gamer", "x", 1042, 1042, "Gamer", "/srv/users/gamer", "/bin/bash"))
            attacker_entry = pwd.struct_passwd(("attacker", "x", 1099, 1099, "Attacker", "/home/attacker", "/bin/bash"))

            def fake_getpwnam(name: str):
                if name == "gamer":
                    return gamer_entry
                if name == "attacker":
                    return attacker_entry
                raise KeyError(name)

            with mock.patch.dict(sys.modules, {"decky": fake_decky}), \
                 mock.patch.dict(os.environ, {"STEAMOS_CEC_CONFIG": str(conf)}, clear=False), \
                 mock.patch("pwd.getpwnam", side_effect=fake_getpwnam), \
                 mock.patch("pathlib.Path.iterdir", side_effect=AssertionError("must never scan /home")):
                main_mod = load_script("decky_main_test", ROOT / "decky" / "main.py")
                plugin = main_mod.Plugin()
                self.assertEqual(plugin._home, Path("/srv/users/gamer"))
                self.assertEqual(plugin._uid, 1042)
                self.assertEqual(plugin._ctl_path, Path("/srv/users/gamer/.local/bin/steamos-cec-toolkitctl"))

            # When config has no user and attacker exists under /home, Decky falls back to DECKY_USER_HOME/DECKY_USER.
            conf.write_text("", encoding="utf-8")
            fake_decky_2 = types.SimpleNamespace(
                logger=types.SimpleNamespace(info=lambda *a, **k: None),
                DECKY_USER=None,
                DECKY_USER_HOME="/srv/users/deckyuser",
            )
            decky_entry = pwd.struct_passwd(("deckyuser", "x", 1055, 1055, "Decky", "/srv/users/deckyuser", "/bin/bash"))
            with mock.patch.dict(sys.modules, {"decky": fake_decky_2}), \
                 mock.patch.dict(os.environ, {"STEAMOS_CEC_CONFIG": str(conf)}, clear=False), \
                 mock.patch("pwd.getpwall", return_value=[attacker_entry, decky_entry]), \
                 mock.patch("pathlib.Path.iterdir", side_effect=AssertionError("must never scan /home")):
                main_mod = load_script("decky_main_test_2", ROOT / "decky" / "main.py")
                plugin = main_mod.Plugin()
                self.assertEqual(plugin._home, Path("/srv/users/deckyuser"))
                self.assertEqual(plugin._uid, 1055)


if __name__ == "__main__":
    unittest.main()
