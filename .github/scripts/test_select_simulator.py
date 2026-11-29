import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import select_simulator as picker  # noqa: E402

RUNTIME = "com.apple.CoreSimulator.SimRuntime.iOS-{}"


def device(name, udid, available=True):
    return {"name": name, "udid": udid, "isAvailable": available}


# The Xcode 27 runner image: conventional iPhones on iOS 27.0 and 27.2, only the Duo on 27.1.
XCODE_27_IMAGE = {
    RUNTIME.format("27-0"): [device("iPhone 17", "17-on-27.0"), device("iPhone Air", "air-on-27.0")],
    RUNTIME.format("27-1"): [device("iPhone Duo", "duo-on-27.1")],
    RUNTIME.format("27-2"): [device("iPhone 17", "17-on-27.2"), device("iPhone Duo", "duo-on-27.2"),
                             device("iPad Air 11-inch (M4)", "ipad-on-27.2")],
    "com.apple.CoreSimulator.SimRuntime.watchOS-27-0": [device("Apple Watch", "watch")],
}


class SelectSimulatorTests(unittest.TestCase):
    def test_a_runtime_newer_than_the_selected_xcode_is_never_chosen(self):
        version, name, udid = picker.choose(XCODE_27_IMAGE, (27, 1))
        self.assertEqual(version, (27, 0))
        self.assertEqual(udid, "air-on-27.0")

    def test_a_conventional_iphone_wins_over_the_duo_on_the_newest_runtime(self):
        self.assertEqual(picker.choose(XCODE_27_IMAGE, (27, 2))[2], "17-on-27.2")

    def test_the_duo_is_used_when_it_is_the_only_iphone(self):
        only_duo = {RUNTIME.format("27-1"): [device("iPhone Duo", "duo-on-27.1")]}
        self.assertEqual(picker.choose(only_duo, (27, 1))[2], "duo-on-27.1")

    def test_unavailable_devices_and_other_platforms_are_ignored(self):
        devices = {
            RUNTIME.format("27-0"): [device("iPhone 17", "unavailable", available=False)],
            "com.apple.CoreSimulator.SimRuntime.watchOS-27-0": [device("Apple Watch", "watch")],
        }
        self.assertIsNone(picker.choose(devices, (27, 1)))


if __name__ == "__main__":
    unittest.main()
