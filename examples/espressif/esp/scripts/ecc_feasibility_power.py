#!/usr/bin/env python3
"""What the ECC feasibility mode's timing tests can see at their pair counts, from measured runs.

docs/design/esp-ecc-blinding.md, Evidence, G3 "Pair count" and F2's control, cite this script's
output. Its inputs are lines of the XIAO ESP32-C6 runs: bench #17 (256 pairs per step) and run A
of bench #18 (16,640 pairs per G3 series).

A positive control adds `delta` cycles when bit 0 of k is set: always on the fixed side, on about
half of the random side. Fixed minus random is then about delta/2, and the random side gains the
variance of a coin of delta/2, delta^2/4. With V the sum of the two sides' base variances,
Welch's first-order t after n pairs is about

    E[t] = (delta/2) / sqrt((V + delta^2/4) / n)

G3. The noise behind G3 is not one that makes t vary by 1 about E[t]. Bench #17's G3 base series
was, by inference (BASE_LONG below), flat but for one 1,124-cycle sample in 512. Under such
noise a side with no long sample has no spread at all, and a control's t swings between the value
a flat side gives and the value one long sample gives. So this script does not fit V by least
squares; it simulates the control under a model of that noise (every sample the same cycles,
plus `OUTLIER` cycles with probability q), exactly from the counts of each kind of sample, and:
  1. prints the spread of t at bench #17's 256 pairs, at #17's inferred outlier rate;
  2. finds the outlier rates under which #17's runs are likely: its seven control steps (each
     detected or not, as on the chip) and its base series (one long sample in 512 as inferred, a
     binomial count), with the interval where the joint log-likelihood is within 1.92 of its best;
  3. prints the detection rate at G3's 16,640 pairs over that interval, raw and cropped. The
     cropped rate follows from the model's construction: its crop drops exactly the long samples,
     so the cropped sides are flat but for the delay's coin and no measured noise is left in them;
  4. reads run A of bench #18: from its first control step's t, the base variance the step had.
No power figure follows from #17: over the outlier rates its runs allow, the raw t's detection
rate at 9 cycles ranges from near certain to small. Run A measured the count's result directly.

F2. Bench #17's F2 control steps are fitted as before: least squares of E[t] to the steps, each t
taken to vary by 1 about E[t]. That assumption is not tested here; F2's whole-call samples spread
over thousands of cycles, unlike G3's, but #17 printed no per-sample spread to check it against.

    python3 ecc_feasibility_power.py
"""

import math
import random

THRESHOLD = 4.5
Z95 = 1.645
STEP_PAIRS = 256
G3_PAIRS = 16640
CROP_PERCENTILE = 90
TRIALS = 4000
SEED = 17

# Bench #17, G3 control: injected cycles and t1 at each step; only the last (69 cycles) detected.
G3_STEPS = [(4, 1.77), (9, 2.17), (9, 1.33), (13, 2.02), (21, 1.07), (37, 3.75), (69, 7.21)]
G3_DETECTED = [False, False, False, False, False, False, True]
# Bench #17, G3 base, inferred: the run printed no count, only `t1=-1.00 t2=-1.00
# fixed_max_cycles=667458 random_max_cycles=668582` and `cost prepare n=512 mean_cycles=667460`.
# Against a flat side, j long samples among 256 give |t1| = sqrt(j * 255 / (256 - j)): exactly 1
# for j = 1, 1.417 for j = 2. One long sample of 1,124 cycles in 512 gives a mean of 667,460.2,
# which the image's integer mean floors to 667,460; two would give 667,462. So: the fixed side's
# 256 samples all 667,458 cycles, the random side's equal but for one sample at 668,582.
OUTLIER = 668_582 - 667_458
BASE_SAMPLES = 2 * STEP_PAIRS
BASE_LONG = 1
Q17 = BASE_LONG / BASE_SAMPLES
# Bench #18 run A, the first G3 control step: 1 cycle requested, 4 injected, 16,640 pairs.
RUN_A = {"injected": 4, "t1": 112.34, "t2": -2.81, "cropped_t1": 129.84, "cropped_t2": -9844.91}
# Bench #17, F2 control: delay cycles and t1 at each step.
F2_STEPS = [(64, -1.98), (128, -1.40), (256, 0.04), (512, -0.35), (1024, 1.23), (2048, 1.23), (4096, 2.18), (8192, 2.07), (16384, 7.78)]
F2_TARGET = 4096  # cycles


def expected_t(delta, v, n):
    return (delta / 2) / math.sqrt((v + delta * delta / 4) / n)


# ---- G3: the control under outlier noise, from counts ----

def moments(kinds):
    """(n, mean, sum of squared deviations) of the samples, and of their squared deviations
    (dudect's second order), from (value, count) pairs."""
    kinds = [(v, c) for v, c in kinds if c]
    n = sum(c for _, c in kinds)
    mean = sum(v * c for v, c in kinds) / n
    m2 = sum(c * (v - mean) ** 2 for v, c in kinds)
    squares = [((v - mean) ** 2, c) for v, c in kinds]
    mean2 = m2 / n
    return (n, mean, m2), (n, mean2, sum(c * (d - mean2) ** 2 for d, c in squares))


def welch(a, b):
    """Welch's t as the image computes it: sides without spread compare their means exactly."""
    (na, ma, sa), (nb, mb, sb) = a, b
    error = sa / ((na - 1) * na) + sb / ((nb - 1) * nb)
    if error == 0:
        return 0.0 if ma == mb else math.copysign(math.inf, ma - mb)
    return (ma - mb) / math.sqrt(error)


def control(n, delta, q, rng):
    """One control series: raw (t1, t2) and cropped (t1, t2). The crop keeps samples at or below
    the 90th percentile of the calibration batch; with long samples under a tenth of it that is
    the delayed value, so the crop drops exactly the long samples."""
    fixed_long = rng.binomialvariate(n, q)
    delayed = rng.binomialvariate(n, 0.5)
    delayed_long = rng.binomialvariate(delayed, q)
    plain_long = rng.binomialvariate(n - delayed, q)
    fixed = [(delta, n - fixed_long), (delta + OUTLIER, fixed_long)]
    rand = [(delta, delayed - delayed_long), (delta + OUTLIER, delayed_long), (0, n - delayed - plain_long), (OUTLIER, plain_long)]
    (f1, f2), (r1, r2) = moments(fixed), moments(rand)
    raw = (welch(f1, r1), welch(f2, r2))
    (cf1, cf2), (cr1, cr2) = moments(fixed[:1]), moments([rand[0], rand[2]])
    return raw, (welch(cf1, cr1), welch(cf2, cr2))


def detects(ts):
    return abs(ts[0]) >= THRESHOLD or abs(ts[1]) >= THRESHOLD


def base_loglik(q):
    """log P(X = BASE_LONG) for X ~ Binomial(BASE_SAMPLES, q): bench #17's base series printed no
    count; BASE_LONG is inferred from its t and mean (above)."""
    k, n = BASE_LONG, BASE_SAMPLES
    return math.log(math.comb(n, k)) + k * math.log(q) + (n - k) * math.log1p(-q)


def rates(n, delta, q, rng):
    raw_hits = cropped_hits = 0
    t1s = []
    for _ in range(TRIALS):
        raw, cropped = control(n, delta, q, rng)
        raw_hits += detects(raw)
        cropped_hits += detects(cropped)
        t1s.append(raw[0])
    finite = [t for t in t1s if math.isfinite(t)]
    mean = sum(finite) / len(finite)
    sd = math.sqrt(sum((t - mean) ** 2 for t in finite) / len(finite))
    return raw_hits / TRIALS, cropped_hits / TRIALS, mean, sd


def g3():
    rng = random.Random(SEED)
    print(f"g3: noise model: flat, plus {OUTLIER} cycles with probability q per sample; "
          f"{TRIALS} simulated series per figure, seed {SEED}")
    print(f"g3 1. bench #17's base: q = 1/{1 / Q17:.0f}; at {STEP_PAIRS} pairs the raw t1 of each step:")
    for delta, t in G3_STEPS:
        raw, _, mean, sd = rates(STEP_PAIRS, delta, Q17, rng)
        print(f"g3      delta={delta} measured t1={t} simulated mean={mean:.2f} sd={sd:.2f} detects={raw:.3f}")
    print(f"g3 2. outlier rates under which #17's runs are likely: its steps (only 69 cycles detected)"
          f" and its base ({BASE_LONG} long sample in {BASE_SAMPLES}):")
    grid = [2 ** (-k / 4) for k in range(4 * 4, 4 * 10 + 1)]
    fits = []
    for q in grid:
        steps = 0.0
        for (delta, _), hit in zip(G3_STEPS, G3_DETECTED):
            raw, _, _, _ = rates(STEP_PAIRS, delta, q, rng)
            steps += math.log(max(raw if hit else 1 - raw, 1 / TRIALS))
        base = base_loglik(q)
        fits.append((steps + base, q))
        print(f"g3      q=1/{1 / q:.0f} log-likelihood={steps + base:.2f} (steps {steps:.2f}, base {base:.2f})")
    best = max(fits)[0]
    allowed = [q for loglik, q in fits if loglik >= best - 1.92]
    print(f"g3      interval (within 1.92 of the best): q = 1/{1 / max(allowed):.0f} to 1/{1 / min(allowed):.0f}")
    print(f"g3 3. at {G3_PAIRS} pairs over that interval, detection rate raw (cropped; the model's crop drops"
          f" exactly its long samples, so the cropped rate follows from the model, not from a measurement):")
    for q in sorted(allowed):
        cells = []
        for delta in (4, 9, 13):
            raw, cropped, _, _ = rates(G3_PAIRS, delta, q, rng)
            cells.append(f"delta={delta} {raw:.3f} ({cropped:.3f})")
        print(f"g3      q=1/{1 / q:.0f}: " + "  ".join(cells))
    print(f"g3 4. bench #18 run A, first control step at {G3_PAIRS} pairs, {RUN_A['injected']} cycles:")
    delta = RUN_A["injected"]
    for name in ("t1", "cropped_t1"):
        total = G3_PAIRS * (delta / 2 / RUN_A[name]) ** 2
        print(f"g3      {name}={RUN_A[name]}: the two sides' variances sum to {total:.2f} cycles^2, "
              f"{total - delta * delta / 4:.2f} beyond the delay's own {delta * delta / 4:.0f} (if p = 1/2)")
    # A flat base: the fixed side all at base + delta, the random side at base + delta on a share p
    # of its samples. Then t1 = sqrt(n (1 - p) / p) and t2 = -sqrt(n p (1 - p)) / |1 - 2p|, neither
    # depending on delta; t2 grows without bound as p nears 1/2.
    p_t1 = 1 / (1 + RUN_A["cropped_t1"] ** 2 / G3_PAIRS)
    gap = math.sqrt(G3_PAIRS) * 0.5 / abs(RUN_A["cropped_t2"])  # |1 - 2p|, p(1 - p) ~ 1/4
    print(f"g3      a flat base: cropped t1 = sqrt(n (1 - p) / p) and t2 = -sqrt(n p (1 - p)) / |1 - 2p|, with p the random"
          f" side's share delayed, whatever delta is")
    print(f"g3      cropped_t1={RUN_A['cropped_t1']} gives p = {p_t1:.4f}; cropped_t2={RUN_A['cropped_t2']} gives"
          f" p = {(1 - gap) / 2:.4f} or {(1 + gap) / 2:.4f}: one p fits both, as a flat base predicts")


# ---- F2: least squares, each t of unit variance (assumed) ----

def power(delta, v, n):
    return 0.5 * (1 + math.erf((expected_t(delta, v, n) - THRESHOLD) / math.sqrt(2)))


def residual(steps, v):
    return sum((t - expected_t(d, v, STEP_PAIRS)) ** 2 for d, t in steps)


def fit(steps, low, high):
    """V minimising the residual on a log grid, and its 1-sigma and 95% intervals."""
    grid = [low * (high / low) ** (i / 20000) for i in range(20001)]
    values = [(residual(steps, v), v) for v in grid]
    best, v_best = min(values)
    inside = lambda limit: [v for r, v in values if r <= best + limit]
    one, ninety_five = inside(1.0), inside(3.84)
    return v_best, (min(one), max(one)), (min(ninety_five), max(ninety_five))


def pairs_for(delta, v):
    need = (THRESHOLD + Z95) ** 2 * (v + delta * delta / 4) / (delta / 2) ** 2
    return need, 256 * math.ceil(need / 256)


def f2():
    v, one, ninety_five = fit(F2_STEPS, 1e6, 1e10)
    print(f"f2: fitted V={v:.4g} cycles^2, 1-sigma {one[0]:.4g}..{one[1]:.4g}, 95% {ninety_five[0]:.4g}..{ninety_five[1]:.4g}"
          " (each t taken to vary by 1 about E[t]: assumed, not tested)")
    design = ninety_five[1]
    need, chosen = pairs_for(F2_TARGET, design)
    print(f"f2: target {F2_TARGET} cycles at V={design:.4g}: E[t] = 4.5 + 1.645 needs {need:.0f} pairs; chosen {chosen}")
    for delta in sorted({d for d, _ in F2_STEPS} | {F2_TARGET}):
        print(f"f2:   delta={delta} E[t]={expected_t(delta, design, chosen):.2f} power={power(delta, design, chosen):.3f}"
              f" (fitted V: E[t]={expected_t(delta, v, chosen):.2f} power={power(delta, v, chosen):.3f})")


if __name__ == "__main__":
    g3()
    f2()
