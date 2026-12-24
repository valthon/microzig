import unittest
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
import time
from types import SimpleNamespace
from unittest.mock import Mock, call, patch

from pico_peer import EspConsole, exchange, paired_done, run_lp_deep, standalone_trial, validate_lp_deep, wired_trial


TRIAL = "0123456789abcdef0123456789abcdef"
STALE = "a" * 32
REQUEST = "b" * 32


def peer_record(record, trial=TRIAL):
    return f"LP_PEER id={trial} PEER {record} END"


PEER_TRIAL = peer_record("lp_trial start_us=0")
LEGACY_PROMPT = "LP_TRIAL send 32 lowercase hex digits"
ID_PROMPT = LEGACY_PROMPT + " END"
POWER_HEADER = "LP_BENCH boot=1 decision=fresh expected=absent reset=0x4001 prior_sleep=0x0 stage=0"
ESP_PORT = SimpleNamespace(device="COM5", vid=0x303A, pid=0x1001, serial_number="DEVICE")


def peer_status(mode, trial=TRIAL):
    return peer_record(f"{mode} c6 frames=0 bytes=0 edges=0,0,0,0,0,0,0,0,0,0 errors=0 clk_hz=0", trial)


def esp_verdict(variant, suffix="", trial=TRIAL):
    return f"LP_TRIAL id={trial} SELFTEST lp_deep_{variant} DONE pass=3 fail=0{suffix} END\n"


def power_reply(variant, request, ticks):
    return f"LP_POWER id={request} variant={variant} reset=0x4001 ticks={ticks} pass=1 fail=0 END\r\n".encode()


class LpDeepEvidenceTests(unittest.TestCase):
    def test_both_uart_profiles_require_all_witnesses_and_frames(self):
        reports = [
            "PEER lpuart entry1 at_us=90",
            "PEER lpuart nonmatch tx=LP? baud=9600 start_us=100 end_us=3225",
            "PEER lpuart first_match tx=LP! baud=9600 start_us=253225 end_us=256350",
            "PEER lpuart gate_closed at_us=260000",
            "PEER lpuart closed_match tx=LP! baud=9600 start_us=270000 end_us=273125",
            "PEER lpuart rearmed at_us=280000",
            "PEER lpuart entry2 at_us=300000",
            "PEER lpuart fresh_match tx=LP! baud=9600 start_us=301000 end_us=304125",
        ]
        reports = [peer_record(line.removeprefix("PEER ")) for line in reports]
        for variant in ("uart_irq", "uart_pmu"):
            with self.subTest(variant=variant):
                verdict = esp_verdict(variant)
                args = variant, TRIAL, verdict * 2
                status = peer_status("lpuart")
                validate_lp_deep(*args, [PEER_TRIAL, *reports], status)
                for i in range(len(reports)):
                    with self.assertRaises(ValueError):
                        validate_lp_deep(*args, [PEER_TRIAL, *reports[:i], *reports[i + 1:]], status)
                for old, new in (
                    ("entry1 at_us=90", "entry1 at_us=110"),
                    ("entry2 at_us=300000", "entry2 at_us=302000"),
                    ("nonmatch tx=LP?", "nonmatch tx=LP!"),
                    ("end_us=304125", "end_us=301010"),
                    ("start_us=270000", "start_us=255000"),
                ):
                    with self.assertRaises(ValueError):
                        validate_lp_deep(*args, [PEER_TRIAL, *(r.replace(old, new) for r in reports)], status)

    def test_both_boundary_outcomes_require_one_capture_and_both_stimuli(self):
        variant = "independent_wake"
        reports = [PEER_TRIAL, peer_record("lp_ext1 gpio=0x08"), peer_record("lp_boundary gpio=0x0c")]
        status = peer_status("idle")
        woke = esp_verdict(variant, " outcome=woke cause=0x2 gpio_captures=1")
        rejected = woke.replace("woke", "rejected")
        for log in (woke, rejected):
            validate_lp_deep(variant, TRIAL, log * 2, reports, status)
            for i in range(len(reports)):
                with self.assertRaises(ValueError):
                    validate_lp_deep(variant, TRIAL, log, reports[:i] + reports[i + 1:], status)
        for log in (woke + rejected, woke.replace("0x2", "0x10"), woke.replace("captures=1", "captures=2")):
            with self.assertRaises(ValueError):
                validate_lp_deep(variant, TRIAL, log, reports, status)

    def test_stale_or_partial_records_cannot_complete_current_trial(self):
        for variant in ("uart_irq", "uart_pmu", "independent_wake"):
            suffix = " outcome=rejected cause=0x800 gpio_captures=1" if variant == "independent_wake" else ""
            verdict = esp_verdict(variant, suffix)
            stale = esp_verdict(variant, suffix, STALE)
            status = peer_status("idle" if suffix else "lpuart")
            for log in (
                f"LP_TRIAL id={TRIAL}\n" + stale,
                verdict.removesuffix("\n"),
                verdict.removesuffix("\n") + "\r",
                verdict.split(" DONE ")[0] + "\n" + stale,
            ):
                with self.assertRaisesRegex(ValueError, "ESP verdict"):
                    validate_lp_deep(variant, TRIAL, log, [PEER_TRIAL], status)

    def test_boundary_ignores_other_trials_and_rejects_current_failure(self):
        variant = "independent_wake"
        verdict = esp_verdict(variant, " outcome=woke cause=0x802 gpio_captures=1")
        failure = f"LP_TRIAL id={TRIAL} SELFTEST lp_deep_{variant} DONE pass=0 fail=1 error=Rejected END\n"
        reports = [PEER_TRIAL, peer_record("lp_ext1 gpio=0x08"), peer_record("lp_boundary gpio=0x0c")]
        status = peer_status("idle")
        validate_lp_deep(variant, TRIAL, verdict + failure.replace(TRIAL, STALE),
                         reports + [peer_record("idle frame: FAIL error=Old", STALE)], status)
        with self.assertRaisesRegex(ValueError, "Pico status"):
            validate_lp_deep(variant, TRIAL, verdict, reports + [peer_record("idle frame: FAIL error=Lost")], status)
        with self.assertRaisesRegex(ValueError, "ESP verdict"):
            validate_lp_deep(variant, TRIAL, verdict + failure, reports, status)
        with self.assertRaisesRegex(ValueError, "peer evidence"):
            validate_lp_deep(variant, TRIAL, verdict, reports[:2] + [reports[2].replace(TRIAL, STALE)], status)
        with self.assertRaisesRegex(ValueError, "Pico status"):
            validate_lp_deep(variant, TRIAL, verdict, reports, peer_status("idle", STALE))

    def test_offline_counts_only_complete_failure_replay(self):
        prefix = f"LP_TRIAL id={TRIAL} SELFTEST lp_deep_gpio DONE pass=0 fail=1 error=MissingSt"
        log = prefix + "\r\n" + prefix + "imulus END\r\n"
        self.assertIsNone(paired_done(prefix))
        with self.assertRaisesRegex(ValueError, "ESP verdict.*error=MissingStimulus$"):
            validate_lp_deep("gpio", TRIAL, log, [PEER_TRIAL], peer_status("idle"))


class TrialTranscriptTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(redirect_stdout(StringIO()))

    def run_transcript(self, variant, mode, passes, arm, reports, prompts=(), suffix=""):
        verdict = f"LP_TRIAL id={TRIAL} SELFTEST lp_deep_{variant} DONE pass={passes} fail=0{suffix} END"
        actions = []
        console = Mock()
        def write_id(value):
            actions.append(("id", value))
            return True

        console.write_id.side_effect = write_id

        def esp_events():
            self.assertEqual(actions, [
                ("peer", f"mode {mode} c6"), ("peer", "lp_trial " + TRIAL),
                *(("peer", command) for command in arm), ("boot", None),
            ])
            yield verdict.replace(TRIAL, STALE)
            yield ID_PROMPT
            self.assertEqual(actions[-2:], [("peer", "lp_start"), ("id", TRIAL)])
            yield ID_PROMPT
            for ordinal in prompts:
                yield f"LP_TRIAL id={TRIAL} SELFTEST lp_deep_{variant} STIMULUS {ordinal} END"
            yield verdict

        console.events.return_value = esp_events()
        status_device = Mock()
        status_device.__enter__ = Mock(return_value=status_device)
        status_device.__exit__ = Mock(return_value=False)
        status_lines = [
            peer_status(mode, STALE), f"LP_SNAPSHOT id={REQUEST} BEGIN END",
            PEER_TRIAL, *map(peer_record, reports), peer_status(mode), f"LP_SNAPSHOT id={REQUEST} OK END",
        ]
        status_device.write.side_effect = len
        status_device.read.return_value = ("\r\n".join(status_lines) + "\r\n").encode()

        def snapshot(trial):
            exchange("PEER", "lp_status", None, lp_deep=trial)
            actions.append(("snapshot", None))

        with patch("pico_peer.open_port", return_value=status_device), \
                patch("pico_peer.secrets.token_hex", return_value=REQUEST):
            wired_trial(variant, TRIAL, console, lambda value: actions.append(("peer", value)),
                        lambda: actions.append(("boot", None)), snapshot)
        status_device.write.assert_called_once_with(f"lp_status {REQUEST}\n".encode())
        console.write_id.assert_called_once_with(TRIAL)
        return actions

    def test_gpio_and_pulse_reports(self):
        edge1 = "lp_gpio ordinal=1 rise_us=900000"
        edge2 = "lp_gpio ordinal=2 rise_us=1000000"
        edge3 = "lp_gpio ordinal=3 rise_us=1100100"
        self.run_transcript("gpio", "idle", 1, ["lp_arm gpio"], [edge1])
        self.run_transcript("pulse", "idle", 1, ["lp_arm pulse"], [edge1, edge2, edge3])
        with self.assertRaisesRegex(ValueError, "GPIO spacing"):
            self.run_transcript("pulse", "idle", 1, ["lp_arm pulse"],
                                [edge1, edge2, edge3.replace("1100100", "1099900")])

    def test_i2c_reports_both_sample_values(self):
        report = "lp_i2c addr=0x42 low=0x40 reads=3 high=0x80 reads=1"
        self.run_transcript("i2c", "i2c", 2, ["lp_arm i2c"], [report])
        with self.assertRaisesRegex(ValueError, "I2C sample"):
            self.run_transcript("i2c", "i2c", 2, ["lp_arm i2c"], [report[:-1] + "0"])

    def test_stimulus_ordinals_with_replayed_prompts(self):
        for variant, mode, reports in (
            ("lp_irq_gpio", "idle", ["lp_gpio ordinal=1 rise_us=5000", "lp_gpio ordinal=2 rise_us=8000"]),
            ("lp_irq_uart", "lpuart", [
                "lp_irq_uart ordinal=1 tx=LP! baud=9600 start_us=5000 end_us=8125",
                "lp_irq_uart ordinal=2 tx=LP! baud=9600 start_us=20100 end_us=23225",
            ]),
        ):
            with self.subTest(variant=variant):
                actions = self.run_transcript(variant, mode, 1, ["lp_arm " + variant], reports, [1, 1, 2, 2])
                self.assertEqual(actions[-3:], [("peer", "lp_fire 1"), ("peer", "lp_fire 2"), ("snapshot", None)])
                with self.assertRaisesRegex(ValueError, "unexpected ESP stimulus prompt"):
                    self.run_transcript(variant, mode, 1, ["lp_arm " + variant], reports, [2])
                with self.assertRaisesRegex(ValueError, "peer evidence"):
                    self.run_transcript(variant, mode, 1, ["lp_arm " + variant], reports[:1], [1, 2])

    def test_independent_wake_arms_before_boot(self):
        self.run_transcript("independent_wake", "idle", 3, ["lp_ext1", "lp_boundary"],
                            ["lp_ext1 gpio=0x08", "lp_boundary gpio=0x0c"],
                            suffix=" outcome=woke cause=0x802 gpio_captures=1")

    def test_wired_waits_through_partial_verdicts_until_complete_replay(self):
        variant = "independent_wake"
        verdict = esp_verdict(variant, " outcome=woke cause=0x802 gpio_captures=1")
        prefix = verdict.split(" DONE ")[0] + " DONE "
        device = Mock(in_waiting=512)
        device.write.side_effect = len
        device.read.side_effect = [
            (ID_PROMPT + "\r\n" + prefix + "pass=3 fai").encode(),
            ("\r\n" + prefix + "pass=3 fail=0").encode(),
            ("\r\n" + verdict).encode(),
        ]
        console = EspConsole("COM5", lambda: [ESP_PORT])
        peer, boot, snapshot = Mock(), Mock(), Mock()
        with patch("pico_peer.open_port", return_value=device):
            wired_trial(variant, TRIAL, console, peer, boot, snapshot)
        snapshot.assert_called_once_with((variant, TRIAL, verdict))
        self.assertEqual(device.read.call_count, 3)

    def test_live_waits_for_complete_failure_replay(self):
        prefix = f"LP_TRIAL id={TRIAL} SELFTEST lp_deep_gpio DONE pass=0 fail=1 error=MissingSt"
        device = Mock(in_waiting=512)
        device.write.side_effect = len
        device.read.side_effect = [
            f"{LEGACY_PROMPT}\r\n{ID_PROMPT}\r\n{prefix}".encode(),
            f"\r\n{prefix}imulus END\r\n".encode(),
        ]
        console = EspConsole("COM5", lambda: [ESP_PORT])
        with patch("pico_peer.open_port", return_value=device):
            with self.assertRaisesRegex(ValueError, "ESP self-test failed: .*MissingStimulus END$"):
                wired_trial("gpio", TRIAL, console, Mock(), Mock(), Mock())
        self.assertEqual(device.read.call_count, 2)

    def test_pre_id_failure_is_terminal_before_and_after_writing_id(self):
        failure = "LP_TRIAL id=- SELFTEST lp_deep_i2c DONE pass=0 fail=1 error=MissingTrialId END"
        for prompt in ([], [LEGACY_PROMPT, ID_PROMPT]):
            with self.subTest(after_write=bool(prompt)):
                console, peer, snapshot = Mock(), Mock(), Mock()
                console.events.return_value = iter([
                    failure.replace("lp_deep_i2c", "lp_deep_gpio"), *prompt, failure,
                ])
                with self.assertRaisesRegex(ValueError, "ESP self-test failed: .*MissingTrialId END$"):
                    wired_trial("i2c", TRIAL, console, peer, Mock(), snapshot)
                self.assertEqual(console.write_id.call_count, int(bool(prompt)))
                self.assertEqual(peer.call_args_list.count(call("lp_start")), int(bool(prompt)))
                snapshot.assert_not_called()

    def test_failed_id_write_can_still_surface_firmware_timeout(self):
        device = Mock(in_waiting=512)
        device.write.side_effect = OSError("disconnected during write")
        device.read.return_value = (ID_PROMPT + "\r\n").encode()
        reconnected = Mock(in_waiting=512)
        reconnected.read.return_value = (
            b"LP_TRIAL id=- SELFTEST lp_deep_i2c DONE pass=0 fail=1 error=MissingTrialId END\r\n"
        )
        console = EspConsole("COM5", lambda: [ESP_PORT])
        with patch("pico_peer.open_port", side_effect=[device, reconnected]):
            with self.assertRaisesRegex(ValueError, "MissingTrialId END$"):
                wired_trial("i2c", TRIAL, console, Mock(), Mock(), Mock())

    def test_snapshot_requires_current_request_and_complete_status(self):
        device = Mock()
        device.__enter__ = Mock(return_value=device)
        device.__exit__ = Mock(return_value=False)
        device.write.side_effect = len
        status = peer_status("idle")
        transcript = [
            f"LP_SNAPSHOT id={STALE} BEGIN END", PEER_TRIAL, status,
            f"LP_SNAPSHOT id={STALE} OK END",
            f"LP_SNAPSHOT id={REQUEST} BEGIN END", PEER_TRIAL, status.removesuffix(" END"),
            f"LP_SNAPSHOT id={REQUEST} OK END",
        ]
        device.read.return_value = ("\r\n".join(transcript) + "\r\n").encode()
        with patch("pico_peer.open_port", return_value=device), \
                patch("pico_peer.secrets.token_hex", return_value=REQUEST):
            with self.assertRaisesRegex(ValueError, "missing or conflicting Pico trial status"):
                exchange("COM8", "lp_status", None, lp_deep=("gpio", TRIAL, ""))

    def test_irq_phases_have_separate_id_and_stimulus_budgets(self):
        for variant, mode, reports in (
            ("lp_irq_gpio", "idle", ["lp_gpio ordinal=1 rise_us=16000000",
                                    "lp_gpio ordinal=2 rise_us=32000000"]),
            ("lp_irq_uart", "lpuart", [
                "lp_irq_uart ordinal=1 tx=LP! baud=9600 start_us=16000000 end_us=16003125",
                "lp_irq_uart ordinal=2 tx=LP! baud=9600 start_us=32000000 end_us=32003125",
            ]),
        ):
            with self.subTest(variant=variant):
                verdict = esp_verdict(variant).replace("pass=3", "pass=1")
                stimulus = f"LP_TRIAL id={TRIAL} SELFTEST lp_deep_{variant} STIMULUS "
                transcript = iter([
                    (29, ID_PROMPT),
                    (30, stimulus.replace(TRIAL, STALE) + "2"),
                    (45, stimulus + "1 END"),
                    (61, stimulus + "2 END"),
                    (66, verdict.rstrip("\n")),
                ])
                now = 0

                def events(deadline):
                    nonlocal now
                    for at, line in transcript:
                        now = at
                        if at >= deadline:
                            return
                        yield line

                console = Mock()
                console.events.side_effect = events
                peer = Mock()
                with patch("pico_peer.time.monotonic", side_effect=lambda: now):
                    wired_trial(variant, TRIAL, console, peer, Mock(), lambda trial: validate_lp_deep(
                        *trial, [PEER_TRIAL, *map(peer_record, reports)], peer_status(mode)))
                self.assertEqual(peer.call_args_list[-3:], [
                    call("lp_start"), call("lp_fire 1"), call("lp_fire 2")])

    def test_irq_reports_allow_stimuli_at_16_and_32_seconds(self):
        for variant, mode, reports in (
            ("lp_irq_gpio", "idle", ["lp_gpio ordinal=1 rise_us=16000000",
                                    "lp_gpio ordinal=2 rise_us=32000000"]),
            ("lp_irq_uart", "lpuart", [
                "lp_irq_uart ordinal=1 tx=LP! baud=9600 start_us=16000000 end_us=16003125",
                "lp_irq_uart ordinal=2 tx=LP! baud=9600 start_us=32000000 end_us=32003125",
            ]),
        ):
            with self.subTest(variant=variant):
                verdict = esp_verdict(variant).replace("pass=3", "pass=1")
                validate_lp_deep(variant, TRIAL, verdict, [PEER_TRIAL, *map(peer_record, reports)],
                                 peer_status(mode))

    def test_reconnect_discards_fragment_and_follows_usb_serial(self):
        before = SimpleNamespace(device="COM5", vid=0x303A, pid=0x1001, serial_number="DEVICE")
        after = SimpleNamespace(**{**vars(before), "device": "COM9"})
        old_port, new_port = Mock(in_waiting=64), Mock(in_waiting=64)
        new_port.write.side_effect = len
        old_port.read.side_effect = [b"LP_TRIAL bogus", OSError("removed")]
        new_port.read.return_value = b"suffix\r\nLP_TRIAL send 32 lowercase hex digits\r\n"
        console = EspConsole("COM5", Mock(side_effect=[[before], [before], [after]]))
        with patch("pico_peer.open_port", side_effect=[old_port, new_port]) as open_port:
            events = console.events(time.monotonic() + 1)
            self.assertEqual(next(events), "suffix")
            self.assertEqual(next(events), "LP_TRIAL send 32 lowercase hex digits")
            console.write_id(TRIAL)
        self.assertEqual([call.args[0] for call in open_port.call_args_list], ["COM5", "COM9"])
        old_port.close.assert_called_once()
        new_port.write.assert_called_once_with(b"\n" + TRIAL.encode() + b"\n")
        console.close()

    def test_standalone_ignores_partial_done(self):
        standalone_trial("debug_attached", [
            "SELFTEST lp_deep_debug_attached DONE pass=2 fai",
            "SELFTEST lp_deep_debug_attached DONE pass=2 fail=0",
        ])

    def test_power_on_rejects_previous_boot_when_initial_usb_inventory_is_empty(self):
        variant = "ocode_snapshot_timeout"
        verdict = f"SELFTEST lp_deep_{variant} DONE pass=1 fail=0"
        stale = Mock(in_waiting=512)
        stale.write.side_effect = len
        ports = Mock(side_effect=[[], []])
        now = 0

        def read(_size):
            nonlocal now
            now += 1
            if now == 3:
                return (POWER_HEADER + "\r\n" + verdict + "\r\nLP_POWER ready END\r\n").encode()
            if now == 4:
                # Even a live answer to this run's challenge is stale when
                # the answering boot predates the prompt.
                return power_reply(variant, REQUEST, 600_000)
            if now > 5:
                now = 126
            return b""

        stale.read.side_effect = read
        args = SimpleNamespace(variant=variant, esp_port="COM5")
        with patch.dict("sys.modules", {"serial.tools.list_ports": SimpleNamespace(comports=ports)}), \
                patch("pico_peer.open_port", return_value=stale), \
                patch("pico_peer.secrets.token_hex", return_value=REQUEST), \
                patch("pico_peer.time.monotonic", side_effect=lambda: now):
            with self.assertRaisesRegex(TimeoutError, "fresh power-on"):
                run_lp_deep(args)
        stale.write.assert_called_once_with(f"\n{REQUEST}\n".encode())

    def test_power_cycle_uses_fresh_complete_witness_after_com_renumbering(self):
        variant = "power_cycle"
        old, new = Mock(in_waiting=512), Mock(in_waiting=512)
        old.read.return_value = b"SELFTEST lp_deep_power_cycle POWER_CYCLE END\r\n"
        new.write.side_effect = len
        now = 0

        def read(_size):
            nonlocal now
            now += 1
            return {
                3: b"LP_POWER ready END\r\n",
                4: power_reply(variant, STALE, 20_000),
                5: power_reply(variant, REQUEST, 20_000).replace(b" END", b""),
                6: power_reply(variant, REQUEST, 20_000),
            }[now]

        new.read.side_effect = read
        after = SimpleNamespace(**{**vars(ESP_PORT), "device": "COM9"})
        ports = Mock(side_effect=[[ESP_PORT], [ESP_PORT], [after]])
        args = SimpleNamespace(variant=variant, esp_port="COM5")
        modules = {"serial.tools.list_ports": SimpleNamespace(comports=ports),
                   "esptool": SimpleNamespace(FatalError=ValueError),
                   "ble_smp_user": SimpleNamespace(wdt_reset=Mock())}
        with patch.dict("sys.modules", modules), \
                patch("pico_peer.open_port", side_effect=[old, new]) as opened, \
                patch("pico_peer.secrets.token_hex", return_value=REQUEST), \
                patch("pico_peer.time.monotonic", side_effect=lambda: now):
            now = 2
            self.assertEqual(run_lp_deep(args), 0)
        self.assertEqual(opened.call_args_list, [call("COM5"), call("COM9")])
        self.assertEqual(new.read.call_count, 4)

    def test_cancellation_after_lp_start_idles_every_wired_mode(self):
        for variant in ("uart_irq", "uart_pmu", "independent_wake", "gpio", "pulse", "i2c",
                        "lp_irq_uart", "lp_irq_gpio"):
            with self.subTest(variant=variant):
                console = Mock()
                console.events.return_value = iter([ID_PROMPT])
                cancelled = KeyboardInterrupt()
                console.write_id.side_effect = cancelled
                args = SimpleNamespace(variant=variant, esp_port="COM5", peer_port="COM8", uf2=None)
                commands = []

                def peer(_port, command, **options):
                    commands.append(command)
                    if command.startswith("mode idle c6 ") and options.get("resync"):
                        raise RuntimeError("cleanup failed")

                modules = {"serial.tools.list_ports": SimpleNamespace(comports=Mock()),
                           "esptool": SimpleNamespace(FatalError=ValueError),
                           "ble_smp_user": SimpleNamespace(wdt_reset=Mock())}
                with patch.dict("sys.modules", modules), patch("pico_peer.EspConsole", return_value=console), \
                        patch("pico_peer.peer_command", side_effect=peer), redirect_stderr(StringIO()) as stderr:
                    with self.assertRaises(KeyboardInterrupt) as failure:
                        run_lp_deep(args)
                self.assertIs(failure.exception, cancelled)
                self.assertEqual(commands[-2], "lp_start")
                self.assertTrue(commands[-1].startswith("mode idle c6 "))
                self.assertIn("cleanup failed", stderr.getvalue())
                console.close.assert_called_once()

    def test_failed_trial_reads_the_pico_status_before_idling_it(self):
        args = SimpleNamespace(variant="gpio", esp_port="COM5", peer_port="COM8", uf2=None)
        failed = ValueError("ESP self-test failed")
        actions = []
        modules = {"serial.tools.list_ports": SimpleNamespace(comports=Mock())}

        device = Mock()
        device.__enter__ = Mock(return_value=device)
        device.__exit__ = Mock(return_value=False)
        status = peer_status("idle")
        device.read.side_effect = [f"LP_SNAPSHOT id={REQUEST} BEGIN END\r\n{status}\r\n"
                                   f"LP_SNAPSHOT id={REQUEST} OK END\r\n".encode()]

        def write(message):
            actions.append(message)
            return len(message)

        device.write.side_effect = write

        with patch.dict("sys.modules", modules), patch("pico_peer.EspConsole"), \
                patch("pico_peer.wired_trial", side_effect=failed), \
                patch("pico_peer.open_port", return_value=device), \
                patch("pico_peer.secrets.token_hex", return_value=REQUEST), \
                patch("pico_peer.validate_lp_deep") as validate, \
                patch("pico_peer.idle_peer", side_effect=lambda _port: actions.append("idle")), \
                redirect_stdout(StringIO()) as stdout, redirect_stderr(StringIO()) as stderr:
            with self.assertRaises(ValueError) as failure:
                run_lp_deep(args)
        self.assertIs(failure.exception, failed)
        self.assertEqual(actions, [f"lp_status {REQUEST}\n".encode(), "idle"])
        self.assertIn(status, stdout.getvalue())
        self.assertEqual(stderr.getvalue(), "")
        validate.assert_not_called()

    def test_i2c_cancellation_retries_idle_after_transient_open_error(self):
        console = Mock()
        console.events.return_value = iter([LEGACY_PROMPT, ID_PROMPT])
        cancelled = KeyboardInterrupt()
        console.write_id.side_effect = cancelled
        args = SimpleNamespace(variant="i2c", esp_port="COM5", peer_port="COM8", uf2=None)
        pico = Mock()
        pico.__enter__ = Mock(return_value=pico)
        pico.__exit__ = Mock(return_value=False)
        pico.write.side_effect = len
        commands = ["mode i2c c6", "lp_trial " + REQUEST, "lp_arm i2c", "lp_start"]
        pico.read.side_effect = [
            *(f"OK {command}\r\n".encode() for command in commands),
            b"OK mode idle c6\r\n",
            f"OK mode idle c6 {REQUEST} END\r\n".encode(),
        ]
        modules = {"serial.tools.list_ports": SimpleNamespace(comports=Mock()),
                   "esptool": SimpleNamespace(FatalError=ValueError),
                   "ble_smp_user": SimpleNamespace(wdt_reset=Mock())}
        with patch.dict("sys.modules", modules), patch("pico_peer.EspConsole", return_value=console), \
                patch("pico_peer.secrets.token_hex", return_value=REQUEST), \
                patch("pico_peer.open_port", side_effect=[pico] * 4 + [OSError("busy"), pico]) as opened:
            with self.assertRaises(KeyboardInterrupt) as failure:
                run_lp_deep(args)
        self.assertIs(failure.exception, cancelled)
        self.assertEqual(opened.call_count, 6)
        pico.write.assert_called_with(f"\0\nmode idle c6 {REQUEST}\n".encode())
        self.assertEqual(pico.read.call_count, 6)

    def test_peer_cleanup_invalidates_partial_command_and_waits_for_idle_ack(self):
        device = Mock()
        device.__enter__ = Mock(return_value=device)
        device.__exit__ = Mock(return_value=False)
        device.write.side_effect = len
        device.read.side_effect = [b"ERR command\r\n", b"OK mode idle c6\r\n"]
        with patch("pico_peer.open_port", return_value=device):
            self.assertEqual(exchange("COM8", "mode idle c6", "OK mode idle c6", resync=True), 0)
        device.write.assert_called_once_with(b"\0\nmode idle c6\n")


class StatusSessionTests(unittest.TestCase):
    """The peer drops verdicts produced while the port is closed; status alone must judge."""

    def setUp(self):
        self.enterContext(redirect_stdout(StringIO()))

    def status(self, *lines):
        device = Mock()
        device.__enter__ = Mock(return_value=device)
        device.__exit__ = Mock(return_value=False)
        device.write.side_effect = len
        device.read.return_value = ("\r\n".join(lines) + "\r\n").encode()
        with patch("pico_peer.open_port", return_value=device):
            return exchange("COM8", "status", None)

    def test_status_fails_a_run_whose_frame_failures_were_never_delivered(self):
        self.assertEqual(self.status(
            "PEER spi c6 frames=3 bytes=48 edges=0,0,0,0,0,0,0,0,0,0 errors=1 clk_hz=1000000"), 1)

    def test_status_fails_on_a_repeated_verdict(self):
        self.assertEqual(self.status(
            "PEER rmt tx_widths_64: FAIL first_bad=3",
            "PEER rmt c6 frames=1 bytes=256 edges=0,0,0,0,0,0,0,0,0,0 errors=0 clk_hz=0"), 1)

    def test_status_passes_a_clean_run_from_its_own_reply(self):
        self.assertEqual(self.status(
            "PEER uart parity_rx: PASS",
            "PEER uart clk: PASS hz=115200 expected=115200 tol=1%",
            "PEER uart c6 frames=4 bytes=64 edges=0,0,0,0,0,0,0,0,0,0 errors=0 clk_hz=115200"), 0)


if __name__ == "__main__":
    unittest.main()
