"""Decoder v2 reference model (final). CWDecoder.swift mirrors this file.

Front end — a 51-channel filterbank (250-1250 Hz, 20 Hz apart, 4th-order Butterworth, 100 Hz) used to
*find* signals and to measure the noise floor; it is not what gets decoded.

Selection — per channel, over 2.5 s: activity = p90 - p15 of the (10 ms smoothed, noise-referenced)
level. Candidates are local peaks clearly above the typical channel. The preferred pitch (the radio's
CW pitch, or a click) wins: anything within ±60 Hz is chosen at once and kept between overs; other
signals are used only when nothing is on the pitch. A candidate must persist 0.3 s.
The exact tone comes from a 16k-point FFT of the last 1.5 s (0.5 Hz bins); AFC re-measures each second.
On a change of station the last 1.5 s of audio is replayed so nothing is lost.

Detection — two detectors run on the chosen tone all the time:
  sensitive: 2 one-pole low-pass (100 Hz), absolute level. Best on weak signals on an open band.
  robust:    4th-order Butterworth (70 Hz), level divided by the noise reference (median over 20 ms
             of the 40th percentile of quiet in-passband channels), key-up debounce 0.3 dit.
             Survives AGC pumping from a strong neighbour and the radio's narrow CW filter.
The robust one is used when the passband is narrow (<60 % of the bank) or another strong signal is
more than 150 Hz away; otherwise the sensitive one. Switching happens only between overs.

Timing — level tracker + noise gate (v1), dit grid search, boundaries adapted to the sender.
"""
import numpy as np
from scipy.signal import lfilter, butter, sosfilt
from decoder_timing import Timing

FS = 8000
HOP = 16
DT = HOP / FS


class Path:
    """One detector: filter at the target tone + level tracker + gate. Emits intervals."""

    def __init__(self, robust):
        self.robust = robust
        self.sos = butter(4, 70 / 2, fs=FS, output='sos') if robust else None
        self.alpha = 1 - np.exp(-2 * np.pi * 50 / FS)
        self.reset()

    def reset(self):
        self.phase = 0.0
        self.zi = np.zeros((2, 2), complex) if self.robust else None
        self.izi = [np.zeros(1, complex), np.zeros(1, complex)]
        self.acc = np.zeros(0)
        self.lo = self.hi = self.npk = None; self.settle = 0
        self.state = False; self.run = 0; self.since_mark = 0; self.mark_peak = -999; self.off_run = 0
        self.Lh = []; self.Lsm = []

    def filter(self, x, tone):
        n = np.arange(1, len(x) + 1); w = 2 * np.pi * tone / FS
        ph = self.phase + w * n; self.phase = ph[-1] % (2 * np.pi)
        z = x * np.exp(-1j * ph)
        if self.robust:
            z, self.zi = sosfilt(self.sos, z, zi=self.zi)
        else:
            a = self.alpha
            z, self.izi[0] = lfilter([a], [1, -(1 - a)], z, zi=self.izi[0])
            z, self.izi[1] = lfilter([a], [1, -(1 - a)], z, zi=self.izi[1])
        self.acc = np.concatenate([self.acc, np.abs(z) ** 2])
        out = []
        while len(self.acc) >= HOP:
            out.append(self.acc[:HOP].mean()); self.acc = self.acc[HOP:]
        return out

    def level(self, pw, ref, unit, sink):
        """sink(is_mark, seconds) for finished intervals, sink(None, gap_so_far) while in a gap."""
        zdb = 10 * np.log10((pw / ref if (self.robust and getattr(self, 'normalise', True)) else pw) + 1e-20)
        u = unit
        k = int(round(min(0.012, max(0.002, 0.25 * u)) / DT))
        self.Lsm = (self.Lsm + [10 ** (zdb / 10)])[-max(1, k):]
        L = 10 * np.log10(np.mean(self.Lsm[-k:]))
        self.Lh = (self.Lh + [L])[-5:]
        Ls = min(self.Lh)
        self.settle += 1
        if self.settle <= 25:
            self.lo = L if self.lo is None else self.lo + (L - self.lo) / self.settle
            self.hi = self.lo + 3; self.npk = self.lo + 6
            return
        span = self.hi - self.lo
        Ahi = 10 ** (self.hi / 20); Alo = 10 ** (self.lo / 20); A = 10 ** (L / 20)
        mid = Alo + 0.5 * (Ahi - Alo); h = 0.1 * (Ahi - Alo)
        on = self.state
        if self.hi < self.npk + (1 if self.state else 3) + getattr(self, 'extra_gate', 0.0) or span < 6: on = False
        elif A > mid + h: on = True
        elif A < mid - h: on = False
        if on:
            self.hi += 0.3 * (Ls - self.hi) if Ls > self.hi else 0.02 * (L - self.hi)
            self.since_mark = 0; self.mark_peak = max(self.mark_peak, Ls)
        else:
            self.lo += 0.02 * (L - self.lo)
            self.npk += 0.01 if Ls > self.npk else -0.0002
            self.npk = min(max(self.npk, self.lo + 3), self.lo + 10)
            if Ls > self.hi: self.hi += 0.3 * (Ls - self.hi)
            self.since_mark += 1
            if self.since_mark * DT > 4 * u: self.hi += 0.002 * (self.npk - self.hi)
        self.hi = max(self.hi, self.lo + 3)
        if self.state and not on and self.run * DT > 0.012:
            self.hi += 0.5 * (self.mark_peak - self.hi)
        if not on: self.mark_peak = -999
        if self.robust and self.state and not on:
            # debounce key-up: a dip < 0.3 dit (AGC reacting to a neighbour) doesn't end the mark
            hold = max(2, int(0.3 * u / DT))
            self.off_run += 1
            if self.off_run < hold:
                self.run += 1
                return
            sink(True, (self.run + 1 - self.off_run) * DT)
            self.state = False; self.run = self.off_run; self.off_run = 0
            return
        self.off_run = 0
        if on == self.state:
            self.run += 1
            if not on: sink(None, self.run * DT)
        else:
            sink(self.state, self.run * DT)
            self.state = on; self.run = 1


class Decoder3:
    F0, F1, STEP = 250.0, 1250.0, 20.0
    ZONE = 60.0

    def __init__(self, pitch=600.0, manual_wpm=None, mode='auto'):
        self.freqs = np.arange(self.F0, self.F1 + 1, self.STEP); self.K = len(self.freqs)
        self.sos = butter(4, 50, fs=FS, output='sos')
        self.zi = np.zeros((2, self.K, 2), complex)
        self.n = 0; self.acc = np.zeros((self.K, 0))
        self.slow = None; self.ref_hist = []; self.ref_ring = []; self.sm = []
        self.H = int(2.5 / DT); self.hist = np.zeros((self.K, self.H)); self.hp = 0; self.filled = 0
        self.frames = 0
        self.pitch = pitch; self.manual_wpm = manual_wpm; self.force_mode = mode
        self.target = None; self.tone = None; self.seen = {}
        self.challenger = None; self.chal_frames = 0; self.inactive_frames = 0
        self.activity = np.zeros(self.K)
        self.ring = np.zeros(0)
        self.out = ''
        self.paths = {'sensitive': Path(False), 'robust': Path(True)}
        self.active = 'sensitive'; self.wanted = 'sensitive'
        self.narrow = False; self.crowded = False; self.sig = np.zeros(self.K, bool)
        self.timing = Timing(self.emit, manual_wpm)

    def emit(self, ch): self.out += ch

    # ---------------- audio ----------------
    def process(self, x):
        x = np.asarray(x, dtype=np.float64)
        self.ring = np.concatenate([self.ring, x])[-int(1.5 * FS):]
        self.replayed = False
        self.bank(x)
        if self.tone is not None and not self.replayed:
            self.detect(x, self.ref_ring)

    def detect(self, x, refs):
        outs = {name: p.filter(x, self.tone) for name, p in self.paths.items()}
        n = len(outs['robust'])
        rr = list(refs)[-n:] if n else []
        if len(rr) < n: rr = [rr[0] if rr else 1.0] * (n - len(rr)) + rr
        for i in range(n):
            for name, p in self.paths.items():
                sink = self.sink if name == self.active else (lambda m, d: None)
                p.level(outs[name][i], rr[i], self.timing.unit, sink)
            self.maybe_change_path()

    def sink(self, is_mark, d):
        if is_mark is None: self.timing.gap_running(d)
        else: self.timing.interval(is_mark, d)

    def maybe_change_path(self):
        if self.force_mode != 'auto':
            self.active = self.force_mode; return
        if self.wanted == self.active: return
        cur = self.paths[self.active]
        # only at a word gap or between overs, never inside a character
        if not cur.state and cur.run * DT > max(0.3, 5 * self.timing.unit):
            self.active = self.wanted

    # ---------------- filterbank ----------------
    def bank(self, x):
        nidx = self.n + np.arange(1, len(x) + 1); self.n += len(x)
        z = x[None, :] * np.exp(-1j * 2 * np.pi * self.freqs[:, None] * nidx[None, :] / FS)
        z, self.zi = sosfilt(self.sos, z, axis=1, zi=self.zi)
        self.acc = np.concatenate([self.acc, np.abs(z) ** 2], axis=1)
        while self.acc.shape[1] >= HOP:
            self.frame(self.acc[:, :HOP].mean(axis=1)); self.acc = self.acc[:, HOP:]

    def frame(self, p):
        self.frames += 1
        self.slow = p.copy() if self.slow is None else self.slow + 0.002 * (p - self.slow)
        # passband noise floor = level shared by the most channels (3 dB window)
        Ls = np.sort(10 * np.log10(self.slow + 1e-30))
        best_n, best_lv, j = 0, Ls[0], 0
        for i in range(self.K):
            while Ls[j] < Ls[i] - 3: j += 1
            if i - j + 1 >= best_n: best_n, best_lv = i - j + 1, np.median(Ls[j:i + 1])
        noise = 10 ** (best_lv / 10)
        passband = self.slow > noise / 2.5
        sig = self.slow > 4 * noise
        near = np.convolve(sig.astype(float), np.ones(13), mode='same') > 0
        quiet = passband & ~near
        if getattr(self, 'ref_p10', False):
            # quietest 10% of the passband this frame: stays on noise even with several stations keying
            ref = np.percentile(p, 10) if getattr(self, 'ref_all', True) else (np.percentile(p[passband], 10) if passband.sum() >= 10 else np.percentile(p, 10))
        elif quiet.sum() >= 5: ref = np.percentile(p[quiet], 40)
        elif passband.sum() >= 5: ref = np.percentile(p[passband], 20)
        else: ref = np.percentile(p, 20)
        self.ref_hist = (self.ref_hist + [ref])[-getattr(self, "ref_len", 10):]
        refs = np.median(self.ref_hist) + 1e-20
        self.ref_ring = (self.ref_ring + [refs])[-int(1.6 / DT):]
        if getattr(self, 'edge_narrow', False):
            # a narrow radio filter leaves a deep stopband: the quietest channels sit far below the median
            # either most channels sit far (>20 dB) below the upper quartile (CW 250–500 Hz filters),
            # or a few channels tower >40 dB over the rest (50–100 Hz filters)
            p75 = np.percentile(self.slow, 75)
            self.narrow = (np.mean(self.slow > p75 / 100) < 0.6) or (self.slow.max() > 1e4 * np.median(self.slow))
        else:
            self.narrow = passband.sum() < 0.6 * self.K
        self.passband = passband
        self.p_hist = (getattr(self, 'p_hist', []) + [p])[-5:]
        self.sig = sig
        self.update_wanted()
        zr = p / (np.median(p) + 1e-30) if getattr(self, 'hist_median', False) else p / refs
        self.sm = (self.sm + [zr])[-5:]
        self.hist[:, self.hp] = 10 * np.log10(np.mean(self.sm, axis=0) + 1e-12)
        self.hp = (self.hp + 1) % self.H; self.filled = min(self.H, self.filled + 1)
        if self.frames % 50 == 0 and self.filled > 400:
            self.select()

    def update_wanted(self):
        if self.tone is not None:
            far = np.abs(self.freqs - self.tone) > 150
            self.crowded = bool(np.any(self.sig & far))
        self.wanted = 'robust' if (self.narrow or self.crowded) else 'sensitive'

    # ---------------- selection ----------------
    def select(self):
        h = self.hist[:, :self.filled]
        act = np.percentile(h, 90, axis=1) - np.percentile(h, 15, axis=1)
        self.activity = act
        floor = np.median(act)
        def peak(k): return act[k] >= act[max(0, k - 1)] and act[k] >= act[min(self.K - 1, k + 1)]
        in_zone = lambda k: abs(self.freqs[k] - self.pitch) <= self.ZONE
        def strong(k):
            return act[k] >= floor + 4 if in_zone(k) else (act[k] >= floor + 6.5 and act[k] >= 9)
        cand = [k for k in range(self.K) if strong(k) and peak(k)]
        self.seen = {k: self.seen.get(k, 0) + 1 for k in cand}
        def stable(k): return any(self.seen.get(j, 0) >= 3 for j in (k - 1, k, k + 1))
        zone = [k for k in cand if in_zone(k) and stable(k)]
        out = [k for k in cand if stable(k) and not in_zone(k)]
        cur = self.target
        if cur is not None:
            for nb in (cur - 1, cur + 1):
                if 0 <= nb < self.K and act[nb] > act[cur] + 1.5 and peak(nb):
                    self.target = cur = nb; break
            if self.frames % 500 == 0:                      # AFC once a second
                f = self.fine_tone(self.tone, 25.0)
                if abs(f - self.tone) < 25: self.tone += 0.5 * (f - self.tone)
            self.inactive_frames = 0 if act[cur] >= floor + 4 else self.inactive_frames + 50
        if zone:
            best = max(zone, key=lambda k: act[k])
            if cur is None or not in_zone(cur):
                self.switch(best)
            elif abs(best - cur) > 2 and self.inactive_frames > 500 and act[best] > act[cur] + 3:
                self.switch(best)
            return
        if cur is not None and in_zone(cur) and (self.inactive_frames < 5000 or not out):
            return
        if not out: return
        best = max(out, key=lambda k: act[k])
        if cur is None: self.switch(best); return
        if abs(best - cur) <= 3: return
        if self.inactive_frames > 750 or act[best] > act[cur] + 6:
            if self.challenger == best: self.chal_frames += 50
            else: self.challenger, self.chal_frames = best, 50
            if self.chal_frames >= 300: self.switch(best)
        else:
            self.chal_frames = 0

    def fine_tone(self, f0, span=45.0):
        x = self.ring
        if len(x) < 2048: return f0
        X = np.abs(np.fft.rfft(x * np.hanning(len(x)), 16384)) ** 2
        df = FS / 16384
        lo, hi = int((f0 - span) / df), int((f0 + span) / df)
        k = lo + int(np.argmax(X[lo:hi + 1]))
        a, b, c_ = np.log(X[k - 1:k + 2] + 1e-30)
        den = a - 2 * b + c_
        off = 0.5 * (a - c_) / den if den < 0 else 0.0
        return (k + float(np.clip(off, -0.5, 0.5))) * df

    def switch(self, k, tone=None):
        self.target = k; self.challenger = None; self.chal_frames = 0; self.inactive_frames = 0
        self.tone = tone if tone is not None else self.fine_tone(self.freqs[k])
        for p in self.paths.values(): p.reset()
        self.timing = Timing(self.emit, self.manual_wpm)
        self.update_wanted()
        self.active = self.wanted if self.force_mode == 'auto' else self.force_mode
        self.detect(self.ring, self.ref_ring)          # replay the last 1.5 s
        self.replayed = True

    def choose(self, hz):
        """Operator clicked: prefer this pitch and decode there now."""
        self.pitch = hz
        k = int(np.argmin(np.abs(self.freqs - hz)))
        self.switch(k, tone=self.fine_tone(hz, 25.0))


if __name__ == '__main__':
    import realsim as r, decoder_v1 as c
    from multiprocessing import Pool
    def run(args):
        w, sc = args
        mk = {'old': lambda: c.Decoder(), 'new': lambda: Decoder3()}[w]
        return w, sc, r.evaluate(mk, seeds=range(4), scenarios=[sc])[sc]
    scs = r.SCENARIOS + ['ssb_agc_m3db']
    with Pool(2) as p: res = p.map(run, [(w, s) for s in scs for w in ('old', 'new')])
    tab = {}
    for w, sc, v in res: tab.setdefault(sc, {})[w] = v
    print(f"{'scenario':26s}   old    new")
    for sc in scs: print(f"{sc:26s} {tab[sc]['old']:5.1%} {tab[sc]['new']:6.1%}")
    print(f"{'mean':26s} {np.mean([t['old'] for t in tab.values()]):5.1%} {np.mean([t['new'] for t in tab.values()]):6.1%}")
