"""Unit tests for the parts of the helper that can break quietly."""

import ipaddress
import json
import os
import shutil
import signal
import socket
import threading
import time
import unittest
import urllib.error

from helpers import CLOUD_ID, LAN_ID, PLUG_ID, FakeCloud, helper as h


class ThemeFiles:
    """A fake Omarchy current theme for the length of a with block."""

    def __init__(self, keyboard=None, accent=None):
        self.files = {}
        if keyboard is not None:
            self.files["keyboard.rgb"] = keyboard + "\n"
        if accent is not None:
            self.files["colors.toml"] = f'mode = "dark"\n\naccent = "{accent}"\nbackground = "#000000"\n'

    def __enter__(self):
        os.makedirs(h.OMARCHY_THEME_DIR)
        for name, text in self.files.items():
            with open(os.path.join(h.OMARCHY_THEME_DIR, name), "w") as handle:
                handle.write(text)

    def __exit__(self, *exc):
        shutil.rmtree(h.OMARCHY_THEME_DIR)


class Parsing(unittest.TestCase):
    def test_device_ids_are_normalised_and_checked(self):
        self.assertEqual(h.norm_id("aa:bb:cc:dd:ee:ff:00:11"), "AA:BB:CC:DD:EE:FF:00:11")
        self.assertEqual(h.norm_id("../../etc/passwd"), "")
        self.assertEqual(h.norm_id("AA:BB"), "")

    def test_colours(self):
        self.assertEqual(h.parse_color("#FF8800"), (255, 136, 0))
        self.assertEqual(h.parse_color("red"), (255, 0, 0))
        self.assertEqual(h.hex_color((255, 136, 0)), "#ff8800")
        with self.assertRaises(h.GoveeError):
            h.parse_color("blurple")

    def test_theme_is_a_colour_name(self):
        with ThemeFiles(keyboard="00ff80"):
            self.assertEqual(h.parse_color("theme"), (0, 255, 128))
        with self.assertRaises(h.GoveeError):
            h.parse_color("theme")  # no theme files

    def test_names_lose_control_characters(self):
        self.assertEqual(h.clean_text("Desk\x1b[31m Lamp\n"), "Desk [31m Lamp")
        self.assertEqual(h.clean_text("", "fallback"), "fallback")

    def test_brightness_scales_to_odd_ranges(self):
        self.assertEqual(h.from_percent(50, [1, 100]), 50)
        self.assertEqual(h.from_percent(100, [0, 254]), 254)
        self.assertEqual(h.to_percent(127, [0, 254]), 50)

    def test_test_hooks_only_accept_loopback(self):
        self.assertTrue(h._loopback_url("http://127.0.0.1:8080"))
        self.assertTrue(h._loopback_url("http://[::1]:8080"))
        for url in ("https://evil.example", "http://192.168.1.10:80", "http://evil@127.0.0.1:80",
                    "http://127.0.0.1@evil.example:80", "file://127.0.0.1/etc/passwd",
                    "http://localhost.evil.example:80", "http://127.0.0.1", "127.0.0.1"):
            self.assertFalse(h._loopback_url(url), url)


class CloudDevices(unittest.TestCase):
    def setUp(self):
        self.raw = FakeCloud()

    def tearDown(self):
        self.raw.close()

    def test_switchable_devices_only(self):
        devices = [d for d in map(h.summarize_cloud, self.raw.devices) if d]
        self.assertEqual([d["id"] for d in devices], [LAN_ID, CLOUD_ID, PLUG_ID])

    def test_capabilities(self):
        light = h.summarize_cloud(self.raw.devices[1])
        self.assertEqual(light["supports"], {"power": True, "brightness": True, "color": True,
                                             "temp": True, "scenes": True})
        self.assertEqual(light["tempRange"], [2000, 9000])
        plug = h.summarize_cloud(self.raw.devices[2])
        self.assertEqual(plug["kind"], "plug")
        self.assertFalse(plug["supports"]["brightness"])

    def test_untrusted_fields_are_rejected(self):
        self.assertIsNone(h.summarize_cloud({"sku": "H6008", "device": "not-an-id",
                                             "capabilities": [{"type": "devices.capabilities.on_off",
                                                               "instance": "powerSwitch"}]}))
        self.assertIsNone(h.summarize_cloud("garbage"))


class CloudState(unittest.TestCase):
    device = {"brightnessRange": [1, 100]}

    def state(self, **values):
        kinds = {"powerSwitch": "on_off", "brightness": "range", "colorRgb": "color_setting",
                 "colorTemperatureK": "color_setting", "online": "online"}
        return h.read_cloud_state([{"type": f"devices.capabilities.{kinds[k]}", "instance": k,
                                    "state": {"value": v}} for k, v in values.items()], self.device)

    def test_colour_mode(self):
        self.assertEqual(self.state(powerSwitch=1, brightness=30, colorRgb=0x00FF00, colorTemperatureK=0),
                         {"power": True, "brightness": 30, "mode": "color", "color": "#00ff00"})

    def test_temperature_mode_wins_when_set(self):
        self.assertEqual(self.state(colorRgb=0, colorTemperatureK=2700)["mode"], "temp")

    def test_offline(self):
        self.assertEqual(self.state(online=False), {"online": False})


class Lan(unittest.TestCase):
    def test_messages(self):
        self.assertEqual(h.lan_message("power", True), ("turn", {"value": 1}))
        self.assertEqual(h.lan_message("brightness", 0), ("brightness", {"value": 1}))
        self.assertEqual(h.lan_message("color", (1, 2, 3)),
                         ("colorwc", {"color": {"r": 1, "g": 2, "b": 3}, "colorTemInKelvin": 0}))
        self.assertEqual(h.lan_message("temp", 2700)[1]["colorTemInKelvin"], 2700)
        self.assertIsNone(h.lan_message("scene", {}))

    def test_status(self):
        self.assertEqual(h.read_lan_state({"onOff": 1, "brightness": 55,
                                           "color": {"r": 255, "g": 0, "b": 0}, "colorTemInKelvin": 0}),
                         {"online": True, "power": True, "brightness": 55, "mode": "color",
                          "color": "#ff0000"})


class Resolve(unittest.TestCase):
    state = {"devices": [
        {"id": LAN_ID, "name": "Desk Lamp", "hidden": False},
        {"id": CLOUD_ID, "name": "Shelf Strip", "hidden": False},
        {"id": PLUG_ID, "name": "Desk Fan", "hidden": True},
    ]}
    config = {"groups": {"Office": [LAN_ID, CLOUD_ID]}}

    def names(self, target):
        return [d["name"] for d in h.resolve(self.state, self.config, target)]

    def test_all_skips_hidden(self):
        self.assertEqual(self.names("all"), ["Desk Lamp", "Shelf Strip"])

    def test_group_name_is_case_insensitive(self):
        self.assertEqual(self.names("office"), ["Desk Lamp", "Shelf Strip"])

    def test_exact_name_beats_partial(self):
        self.assertEqual(self.names("desk lamp"), ["Desk Lamp"])

    def test_unique_partial(self):
        self.assertEqual(self.names("shelf"), ["Shelf Strip"])

    def test_ambiguous_partial(self):
        with self.assertRaises(h.GoveeError):
            self.names("desk")

    def test_device_id(self):
        self.assertEqual(self.names(CLOUD_ID.lower()), ["Shelf Strip"])


class Scenes(unittest.TestCase):
    options = [{"name": "Sunrise", "kind": "scene"}, {"name": "Sunset", "kind": "scene"},
               {"name": "Aurora", "kind": "scene"}]

    def test_exact_and_unique_partial(self):
        self.assertEqual(h.find_scene(self.options, "sunrise")["name"], "Sunrise")
        self.assertEqual(h.find_scene(self.options, "aur")["name"], "Aurora")
        self.assertIsNone(h.find_scene(self.options, "sun"))



class ThemeColour(unittest.TestCase):
    def test_keyboard_colour_wins_and_is_scaled_to_full_strength(self):
        with ThemeFiles(keyboard="7f007f", accent="#7aa2f7"):
            self.assertEqual(h.theme_color(), (255, 0, 255))

    def test_accent_when_the_theme_has_no_keyboard_colour(self):
        with ThemeFiles(keyboard="not a colour", accent="#7aa2f7"):
            self.assertEqual(h.theme_color(), (126, 167, 255))

    def test_grey_accents_make_white_light(self):
        with ThemeFiles(accent="#6e6e6e"):
            self.assertEqual(h.theme_color(), (255, 255, 255))

    def test_no_theme(self):
        self.assertIsNone(h.theme_color())



class UntrustedInput(unittest.TestCase):
    """Data from the network and from Govee is checked before it is used."""

    def test_lan_status_with_wrong_types_is_ignored_not_fatal(self):
        self.assertEqual(h.read_lan_state({"onOff": True, "brightness": 900, "colorTemInKelvin": 0,
                                           "color": {"r": float("inf"), "g": 0, "b": 0}}),
                         {"online": True})
        self.assertEqual(h.read_lan_state({"onOff": 1, "brightness": 40, "color": {"r": 255, "g": 0, "b": 1}}),
                         {"online": True, "power": True, "brightness": 40, "mode": "color", "color": "#ff0001"})

    def test_only_addresses_on_a_connected_network_count_as_lights(self):
        saved = list(h._networks)
        try:
            h._networks[:] = [ipaddress.ip_network("192.168.0.0/22"), ipaddress.ip_network("100.64.0.0/24"), None]
            for ip in ("192.168.1.20", "192.168.1.255", "100.64.0.9"):
                self.assertTrue(h.lan_source_ok(ip), ip)
            for ip in ("192.168.3.255", "192.168.0.0", "10.0.0.7", "8.8.8.8", "224.0.0.1", "0.0.0.0",
                       "::1", "fe80::1", "nonsense"):
                self.assertFalse(h.lan_source_ok(ip), ip)
            h._networks[:] = [None]  # the networks could not be read: nothing counts, no guess
            for ip in ("10.0.0.7", "192.168.1.20", "169.254.1.1", "8.8.8.8"):
                self.assertFalse(h.lan_source_ok(ip), ip)
            # This machine is not a light: another user here could answer from its address.
            h._networks[:] = [ipaddress.ip_network("192.168.0.0/22"), None]
            h._own_addresses.add("192.168.1.5")
            self.assertFalse(h.lan_source_ok("192.168.1.5"))
            self.assertTrue(h.lan_source_ok("192.168.1.6"))
        finally:
            h._networks[:] = saved
            h._own_addresses.discard("192.168.1.5")

    def test_malformed_cloud_devices_are_skipped(self):
        junk = [{"device": "AA:BB:CC:DD:EE:FF:00:11", "sku": "H6008", "capabilities": [
                    {"type": "devices.capabilities.on_off", "instance": "powerSwitch", "parameters": [1]},
                    {"type": "devices.capabilities.range", "instance": "brightness",
                     "parameters": {"range": {"min": 10 ** 400, "max": "x"}}},
                    {"type": "devices.capabilities.dynamic_scene", "instance": "snapshot",
                     "parameters": {"options": [{"name": "Bad", "value": {"x": [1]}}, 7]}}]},
                {"device": 5, "sku": None}, "not a device", {"device": "AA:BB:CC:DD:EE:FF:00:12", "sku": "-h"}]
        devices = [d for d in map(h.summarize_cloud, junk) if d]
        self.assertEqual([d["id"] for d in devices], ["AA:BB:CC:DD:EE:FF:00:11"])
        self.assertEqual(devices[0]["brightnessRange"], [1, 100])
        self.assertEqual(devices[0]["snapshots"], [])
        self.assertEqual(h.read_cloud_state([{"state": [1]}, 3, {"type": "x", "state": {"value": True}}],
                                            devices[0]), {})

    def test_scene_values_are_numbers_or_small_objects_of_numbers(self):
        self.assertEqual(h.scene_value(12), 12)
        self.assertEqual(h.scene_value({"paramId": 1, "id": 2}), {"paramId": 1, "id": 2})
        for bad in (True, "x", -1, {"a": "b"}, {str(i): i for i in range(9)}, [1]):
            self.assertIsNone(h.scene_value(bad), bad)

    def test_remembered_lan_lights_expire(self):
        now = h.time.time()
        cache = {"lanKnown": {"AA:BB:CC:DD:EE:FF:00:11": "H6008",
                              "AA:BB:CC:DD:EE:FF:00:12": {"sku": "H6072", "seenAt": now - 40 * 86400},
                              "AA:BB:CC:DD:EE:FF:00:13": {"sku": "H6072", "seenAt": now},
                              "../etc": {"sku": "H6072", "seenAt": now}}}
        self.assertEqual(h.lan_known(cache), {"AA:BB:CC:DD:EE:FF:00:11": "H6008",
                                              "AA:BB:CC:DD:EE:FF:00:13": "H6072"})


class Files(unittest.TestCase):
    def setUp(self):
        self.dir = os.path.join(os.environ["HOME"], "files-test")

    def tearDown(self):
        shutil.rmtree(self.dir, ignore_errors=True)

    def test_atomic_write_is_private_and_leaves_nothing_behind(self):
        path = os.path.join(self.dir, "secret.json")
        h.write_atomic(path, "x")
        self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)
        self.assertEqual(os.listdir(self.dir), ["secret.json"])
        with self.assertRaises(AttributeError):
            h.write_atomic(path, 5)  # fails after the temporary file exists
        self.assertEqual(os.listdir(self.dir), ["secret.json"])

    def test_malformed_config_entries_are_dropped(self):
        os.makedirs(os.path.dirname(h.CONFIG_PATH), exist_ok=True)
        with open(h.CONFIG_PATH, "w") as handle:
            handle.write('{"groups": {"Office": ["AA:BB:CC:DD:EE:FF:00:11", 5, "../x"], "": []},'
                         ' "aliases": {"nope": "x", "AA:BB:CC:DD:EE:FF:00:11": "Lamp"}, "hidden": [1],'
                         ' "followTheme": [2, "Office"]}')
        try:
            config = h.load_config()
        finally:
            os.remove(h.CONFIG_PATH)
        self.assertEqual(config["groups"], {"Office": ["AA:BB:CC:DD:EE:FF:00:11"]})
        self.assertEqual(config["aliases"], {"AA:BB:CC:DD:EE:FF:00:11": "Lamp"})
        self.assertEqual((config["hidden"], config["followTheme"]), ([], ["Office"]))



class StubLan:
    """Stands in for the network: a scan answered from many addresses."""
    scans, answering, conflicts = [], set(), set()
    identities, asked = {}, []  # {ip: the id the light there gives}, every confirm() question

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False

    def scan(self, timeout=0):
        self.conflicts = set(StubLan.conflicts)
        return StubLan.scans.pop(0) if StubLan.scans else {}

    def confirm(self, expected, timeout=0):
        StubLan.asked.append(dict(expected))
        return {ip: StubLan.identities[ip] == device_id for ip, device_id in expected.items()
                if ip in StubLan.identities}

    def status(self, ips, timeout=0):
        return {ip: {"online": True, "power": True} for ip in ips if ip in StubLan.answering}


class Discovery(unittest.TestCase):
    """poll() against a network the test controls."""

    def setUp(self):
        self.saved = h.Lan
        h.Lan = StubLan
        StubLan.scans, StubLan.answering, StubLan.conflicts = [], set(), set()
        StubLan.identities, StubLan.asked = {}, []
        self.networks = list(h._networks)
        h._networks[:] = [ipaddress.ip_network("192.168.0.0/16"), None]
        for path in (h.CONFIG_PATH, h.CACHE_PATH, h.STATE_PATH):
            if os.path.exists(path):
                os.remove(path)
        h.save_config({"lanOnly": True})

    def tearDown(self):
        h.Lan = self.saved
        h._networks[:] = self.networks

    def cache(self):
        with open(h.CACHE_PATH) as handle:
            return json.load(handle)

    def test_a_flood_from_many_addresses_stays_bounded_across_polls(self):
        real = {"AA:BB:CC:DD:EE:FF:00:11": {"ip": "192.168.1.10", "sku": "H6008"}}
        StubLan.answering = {"192.168.1.10"}
        for round in range(6):
            fakes = {"AA:BB:CC:%02X:%02X:00:00:01" % (round, i): {"ip": "192.168.%d.%d" % (round + 2, i), "sku": "H6008"}
                     for i in range(64)}
            StubLan.scans.append(dict(real, **fakes))
            state = h.poll(max_age=0)
            self.assertLessEqual(len(state["devices"]), 1 + 64)
        cache = self.cache()
        self.assertEqual(list(cache["lanKnown"]), ["AA:BB:CC:DD:EE:FF:00:11"])
        self.assertEqual(list(cache["lan"]), ["AA:BB:CC:DD:EE:FF:00:11"])
        state = h.poll(max_age=0, scan=False)
        self.assertEqual([d["id"] for d in state["devices"]], ["AA:BB:CC:DD:EE:FF:00:11"])

    def test_an_id_claimed_twice_loses_its_cached_address(self):
        lamp = "AA:BB:CC:DD:EE:FF:00:11"
        StubLan.answering = {"192.168.1.66"}
        StubLan.scans.append({lamp: {"ip": "192.168.1.66", "sku": "H6008"}})  # the impostor first
        h.poll(max_age=0)
        StubLan.conflicts = {lamp}  # now the real light answers too
        StubLan.scans.append({})
        state = h.poll(max_age=0)
        self.assertNotIn(lamp, self.cache()["lan"])
        self.assertFalse(next(d for d in state["devices"] if d["id"] == lamp)["lan"])

    def remember(self, lights):
        """A first poll in which every light answers the scan."""
        StubLan.answering = {v["ip"] for v in lights.values()}
        StubLan.scans.append(lights)
        h.poll(max_age=0)

    def lan(self, state, device_id):
        return next(d for d in state["devices"] if d["id"] == device_id)["lan"]

    def test_a_cached_address_is_used_only_while_the_light_there_confirms_it(self):
        lamp = "AA:BB:CC:DD:EE:FF:00:11"
        self.remember({lamp: {"ip": "192.168.1.10", "sku": "H6008"}})
        StubLan.scans.append({})  # missed the scan, but says who it is when asked
        StubLan.identities = {"192.168.1.10": lamp}
        self.assertTrue(self.lan(h.poll(max_age=0), lamp))
        self.assertEqual(StubLan.asked[-1], {"192.168.1.10": lamp})
        StubLan.scans.append({})  # now another light has the address
        StubLan.identities = {"192.168.1.10": "AB:AB:AB:AB:AB:AB:AB:AB"}
        self.assertFalse(self.lan(h.poll(max_age=0), lamp))
        self.assertNotIn(lamp, self.cache()["lan"])

    def test_a_cached_address_a_scanned_light_answers_from_is_dropped_unasked(self):
        lamp, other = "AA:BB:CC:DD:EE:FF:00:11", "AB:AB:AB:AB:AB:AB:AB:AB"
        self.remember({lamp: {"ip": "192.168.1.10", "sku": "H6008"}})
        StubLan.scans.append({other: {"ip": "192.168.1.10", "sku": "H6008"}})
        StubLan.identities = {"192.168.1.10": lamp}  # even a matching answer would not count
        state = h.poll(max_age=0)
        self.assertFalse(self.lan(state, lamp))
        self.assertTrue(self.lan(state, other))
        self.assertEqual(StubLan.asked[-1], {})
        self.assertNotIn(lamp, self.cache()["lan"])

    def test_two_cached_lights_at_one_address_are_neither_believed(self):
        one, two = "AA:BB:CC:DD:EE:FF:00:11", "AA:BB:CC:DD:EE:FF:00:22"
        self.remember({one: {"ip": "192.168.1.10", "sku": "H6008"}, two: {"ip": "192.168.1.11", "sku": "H6008"}})

        def collide(cache):
            cache["lan"][two]["ip"] = "192.168.1.10"
        h.update_file(h.CACHE_PATH, collide)
        StubLan.scans.append({})
        StubLan.identities = {"192.168.1.10": one}
        state = h.poll(max_age=0)
        self.assertEqual(StubLan.asked[-1], {})
        self.assertFalse(self.lan(state, one) or self.lan(state, two))

    def test_send_plan_asks_who_is_there_and_sends_nothing_to_anyone_else(self):
        lamp = "AA:BB:CC:DD:EE:FF:00:11"
        self.remember({lamp: {"ip": "192.168.1.10", "sku": "H6008"}})
        sent = []
        StubLan.command = lambda self, ip, cmd, data: sent.append((ip, cmd))
        try:
            for identities in ({}, {"192.168.1.10": "AB:AB:AB:AB:AB:AB:AB:AB"}):
                StubLan.identities = identities
                with self.assertRaises(h.GoveeError):
                    h.apply(lamp, "power", False)
                self.assertEqual(sent, [])
            StubLan.identities = {"192.168.1.10": lamp}
            h.apply(lamp, "power", False)
            self.assertEqual(sent, [("192.168.1.10", "turn")])
        finally:
            del StubLan.command

    def test_a_remembered_address_from_another_network_is_not_carried_over(self):
        lamp = "AA:BB:CC:DD:EE:FF:00:11"
        self.remember({lamp: {"ip": "192.168.1.10", "sku": "H6008"}})
        h._networks[:] = [ipaddress.ip_network("10.0.0.0/24"), None]  # the laptop has moved
        StubLan.scans.append({})
        StubLan.identities = {"192.168.1.10": lamp}
        state = h.poll(max_age=0)
        self.assertEqual(StubLan.asked[-1], {})
        self.assertFalse(self.lan(state, lamp))
        self.assertFalse(self.lan(h.poll(max_age=0, scan=False), lamp))

    def test_a_stuck_cloud_request_does_not_hold_up_the_rollback(self):
        lamp = "AA:BB:CC:DD:EE:FF:00:11"
        self.remember({lamp: {"ip": "192.168.1.10", "sku": "H6008"}})
        state = h.read_json(h.STATE_PATH, {})
        state["devices"][0].update(cloud=True, power=False)
        h.write_json(h.STATE_PATH, state)
        release = threading.Event()
        saved = h.has_cloud, h.api_key, h.Cloud, h.cloud_call, signal.getsignal(signal.SIGALRM)
        h.has_cloud, h.api_key, h.Cloud = (lambda config: True), (lambda config: "k"), (lambda key: object())
        h.cloud_call = lambda *args: release.wait(8)  # a socket that never answers
        signal.signal(signal.SIGALRM, h._timed_out)
        started = time.monotonic()
        try:
            signal.setitimer(signal.ITIMER_REAL, 0.5)  # the run's deadline
            with self.assertRaises(h.TimedOut):
                h.apply(lamp, "power", True)  # silent on the LAN, so it goes to the cloud
        finally:
            signal.setitimer(signal.ITIMER_REAL, 0)
            release.set()
            h.has_cloud, h.api_key, h.Cloud, h.cloud_call = saved[:4]
            signal.signal(signal.SIGALRM, saved[4])
        self.assertLess(time.monotonic() - started, 3)
        state = h.read_json(h.STATE_PATH, {})
        self.assertIs(state["devices"][0]["power"], False)
        self.assertIn("took too long", state["error"]["message"])

    def test_a_light_the_cloud_confirmed_is_not_rolled_back_with_the_one_still_out(self):
        one, two = "AA:BB:CC:DD:EE:FF:00:11", "AA:BB:CC:DD:EE:FF:00:22"
        self.remember({one: {"ip": "192.168.1.10", "sku": "H6008"}, two: {"ip": "192.168.1.11", "sku": "H6008"}})
        state = h.read_json(h.STATE_PATH, {})
        for device in state["devices"]:
            device.update(cloud=True, power=False)
        h.write_json(h.STATE_PATH, state)
        release = threading.Event()
        saved = h.has_cloud, h.api_key, h.Cloud, h.cloud_call, signal.getsignal(signal.SIGALRM)
        h.has_cloud, h.api_key, h.Cloud = (lambda config: True), (lambda config: "k"), (lambda key: object())
        h.cloud_call = lambda cloud, device, *rest: None if device["id"] == one else release.wait(8)
        signal.signal(signal.SIGALRM, h._timed_out)
        try:
            signal.setitimer(signal.ITIMER_REAL, 0.6)
            with self.assertRaises(h.TimedOut):
                h.apply("all", "power", True)
        finally:
            signal.setitimer(signal.ITIMER_REAL, 0)
            release.set()
            h.has_cloud, h.api_key, h.Cloud, h.cloud_call = saved[:4]
            signal.signal(signal.SIGALRM, saved[4])
        power = {d["id"]: d["power"] for d in h.read_json(h.STATE_PATH, {})["devices"]}
        self.assertEqual(power, {one: True, two: False})

    def test_a_time_out_mid_command_rolls_back(self):
        lamp = "AA:BB:CC:DD:EE:FF:00:11"
        StubLan.answering = {"192.168.1.10"}
        StubLan.scans.append({lamp: {"ip": "192.168.1.10", "sku": "H6008"}})
        h.poll(max_age=0)
        h.patch_devices({lamp: {"power": False}})
        saved = h.send_plan

        def stuck(*args):
            raise h.TimedOut("took too long; gave up")

        h.send_plan = stuck
        try:
            with self.assertRaises(h.TimedOut):
                h.apply(lamp, "power", True)
        finally:
            h.send_plan = saved
        with open(h.STATE_PATH) as handle:
            state = json.load(handle)
        self.assertIs(next(d for d in state["devices"] if d["id"] == lamp)["power"], False)
        self.assertIn("too long", state["error"]["message"])


if __name__ == "__main__":
    unittest.main()


class RecordingSocket:
    """A socket that notes what is sent and never hears an answer."""

    def __init__(self):
        self.sent, self.flags = [], []

    def sendto(self, data, *rest):
        self.sent.append(rest[-1])
        self.flags.append(rest[0] if len(rest) == 2 else 0)

    def settimeout(self, seconds):
        pass

    def recvfrom(self, size):
        raise socket.timeout

    def close(self):
        pass


class Route(unittest.TestCase):
    """Nothing is sent to a remembered address that is not on this network."""

    LAMP = "AA:BB:CC:DD:EE:FF:00:11"

    def setUp(self):
        self.networks = list(h._networks)
        h._networks[:] = [ipaddress.ip_network("192.168.1.0/24"), None]
        self.lan = h.Lan()
        self.lan.sock = RecordingSocket()

    def tearDown(self):
        h._networks[:] = self.networks

    def test_the_question_who_is_there_stays_on_this_network(self):
        for elsewhere in ("10.9.9.9", "8.8.8.8", "192.168.2.10", "192.168.1.255", "224.0.0.1", "nonsense", 3232235786):
            self.assertEqual(self.lan.confirm({elsewhere: self.LAMP}, timeout=0), {})
        self.assertEqual(self.lan.sock.sent, [])  # not to the address, and no broadcast for it either
        self.lan.confirm({"192.168.1.10": self.LAMP, "10.9.9.9": self.LAMP}, timeout=0)
        self.assertEqual(self.lan.sock.sent, [("192.168.1.10", h.LAN_SCAN_PORT), (h.LAN_SCAN_ADDR, h.LAN_SCAN_PORT)])

    def test_controls_and_status_requests_stay_on_this_network(self):
        with self.assertRaises(h.GoveeError):
            self.lan.command("10.9.9.9", "turn", {"value": 1})
        self.assertEqual(self.lan.status(["10.9.9.9", "8.8.8.8"], timeout=0), {})
        self.assertEqual(self.lan.sock.sent, [])
        self.lan.command("192.168.1.10", "turn", {"value": 1})
        self.assertEqual(self.lan.sock.sent, [("192.168.1.10", h.LAN_CONTROL_PORT)])
        self.assertEqual(self.lan.sock.flags, [socket.MSG_DONTROUTE])  # the kernel is told too

    def test_remembered_addresses_from_another_network_are_not_read_back(self):
        now = time.time()
        cache = {"lan": {self.LAMP: {"ip": "10.9.9.9", "sku": "H6008", "seenAt": now},
                         "AA:BB:CC:DD:EE:FF:00:22": {"ip": "192.168.1.10", "sku": "H6008", "seenAt": now},
                         "AA:BB:CC:DD:EE:FF:00:33": {"ip": 3232235786, "sku": "H6008", "seenAt": now},
                         "AA:BB:CC:DD:EE:FF:00:44": {"ip": "192.168.1.11", "sku": "H6008", "seenAt": "now"}}}
        self.assertEqual(list(h.lan_ips(cache, {})), ["AA:BB:CC:DD:EE:FF:00:22"])
        self.assertEqual(h.lan_ips({"lan": [1, 2]}, {}), {})


class Deadlines(unittest.TestCase):
    """A stuck or trickling cloud cannot hold a run past its deadline."""

    def test_an_error_body_that_trickles_is_given_up_on(self):
        class Trickle:
            def read(self, size=-1):
                time.sleep(5)  # what reading a fixed size from a trickle amounts to
                return b""

            def read1(self, size=-1):
                time.sleep(0.1)
                return b"x"

            def close(self):
                pass

        class Opener:
            def open(self, request, timeout=None):
                raise urllib.error.HTTPError(request.full_url, 500, "boom", {}, Trickle())

        saved = h._opener, h.CLOUD_DEADLINE
        h._opener, h.CLOUD_DEADLINE = Opener(), 0.4
        started = time.monotonic()
        try:
            with self.assertRaisesRegex(h.GoveeError, "Govee cloud error 500"):
                h.Cloud("k").request("GET", "/user/devices")
        finally:
            h._opener, h.CLOUD_DEADLINE = saved
        self.assertLess(time.monotonic() - started, 2)

    def test_an_error_body_is_capped_in_size(self):
        class Flood:
            def read1(self, size=-1):
                return b"x" * 65536

            def close(self):
                pass

        with self.assertRaisesRegex(h.GoveeError, "too large"):
            h.read_bounded(Flood(), time.monotonic() + 5, limit=65536)

    def test_a_time_out_does_not_wait_for_stuck_workers(self):
        release = threading.Event()
        saved = signal.signal(signal.SIGALRM, h._timed_out)
        started = time.monotonic()
        try:
            signal.setitimer(signal.ITIMER_REAL, 0.3)
            with self.assertRaises(h.TimedOut):
                h.in_parallel(lambda item: release.wait(8), range(12))
        finally:
            signal.setitimer(signal.ITIMER_REAL, 0)
            release.set()
            signal.signal(signal.SIGALRM, saved)
        self.assertLess(time.monotonic() - started, 2)

    def test_results_come_back_in_order(self):
        self.assertEqual(h.in_parallel(lambda n: n * 2, range(20)), [n * 2 for n in range(20)])


class Bounds(unittest.TestCase):
    """What the panel takes into the shared shell is bounded where it is made."""

    def device(self, n, snapshots=0):
        return {"id": "AA:BB:CC:DD:%02X:%02X:00:11" % (n // 256, n % 256), "name": "Light %d" % n,
                "snapshots": [{"name": "s" * 60, "kind": "snapshot", "instance": "snapshot", "value": i}
                              for i in range(snapshots)]}

    def size(self, state):
        return len(json.dumps(state, indent=2)) + 1

    def test_a_normal_state_is_left_alone(self):
        state = {"configured": True, "devices": [self.device(n, 3) for n in range(40)], "groups": []}
        self.assertIs(h.fit_state(state), state)

    def test_snapshot_lists_go_before_devices(self):
        state = {"configured": True, "devices": [self.device(n, 100) for n in range(200)], "groups": []}
        self.assertGreater(self.size(state), h.MAX_STATE_BYTES)
        fitted = h.fit_state(state)
        self.assertLessEqual(self.size(fitted), h.MAX_STATE_BYTES)
        self.assertEqual(len(fitted["devices"]), 200)
        self.assertEqual(fitted["devices"][0]["snapshots"], [])
        self.assertEqual(len(state["devices"][0]["snapshots"]), 100)  # the caller's copy is untouched

    def test_too_many_devices_are_cut_and_the_panel_is_told(self):
        devices = [dict(self.device(n), padding="x" * 400) for n in range(4000)]
        groups = [{"name": "all", "members": [d["id"] for d in devices]}]
        fitted = h.fit_state({"configured": True, "devices": devices, "groups": groups})
        self.assertLessEqual(self.size(fitted), h.MAX_STATE_BYTES)
        self.assertLess(len(fitted["devices"]), 4000)
        self.assertEqual(len(fitted["groups"][0]["members"]), len(fitted["devices"]))
        self.assertIn("too many devices", fitted["error"]["message"])

    def test_the_state_file_is_written_within_what_the_panel_reads(self):
        devices = [dict(self.device(n), padding="x" * 400) for n in range(4000)]
        h.write_json(h.STATE_PATH, {"configured": True, "devices": devices, "groups": []})
        self.assertLessEqual(os.path.getsize(h.STATE_PATH), h.MAX_STATE_BYTES)
        self.assertLess(h.MAX_STATE_BYTES, 1048576)  # Panel.qml's stateLimit
        os.remove(h.STATE_PATH)

    def test_an_oversized_or_odd_file_is_not_read(self):
        os.makedirs(h.STATE_DIR, mode=0o700, exist_ok=True)
        path = os.path.join(h.STATE_DIR, "big.json")
        saved = h.MAX_FILE_BYTES
        try:
            h.MAX_FILE_BYTES = 1000
            with open(path, "w") as handle:
                handle.write(json.dumps({"a": "x" * 2000}))
            self.assertEqual(h.read_json(path, {"default": True}), {"default": True})
            with open(path, "w") as handle:
                handle.write(json.dumps({"a": 1}))
            self.assertEqual(h.read_json(path, {}), {"a": 1})
            self.assertEqual(h.read_json(h.STATE_DIR, {"dir": True}), {"dir": True})
            with open(path, "w") as handle:
                handle.write("[" * 900)
            self.assertEqual(h.read_json(path, {}), {})
        finally:
            h.MAX_FILE_BYTES = saved
            os.remove(path)

    def test_only_so_many_cloud_devices_are_listed(self):
        raw = [{"sku": "H6008", "device": "AA:BB:CC:DD:%02X:%02X:00:11" % (n // 256, n % 256), "deviceName": "L",
                "type": "devices.types.light",
                "capabilities": [{"type": "devices.capabilities.on_off", "instance": "powerSwitch"}]}
               for n in range(1000)]
        config = {"aliases": {}, "hidden": []}
        self.assertEqual(len(h.build_registry(config, {"devices": {"list": raw}}, {})), h.MAX_CLOUD_DEVICES)

    def test_output_is_cut_off(self):
        class Sink:
            def __init__(self):
                self.text = ""

            def write(self, text):
                self.text += text

            def flush(self):
                pass

        sink = Sink()
        out = h.CappedOutput(sink, limit=10)
        self.assertEqual(out.write("12345678"), 8)
        out.write("abcdef")
        out.write("more")
        out.flush()
        self.assertEqual(sink.text, "12345678ab")


class Leaving(unittest.TestCase):
    """The deadline cannot be mistaken for an ordinary error, and nothing waits without limit."""

    def test_the_deadline_is_not_an_ordinary_error(self):
        for kind in (h.TimedOut, h.Stopped):
            self.assertFalse(issubclass(kind, Exception))
            self.assertFalse(issubclass(kind, h.GoveeError))
            with self.assertRaises(kind):
                try:
                    raise kind("x")
                except (h.GoveeError, Exception):
                    self.fail("swallowed")

    def test_a_lock_another_run_holds_is_not_waited_for_without_limit(self):
        import fcntl
        os.makedirs(h.STATE_DIR, mode=0o700, exist_ok=True)
        path = os.path.join(h.STATE_DIR, "held.lock")
        holder = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
        fcntl.flock(holder, fcntl.LOCK_EX)
        saved = h.LOCK_WAIT
        h.LOCK_WAIT = 0.3
        started = time.monotonic()
        try:
            with self.assertRaisesRegex(h.GoveeError, "busy"):
                with h.locked(path):
                    self.fail("got a lock that is held")
        finally:
            h.LOCK_WAIT = saved
            os.close(holder)
            os.remove(path)
        self.assertLess(time.monotonic() - started, 2)

    def test_lock_files_are_not_followed_through_links(self):
        os.makedirs(h.STATE_DIR, mode=0o700, exist_ok=True)
        target, link = os.path.join(h.STATE_DIR, "elsewhere"), os.path.join(h.STATE_DIR, "linked.lock")
        os.symlink(target, link)
        try:
            with self.assertRaises(OSError):
                with h.locked(link):
                    pass
            self.assertFalse(os.path.exists(target))
        finally:
            os.remove(link)

    def test_slow_work_is_abandoned_not_waited_for(self):
        release = threading.Event()
        started = time.monotonic()
        try:
            with self.assertRaisesRegex(h.GoveeError, "late"):
                h.within(0.2, lambda: release.wait(8), "late")
        finally:
            release.set()
        self.assertLess(time.monotonic() - started, 1)
        self.assertEqual(h.within(1, lambda: 7, "late"), 7)
        with self.assertRaises(KeyError):
            h.within(1, lambda: {}["missing"], "late")

    def test_a_request_stuck_before_its_first_byte_has_a_deadline_too(self):
        release = threading.Event()

        class Opener:
            def open(self, request, timeout=None):
                release.wait(8)  # a handshake or header that trickles: no read ever times out
                raise OSError("never")

        saved = h._opener, h.CLOUD_DEADLINE
        h._opener, h.CLOUD_DEADLINE = Opener(), 0.2
        started = time.monotonic()
        try:
            with self.assertRaisesRegex(h.GoveeError, "took too long"):
                h.Cloud("test-key-1234").request("GET", "/user/devices")
        finally:
            release.set()
            h._opener, h.CLOUD_DEADLINE = saved
        self.assertLess(time.monotonic() - started, 4)

    def test_tls_is_set_by_the_helper(self):
        import ssl
        context = h.tls_context()
        self.assertGreaterEqual(context.minimum_version, ssl.TLSVersion.TLSv1_2)
        self.assertEqual(context.verify_mode, ssl.CERT_REQUIRED)
        self.assertTrue(context.check_hostname)


class Children(unittest.TestCase):
    """Every child process: a deadline that covers its descendants, and a cap on what is kept."""

    def test_output_is_capped_and_the_child_still_finishes(self):
        code, out, err = h.run_tool(["sh", "-c", "head -c 3000000 /dev/zero | tr '\\0' x; echo oops >&2"], limit=1000)
        self.assertEqual((code, len(out), err), (0, 1000, "oops\n"))

    def test_stdin_reaches_the_child(self):
        self.assertEqual(h.run_tool(["cat"], stdin="secret"), (0, "secret", ""))

    def test_a_child_that_runs_out_of_time_is_killed_with_its_descendants(self):
        marker = os.path.join(h.STATE_DIR, "grandchild.pid")
        os.makedirs(h.STATE_DIR, mode=0o700, exist_ok=True)
        started = time.monotonic()
        result = h.run_tool(["sh", "-c", f"sleep 30 & echo $! > {marker}; wait"], timeout=0.5)
        self.assertIsNone(result)
        self.assertLess(time.monotonic() - started, 3)
        with open(marker) as handle:
            grandchild = int(handle.read())
        os.remove(marker)
        time.sleep(0.2)
        with self.assertRaises(ProcessLookupError):
            os.kill(grandchild, 0)

    def test_a_program_that_is_not_there(self):
        self.assertIsNone(h.run_tool(["/nonexistent/program"]))

    def test_system_programs_are_not_looked_up_on_the_path(self):
        saved = h.TEST_HOOKS
        try:
            h.TEST_HOOKS = False  # as installed; PATH here starts with the tests' fake secret-tool
            self.assertIn(os.path.dirname(h.find_tool("ip")), h.TOOL_DIRS)
            found = h.find_tool("secret-tool")
            self.assertTrue(found is None or os.path.dirname(found) in h.TOOL_DIRS)
            self.assertIsNone(h.find_tool("../bin/sh"))
        finally:
            h.TEST_HOOKS = saved


class Stored(unittest.TestCase):
    """What is kept on disk is checked data of bounded size, and is checked again when read back."""

    def raw(self, n=0, **extra):
        return dict({"sku": "H6008", "device": "AA:BB:CC:DD:%02X:%02X:00:11" % (n // 256, n % 256),
                     "deviceName": "Lamp %d" % n, "type": "devices.types.light",
                     "capabilities": [
                         {"type": "devices.capabilities.on_off", "instance": "powerSwitch"},
                         {"type": "devices.capabilities.range", "instance": "brightness",
                          "parameters": {"range": {"min": 1, "max": 254}}},
                         {"type": "devices.capabilities.color_setting", "instance": "colorRgb"},
                         {"type": "devices.capabilities.color_setting", "instance": "colorTemperatureK",
                          "parameters": {"range": {"min": 2700, "max": 6500}}},
                         {"type": "devices.capabilities.dynamic_scene", "instance": "diyScene"},
                         {"type": "devices.capabilities.dynamic_scene", "instance": "snapshot",
                          "parameters": {"options": [{"name": "Evening", "value": 12}]}}]}, **extra)

    def test_the_stored_device_list_means_the_same_as_the_cloud_s(self):
        raws = [self.raw(1), self.raw(2, type="devices.types.socket"), {"sku": "H5179", "device": "x"}, "junk"]
        stored = h.storable_devices(raws)
        self.assertEqual(len(stored), 2)
        for raw, kept in zip(raws, stored):
            self.assertEqual(h.summarize_cloud(kept), h.summarize_cloud(raw))
        self.assertEqual(h.storable_devices(stored), stored)

    def test_what_the_cloud_pads_its_answer_with_is_not_stored(self):
        deep = "x"
        for _ in range(200):
            deep = [deep]
        raw = self.raw(1, padding=deep, more=["y" * 1000] * 1000)
        raw["capabilities"].append({"type": "devices.capabilities.other", "instance": "junk", "parameters": deep})
        stored = h.storable_devices([raw] * 3 + [self.raw(n) for n in range(2, 1000)])
        self.assertEqual(len(stored), h.MAX_CLOUD_DEVICES)
        self.assertLess(len(json.dumps(stored, indent=2)), 1024 * 1024)
        self.assertNotIn("padding", stored[0])

    def test_a_file_too_large_to_read_back_is_not_written(self):
        saved = h.MAX_FILE_BYTES
        os.makedirs(h.STATE_DIR, mode=0o700, exist_ok=True)
        path = os.path.join(h.STATE_DIR, "big.json")
        try:
            h.MAX_FILE_BYTES = 1000
            with self.assertRaisesRegex(h.GoveeError, "too large"):
                h.write_json(path, {"a": "x" * 2000})
            self.assertFalse(os.path.exists(path))
        finally:
            h.MAX_FILE_BYTES = saved

    def test_config_collections_are_counted(self):
        ids = ["AA:BB:CC:DD:%02X:%02X:00:11" % (n // 256, n % 256) for n in range(600)]
        os.makedirs(h.CONFIG_DIR, mode=0o700, exist_ok=True)
        with open(h.CONFIG_PATH, "w") as handle:
            json.dump({"lanOnly": True, "groups": {"g%d" % n: ids if n == 0 else ids[:2] for n in range(500)},
                       "aliases": {i: "name" for i in ids}, "hidden": ids,
                       "followTheme": ids + ["x" * 5000, 7]}, handle)
        try:
            config = h.load_config()
            self.assertEqual(len(config["groups"]), h.MAX_GROUPS)
            self.assertEqual(len(config["groups"]["g0"]), h.MAX_LISTED)
            for key in ("aliases", "hidden", "followTheme"):
                self.assertEqual(len(config[key]), h.MAX_LISTED)
            with open(h.CONFIG_PATH, "w") as handle:
                handle.write(json.dumps({"lanOnly": True, "pad": "x" * (h.MAX_CONFIG_BYTES + 10)}))
            with self.assertRaisesRegex(h.GoveeError, "cannot read"):
                h.load_config()
        finally:
            os.remove(h.CONFIG_PATH)

    def test_a_stored_key_that_is_not_a_key_is_refused_and_never_shown(self):
        bad = "abcd1234\r\nX-Evil: 1"
        with self.assertRaises(h.GoveeError) as caught:
            h.api_key({"apiKey": bad})
        self.assertNotIn("Evil", str(caught.exception))
        self.assertEqual(h.api_key({"apiKey": "  test-key-1234-abcd \n"}), "test-key-1234-abcd")
        self.assertEqual(h.api_key({"apiKey": 12345678}), "")

    def test_a_folder_others_can_write_to_is_refused(self):
        import tempfile
        base = tempfile.mkdtemp(prefix="eld-govee-dirs-")
        try:
            good = os.path.join(base, "good")
            h.private_dir(good)
            self.assertEqual(os.stat(good).st_mode & 0o777, 0o700)
            loose = os.path.join(base, "loose")
            os.mkdir(loose)
            os.chmod(loose, 0o777)
            with self.assertRaisesRegex(h.GoveeError, "writable by nobody else"):
                h.private_dir(loose)
            # A link is followed only to somewhere that passes the same walk.
            os.symlink(good, os.path.join(base, "to-good"))
            h.private_dir(os.path.join(base, "to-good"))
            os.symlink(loose, os.path.join(base, "to-loose"))
            with self.assertRaisesRegex(h.GoveeError, "writable by nobody else"):
                h.private_dir(os.path.join(base, "to-loose"))
            # ...and a link cannot hide a loose folder on the way to its target.
            os.mkdir(os.path.join(loose, "real"), 0o700)
            os.symlink(os.path.join(loose, "real"), os.path.join(base, "state"))
            with self.assertRaisesRegex(h.GoveeError, "lets someone else replace"):
                h.private_dir(os.path.join(base, "state", "eld-govee"))
            self.assertFalse(os.path.exists(os.path.join(loose, "real", "eld-govee")))  # nothing made before the check
            with open(os.path.join(good, "file"), "w"):
                pass
            with self.assertRaisesRegex(h.GoveeError, "not a folder"):
                h.private_dir(os.path.join(good, "file"))
            self.assertFalse(h.private_group(0))
            os.chmod(base, 0o777)  # a parent anyone can rename things in
            with self.assertRaisesRegex(h.GoveeError, "lets someone else replace"):
                h.private_dir(os.path.join(base, "inner"))
            self.assertFalse(os.path.exists(os.path.join(base, "inner")))
        finally:
            os.chmod(base, 0o700)
            shutil.rmtree(base)

    def test_stale_partial_files_are_swept(self):
        os.makedirs(h.STATE_DIR, mode=0o700, exist_ok=True)
        old = os.path.join(h.STATE_DIR, ".sweep.json.123.abcd.tmp")
        fresh = os.path.join(h.STATE_DIR, ".sweep.json.456.abcd.tmp")
        other = os.path.join(h.STATE_DIR, ".other.json.123.abcd.tmp")
        for path in (old, fresh, other):
            open(path, "w").close()
        os.utime(old, (time.time() - 7200,) * 2)
        os.utime(other, (time.time() - 7200,) * 2)
        try:
            h.write_json(os.path.join(h.STATE_DIR, "sweep.json"), {})
            self.assertFalse(os.path.exists(old))
            self.assertTrue(os.path.exists(fresh) and os.path.exists(other))
        finally:
            for path in (fresh, other, os.path.join(h.STATE_DIR, "sweep.json")):
                os.remove(path)


class SecondLook(unittest.TestCase):
    """From reviewing the fixes themselves."""

    def test_a_group_name_can_never_be_mistaken_for_another_target(self):
        for name in ("Office", "Bed room", "idle", "groupies"):
            self.assertTrue(h.group_name_ok(name), name)
        for name in ("", "all", "ALL", "id:x", "ID:AA", "group:Office", "aa:bb:cc:dd:ee:ff:00:11"):
            self.assertFalse(h.group_name_ok(name), name)

    def test_a_lock_this_run_already_holds_is_not_waited_for(self):
        os.makedirs(h.STATE_DIR, mode=0o700, exist_ok=True)
        path = os.path.join(h.STATE_DIR, "own.lock")
        saved = h.LOCK_WAIT
        h.LOCK_WAIT = 0.3
        started = time.monotonic()
        try:
            with h.locked(path):
                with h.locked(path):  # the rollback, arriving inside a locked section
                    pass
                self.assertIn((threading.get_ident(), path), h._held)  # still held by the outer one
            self.assertNotIn((threading.get_ident(), path), h._held)
        finally:
            h.LOCK_WAIT = saved
            os.remove(path)
        self.assertLess(time.monotonic() - started, 0.3)

    def test_the_lan_is_not_touched_when_the_networks_cannot_be_read(self):
        saved, test = list(h._networks), h.LAN_TEST
        try:
            h._networks[:] = [None]
            h.LAN_TEST = False
            with self.assertRaisesRegex(h.GoveeError, "cannot tell which networks"):
                with h.Lan():
                    self.fail("opened a socket")
        finally:
            h._networks[:] = saved
            h.LAN_TEST = test

    def test_a_reader_that_has_gone_does_not_end_the_run(self):
        import subprocess
        import sys
        from helpers import CLI
        proc = subprocess.Popen([sys.executable, CLI, "--help"], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        proc.stdout.close()  # `eld-govee … | head`, and head has left
        self.assertEqual(proc.wait(10), 0)
        self.assertEqual(proc.stderr.read(), b"")
        proc.stderr.close()
        self.assertEqual(h.run_tool(["true"], stdin="x" * 100000)[0], 0)  # a child that never reads its stdin


class ThirdLook(unittest.TestCase):
    """What the review before the 0.3.3 release found, in the fixes and beside them."""

    LAMP = "AA:BB:CC:DD:EE:FF:00:11"
    OTHER = "AA:BB:CC:DD:EE:FF:00:22"

    def test_dot_dot_goes_to_the_parent_of_the_folder_reached_not_of_the_text(self):
        base = os.path.join(os.environ["HOME"], "dotdot-test")
        os.makedirs(os.path.join(base, "home"), mode=0o700)
        os.makedirs(os.path.join(base, "elsewhere", "deep"), mode=0o700)
        os.makedirs(os.path.join(base, "dotfiles", "eld"), mode=0o700)
        os.chmod(os.path.join(base, "elsewhere"), 0o777)  # anyone can put things here
        os.symlink(os.path.join(base, "elsewhere", "deep"), os.path.join(base, "home", "link"))
        os.symlink("../dotfiles/eld", os.path.join(base, "home", "config"))  # as a dotfile manager links it
        try:
            # As text this is home/made; the kernel goes to elsewhere/made, which is open to all.
            path = os.path.join(base, "home", "link", "..", "made")
            with self.assertRaises(h.GoveeError):
                h.private_dir(path)
            self.assertEqual(sorted(os.listdir(os.path.join(base, "home"))), ["config", "link"])
            self.assertEqual(os.listdir(os.path.join(base, "elsewhere")), ["deep"])  # nothing was made
            with self.assertRaises(h.GoveeError):
                h.private_dir("relative/made")
            h.private_dir(os.path.join(base, "home", "config", "eld-govee"))  # a link with ".." to a private place
            self.assertEqual(os.listdir(os.path.join(base, "dotfiles", "eld")), ["eld-govee"])
        finally:
            os.chmod(os.path.join(base, "elsewhere"), 0o700)
            shutil.rmtree(base, ignore_errors=True)

    def test_an_access_list_makes_a_group_writable_folder_not_private(self):
        folder = os.path.join(os.environ["HOME"], "acl-test")
        os.makedirs(folder)
        os.chmod(folder, 0o770)
        saved_group, saved_xattr = h.private_group, h.os.getxattr
        try:
            h.private_group = lambda gid: True
            h.os.getxattr = lambda *a, **k: b"acl"
            self.assertTrue(h._writable_by_others(os.lstat(folder), folder))

            def none(*a, **k):
                raise OSError(h.errno.ENODATA, "no data")
            h.os.getxattr = none
            self.assertFalse(h._writable_by_others(os.lstat(folder), folder))
        finally:
            h.private_group, h.os.getxattr = saved_group, saved_xattr
            shutil.rmtree(folder, ignore_errors=True)

    def test_this_machines_addresses_count_whatever_the_link_state(self):
        links = [{"operstate": "UP", "flags": ["UP", "LOWER_UP"],
                  "addr_info": [{"local": "192.168.1.20", "prefixlen": 24}]},
                 {"operstate": "DOWN", "flags": ["UP", "NO-CARRIER"],
                  "addr_info": [{"local": "192.168.1.5", "prefixlen": 24}, {"local": "10.1.1.1", "prefixlen": 8}]}]
        saved = (list(h._networks), set(h._own_addresses), h.find_tool, h.run_tool, h.LAN_TEST)
        try:
            h._networks[:] = []
            h._own_addresses.clear()
            asked = []
            h.find_tool, h.LAN_TEST = (lambda name: "/sbin/ip"), False
            h.run_tool = lambda argv, **k: asked.append(argv) or (0, json.dumps(links), "")
            self.assertEqual([str(n) for n in h.local_networks()], ["192.168.1.0/24"])  # the dead link's network does not count
            self.assertFalse(h.lan_source_ok("192.168.1.5"))  # but its address is still ours
            self.assertFalse(h.lan_source_ok("192.168.1.20"))
            self.assertTrue(h.lan_source_ok("192.168.1.30"))
            self.assertFalse(h.lan_source_ok("10.2.2.2"))
            self.assertNotIn("up", asked[0])  # every interface is asked for, not only those that are up
        finally:
            h._networks[:] = saved[0]
            h._own_addresses.clear()
            h._own_addresses.update(saved[1])
            h.find_tool, h.run_tool, h.LAN_TEST = saved[2:]

    def test_an_address_that_names_two_lights_is_believed_for_neither(self):
        def reply(device):
            return json.dumps({"msg": {"cmd": "scan", "data": {"device": device, "sku": "H6008"}}}).encode()

        class Answers(RecordingSocket):
            queue = [(reply(self.LAMP), ("192.168.1.50", 4002)), (reply(self.OTHER), ("192.168.1.50", 4002)),
                     (reply("AA:BB:CC:DD:EE:FF:00:33"), ("192.168.1.51", 4002))]

            def recvfrom(self, size):
                if not self.queue:
                    raise socket.timeout
                return self.queue.pop(0)

        saved = list(h._networks)
        try:
            h._networks[:] = [ipaddress.ip_network("192.168.1.0/24"), None]
            lan = h.Lan()
            lan.sock = Answers()
            self.assertEqual(lan.scan(timeout=0.2), {"AA:BB:CC:DD:EE:FF:00:33": {"ip": "192.168.1.51", "sku": "H6008"}})
        finally:
            h._networks[:] = saved

    def test_theme_followers_are_found_by_id_or_exact_group_only(self):
        def device(device_id, name):
            return {"id": device_id, "name": name, "hidden": False}
        state = {"devices": [device(self.LAMP, "Hall AA:BB:CC:DD:EE:FF:00:99"), device(self.OTHER, "My Evening lamp")]}
        config = {"groups": {"Desk": [self.OTHER]}, "followTheme": ["AA:BB:CC:DD:EE:FF:00:99", "Evening", "Hall"]}
        self.assertEqual(h.theme_followers(config, state), [])  # stale keys match no light by name
        config["followTheme"] = [self.LAMP, "Desk"]
        self.assertEqual([d["id"] for d in h.theme_followers(config, state)], [self.LAMP, self.OTHER])

    def test_no_request_is_started_once_the_run_is_leaving(self):
        calls = []
        cloud = h.Cloud("test-key")
        cloud._request = lambda *a: calls.append(a) or {}
        cloud.request("GET", "/user/devices")
        saved = list(h._leaving)
        try:
            h._leaving[:] = [signal.SIGTERM, time.monotonic() + 5]
            with self.assertRaises(h.GoveeError):
                cloud.request("POST", "/device/control", {})
        finally:
            h._leaving[:] = saved
        self.assertEqual(len(calls), 1)

    def test_a_late_deadline_is_not_taken_for_the_hard_limit(self):
        saved = list(h._leaving)
        exits = []
        hard = h._hard_exit
        try:
            h._hard_exit = lambda *a: exits.append(1)
            h._leaving[:] = [signal.SIGHUP, time.monotonic() + 5]  # leaving; the grace has not passed
            h._leave(signal.SIGALRM, None)  # the run's own deadline, arriving late
            h._leave(signal.SIGTERM, None)
            self.assertEqual(exits, [])
            h._leaving[1] = time.monotonic() - 1
            h._leave(signal.SIGTERM, None)  # only the alarm is the hard limit
            self.assertEqual(exits, [])
            h._leave(signal.SIGALRM, None)
            self.assertEqual(exits, [1])
        finally:
            h._hard_exit = hard
            h._leaving[:] = saved

    def test_devices_are_checked_wherever_the_state_file_is_read(self):
        os.makedirs(h.STATE_DIR, mode=0o700, exist_ok=True)
        with open(h.STATE_PATH, "w") as handle:
            json.dump({"devices": [{"id": []}, 5, {"id": self.LAMP, "sku": "H6008", "name": "Lamp"}]}, handle)
        try:
            self.assertEqual([d["id"] for d in h.read_state()["devices"]], [self.LAMP])
            os.makedirs(h.CONFIG_DIR, mode=0o700, exist_ok=True)
            h.patch_devices({self.LAMP: {"power": True}})
            with open(h.STATE_PATH) as handle:
                stored = json.load(handle)
            self.assertEqual([(d["id"], d["power"]) for d in stored["devices"]], [(self.LAMP, True)])
        finally:
            os.remove(h.STATE_PATH)

    def test_stored_parts_sum_to_less_than_the_file_limit(self):
        self.assertLess(h.MAX_SCENE_LISTS * h.MAX_SCENE_LIST_BYTES * 1.3 + h.MAX_DEVICE_LIST_BYTES * 1.3, h.MAX_FILE_BYTES)
        scenes = [{"name": "é" * 60, "kind": "scene", "instance": "lightScene", "value": {"paramId": i, "id": i}}
                  for i in range(500)]
        kept = h.fit_items(scenes, h.MAX_SCENE_LIST_BYTES)
        self.assertLessEqual(h.stored_size(kept), h.MAX_SCENE_LIST_BYTES)
        self.assertGreater(len(kept), 100)
        raw = [{"device": "AA:BB:CC:DD:EE:%02X:00:11" % (i % 256) + "", "sku": "H6008", "deviceName": "x" * 60,
                "capabilities": [{"type": "devices.capabilities.on_off", "instance": "powerSwitch"},
                                 {"type": "devices.capabilities.dynamic_scene", "instance": "snapshot",
                                  "parameters": {"options": [{"name": "é" * 60, "value": {"a": 1, "b": 2}}] * 100}}]}
               for i in range(256)]
        self.assertLessEqual(h.stored_size(h.storable_devices(raw)), h.MAX_DEVICE_LIST_BYTES)

    def test_devices_read_back_from_the_state_file_are_checked(self):
        good = {"id": self.LAMP, "sku": "H6008", "name": "Lamp", "cloud": True, "power": True, "brightness": 40,
                "ip": "192.168.1.10", "supports": {"power": True, "brightness": True}, "brightnessRange": [1, 100],
                "tempRange": [2000, 9000], "snapshots": [], "updatedAt": 5, "via": "lan"}
        device = h.checked_device(good)
        self.assertEqual((device["id"], device["ip"], device["brightness"], device["via"]), (self.LAMP, "192.168.1.10", 40, "lan"))
        odd = h.checked_device(dict(good, ip=[1], brightnessRange="x", tempRange=[9000, 2000], supports=5,
                                    snapshots=[{"name": 5}], power="yes", brightness=1e9, name=["x"], via={}))
        self.assertEqual((odd["ip"], odd["brightnessRange"], odd["tempRange"], odd["snapshots"], odd["power"],
                          odd["brightness"], odd["name"], odd["via"], odd["supports"]["power"]),
                         (None, [1, 100], [2000, 9000], [], None, None, "H6008", "", False))
        for bad in (5, {}, dict(good, id="../x"), dict(good, id=5), dict(good, sku=["H"]), dict(good, id=""),
                    dict(good, sku="")):
            self.assertIsNone(h.checked_device(bad))

    def test_what_a_child_leaves_behind_does_not_outlive_the_call(self):
        marker = os.path.join(h.STATE_DIR, "left-behind.pid")
        os.makedirs(h.STATE_DIR, mode=0o700, exist_ok=True)
        result = h.run_tool(["sh", "-c", f"sleep 30 >/dev/null 2>&1 & echo $! > {marker}"])
        self.assertEqual(result[0], 0)
        with open(marker) as handle:
            left = int(handle.read())
        os.remove(marker)
        time.sleep(0.2)
        with self.assertRaises(ProcessLookupError):
            os.kill(left, 0)

    def test_two_threads_of_one_run_take_turns_at_a_lock(self):
        os.makedirs(h.STATE_DIR, mode=0o700, exist_ok=True)
        path = os.path.join(h.STATE_DIR, "threads.lock")
        inside, most, errors = [0], [0], []

        def work():
            try:
                for _ in range(20):
                    with h.locked(path):
                        inside[0] += 1
                        most[0] = max(most[0], inside[0])
                        time.sleep(0.001)
                        inside[0] -= 1
            except BaseException as error:
                errors.append(error)

        threads = [threading.Thread(target=work) for _ in range(6)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join(30)
        os.remove(path)
        self.assertEqual((errors, most[0], h._held), ([], 1, {}))

    def test_the_lan_test_hook_needs_the_api_hook(self):
        import subprocess
        import sys
        from helpers import CLI
        code = ("import importlib.machinery, importlib.util, sys;"
                "l = importlib.machinery.SourceFileLoader('eg', sys.argv[1]);"
                "m = importlib.util.module_from_spec(importlib.util.spec_from_loader('eg', l)); l.exec_module(m);"
                "print(m.LAN_TEST, m.LAN_SCAN_PORT)")
        env = {k: v for k, v in os.environ.items() if k != "ELD_GOVEE_TEST_API_BASE"}
        env["ELD_GOVEE_TEST_LAN"] = "127.0.0.1:5001:5002:5003"
        out = subprocess.run([sys.executable, "-c", code, CLI], env=env, capture_output=True, text=True, timeout=20)
        self.assertEqual(out.stdout.split(), ["False", "4001"], out.stderr)

    def test_a_child_already_reaped_is_a_result_not_an_error(self):
        import subprocess
        import sys
        from helpers import CLI
        # As a launcher that ignores SIGCHLD starts it: the kernel reaps children itself.
        code = ("import signal, subprocess, sys; signal.signal(signal.SIGCHLD, signal.SIG_IGN);"
                "sys.exit(subprocess.call([sys.executable, sys.argv[1], 'group', 'list']))")
        out = subprocess.run([sys.executable, "-c", code, CLI], capture_output=True, text=True, timeout=30)
        self.assertEqual((out.returncode, out.stderr), (0, ""))
        saved = signal.signal(signal.SIGCHLD, signal.SIG_IGN)
        try:
            self.assertEqual(h.run_tool(["/bin/sh", "-c", "echo hi"])[1], "hi\n")
        finally:
            signal.signal(signal.SIGCHLD, saved)

    def test_cached_scenes_are_rebuilt_from_checked_values(self):
        device = {"id": self.LAMP, "cloud": True, "supports": {"scenes": True}, "snapshots": []}
        saved = h.load_cache
        try:
            h.load_cache = lambda: {"scenes": {self.LAMP: {"fetchedAt": time.time(), "options": [
                {"name": "x" * 3000, "instance": "lightScene", "value": 1},
                {"name": ["x"], "instance": "lightScene", "value": 1},
                {"name": "Dawn", "kind": {"odd": 1}, "instance": "lightScene", "value": 2, "extra": "y" * 1000}]}}}
            options = h.scene_options(device, object())
        finally:
            h.load_cache = saved
        self.assertEqual([(len(o["name"]), o["kind"], sorted(o)) for o in options],
                         [(60, "scene", ["instance", "kind", "name", "value"]),
                          (4, "scene", ["instance", "kind", "name", "value"])])
