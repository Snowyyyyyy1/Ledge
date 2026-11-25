"""Frozen v2 production-icon regression tests (Pillow and macOS iconutil).

Run: python3 -B -m unittest discover -s macOS/scripts -p test_make_icons.py
Asset generation/ICNS decoding writes only to temporary directories. CLI tests
mock rendering, installation, and filesystem writes; resources are read-only.
"""
from contextlib import ExitStack, redirect_stdout
import hashlib
import importlib.util
import io
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import unittest
from unittest import mock

from PIL import Image


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "macOS/scripts/make-icons.py"
KIT = ROOT / "design/icon-20260911/kit-v2"
CHARCOAL = KIT / "charcoal"
SOURCE_SHA256 = "7111afa8197bcc2f060cf0615d9b8ca29f508bfb7855b11e37ef2e9653cf9c58"
ICO_SIZES = (16, 20, 24, 32, 40, 48, 64, 96, 128, 256)
ICONSET = (
    (16, "icon_16x16.png"), (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"), (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"), (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"), (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"), (1024, "icon_512x512@2x.png"),
)
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"


def load_generator():
    spec = importlib.util.spec_from_file_location("ledge_make_icons", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class ProductionIconTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.icons = load_generator()

    def assert_pixels_equal(self, actual, reference):
        with Image.open(reference) as expected:
            self.assertEqual(actual.size, expected.size, str(reference))
            # Compare all four channels, including RGB under transparent pixels.
            # ImageChops.getbbox on RGBA can miss RGB-only differences.
            self.assertTrue(actual.convert("RGBA").tobytes() ==
                            expected.convert("RGBA").tobytes(),
                            f"RGBA pixels differ from {reference}")

    def test_original_source_bytes(self):
        self.assertEqual(self.icons.SOURCE, ROOT / "macOS/scripts/icon-source.png")
        source = self.icons.SOURCE.read_bytes()
        self.assertEqual(hashlib.sha256(source).hexdigest(), SOURCE_SHA256)
        self.assertEqual(source, (ROOT / "design/icon-20260911/original.png").read_bytes())

    def test_size_contracts(self):
        self.assertEqual(tuple(self.icons.ICO_SIZES), ICO_SIZES)
        self.assertEqual(tuple(self.icons.ICONSET), ICONSET)

    def test_rendered_charcoal_matches_frozen_master_and_sizes(self):
        for size in (*ICO_SIZES, 512, 1024):
            with self.subTest(size=size):
                image = self.icons.render_icon(size)
                self.assertEqual(image.mode, "RGBA")
                self.assertEqual(image.size, (size, size))
                reference = (CHARCOAL / "master.png" if size == 1024 else
                             CHARCOAL / "png" / f"icon-{size}.png")
                self.assert_pixels_equal(image, reference)

    def test_rendered_and_installed_menu_matches_default_black_template(self):
        for size, name in ((18, "menu.png"), (36, "menu@2x.png")):
            with self.subTest(size=size):
                reference = KIT / "menu" / name
                image = self.icons.render_menu(size)
                self.assertEqual(image.mode, "RGBA")
                self.assertEqual(image.size, (size, size))
                self.assertEqual(image.convert("RGB").getextrema(), ((0, 0),) * 3)
                self.assertIsNotNone(image.getchannel("A").getbbox())
                self.assert_pixels_equal(image, reference)
                with Image.open(ROOT / "macOS/Resources" / name) as installed:
                    self.assert_pixels_equal(installed, reference)

    def assert_ico_frames(self, path):
        data = path.read_bytes()
        self.assertEqual(struct.unpack_from("<HHH", data), (0, 1, 10))
        next_offset = 6 + 16 * len(ICO_SIZES)
        with Image.open(path) as container:
            self.assertEqual(container.format, "ICO")
            self.assertEqual(container.ico.sizes(), {(s, s) for s in ICO_SIZES})
            for index, size in enumerate(ICO_SIZES):
                with self.subTest(path=path.name, size=size):
                    w, h, colors, reserved, planes, bits, length, offset = (
                        struct.unpack_from("<BBBBHHII", data, 6 + 16 * index))
                    self.assertEqual((w or 256, h or 256), (size, size))
                    self.assertEqual((colors, reserved, planes, bits), (0, 0, 1, 32))
                    self.assertEqual(offset, next_offset)
                    self.assertGreater(length, 0)
                    self.assertLessEqual(offset + length, len(data))
                    payload = data[offset:offset + length]
                    if size <= 64:
                        header_size, width, height, planes, bpp, compression = (
                            struct.unpack_from("<IiiHHI", payload))
                        self.assertEqual((header_size, width, height, planes, bpp, compression),
                                         (40, size, size * 2, 1, 32, 0))
                        self.assertEqual(length, 40 + size * size * 4 +
                                         ((size + 31) // 32) * 4 * size)
                    else:
                        self.assertTrue(payload.startswith(PNG_SIGNATURE))
                    frame = container.ico.getimage((size, size))
                    frame.load()
                    self.assert_pixels_equal(frame, CHARCOAL / "png" / f"icon-{size}.png")
                    next_offset += length
        self.assertEqual(next_offset, len(data), "Unexpected trailing ICO bytes")

    def test_generated_and_installed_ico_matches_frozen_hybrid(self):
        frozen = (CHARCOAL / "Windows/Ledge.ico").read_bytes()
        installed = ROOT / "Windows/Assets/Ledge.ico"
        self.assertTrue(installed.read_bytes() == frozen, "Installed ICO differs from frozen v2")
        self.assert_ico_frames(installed)
        with tempfile.TemporaryDirectory(prefix="ledge-ico-test-") as directory:
            generated = Path(directory) / "Ledge.ico"
            self.icons.write_ico(generated)
            self.assertTrue(generated.read_bytes() == frozen,
                            "Generated ICO differs from frozen v2")
            self.assert_ico_frames(generated)

    def decode_icns(self, path, output):
        iconutil = shutil.which("iconutil")
        self.assertIsNotNone(iconutil, "macOS iconutil is required; do not skip ICNS slots")
        subprocess.run([iconutil, "-c", "iconset", str(path), "-o", str(output)],
                       check=True, capture_output=True, text=True, timeout=60)
        self.assertEqual({p.name for p in output.iterdir()}, {name for _, name in ICONSET})

    def assert_icns_representations(self, path, output, reference):
        self.decode_icns(path, output)
        for size, name in ICONSET:
            with self.subTest(icns=path.name, slot=name):
                with Image.open(output / name) as frame:
                    self.assertEqual(frame.size, (size, size))
                    self.assert_pixels_equal(frame, reference / name)

    def test_generated_and_installed_icns_all_ten_representations(self):
        # Native decoding preserves logical 1x/2x slot identity, including ic04
        # and ic05 which Pillow does not decode. ICNS metadata bytes may vary.
        with tempfile.TemporaryDirectory(prefix="ledge-icns-test-") as directory:
            temporary = Path(directory)
            # Compare compiled-to-compiled: native encoding changes the legacy
            # 16/32px 1x slots compared with their pre-encoding PNG inputs.
            reference = temporary / "frozen.iconset"
            self.decode_icns(CHARCOAL / "macOS/AppIcon.icns", reference)
            self.assert_icns_representations(ROOT / "macOS/Resources/AppIcon.icns",
                                             temporary / "installed.iconset", reference)
            generated = temporary / "generated.icns"
            self.icons.write_icns(generated)
            self.assert_icns_representations(generated, temporary / "generated.iconset", reference)


class AssetInstallationTests(unittest.TestCase):
    def setUp(self):
        self.icons = load_generator()
        temporary = tempfile.TemporaryDirectory(prefix="ledge-install-test-")
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        self.source = self.directory / "source.png"
        self.destination = self.directory / "installed.png"
        self.source.write_bytes(b"new complete asset")

    def test_existing_asset_replaced_and_mode_preserved(self):
        self.destination.write_bytes(b"old asset")
        self.destination.chmod(0o640)
        self.icons.install_asset(self.source, self.destination)
        self.assertEqual(self.destination.read_bytes(), b"new complete asset")
        self.assertEqual(self.destination.stat().st_mode & 0o777, 0o640)
        self.assertEqual(self.source.read_bytes(), b"new complete asset")
        self.assertEqual(set(self.directory.iterdir()), {self.source, self.destination})

    def test_new_asset_uses_default_mode(self):
        self.icons.install_asset(self.source, self.destination)
        self.assertEqual(self.destination.read_bytes(), b"new complete asset")
        self.assertEqual(self.destination.stat().st_mode & 0o777, 0o644)
        self.assertEqual(set(self.directory.iterdir()), {self.source, self.destination})

    def test_partial_copy_failure_preserves_old_asset_and_cleans_pending(self):
        self.destination.write_bytes(b"old asset")
        self.destination.chmod(0o640)
        unrelated = self.directory / ".installed.png-unrelated"
        unrelated.write_bytes(b"leave this alone")

        def partial_copy(source, pending):
            self.assertEqual(source, self.source)
            self.assertEqual(pending.parent, self.destination.parent)
            self.assertNotEqual(pending, self.destination)
            pending.write_bytes(b"partial")
            raise OSError("simulated interrupted copy")

        with mock.patch.object(self.icons.shutil, "copyfile", side_effect=partial_copy) as copy:
            with self.assertRaisesRegex(OSError, "simulated interrupted copy"):
                self.icons.install_asset(self.source, self.destination)
        copy.assert_called_once()
        self.assertEqual(self.destination.read_bytes(), b"old asset")
        self.assertEqual(self.destination.stat().st_mode & 0o777, 0o640)
        self.assertEqual(self.source.read_bytes(), b"new complete asset")
        self.assertEqual(unrelated.read_bytes(), b"leave this alone")
        self.assertEqual(set(self.directory.iterdir()),
                         {self.source, self.destination, unrelated})


class IconCLITests(unittest.TestCase):
    def setUp(self):
        self.icons = load_generator()
        self.staging = Path("/mock-ledge-icon-staging")
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.temporary = self.stack.enter_context(mock.patch.object(
            self.icons.tempfile, "TemporaryDirectory"))
        self.temporary.return_value.__enter__.return_value = str(self.staging)
        self.icns = self.stack.enter_context(mock.patch.object(self.icons, "write_icns"))
        self.ico = self.stack.enter_context(mock.patch.object(self.icons, "write_ico"))
        self.menu_images = {size: mock.Mock(name=f"menu_{size}") for size in (18, 36)}
        self.menu = self.stack.enter_context(mock.patch.object(
            self.icons, "render_menu", side_effect=self.menu_images.__getitem__))
        self.install = self.stack.enter_context(mock.patch.object(self.icons, "install_asset"))
        self.mkdir = self.stack.enter_context(mock.patch.object(Path, "mkdir"))
        # Fail closed if future main() code starts writing outside these mocks.
        self.stack.enter_context(mock.patch("builtins.open", side_effect=AssertionError(
            "CLI test must not open files")))
        self.stack.enter_context(mock.patch("io.open", side_effect=AssertionError(
            "CLI test must not open files")))
        self.stack.enter_context(mock.patch.object(self.icons.subprocess, "run",
                                                   side_effect=AssertionError(
                                                       "CLI test must not run commands")))

    def run_main(self, arguments):
        with mock.patch("sys.argv", [str(SCRIPT), *arguments]), redirect_stdout(io.StringIO()):
            return self.icons.main()

    def assert_selection(self, arguments, macos, windows):
        self.assertEqual(self.run_main(arguments), 0)
        expected = []
        if macos:
            self.icns.assert_called_once_with(self.staging / "AppIcon.icns")
            self.assertEqual(self.menu.call_args_list, [mock.call(18), mock.call(36)])
            for size, name in ((18, "menu.png"), (36, "menu@2x.png")):
                self.menu_images[size].save.assert_called_once_with(self.staging / name)
            expected.extend(mock.call(self.staging / name, ROOT / "macOS/Resources" / name)
                            for name in ("AppIcon.icns", "menu.png", "menu@2x.png"))
        else:
            self.icns.assert_not_called()
            self.menu.assert_not_called()
        if windows:
            self.ico.assert_called_once_with(self.staging / "Ledge.ico")
            expected.append(mock.call(self.staging / "Ledge.ico", ROOT / "Windows/Assets/Ledge.ico"))
        else:
            self.ico.assert_not_called()
        self.assertEqual(self.install.call_args_list, expected)
        self.assertEqual(self.mkdir.call_count, len(expected))

    def test_only_macos(self):
        self.assert_selection(["--only", "macos"], macos=True, windows=False)

    def test_only_windows(self):
        self.assert_selection(["--only", "windows"], macos=False, windows=True)

    def test_default_both_platforms(self):
        self.assert_selection([], macos=True, windows=True)

    def test_generation_failure_does_not_install_partial_outputs(self):
        self.ico.side_effect = RuntimeError("generation failed")
        with self.assertRaisesRegex(RuntimeError, "generation failed"):
            self.run_main([])
        self.icns.assert_called_once()
        self.install.assert_not_called()
        self.mkdir.assert_not_called()

    def test_invalid_only_is_rejected_before_generation(self):
        with redirect_stdout(io.StringIO()), mock.patch("sys.stderr", new_callable=io.StringIO):
            with self.assertRaises(SystemExit) as error:
                self.run_main(["--only", "linux"])
        self.assertEqual(error.exception.code, 2)
        self.temporary.assert_not_called()
        self.icns.assert_not_called()
        self.ico.assert_not_called()
        self.menu.assert_not_called()
        self.install.assert_not_called()


if __name__ == "__main__":
    unittest.main()
