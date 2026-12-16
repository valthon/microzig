#!/usr/bin/env python3
"""Judge a coexistence session's unexplained Wi-Fi echo loss against its
interleaved Wi-Fi-only control.

The rule is "Wi-Fi echo loss against a Wi-Fi-only control" in
docs/design/esp-ieee802154-coex.md. The input is a manifest of
``pair,arm,log`` rows in run order, ``arm`` either ``coex`` or ``control``.
A relative log path is read from the manifest's directory.

Exit status: 0 PASS, 1 FAIL, 2 INCOMPLETE, 3 malformed input, a usage error
or an internal error, with a message and no verdict line. ``-h`` or
``--help`` prints the usage to standard output and exits 0 with no verdict
line: a caller reads PASS from the verdict line, not from the status alone.
Standard library only.
"""

import argparse
import csv
import math
import os
import re
import sys
import traceback
from dataclasses import dataclass, field

# Session rule (esp-ieee802154-coex.md).
RATIO_MARGIN = 2.0
DIFFERENCE_MARGIN = 0.007
ALPHA_R = 0.05
ALPHA_D = 0.025
MIN_PAIRS = 15
MIN_N = 2000
VOID_LIMIT = 4
OUTAGE_RUN = 10
# A position the control loses more than this often is shared by both arms.
CONTROL_SHARED_LOSSES = 1

START_ORDERS = ("zwb", "zbw", "wzb", "wbz", "bzw", "bwz")


@dataclass(frozen=True)
class Image:
    name: str
    # Determinism check: coexistence losses at one position that flag it.
    m: int
    # The fields of a configuration that the rotation varies.
    fields: tuple
    configurations: frozenset


IMAGES = {
    "selftest_coex_wifi_ieee802154": Image(
        "pair",
        6,
        ("ieee802154_first",),
        frozenset((first,) for first in (False, True)),
    ),
    "selftest_coex_wifi_ble_ieee802154": Image(
        "triple",
        5,
        ("start_order",),
        frozenset((order,) for order in START_ORDERS),
    ),
}


class Malformed(Exception):
    """The input breaks a complete-attempt or session check."""


@dataclass(frozen=True)
class Config:
    isolation: str
    start_order: str
    ieee802154_first: bool

    def key(self, image):
        return tuple(getattr(self, name) for name in image.fields)

    def describe(self):
        first = "true" if self.ieee802154_first else "false"
        return (f"isolation={self.isolation} start_order={self.start_order} "
                f"ieee802154_first={first}")


@dataclass
class Attempt:
    source: str
    verdict: str = None  # "DONE", "FAIL" or None (no final verdict)
    suite: str = None
    run: int = None
    config: Config = None
    scheduled: int = None
    # delivered + unexplained: the scored offers less the classified losses.
    n: int = 0
    unexplained: frozenset = frozenset()

    @property
    def k(self):
        return len(self.unexplained)


# Log line formats, printed by coex_ieee802154.zig and coex_bench.zig.
BOOT = re.compile(r"SELFTEST (\S+) BOOT run=(\d+)")
VERDICT = re.compile(r"SELFTEST (\S+) (?:DONE run=(\d+)\s*$|FAIL run=(\d+) error=\S+)")
SUITE = re.compile(r"SELFTEST (\S+) ")
RUN_TAG = re.compile(r"\brun=(\d+)")
WIFI_DIRECTION = r"(?:startup_)?wifi_udp_echo"
OUTCOME = re.compile(
    r"COEX run=(\d+) direction=" + WIFI_DIRECTION +
    r" interval=\d+ seq=(\d+) offered_us=\d+ received_us=\S+ outcome=(delivered|late|lost)\s*$")
LOSS_EVIDENCE = re.compile(
    r"COEX loss_evidence run=(\d+) interval=\d+ direction=" + WIFI_DIRECTION + r" seq=(\d+) cause=(\S+)\s*$")
TALLY = re.compile(
    r"COEX wifi_echo_tally run=(?P<run>\d+) isolation=(?P<isolation>\S+) start_order=(?P<start_order>\S+) "
    r"ieee802154_first=(?P<first>true|false) scheduled=(?P<scheduled>\d+) "
    r"offered=(?P<offered>\d+) delivered=(?P<delivered>\d+) unexplained=(?P<unexplained>\d+) "
    r"classified=(?P<classified>\d+) longest_unexplained_run=(?P<longest>\d+)\s*$")


def tally_config(match):
    return Config(match["isolation"], match["start_order"], match["first"] == "true")


def parse_log(text, source="log"):
    """One attempt from its DUT log. Only a DONE attempt is checked whole."""
    lines = text.splitlines()
    attempt = Attempt(source)
    for line in lines:
        suite = SUITE.search(line)
        if suite:
            attempt.suite = suite.group(1)
            break
    boots = sum(1 for line in lines if BOOT.search(line))
    verdicts = [match for match in map(VERDICT.search, lines) if match]
    tallies = [match for match in map(TALLY.search, lines) if match]
    if verdicts and boots <= 1:
        last = verdicts[-1]
        attempt.verdict = "DONE" if last.group(2) is not None else "FAIL"
        attempt.run = int(last.group(2) or last.group(3))
    if len(tallies) == 1:
        attempt.config = tally_config(tallies[0])
        if attempt.run is None:
            attempt.run = int(tallies[0]["run"])
    if attempt.run is None:
        tags = {int(match.group(1)) for line in lines for match in RUN_TAG.finditer(line)}
        if len(tags) == 1:
            attempt.run = tags.pop()
    if attempt.verdict != "DONE":
        return attempt

    if len(tallies) != 1:
        raise Malformed(f"{source}: a DONE attempt needs one wifi_echo_tally, found {len(tallies)}")
    tally = tallies[0]
    run = int(tally["run"])
    for number, line in enumerate(lines, 1):
        for match in RUN_TAG.finditer(line):
            if int(match.group(1)) != run:
                raise Malformed(f"{source}:{number}: run tag {match.group(1)}, the tally's is {run}")

    outcomes = {}
    for line in lines:
        match = OUTCOME.search(line)
        if match:
            seq = int(match.group(2))
            if seq in outcomes:
                raise Malformed(f"{source}: two Wi-Fi outcome lines for seq {seq}")
            outcomes[seq] = match.group(3)
    causes = {}
    for line in lines:
        match = LOSS_EVIDENCE.search(line)
        if match:
            seq = int(match.group(2))
            if seq in causes:
                raise Malformed(f"{source}: two Wi-Fi loss_evidence lines for seq {seq}")
            causes[seq] = match.group(3)
    lost = {seq for seq, outcome in outcomes.items() if outcome == "lost"}
    if set(causes) != lost:
        raise Malformed(f"{source}: Wi-Fi loss_evidence sequences {sorted(set(causes) ^ lost)} "
                        "do not match the lost outcomes")
    unexplained = frozenset(seq for seq, cause in causes.items() if cause == "unknown")

    longest = run_length = 0
    for seq in sorted(outcomes):
        if seq in unexplained:
            run_length += 1
            longest = max(longest, run_length)
        elif seq not in lost:
            run_length = 0

    counted = {
        "offered": len(outcomes),
        "delivered": len(outcomes) - len(lost),
        "unexplained": len(unexplained),
        "classified": len(lost) - len(unexplained),
        "longest": longest,
    }
    offered = int(tally["offered"])
    if offered != int(tally["delivered"]) + int(tally["unexplained"]) + int(tally["classified"]):
        raise Malformed(f"{source}: tally offered={offered} is not delivered + unexplained + classified")
    for name, value in counted.items():
        if int(tally[name]) != value:
            label = "longest_unexplained_run" if name == "longest" else name
            raise Malformed(f"{source}: tally {label}={tally[name]}, the log's lines give {value}")
    if longest >= OUTAGE_RUN:
        raise Malformed(f"{source}: longest_unexplained_run={longest} in a DONE attempt")

    attempt.scheduled = int(tally["scheduled"])
    attempt.n = counted["delivered"] + counted["unexplained"]
    attempt.unexplained = unexplained
    return attempt


# Statistics, under the null boundaries of the rule.

def ratio_p(kx, nx, kc, nc, margin=RATIO_MARGIN):
    """Test R: exact conditional test of p_x <= margin * p_c.

    Past about 1030 losses C(k, j) no longer fits in a float, so the tail
    is summed relative to its largest term, whose logarithm comes from the
    exact C(k, j); the other terms follow by their ratios to it."""
    k = kx + kc
    if k == 0:
        return 1.0
    pi0 = margin * nx / (margin * nx + nc)
    if pi0 in (0.0, 1.0):
        return 1.0 if kx == 0 or pi0 == 1.0 else 0.0
    odds = pi0 / (1 - pi0)
    top = min(k, max(kx, math.floor((k + 1) * pi0)))
    log_top = math.log(math.comb(k, top)) + top * math.log(pi0) + (k - top) * math.log1p(-pi0)
    relative = [1.0]
    term = 1.0
    for j in range(top, kx, -1):
        term *= j / ((k - j + 1) * odds)
        relative.append(term)
    term = 1.0
    for j in range(top, k):
        term *= (k - j) * odds / (j + 1)
        relative.append(term)
    return min(1.0, math.exp(log_top) * math.fsum(relative))


def restricted_rates(kx, nx, kc, nc, d=DIFFERENCE_MARGIN):
    """Farrington-Manning maximum-likelihood rates under p_x - p_c = d, in
    closed form (Farrington and Manning, Statistics in Medicine 9:1447, 1990)."""
    p1, p2 = kx / nx, kc / nc
    theta = nc / nx
    a = 1 + theta
    b = -(1 + theta + p1 + theta * p2 + d * (theta + 2))
    c = d * d + d * (2 * p1 + theta + 1) + p1 + theta * p2
    e = -p1 * d * (1 + d)
    v = b ** 3 / (27 * a ** 3) - b * c / (6 * a ** 2) + e / (2 * a)
    u = math.copysign(1.0, v) * math.sqrt(max(b * b / (9 * a * a) - c / (3 * a), 0.0))
    if u == 0:
        px = -b / (3 * a)
    else:
        w = (math.pi + math.acos(max(-1.0, min(1.0, v / u ** 3)))) / 3
        px = 2 * u * math.cos(w) - b / (3 * a)
    return px, px - d


def difference_test(kx, nx, kc, nc, d=DIFFERENCE_MARGIN):
    """Test D: one-sided Farrington-Manning score test of p_x - p_c <= d.
    Returns (z, p_D)."""
    px, pc = restricted_rates(kx, nx, kc, nc, d)
    variance = px * (1 - px) / nx + pc * (1 - pc) / nc
    excess = kx / nx - kc / nc - d
    if variance <= 0:
        z = math.copysign(math.inf, excess) if excess else 0.0
    else:
        z = excess / math.sqrt(variance)
    return z, 0.5 * math.erfc(z / math.sqrt(2))


def rates_reject(kx, nx, kc, nc):
    """True when both R and D reject: coexistence loses clearly more."""
    return difference_test(kx, nx, kc, nc)[1] < ALPHA_D and ratio_p(kx, nx, kc, nc) < ALPHA_R


# Session.

@dataclass
class Occurrence:
    pair: int
    coex: Attempt
    control: Attempt

    @property
    def void(self):
        return self.control.verdict != "DONE"

    @property
    def complete(self):
        return self.coex.verdict == "DONE" and self.control.verdict == "DONE"


@dataclass
class Result:
    verdict: str
    reason: str
    pairs: int = 0
    void: int = 0
    ignored: int = 0
    kx: int = 0
    nx: int = 0
    kc: int = 0
    nc: int = 0
    pi0: float = None
    p_r: float = None
    z: float = None
    p_d: float = None
    flagged: list = field(default_factory=list)
    shared: list = field(default_factory=list)
    report: list = field(default_factory=list)

    @property
    def exit_code(self):
        return {"PASS": 0, "FAIL": 1, "INCOMPLETE": 2}[self.verdict]

    def line(self):
        def p(value):
            return "na" if value is None else f"{value:.4f}"
        return (f"WIFI-CONTROL verdict={self.verdict} reason={self.reason} pairs={self.pairs} "
                f"void={self.void} ignored={self.ignored} coex={self.kx}/{self.nx} "
                f"control={self.kc}/{self.nc} p_R={p(self.p_r)} p_D={p(self.p_d)}")


def occurrences(rows):
    """Group the manifest rows into pair occurrences and check their order."""
    if len(rows) % 2:
        raise Malformed(f"{len(rows)} rows do not form whole pairs")
    result = []
    for index in range(0, len(rows), 2):
        (pair, first_arm, first), (other_pair, second_arm, second) = rows[index], rows[index + 1]
        if pair != other_pair:
            raise Malformed(f"rows {index + 1} and {index + 2} name pairs {pair} and {other_pair}")
        expected = ("coex", "control") if pair % 2 else ("control", "coex")
        if (first_arm, second_arm) != expected:
            raise Malformed(f"pair {pair} runs {first_arm} then {second_arm}, its order is {' then '.join(expected)}")
        coex, control = (first, second) if first_arm == "coex" else (second, first)
        previous = result[-1] if result else None
        if previous is None:
            if pair != 1:
                raise Malformed(f"the session starts with pair {pair}, not pair 1")
        elif previous.void and pair != previous.pair:
            raise Malformed(f"void pair {previous.pair} is followed by pair {pair}, not by its rerun")
        elif not previous.void and pair != previous.pair + 1:
            raise Malformed(f"pair {previous.pair} is followed by pair {pair}")
        result.append(Occurrence(pair, coex, control))
    return result


def check_session(occurrences_, image_hint=None):
    """The session checks. Returns the image."""
    attempts = [(arm, attempt) for occurrence in occurrences_
                for arm, attempt in (("coex", occurrence.coex), ("control", occurrence.control))]
    suites = {attempt.suite for _, attempt in attempts if attempt.suite is not None}
    if len(suites) != 1:
        raise Malformed(f"the logs name suites {sorted(suites)}, a session has one")
    suite = suites.pop()
    if suite not in IMAGES:
        raise Malformed(f"{suite} does not offer Wi-Fi echoes under the control comparison")
    image = IMAGES[suite]

    tags = {"coex": set(), "control": set()}
    for arm, attempt in attempts:
        if attempt.run is not None:
            tags[arm].add(attempt.run)
    for arm, found in tags.items():
        if len(found) > 1:
            raise Malformed(f"{arm} logs carry run tags {sorted(found)}, an arm has one")
    if tags["coex"] & tags["control"]:
        raise Malformed(f"coexistence and control logs share run tag {min(tags['coex'] & tags['control'])}")

    scheduled = {attempt.scheduled for _, attempt in attempts if attempt.verdict == "DONE"}
    if len(scheduled) > 1:
        raise Malformed(f"complete attempts schedule {sorted(scheduled)} Wi-Fi offers, a session has one count")

    configurations = {}
    for occurrence in occurrences_:
        coex, control = occurrence.coex.config, occurrence.control.config
        if coex is not None:
            if coex.isolation != "contended":
                raise Malformed(f"{occurrence.coex.source}: coexistence attempt has isolation={coex.isolation}")
            if coex.key(image) not in image.configurations:
                raise Malformed(f"{occurrence.coex.source}: {coex.describe()} is not a configuration of the {image.name} image")
        if control is not None and control.isolation != "wifi_only":
            raise Malformed(f"{occurrence.control.source}: control attempt has isolation={control.isolation}")
        known = configurations.setdefault(occurrence.pair, {})
        for arm, config in (("coex", coex), ("control", control)):
            if config is None:
                continue
            if known.setdefault(arm, config) != config:
                raise Malformed(f"pair {occurrence.pair} runs {arm} as {known[arm].describe()} and as {config.describe()}")
    return image


def judge(rows):
    """The verdict over manifest rows of (pair, arm, Attempt) in run order."""
    session = occurrences(rows)
    image = check_session(session)
    result = Result("INCOMPLETE", "sample")

    used = []
    voids = 0
    stop = None
    covered = set()
    nx = nc = 0
    for index, occurrence in enumerate(session):
        if occurrence.void:
            voids += 1
            if voids == VOID_LIMIT:
                stop = index
                break
            continue
        if not occurrence.complete:
            continue
        used.append(occurrence)
        nx += occurrence.coex.n
        nc += occurrence.control.n
        covered.add(occurrence.coex.config.key(image))
        if len(used) >= MIN_PAIRS and nx >= MIN_N and nc >= MIN_N and covered >= image.configurations:
            stop = index
            break
    counted = session if stop is None else session[:stop + 1]
    result.pairs = len(used)
    result.void = sum(1 for occurrence in counted if occurrence.void)
    result.ignored = len(session) - len(counted)

    for index, occurrence in enumerate(session):
        state = ("ignored" if index >= len(counted) else "void" if occurrence.void
                 else "used" if occurrence in used else "coexistence failed")
        config = occurrence.coex.config or occurrence.control.config
        result.report.append(f"pair {occurrence.pair} {state} "
                             f"coex={occurrence.coex.verdict or 'no-verdict'} "
                             f"control={occurrence.control.verdict or 'no-verdict'} "
                             f"{config.describe() if config else 'configuration unknown'}")

    result.kx = sum(occurrence.coex.k for occurrence in used)
    result.kc = sum(occurrence.control.k for occurrence in used)
    result.nx, result.nc = nx, nc
    if nx and nc:
        result.pi0 = RATIO_MARGIN * nx / (RATIO_MARGIN * nx + nc)
        result.p_r = ratio_p(result.kx, nx, result.kc, nc)
        result.z, result.p_d = difference_test(result.kx, nx, result.kc, nc)
        result.report.append(f"coex {result.kx}/{nx} = {100 * result.kx / nx:.3f}%  "
                             f"control {result.kc}/{nc} = {100 * result.kc / nc:.3f}%")
        result.report.append(f"pi0={result.pi0:.4f} p_R={result.p_r:.4f} z={result.z:.3f} p_D={result.p_d:.4f}")

    positions = sorted(set().union(*(occurrence.coex.unexplained | occurrence.control.unexplained for occurrence in used)))
    for seq in positions:
        coex = sum(seq in occurrence.coex.unexplained for occurrence in used)
        control = sum(seq in occurrence.control.unexplained for occurrence in used)
        if coex >= image.m:
            (result.flagged if control <= CONTROL_SHARED_LOSSES else result.shared).append((seq, coex, control))
    for name, entries in (("flagged", result.flagged), ("shared", result.shared)):
        for seq, coex, control in entries:
            result.report.append(f"{name} seq={seq} coex={coex}/{len(used)} control={control}/{len(used)} m={image.m}")

    if any(occurrence.coex.verdict != "DONE" for occurrence in session):
        result.verdict, result.reason = "FAIL", "attempt"
    elif voids >= VOID_LIMIT:
        result.verdict, result.reason = "INCOMPLETE", "voids"
    elif stop is None:
        result.verdict, result.reason = "INCOMPLETE", "sample"
    elif rates_reject(result.kx, nx, result.kc, nc):
        result.verdict, result.reason = "FAIL", "rate"
    elif result.flagged:
        result.verdict, result.reason = "FAIL", "determinism"
    else:
        result.verdict, result.reason = "PASS", "none"
    return result


def read_manifest(path):
    base = os.path.dirname(os.path.abspath(path))
    try:
        with open(path, newline="", encoding="utf-8") as handle:
            lines = list(csv.reader(handle))
    except (OSError, UnicodeDecodeError, csv.Error) as err:
        raise Malformed(f"{path}: {err}") from err
    rows = []
    for number, row in enumerate(lines, 1):
        if not row or not "".join(row).strip() or row[0].lstrip().startswith("#"):
            continue
        if [cell.strip() for cell in row] == ["pair", "arm", "log"]:
            continue
        if len(row) != 3:
            raise Malformed(f"{path}:{number}: expected pair,arm,log")
        pair, arm, log = (cell.strip() for cell in row)
        if not (pair.isascii() and pair.isdigit()) or int(pair) < 1:
            raise Malformed(f"{path}:{number}: pair {pair!r} is not a positive number")
        if arm not in ("coex", "control"):
            raise Malformed(f"{path}:{number}: arm {arm!r} is neither coex nor control")
        log_path = log if os.path.isabs(log) else os.path.join(base, log)
        if "\0" in log_path:
            raise Malformed(f"{path}:{number}: log path {log!r} contains a NUL")
        try:
            with open(log_path, encoding="utf-8", errors="replace") as log_file:
                text = log_file.read()
        except OSError as err:
            raise Malformed(f"{path}:{number}: {err}") from err
        rows.append((int(pair), arm, parse_log(text, log)))
    if not rows:
        raise Malformed(f"{path}: no rows")
    return rows


class Parser(argparse.ArgumentParser):
    """Usage errors exit 3: argparse's own 2 is INCOMPLETE here."""

    def error(self, message):
        self.print_usage(sys.stderr)
        self.exit(3, f"{self.prog}: error: {message}\n")


def main(argv=None):
    parser = Parser(description=__doc__.split("\n\n")[0].replace("\n", " "))
    parser.add_argument("manifest", help="CSV of pair,arm,log rows in run order")
    args = parser.parse_args(argv)
    try:
        result = judge(read_manifest(args.manifest))
    except Malformed as err:
        print(f"WIFI-CONTROL malformed: {err}", file=sys.stderr)
        return 3
    except Exception:
        # Exit 1 is FAIL: an uncaught exception must not read as a verdict.
        print("WIFI-CONTROL internal error:", file=sys.stderr)
        traceback.print_exc()
        return 3
    for line in result.report:
        print(line)
    print(result.line())
    return result.exit_code


if __name__ == "__main__":
    sys.exit(main())
