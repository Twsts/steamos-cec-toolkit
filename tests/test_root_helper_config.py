"""Run with: python3 -m unittest discover -s tests"""

from __future__ import annotations

import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent


class RootHelperConfigTests(unittest.TestCase):
    HELPERS = ("volume-raw", "debug-monitor", "before-sleep", "resume-wake", "permissions-apply")

    def test_user_config_is_parsed_and_never_executed(self) -> None:
        for helper in self.HELPERS:
            text = (ROOT / "bin" / f"steamos-cec-{helper}").read_text(encoding="utf-8")
            start = text.index("load_user_config() {")
            function = text[start:text.index("\n}\n", start) + 3]
            with self.subTest(helper=helper), tempfile.TemporaryDirectory() as tmp:
                marker = Path(tmp) / "executed"
                config = Path(tmp) / "config.conf"
                config.write_text(
                    "# comment\n"
                    "CEC_DEVICE=/dev/cec1  # inline comment\n"
                    "CEC_SLEEP_TV_ACTION='inactive-source'\n"
                    'CEC_SIMPLINK_PAYLOAD="0x02:0x05"\n'
                    f"CEC_PHYSICAL_ADDRESS=$(touch {marker})\n"
                    f'REMOTE_PLAY_MARKER_MAX_AGE_SECONDS="a[$(touch {marker})]"\n'
                    f"touch {marker}\n"
                    f"CEC_SIMPLINK_ACK=1; touch {marker}\n"
                    "STEAMOS_CEC_USER=root\n"
                    "PATH=/evil\n"
                    "TV_LOGICAL_ADDRESS=0",
                    encoding="utf-8",
                )
                script = (
                    "set -euo pipefail\nSTEAMOS_CEC_USER=player CEC_PHYSICAL_ADDRESS=1.0.0.0\n"
                    + function
                    + 'load_user_config "$1"; load_user_config "$1.missing"\n'
                    'printf "%s|" "$CEC_DEVICE" "$CEC_SLEEP_TV_ACTION" "$CEC_SIMPLINK_PAYLOAD" '
                    '"$CEC_PHYSICAL_ADDRESS" "$STEAMOS_CEC_USER" "$TV_LOGICAL_ADDRESS"\n'
                    '[[ "$PATH" != /evil ]]\n'
                )
                result = subprocess.run(
                    ["bash", "-c", script, "bash", str(config)],
                    capture_output=True, text=True, check=False,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(
                    result.stdout, "/dev/cec1|inactive-source|0x02:0x05|1.0.0.0|player|0|"
                )
                self.assertFalse(marker.exists())


if __name__ == "__main__":
    unittest.main()
