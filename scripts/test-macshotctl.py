"""Headless regression tests for the local profiling controller."""
import json
from pathlib import Path
import runpy
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch
from urllib.parse import unquote, urlsplit


ctl = runpy.run_path(str(Path(__file__).with_name("macshotctl")))


class ControllerTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()

    def test_open_preserves_spaces_and_literal_plus_in_query(self):
        image = self.root / "Screen Shot + #1.png"
        image.touch()
        with patch.object(sys, "argv", ["macshotctl", "action", "open", str(image)]), patch("subprocess.run") as launch:
            ctl["main"]()
        url = launch.call_args.args[0][-1]
        # Foundation URL query items percent-decode and leave literal plus signs intact.
        self.assertEqual(unquote(urlsplit(url).query), "file=" + str(image))

    def test_capture_summary_skips_unsuccessful_displays(self):
        labels = [
            "startCapture entered", "SCK rect capture begin screen=0",
            "SCK rect capture failed screen=0", "SCK rect capture begin screen=1",
            "SCK rect capture end screen=1", "SCK rect capture under-painted screen=1, fallback",
            "SCK rect capture begin screen=2", "SCK rect capture end screen=2",
            "overlays installed and shown — INTERACTIVE",
        ]
        log = self.root / "capture.ndjson"
        events = [json.dumps({"eventMessage": f"{i * 10}.0ms (+10.0) [main] {label}"}) for i, label in enumerate(labels)]
        log.write_text("\n".join(events))
        self.assertEqual(ctl["capture_summary"](log)["sessions"], [
            {"capture_begin_ms": 60, "capture_ms": 10, "interactive_ms": 80}
        ])

    def test_gif_comparison_requires_matching_output(self):
        args = SimpleNamespace(before=self.root / "before", after=self.root / "after", target=2)
        metrics = {"gif.cursor": 10}
        for old, new in [({}, {}), ({"cursor": "a" * 64}, {"cursor": "b" * 64})]:
            for path, hashes in [(args.before, old), (args.after, new)]:
                path.write_text(json.dumps({"measurements_ms": metrics, "gif_sha256": hashes}))
            with self.assertRaises(ValueError):
                ctl["compare"](args)


if __name__ == "__main__":
    unittest.main()
