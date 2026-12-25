#!/usr/bin/env python3
"""Verify the isolated Pet Base image enables its pixel UI by default."""
from pathlib import Path
import unittest


class PixelDefaultsTest(unittest.TestCase):
    def test_pet_defaults_enable_face_and_status(self):
        root = Path(__file__).resolve().parents[1]
        defaults = (root / 'pet_configs/pet_firmware_base.defaults').read_text()
        self.assertIn('CONFIG_STACKCHAN_MINIMAL_PET_BASE=y', defaults.splitlines())
        self.assertIn('CONFIG_PET_PIXEL_FACE=y', defaults.splitlines())
        self.assertIn('CONFIG_PET_PIXEL_STATUS=y', defaults.splitlines())
        self.assertNotIn('CONFIG_PET_PIXEL_FACE=y', (root / 'sdkconfig.defaults').read_text().splitlines())
        self.assertNotIn('CONFIG_PET_PIXEL_STATUS=y', (root / 'sdkconfig.defaults').read_text().splitlines())


if __name__ == '__main__':
    unittest.main()
