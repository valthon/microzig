"""Host tests for coex_wifi_control.py. Standard library only.

Run from this directory: python3 -m unittest test_coex_wifi_control
"""

import contextlib
import io
import math
import os
import tempfile
import subprocess
import sys
import unittest
from fractions import Fraction

import coex_wifi_control as control
from coex_wifi_control import Attempt, Config, Malformed

PAIR = "selftest_coex_wifi_ieee802154"
TRIPLE = "selftest_coex_wifi_ble_ieee802154"

# The scored Wi-Fi sequences of each image: 23 offers per interval, Wi-Fi
# in intervals 0, 2, 3 and 4 (pair) or 0 and 2 to 6 (triple).
PROBES = 23
WIFI_INTERVALS = {PAIR: (0, 2, 3, 4), TRIPLE: (0, 2, 3, 4, 5, 6)}


def sequences(suite):
    return [interval * PROBES + index for interval in WIFI_INTERVALS[suite] for index in range(PROBES)]


def rotation(suite):
    if suite == PAIR:
        return [Config("contended", "wbz", first) for first in (False, True)]
    return [Config("contended", order, False) for order in control.START_ORDERS]


def rotated(suite, number):
    """The configuration of pair `number` in the rotation."""
    configs = rotation(suite)
    return configs[(number - 1) % len(configs)]


def control_config(config):
    return Config("wifi_only", "wbz", False)


def attempt(suite, arm, config, unexplained=(), classified=0, verdict="DONE", run=None):
    offered = len(sequences(suite))
    return Attempt(
        source=f"{arm}.log",
        verdict=verdict,
        suite=suite,
        run=run if run is not None else (19 if arm == "coex" else 45),
        config=config if arm == "coex" else control_config(config),
        scheduled=offered,
        n=offered - classified,
        unexplained=frozenset(unexplained),
    )


def session(suite, pairs, coex_loss=None, control_loss=None, coex_classified=None, overrides=None):
    """Rows of complete pairs in rotation and ABBA order. The loss callables
    map a pair number to the lost sequences of that arm."""
    configs = rotation(suite)
    rows = []
    for number in range(1, pairs + 1):
        config = configs[(number - 1) % len(configs)]
        coex = attempt(suite, "coex", config, coex_loss(number) if coex_loss else (),
                       coex_classified(number) if coex_classified else 0)
        ctl = attempt(suite, "control", config, control_loss(number) if control_loss else ())
        if overrides and number in overrides:
            coex, ctl = overrides[number](coex, ctl)
        arms = [(number, "coex", coex), (number, "control", ctl)]
        rows.extend(arms if number % 2 else arms[::-1])
    return rows


def binomial_pmf(n, p):
    if p == 0:
        return [1.0] + [0.0] * n
    return [math.exp(math.lgamma(n + 1) - math.lgamma(k + 1) - math.lgamma(n - k + 1)
                     + k * math.log(p) + (n - k) * math.log1p(-p)) for k in range(n + 1)]


class StatisticsTest(unittest.TestCase):
    def test_ratio_test_closed_form(self):
        self.assertEqual(control.ratio_p(0, 2070, 0, 345), 1.0)
        # k_c = 0: every loss is coexistence's, p_R = pi0 ** k_x.
        self.assertAlmostEqual(control.ratio_p(3, 100, 0, 100), (2 / 3) ** 3, places=12)
        self.assertAlmostEqual(control.ratio_p(0, 100, 5, 100), 1.0, places=12)
        # k = 2, pi0 = 2/3: P(j >= 1) = 1 - (1/3) ** 2.
        self.assertAlmostEqual(control.ratio_p(1, 100, 1, 100), 1 - (1 / 3) ** 2, places=12)
        self.assertAlmostEqual(control.ratio_p(23, 2070, 5, 345), 0.982, places=3)

    def test_ratio_test_matches_the_exact_tail_at_any_loss_count(self):
        def exact(kx, nx, kc, nc):
            k = kx + kc
            pi0 = Fraction(int(control.RATIO_MARGIN) * nx, int(control.RATIO_MARGIN) * nx + nc)
            return float(min(Fraction(1), sum(math.comb(k, j) * pi0 ** j * (1 - pi0) ** (k - j) for j in range(kx, k + 1))))

        cases = [(kx, 2070, 5, 345) for kx in (23, 36, 29, 57)]  # req-078
        # Past about 1030 losses math.comb(k, j) no longer converts to a float.
        cases += [(600, 2070, 500, 2070), (900, 2070, 200, 2070), (1500, 2070, 1400, 2070), (3, 100, 0, 100), (1, 100, 1, 100)]
        for case in cases:
            want = exact(*case)
            self.assertLessEqual(abs(control.ratio_p(*case) - want), 1e-12 * want, case)

    def test_ratio_test_is_unchanged_at_the_req078_arms(self):
        def by_comb(kx, nx, kc, nc):
            k = kx + kc
            pi0 = control.RATIO_MARGIN * nx / (control.RATIO_MARGIN * nx + nc)
            return min(1.0, sum(math.comb(k, j) * pi0 ** j * (1 - pi0) ** (k - j) for j in range(kx, k + 1)))

        for kx in (23, 36, 29, 57):
            self.assertAlmostEqual(control.ratio_p(kx, 2070, 5, 345), by_comb(kx, 2070, 5, 345), places=14, msg=kx)

    def test_restricted_rates_maximise_the_likelihood(self):
        d = control.DIFFERENCE_MARGIN

        def log_likelihood(kx, nx, kc, nc, pc):
            px = pc + d
            return (kx * math.log(px) + (nx - kx) * math.log1p(-px)
                    + (kc * math.log(pc) if kc else 0.0) + (nc - kc) * math.log1p(-pc))

        for case in ((23, 2070, 5, 345), (0, 2070, 0, 2070), (40, 2024, 10, 2024), (93, 2070, 33, 2070), (5, 400, 9, 380)):
            px, pc = control.restricted_rates(*case)
            self.assertAlmostEqual(px - pc, d, places=12)
            # Brute force: a grid over the null boundary, then a finer grid
            # around its best point.
            low, high = 1e-9, 0.2
            for _ in range(3):
                step = (high - low) / 2000
                best = max((low + i * step for i in range(2001)), key=lambda q: log_likelihood(*case, q))
                low, high = max(1e-12, best - step), best + step
            self.assertAlmostEqual(pc, best, delta=1e-6, msg=case)
            self.assertGreaterEqual(log_likelihood(*case, pc), log_likelihood(*case, best) - 1e-9)

    def test_req078_arms_against_their_control(self):
        expected = {"Z": (23, 0.982, 0.979), "X": (36, 0.908, 0.739), "Zp": (29, 0.957, 0.905), "Xp": (57, 0.658, 0.231)}
        for arm, (kx, p_r, p_d) in expected.items():
            self.assertAlmostEqual(control.ratio_p(kx, 2070, 5, 345), p_r, places=3, msg=arm)
            self.assertAlmostEqual(control.difference_test(kx, 2070, 5, 345)[1], p_d, places=3, msg=arm)
            self.assertFalse(control.rates_reject(kx, 2070, 5, 345), arm)

    def test_boundaries_at_the_stop_rule_sample(self):
        for n in (2024, 2070):
            for kc, most_passing in ((0, 21), (33, 93)):
                self.assertFalse(control.rates_reject(most_passing, n, kc, n), (n, kc))
                self.assertTrue(control.rates_reject(most_passing + 1, n, kc, n), (n, kc))

    def test_false_fail_on_the_null_boundary_stays_below_four_percent(self):
        # The design's grid: control rates from 0 to 5% in steps of 0.05 points.
        grid = [step / 2000 for step in range(101)]
        for n in (2024, 2070):
            thresholds = []
            for kc in range(200):
                kx = max(0, thresholds[-1] - 3) if thresholds else 0
                while not control.rates_reject(kx, n, kc, n):
                    kx += 1
                thresholds.append(kx)
            for pc in grid:
                px = max(control.RATIO_MARGIN * pc, pc + control.DIFFERENCE_MARGIN)
                fx, fc = binomial_pmf(n, px), binomial_pmf(n, pc)
                self.assertLess(sum(fc[len(thresholds):]), 1e-12)
                tail = [0.0] * (n + 2)
                for k in range(n, -1, -1):
                    tail[k] = tail[k + 1] + fx[k]
                false_fail = sum(w * tail[thresholds[kc]] for kc, w in enumerate(fc[:len(thresholds)]))
                self.assertLess(false_fail, 0.04, (n, pc))
                if pc in (0.0, 0.025):
                    self.assertGreater(false_fail, 0.02, (n, pc))


class StopRuleTest(unittest.TestCase):
    def test_each_image_stops_at_its_sample(self):
        for suite, stop in ((PAIR, 22), (TRIPLE, 15)):
            result = control.judge(session(suite, stop + 2))
            self.assertEqual((result.verdict, result.reason, result.pairs, result.ignored), ("PASS", "none", stop, 2), suite)
            self.assertEqual(result.nx, stop * len(sequences(suite)))
            short = control.judge(session(suite, stop - 1))
            self.assertEqual((short.verdict, short.reason, short.pairs), ("INCOMPLETE", "sample", stop - 1), suite)

    def test_classified_losses_delay_the_pair_image(self):
        # 22 pairs offer 2024: 24 classified losses leave n = 2000, 25 leave 1999.
        for classified, stop in ((24, 22), (25, 23)):
            result = control.judge(session(PAIR, 24, coex_classified=lambda number: classified if number == 1 else 0))
            self.assertEqual((result.verdict, result.pairs, result.nx, result.nc),
                             ("PASS", stop, stop * 92 - classified, stop * 92), classified)

    def test_fifteen_pairs_are_needed_even_when_n_is_reached_sooner(self):
        rows = session(TRIPLE, 16)
        for _, _, item in rows:
            item.scheduled = item.n = 400
        result = control.judge(rows)
        self.assertEqual((result.verdict, result.pairs, result.ignored), ("PASS", 15, 1))

    def test_every_configuration_must_have_a_complete_pair(self):
        rows = session(TRIPLE, 16)
        # Replace every pair of the last configuration in the rotation with the first.
        first, last = rotation(TRIPLE)[0], rotation(TRIPLE)[-1]
        rows = [(pair, arm, attempt(TRIPLE, arm, first) if rotated(TRIPLE, pair) == last else item) for pair, arm, item in rows]
        result = control.judge(rows)
        self.assertEqual((result.verdict, result.reason), ("INCOMPLETE", "sample"))

    def test_rates_fail(self):
        losses = {PAIR: 22, TRIPLE: 22}
        for suite, stop in ((PAIR, 22), (TRIPLE, 15)):
            positions = sequences(suite)
            spread = iter(range(10_000))
            # 22 unexplained losses at distinct positions against a clean control.
            lost = {number: () for number in range(1, stop + 1)}
            for _ in range(losses[suite]):
                index = next(spread)
                lost[index % stop + 1] += (positions[index // stop],)
            result = control.judge(session(suite, stop, coex_loss=lambda number: lost[number]))
            self.assertEqual((result.verdict, result.reason, result.kx), ("FAIL", "rate", 22), suite)
            self.assertEqual(result.exit_code, 1)


class DeterminismTest(unittest.TestCase):
    def run_position(self, suite, stop, coex_count, control_count):
        seq = sequences(suite)[30]
        return control.judge(session(
            suite, stop,
            coex_loss=lambda number: (seq,) if number <= coex_count else (),
            control_loss=lambda number: (seq,) if number <= control_count else (),
        ))

    def test_a_position_lost_in_m_attempts_against_a_clean_control_fails(self):
        for suite, stop, m in ((PAIR, 22, 6), (TRIPLE, 15, 5)):
            for control_count in (0, 1):
                result = self.run_position(suite, stop, m, control_count)
                self.assertEqual((result.verdict, result.reason), ("FAIL", "determinism"), suite)
                self.assertEqual(result.flagged, [(sequences(suite)[30], m, control_count)])
            passed = self.run_position(suite, stop, m - 1, 0)
            self.assertEqual((passed.verdict, passed.flagged), ("PASS", []), suite)

    def test_a_position_both_arms_lose_is_reported_and_passes(self):
        for suite, stop, m in ((PAIR, 22, 6), (TRIPLE, 15, 5)):
            for control_count in (2, m):
                result = self.run_position(suite, stop, m, control_count)
                self.assertEqual((result.verdict, result.flagged), ("PASS", []), suite)
                self.assertEqual(result.shared, [(sequences(suite)[30], m, control_count)])
                self.assertTrue(any(line.startswith("shared seq=") for line in result.report))

    def test_pairs_after_the_stopping_pair_do_not_count(self):
        seq = sequences(PAIR)[5]
        result = control.judge(session(PAIR, 30, coex_loss=lambda number: (seq,) if number > 22 else ()))
        self.assertEqual((result.verdict, result.ignored, result.kx), ("PASS", 8, 0))


def void_control(coex, ctl):
    ctl.verdict = "FAIL"
    return coex, ctl


class VoidAndOrderTest(unittest.TestCase):
    def rows_with_rerun(self, void_pair, rerun, void=void_control):
        rows = session(PAIR, 23, overrides={void_pair: void})
        index = next(i for i, row in enumerate(rows) if row[0] == void_pair) + 2
        return rows[:index] + rerun(rows[index - 2:index]) + rows[index:]

    def test_a_control_failure_or_missing_verdict_voids_its_pair(self):
        for verdict in ("FAIL", None):
            def lost(coex, ctl, verdict=verdict):
                ctl.verdict = verdict
                return coex, ctl
            rows = self.rows_with_rerun(3, lambda pair: [(3, arm, attempt(PAIR, arm, rotated(PAIR, 3))) for arm in ("coex", "control")],
                                        void=lost)
            self.assertEqual(rows[5][2].verdict, verdict)
            result = control.judge(rows)
            self.assertEqual((result.verdict, result.void, result.pairs), ("PASS", 1, 22))

    def test_void_pairs_after_the_stopping_pair_are_ignored(self):
        rows = session(PAIR, 23, overrides={23: void_control})
        result = control.judge(rows)
        self.assertEqual((result.verdict, result.void, result.pairs, result.ignored), ("PASS", 0, 22, 1))
        self.assertIn("pair 23 ignored coex=DONE control=FAIL", "\n".join(result.report))
        # Four of them reach neither the void limit nor the rates.
        rows += rows[-2:] * 3
        result = control.judge(rows)
        self.assertEqual((result.verdict, result.reason, result.void, result.pairs, result.ignored), ("PASS", "none", 0, 22, 4))

    def test_the_fourth_void_pair_is_incomplete(self):
        rows = self.four_voids()
        result = control.judge(rows)
        self.assertEqual((result.verdict, result.reason, result.void), ("INCOMPLETE", "voids", 4))
        self.assertEqual(result.exit_code, 2)
        # A failed coexistence attempt outranks the void limit.
        rows[0][2].verdict = "FAIL"
        self.assertEqual((control.judge(rows).verdict, control.judge(rows).reason), ("FAIL", "attempt"))

    def four_voids(self):
        rows = []
        for number in range(1, 5):
            config = rotated(PAIR, number)
            coex, ctl = attempt(PAIR, "coex", config), attempt(PAIR, "control", config, verdict=None if number % 2 else "FAIL")
            arms = [(number, "coex", coex), (number, "control", ctl)]
            rows.extend(arms if number % 2 else arms[::-1])
            if number < 4:
                arms = [(number, "coex", attempt(PAIR, "coex", config)), (number, "control", attempt(PAIR, "control", config))]
                rows.extend(arms if number % 2 else arms[::-1])
        return rows

    def test_a_void_pair_rerun_under_its_number_and_order_is_accepted(self):
        def rerun(pair_rows):
            return [(number, arm, attempt(PAIR, arm, rotated(PAIR, 2))) for number, arm, _ in pair_rows]
        result = control.judge(self.rows_with_rerun(2, rerun))
        self.assertEqual((result.verdict, result.void, result.pairs, result.ignored), ("PASS", 1, 22, 1))

    def test_a_rerun_in_the_wrong_order_under_a_new_number_or_in_another_configuration_is_malformed(self):
        def wrong_order(pair_rows):
            return [(2, arm, attempt(PAIR, arm, rotated(PAIR, 2))) for arm in ("coex", "control")]

        def other_config(pair_rows):
            return [(number, arm, attempt(PAIR, arm, rotated(PAIR, 3))) for number, arm, _ in pair_rows]

        for rerun in (wrong_order, other_config):
            with self.assertRaises(Malformed, msg=rerun.__name__):
                control.judge(self.rows_with_rerun(2, rerun))
        rows = session(PAIR, 23, overrides={2: void_control})
        with self.assertRaisesRegex(Malformed, "not by its rerun"):
            control.judge(rows)

    def test_a_broken_abba_order_is_malformed(self):
        rows = session(PAIR, 22)
        rows[0], rows[1] = rows[1], rows[0]
        with self.assertRaisesRegex(Malformed, "order"):
            control.judge(rows)
        with self.assertRaisesRegex(Malformed, "whole pairs"):
            control.judge(session(PAIR, 22)[:-1])
        with self.assertRaisesRegex(Malformed, "pair 1"):
            control.judge(session(PAIR, 22)[2:])

    def test_a_failed_coexistence_attempt_fails_the_session_even_after_the_stopping_pair(self):
        for verdict in ("FAIL", None):
            def failed(coex, ctl, verdict=verdict):
                coex.verdict = verdict
                coex.scheduled = None
                return coex, ctl
            result = control.judge(session(PAIR, 23, overrides={23: failed}))
            self.assertEqual((result.verdict, result.reason, result.pairs, result.ignored), ("FAIL", "attempt", 22, 1))
            self.assertEqual(result.exit_code, 1)


class SessionCheckTest(unittest.TestCase):
    def assertMalformed(self, rows, pattern):
        with self.assertRaisesRegex(Malformed, pattern):
            control.judge(rows)

    def test_run_tags(self):
        def coex_tag(coex, ctl):
            coex.run = 20
            return coex, ctl
        self.assertMalformed(session(PAIR, 22, overrides={5: coex_tag}), "coex logs carry run tags")

        def control_tag(coex, ctl):
            ctl.run = 46
            return coex, ctl
        self.assertMalformed(session(PAIR, 22, overrides={5: control_tag}), "control logs carry run tags")
        rows = [(pair, arm, item) for pair, arm, item in session(PAIR, 22)]
        for _, _, item in rows:
            item.run = 19
        self.assertMalformed(rows, "share run tag")

    def test_isolation_and_schedule(self):
        def isolation(coex, ctl):
            ctl.config = Config("contended", "wbz", False)
            return coex, ctl
        self.assertMalformed(session(PAIR, 22, overrides={3: isolation}), "isolation=contended")

        def scheduled(coex, ctl):
            ctl.scheduled = 91
            return coex, ctl
        self.assertMalformed(session(PAIR, 22, overrides={3: scheduled}), "schedule")

        def suite(coex, ctl):
            ctl.suite = TRIPLE
            return coex, ctl
        self.assertMalformed(session(PAIR, 22, overrides={3: suite}), "suites")

    def test_a_configuration_outside_the_rotation_is_malformed(self):
        def order(coex, ctl):
            coex.config = Config("contended", "zzz", False)
            return coex, ctl
        self.assertMalformed(session(TRIPLE, 15, overrides={3: order}), "not a configuration")


# Synthetic DUT logs. Every line below follows a line of a real bench log
# (req-078) or a format string of coex_ieee802154.zig, with its capture
# prefix.

def stamp(index):
    return f"07:52:{10 + index // 1000:02d}.{index % 1000:03d} [{15 + index / 1000:.6f}] info: "


def synth_log(suite, run, config, outcomes, verdict="DONE", tally=None, boots=0, extra=()):
    """outcomes: {seq: "delivered" | "unknown" | <cause>} in offer order."""
    lines = ["07:51:53.570 --- port open", "07:51:55.255 --- WDT boot (wdt_reset.py rc=0)"]
    lines += [f"SELFTEST {suite} BOOT run={run}"] * boots
    lines += [
        "",
        "[usb logger: lost at most 2 lines since last confirmed report]",
        f"COEX run={run} direction=wifi_scan PASS elapsed_us=2414131 limit_us=10920000 reconnects=0",
        f"SELFTEST {suite} START run={run}",
        f"COEX loss_evidence run={run} interval=1 seq=161 tx_lost=true rx_lost=true tx_cause=tx_coex rx_cause=tx_coex terminal=failed end_us=3978477",
        f"COEX run={run} direction=wifi_udp_echo seq=0 arp_pending request_rc=0",
    ]
    counts = {"offered": 0, "delivered": 0, "unexplained": 0, "classified": 0}
    run_length = longest = 0
    for seq, outcome in outcomes.items():
        lines.append(f"COEX run={run} direction=wifi_udp_echo seq={seq} submission=submitted")
    for seq, outcome in outcomes.items():
        interval = seq // PROBES
        startup = interval in (0, 2) and seq % PROBES < 2
        direction = "startup_wifi_udp_echo" if startup else "wifi_udp_echo"
        shown = (0 if interval == 0 else 1) if startup else interval
        received = "15190938" if outcome == "delivered" else "null"
        lines.append(f"COEX run={run} direction={direction} interval={shown} seq={seq} offered_us=15171762 "
                     f"received_us={received} outcome={'delivered' if outcome == 'delivered' else 'lost'}")
        counts["offered"] += 1
        if outcome == "delivered":
            counts["delivered"] += 1
            run_length = 0
        else:
            lines.append(f"COEX loss_evidence run={run} interval={shown} direction={direction} seq={seq} cause={outcome}")
            if outcome == "unknown":
                counts["unexplained"] += 1
                run_length += 1
                longest = max(longest, run_length)
            else:
                counts["classified"] += 1
    lines.append(f"COEX run={run} direction=wifi_udp_echo interval=0 offered=21 received=20 in_window=20 late=0 lost=1 "
                 "timing_unknown=0 loss_burst=1 max_gap_us=885454 gap_limit_us=1000000 initial_latency_limit_us=1000000 "
                 "median_us=16362 p95_us=19176 max_us=19176")
    lines.append(f"SELFTEST {suite} wifi_udp_echo PASS run={run} interval=0 direction=wifi_udp_echo seq=2")
    lines.append(f"COEX peer_loss_evidence run={run} direction=tx seq=40 cause=tx_coex")
    lines += [line.format(run=run) for line in extra]
    fields = dict(counts, longest=longest, scheduled=len(sequences(suite)))
    if tally is not None:
        fields.update(tally)
    if tally is None or tally.get("present", True):
        first = "true" if config.ieee802154_first else "false"
        lines.append(
            f"COEX wifi_echo_tally run={fields.get('run', run)} isolation={config.isolation} start_order={config.start_order} "
            f"ieee802154_first={first} scheduled={fields['scheduled']} "
            f"offered={fields['offered']} delivered={fields['delivered']} unexplained={fields['unexplained']} "
            f"classified={fields['classified']} longest_unexplained_run={fields['longest']}")
    lines.append(f"COEX main_stack high_water_bytes=9000 total_bytes=24576 untouched_bytes=15576")
    if verdict == "DONE":
        lines.append(f"SELFTEST {suite} DONE run={run}")
    elif verdict == "FAIL":
        lines.append(f"COEX step=run reason=UnexplainedWifiOutage")
        lines.append(f"SELFTEST {suite} FAIL run={run} error=UnexplainedWifiOutage")
    return "\n".join(line if not line or line.startswith(("07:", "[usb")) else stamp(i) + line
                     for i, line in enumerate(lines)) + "\n"


def outcomes_for(suite, unknown=(), causes=None):
    result = {}
    for seq in sequences(suite):
        if seq in unknown:
            result[seq] = "unknown"
        elif causes and seq in causes:
            result[seq] = causes[seq]
        else:
            result[seq] = "delivered"
    return result


class LogParseTest(unittest.TestCase):
    config = Config("contended", "zbw", False)

    def parse(self, **kwargs):
        args = dict(suite=TRIPLE, run=19, config=self.config,
                    outcomes=outcomes_for(TRIPLE, unknown={47, 48, 100}, causes={101: "wifi_probe_arp_timeout"}))
        args.update(kwargs)
        return control.parse_log(synth_log(**args), "dut.log")

    def test_a_done_log_gives_its_counts_and_positions(self):
        parsed = self.parse()
        self.assertEqual((parsed.verdict, parsed.run, parsed.suite, parsed.scheduled), ("DONE", 19, TRIPLE, 138))
        self.assertEqual((parsed.n, parsed.k, parsed.unexplained), (137, 3, frozenset({47, 48, 100})))
        self.assertEqual(parsed.config, self.config)

    def test_final_verdict(self):
        self.assertEqual(self.parse(verdict="FAIL").verdict, "FAIL")
        self.assertIsNone(self.parse(verdict=None).verdict)
        self.assertEqual(self.parse(boots=1).verdict, "DONE")
        second_boot = self.parse(boots=2)
        self.assertIsNone(second_boot.verdict)
        self.assertEqual(second_boot.run, 19)
        # A failed attempt needs no tally and is not cross-checked.
        self.assertEqual(self.parse(verdict="FAIL", tally={"present": False, "offered": 1}).verdict, "FAIL")

    def test_a_tally_that_disagrees_with_the_lines_is_malformed(self):
        for change, pattern in (
            ({"offered": 137, "delivered": 133}, "offered"),
            ({"unexplained": 2, "classified": 2}, "unexplained"),
            ({"delivered": 133}, "not delivered"),
            ({"longest": 1}, "longest_unexplained_run"),
            ({"present": False}, "needs one wifi_echo_tally"),
            ({"run": 20}, "run tag"),
        ):
            with self.assertRaisesRegex(Malformed, pattern, msg=change):
                self.parse(tally=change)

    def test_ten_unexplained_losses_in_a_row_are_malformed_in_a_done_log(self):
        unknown = set(range(20, 23)) | set(range(46, 53))
        with self.assertRaisesRegex(Malformed, "longest_unexplained_run=10 in a DONE attempt"):
            self.parse(outcomes=outcomes_for(TRIPLE, unknown=unknown))
        self.assertEqual(self.parse(outcomes=outcomes_for(TRIPLE, unknown=unknown - {52})).k, 9)
        # A classified loss inside the run neither ends nor extends it.
        unknown = set(range(20, 23)) | set(range(47, 54))
        with self.assertRaisesRegex(Malformed, "longest_unexplained_run=10 in a DONE attempt"):
            self.parse(outcomes=outcomes_for(TRIPLE, unknown=unknown, causes={46: "wifi_probe_arp_timeout"}))

    def test_lines_without_a_cause_or_with_a_foreign_tag_are_malformed(self):
        text = synth_log(TRIPLE, 19, self.config, outcomes_for(TRIPLE, unknown={47, 60}))
        for seq in (47, 60):
            missing = "\n".join(line for line in text.splitlines() if f"wifi_udp_echo seq={seq} cause" not in line)
            with self.assertRaisesRegex(Malformed, "loss_evidence", msg=seq):
                control.parse_log(missing, "dut.log")
        with self.assertRaisesRegex(Malformed, "run tag 7"):
            self.parse(extra=["COEX peer_summary_request run=7 seq=240 attempt=1 terminal=acked response=true matching_unacked=0"])


class EndToEndTest(unittest.TestCase):
    def write_session(self, directory, suite, pairs, coex_unknown=lambda number: (), control_fail=(),
                      control_unknown=lambda number: ()):
        configs = rotation(suite)
        rows = ["pair,arm,log"]
        for number in range(1, pairs + 1):
            config = configs[(number - 1) % len(configs)]
            arms = []
            for arm, run, unknown in (("coex", 19, coex_unknown(number)), ("control", 45, control_unknown(number))):
                name = f"p{number:02d}-{arm}-dut.log"
                verdict = "FAIL" if arm == "control" and number in control_fail else "DONE"
                shown = config if arm == "coex" else control_config(config)
                with open(os.path.join(directory, name), "w", encoding="utf-8") as handle:
                    handle.write(synth_log(suite, run, shown, outcomes_for(suite, unknown=unknown), verdict=verdict))
                arms.append(f"{number},{arm},{name}")
            rows.extend(arms if number % 2 else arms[::-1])
        path = os.path.join(directory, "manifest.csv")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write("\n".join(rows) + "\n")
        return path

    def run_main(self, manifest):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = control.main([manifest])
        return code, out.getvalue(), err.getvalue()

    def test_exit_codes_over_synthetic_logs(self):
        with tempfile.TemporaryDirectory() as directory:
            code, out, _ = self.run_main(self.write_session(directory, TRIPLE, 15, lambda number: (60 + number,) if number % 3 == 0 else ()))
            self.assertEqual(code, 0, out)
            self.assertEqual(out.splitlines()[-1],
                             "WIFI-CONTROL verdict=PASS reason=none pairs=15 void=0 ignored=0 coex=5/2070 control=0/2070 "
                             "p_R=0.1317 p_D=0.9938")
        with tempfile.TemporaryDirectory() as directory:
            code, out, _ = self.run_main(self.write_session(directory, TRIPLE, 15, lambda number: (60,) if number <= 5 else ()))
            self.assertEqual(code, 1)
            self.assertIn("flagged seq=60 coex=5/15 control=0/15 m=5", out)
            self.assertIn("verdict=FAIL reason=determinism", out.splitlines()[-1])
        with tempfile.TemporaryDirectory() as directory:
            code, out, _ = self.run_main(self.write_session(directory, PAIR, 10))
            self.assertEqual(code, 2)
            self.assertIn("verdict=INCOMPLETE reason=sample pairs=10", out.splitlines()[-1])

    def test_malformed_input_exits_three_without_a_verdict(self):
        with tempfile.TemporaryDirectory() as directory:
            manifest = self.write_session(directory, PAIR, 2)
            with open(os.path.join(directory, "p01-coex-dut.log"), "a", encoding="utf-8") as handle:
                handle.write(synth_log(PAIR, 19, rotation(PAIR)[0], outcomes_for(PAIR)))
            code, out, err = self.run_main(manifest)
            self.assertEqual((code, out), (3, ""))
            self.assertIn("WIFI-CONTROL malformed:", err)
            with open(manifest, "a", encoding="utf-8") as handle:
                handle.write("3,coex,missing.log\n")
            self.assertEqual(self.run_main(manifest)[0], 3)

    def test_unreadable_input_exits_three_without_a_verdict(self):
        with tempfile.TemporaryDirectory() as directory:
            manifest = self.write_session(directory, PAIR, 2)
            with open(manifest, "rb") as handle:
                good = handle.read()
            for name, content in (("not UTF-8", good + b"3,coex,p\xff.log\n"),
                                  ("NUL in a log name", good + b"3,coex,p\x00.log\n"),
                                  ("NUL in a pair", good + b"3\x00,coex,p01-coex-dut.log\n"),
                                  ("a non-ASCII digit", good + "²,coex,p01-coex-dut.log\n".encode()),
                                  ("a log that is a directory", good + b"3,coex,.\n")):
                with open(manifest, "wb") as handle:
                    handle.write(content)
                code, out, err = self.run_main(manifest)
                self.assertEqual((code, out), (3, ""), name)
                self.assertIn("WIFI-CONTROL malformed:", err, name)
            for path in (os.path.join(directory, "absent.csv"), directory):
                code, out, err = self.run_main(path)
                self.assertEqual((code, out), (3, ""), path)
                self.assertIn("WIFI-CONTROL malformed:", err, path)

    def test_an_internal_error_exits_three_without_a_verdict(self):
        def broken(rows):
            raise ZeroDivisionError("division by zero")
        judge = control.judge
        control.judge = broken
        try:
            with tempfile.TemporaryDirectory() as directory:
                code, out, err = self.run_main(self.write_session(directory, PAIR, 2))
        finally:
            control.judge = judge
        self.assertEqual((code, out), (3, ""))
        self.assertIn("WIFI-CONTROL internal error:", err)
        self.assertIn("ZeroDivisionError", err)

    def test_usage_errors_exit_three_not_incomplete(self):
        script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "coex_wifi_control.py")
        for args in ([], ["a.csv", "b.csv"], ["--bogus", "a.csv"]):
            done = subprocess.run([sys.executable, script, *args], capture_output=True, text=True,
                                  env=dict(os.environ, NO_COLOR="1"))
            self.assertEqual((done.returncode, done.stdout), (3, ""), args)
            self.assertIn("usage:", done.stderr, args)

    def test_help_exits_zero_without_a_verdict(self):
        script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "coex_wifi_control.py")
        for flag in ("-h", "--help"):
            done = subprocess.run([sys.executable, script, flag], capture_output=True, text=True,
                                  env=dict(os.environ, NO_COLOR="1"))
            self.assertEqual((done.returncode, done.stderr), (0, ""), flag)
            self.assertTrue(done.stdout.startswith("usage:"), flag)
            self.assertNotIn("WIFI-CONTROL", done.stdout, flag)

    def test_more_than_a_thousand_losses_still_give_a_verdict(self):
        # Every other offer lost in both arms: k = 2070, where math.comb(k, j)
        # no longer converts to a float.
        alternate = sequences(TRIPLE)[::2]
        with tempfile.TemporaryDirectory() as directory:
            code, out, err = self.run_main(self.write_session(directory, TRIPLE, 15, lambda number: alternate,
                                                              control_unknown=lambda number: alternate))
            self.assertEqual(code, 0, err)
            self.assertTrue(out.splitlines()[-1].startswith(
                "WIFI-CONTROL verdict=PASS reason=none pairs=15 void=0 ignored=0 coex=1035/2070 control=1035/2070 p_R=1.0000"), out)


if __name__ == "__main__":
    unittest.main()
