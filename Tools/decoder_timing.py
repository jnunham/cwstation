"""Decoder v2 reference model: hands-off. Mirrors CWDecoder.swift (v2).

Front end
  * Filterbank: complex 2-pole channels every 20 Hz, 250-1250 Hz, 2 ms power frames.
  * Noise reference per frame = 30th percentile of channel powers inside the receiver passband
    (passband learned from slow channel averages). Every channel is divided by it, so the statistic
    is independent of audio level, AGC pumping and the radio's filter width.
Signal selection (no clicking needed)
  * Per channel, over the last 2.5 s: activity = p90 - p30 of the normalised level (dB).
    Keyed CW has a large spread; noise and steady carriers don't.
  * Target = most active channel, with a bonus near the preferred pitch (the radio's CW pitch,
    or where the operator clicked). Hysteresis prevents hopping.
  * On a target change the last 1.5 s of that channel's history is replayed, so nothing is lost.
Timing
  * v1 level tracking / gate on the normalised statistic.
  * Speed: grid search (v1). Dit/dah and gap boundaries adapt to the sender's actual clusters.
"""
import numpy as np
from scipy.signal import lfilter, butter, sosfilt
from decoder_v1 import REV

class Timing:
    """Mark/space classifier fed with (is_mark, seconds) intervals and a running gap length."""
    GRID = np.exp(np.linspace(np.log(0.02), np.log(0.24), 80))

    def __init__(self, emit, manual_wpm=None):
        self.emit = emit
        self.dot = 1.2 / manual_wpm if manual_wpm else None
        self.manual = manual_wpm is not None
        self.marks = []; self.gaps = []
        self.warm = None if self.manual else []
        self.sym = ''; self.space_emitted = 2
        self.mark_split = None; self.char_split = None
        self.fit = 1.0
        self.recent = []

    @property
    def unit(self): return self.dot or 0.06

    def interval(self, is_mark, d):
        if self.warm is not None:
            if is_mark and d < 0.012: return
            self.warm.append((is_mark, d))
            if is_mark: self.marks.append(d)
            else: self.gaps.append(d)
            if len(self.marks) >= 6:
                self.dot = 0.06; self.update(force=True)
                ev, self.warm = self.warm, None
                for m, dd in ev:
                    if m: self.mark(dd)
                    else: self.gap_end(dd)
            return
        if is_mark:
            if d < 0.35 * self.unit: return
            self.marks.append(d); self.marks = self.marks[-24:]
            if not self.manual: self.update()
            self.mark(d)
        else:
            if d < 10 * self.unit:
                self.gaps.append(d); self.gaps = self.gaps[-30:]
            self.gap_end(d)

    def mark(self, d):
        split = self.mark_split or 2 * self.unit
        self.sym += '.' if d < split else '-'
        self.space_emitted = 0

    def gap_end(self, g):
        self.gap_running(g)

    def gap_running(self, g):
        if self.warm is not None or self.dot is None: return
        u = self.unit
        cs = self.char_split or 2 * u
        if self.sym and g > cs:
            ch = REV.get(self.sym, '*') if len(self.sym) <= 8 else '*'
            self.emit(ch); self.recent = (self.recent + [ch != '*'])[-30:]
            self.sym = ''; self.space_emitted = 1
        ws = float(np.clip(2.4 * cs, 4.0 * u, 6.5 * u)) if self.char_split else 5 * u
        if self.space_emitted == 1 and g > ws:
            self.emit(' '); self.space_emitted = 2

    def update(self, force=False):
        m = np.array([v for v in self.marks if v >= 0.012])
        if len(m) < 3: return
        l = np.log(m)[None, :]; g = np.log(self.GRID)[:, None]
        e = np.minimum(np.abs(l - g), np.abs(l - g - np.log(3.0)))
        cost = np.minimum(e * e / 0.09, 1.0).sum(axis=1)
        if not force:
            cost += 0.3 * np.abs(np.log(self.GRID) - np.log(self.dot))
        i = int(np.argmin(cost)); est = self.GRID[i]
        self.fit = cost[i] / len(m)
        r = est / (self.dot or est)
        self.dot = est if (force or r > 1.4 or r < 0.7) else 0.7 * self.dot + 0.3 * est
        self.dot = min(0.24, max(0.02, self.dot))
        # adaptive boundaries from the sender's actual clusters
        u = self.dot
        if not getattr(self, 'adaptive', True): return
        dits = m[m < 2 * u]; dahs = m[m >= 2 * u]
        if len(dits) >= 3 and len(dahs) >= 3:
            self.mark_split = float(np.clip(np.sqrt(np.median(dits) * np.median(dahs)), 1.6 * u, 2.6 * u))
        gs = np.array([x for x in self.gaps if x >= 0.4 * u])
        if len(gs) >= 8:
            intra = gs[gs < 2 * u]; inter = gs[(gs >= 2 * u) & (gs < 5 * u)]
            if len(intra) >= 3 and len(inter) >= 2:
                self.char_split = float(np.clip(np.sqrt(np.median(intra) * np.median(inter)), 1.6 * u, 2.6 * u))

class Decoder2:
    F0, F1, STEP = 250.0, 1250.0, 20.0

    def __init__(self, fs=8000, bandwidth=100.0, pitch=600.0, manual_wpm=None, ref_len=10, ref_mode='exclude', fastdrop=False, det_bw=70.0, ref_stat='median', zone_thr=4.0, act_lo=15, gate=3.0, debounce=True, adaptive=True, settle=25, det_type='butter'):
        self.det_type = det_type
        self.debounce = debounce; self.adaptive = adaptive; self.settle_n = settle
        self.gate = gate
        self.act_lo = act_lo
        self.ref_stat = ref_stat; self.zone_thr = zone_thr
        self.fastdrop = fastdrop
        self.ref_len = ref_len; self.ref_mode = ref_mode
        self.fs = fs; self.hop = 16; self.dt = self.hop / fs
        self.freqs = np.arange(self.F0, self.F1 + 1, self.STEP)
        self.K = len(self.freqs)
        # 4th-order Butterworth low-pass per channel (two biquads): -44 dB at 180 Hz off for 100 Hz BW
        self.sos = butter(4, bandwidth / 2, fs=fs, output='sos')
        self.auto_bw = det_bw == 'auto'
        self.det_bw = 70.0 if self.auto_bw else (det_bw or bandwidth)
        self.dsos = butter(4, self.det_bw / 2, fs=fs, output='sos')
        self.zi = np.zeros((self.sos.shape[0], self.K, 2), complex)
        self.sm = []
        self.n = 0
        self.acc = np.zeros((self.K, 0))
        self.slow = None
        self.ref_hist = []
        self.H = int(2.5 / self.dt)                    # 2.5 s activity window
        self.hist = np.full((self.K, self.H), np.nan); self.hp = 0; self.filled = 0
        self.pitch = pitch; self.manual_wpm = manual_wpm
        self.target = None; self.challenger = None; self.chal_frames = 0; self.inactive_frames = 0
        self.frames = 0
        self.out = ''
        self.ring = np.zeros(0)
        self.dalpha = 1 - np.exp(-2 * np.pi * (bandwidth / 2) / fs)
        self.tone = None
        self.new_target_state(None)
        self.activity = np.zeros(self.K)

    # ---------- front end ----------
    def process(self, x):
        x = np.asarray(x, dtype=np.float64)
        self.ring = np.concatenate([self.ring, x])[-int(1.5 * self.fs):]
        self.replayed = False
        self.bank(x)
        if self.target is not None and not self.replayed:
            self.demod(x)

    def demod(self, x, refs=None):
        """Detector at the exact target tone (sharp Butterworth), normalised by the noise reference."""
        n = np.arange(1, len(x) + 1); w = 2 * np.pi * self.tone / self.fs
        ph = self.dphase + w * n; self.dphase = ph[-1] % (2 * np.pi)
        z = x * np.exp(-1j * ph)
        if self.det_type == 'iir2':
            a = 1 - np.exp(-2 * np.pi * (self.det_bw / 2) / self.fs)
            if not hasattr(self, 'izi'): self.izi = [np.zeros(1, complex), np.zeros(1, complex)]
            z, self.izi[0] = lfilter([a], [1, -(1 - a)], z, zi=self.izi[0])
            z, self.izi[1] = lfilter([a], [1, -(1 - a)], z, zi=self.izi[1])
        else:
            z, self.dzi = sosfilt(self.dsos, z, zi=self.dzi)
        self.dacc = np.concatenate([self.dacc, np.abs(z) ** 2])
        out = []
        while len(self.dacc) >= self.hop:
            out.append(self.dacc[:self.hop].mean()); self.dacc = self.dacc[self.hop:]
        if refs is None: refs = self.ref_ring[-len(out):] if out else []
        refs = list(refs)[-len(out):] if out else []
        if len(refs) < len(out): refs = [refs[0] if refs else 1.0] * (len(out) - len(refs)) + refs
        for pw, rf in zip(out, refs):
            self.level(10 * np.log10(pw / (rf if self.ref_mode != 'none' else 1.0) + 1e-20))

    def bank(self, x):
        nidx = self.n + np.arange(1, len(x) + 1); self.n += len(x)
        ph = np.exp(-1j * 2 * np.pi * self.freqs[:, None] * nidx[None, :] / self.fs)
        z = x[None, :] * ph
        z, self.zi = sosfilt(self.sos, z, axis=1, zi=self.zi)
        self.acc = np.concatenate([self.acc, np.abs(z) ** 2], axis=1)
        while self.acc.shape[1] >= self.hop:
            self.frame(self.acc[:, :self.hop].mean(axis=1)); self.acc = self.acc[:, self.hop:]

    def frame(self, p):
        self.frames += 1
        self.slow = p.copy() if self.slow is None else self.slow + 0.002 * (p - self.slow)
        # Noise reference: channels inside the receiver passband and away from any signal.
        # The passband noise floor is the level shared by the most channels (a 3 dB window);
        # signals are peaked and few, so they never form the biggest flat group.
        Ls = np.sort(10 * np.log10(self.slow + 1e-30))
        best_n, best_lv = 0, Ls[0]
        j = 0
        for i in range(self.K):
            while Ls[j] < Ls[i] - 3: j += 1
            if i - j + 1 >= best_n: best_n, best_lv = i - j + 1, np.median(Ls[j:i + 1])
        noise = 10 ** (best_lv / 10)
        passband = self.slow > noise / 2.5                # within 4 dB below the floor, or above
        sig = self.slow > 4 * noise                       # 6 dB above the floor
        near = np.convolve(sig.astype(float), np.ones(13), mode='same') > 0   # ±120 Hz
        quiet = passband & ~near
        if self.ref_mode == 'p30':
            ref = np.percentile(p[passband], 30) if passband.sum() >= 5 else np.percentile(p, 30)
        elif quiet.sum() >= 5: ref = np.percentile(p[quiet], 40)
        elif passband.sum() >= 5: ref = np.percentile(p[passband], 20)
        else: ref = np.percentile(p, 20)
        # AGC attack drops everything within a few ms: follow big drops at once, smooth the rest.
        if self.ref_hist and ref < 0.4 * np.mean(self.ref_hist) and getattr(self, 'fastdrop', True):
            self.ref_hist = [ref] * 3
        self.ref_hist = (self.ref_hist + [ref])[-self.ref_len:]
        refs = ((np.median(self.ref_hist) if self.ref_stat == 'median' else np.mean(self.ref_hist)) + 1e-20) if self.ref_mode != 'none' else 1.0
        self.ref_ring = (getattr(self, 'ref_ring', []) + [refs])[-int(1.6 / self.dt):]
        zr = p / refs
        zdb = 10 * np.log10(zr + 1e-12)
        self.sm = (self.sm + [zr])[-5:]                   # 10 ms smoothing, for activity only
        self.hist[:, self.hp] = 10 * np.log10(np.mean(self.sm, axis=0) + 1e-12)
        self.zraw = getattr(self, 'zraw', None)
        if self.zraw is None: self.zraw = np.full((self.K, self.H), -30.0)
        self.zraw[:, self.hp] = zdb
        self.hp = (self.hp + 1) % self.H; self.filled = min(self.H, self.filled + 1)
        if self.frames % 50 == 0 and self.filled > 400:   # every 100 ms, after 0.8 s of history
            self.select()

    # ---------- signal selection ----------
    ZONE = 60.0          # Hz either side of the preferred pitch
    def select(self):
        h = self.hist[:, :self.filled]
        hi = np.percentile(h, 90, axis=1); mid = np.percentile(h, self.act_lo, axis=1)
        act = hi - mid
        self.activity = act
        floor = np.median(act)                               # what noise alone looks like right now
        def peak(k): return act[k] >= act[max(0, k - 1)] and act[k] >= act[min(self.K - 1, k + 1)]
        in_zone = lambda k: abs(self.freqs[k] - self.pitch) <= self.ZONE
        # inside the pitch window we expect a signal, so a lower bar applies there
        def strong(k):
            return (act[k] >= floor + self.zone_thr and act[k] >= floor + 3) if in_zone(k) else (act[k] >= floor + 6.5 and act[k] >= 9)
        cand = [k for k in range(self.K) if strong(k) and peak(k)]
        zone = [k for k in cand if in_zone(k)]
        # a candidate must show up in 3 consecutive passes (0.3 s) before we act on it
        self.seen = {k: self.seen.get(k, 0) + 1 for k in cand} if hasattr(self, 'seen') else {k: 1 for k in cand}
        def stable(k): return any(self.seen.get(j, 0) >= 3 for j in (k - 1, k, k + 1))
        zone = [k for k in zone if stable(k)]
        out = [k for k in cand if stable(k) and not in_zone(k)]
        cur = self.target

        if cur is not None:
            # follow drift towards a real peak, keeping state (same signal)
            for nb in (cur - 1, cur + 1):
                if 0 <= nb < self.K and act[nb] > act[cur] + 1.5 and peak(nb):
                    self.target = cur = nb
                    break
            if self.tone is not None and self.frames % 500 == 0:      # AFC once a second, phase-continuous
                f = self.fine_tone(self.tone, span=25.0)
                if abs(f - self.tone) < 25: self.tone += 0.5 * (f - self.tone)
            # detector bandwidth follows the sender's speed (narrow = better weak-signal SNR)
            if self.auto_bw and self.timing.dot and not self.state:
                want = float(np.clip(2.2 * 1.2 / self.timing.dot + 20, 50, 120))
                if abs(want - self.det_bw) / self.det_bw > 0.2:
                    self.det_bw = want
                    self.dsos = butter(4, want / 2, fs=self.fs, output='sos')
                    self.dzi = np.zeros((self.dsos.shape[0], 2), complex)
            active = act[cur] >= floor + 4
            self.inactive_frames = 0 if active else self.inactive_frames + 50

        if zone:
            best = max(zone, key=lambda k: act[k])
            if cur is None or not in_zone(cur):
                self.switch(best)                             # something on our pitch: go there now
            elif abs(best - cur) > 2 and self.inactive_frames > 500 and act[best] > act[cur] + 3:
                self.switch(best)                             # a different station in the zone took over
            return
        if cur is not None and in_zone(cur):
            # our pitch is quiet: wait for the other station to come back, unless it's been a long time
            if self.inactive_frames < 5000 or not out:        # 10 s
                return
        if not out:
            return
        best = max(out, key=lambda k: act[k])
        if cur is None:
            self.switch(best); return
        if abs(best - cur) <= 3:
            return
        if self.inactive_frames > 750 or act[best] > act[cur] + 6:
            if self.challenger == best: self.chal_frames += 50
            else: self.challenger, self.chal_frames = best, 50
            if self.chal_frames >= 300:
                self.switch(best)
        else:
            self.chal_frames = 0

    def refined(self, k):
        a = self.activity
        if 0 < k < self.K - 1:
            y0, y1, y2 = a[k - 1], a[k], a[k + 1]; den = y0 - 2 * y1 + y2
            off = 0.5 * (y0 - y2) / den if den < 0 else 0
            return self.freqs[k] + float(np.clip(off, -0.5, 0.5)) * self.STEP
        return self.freqs[k]

    def fine_tone(self, f0, span=45.0):
        """Exact carrier frequency near f0 from a 16k-point FFT of the last 1.5 s (0.5 Hz bins)."""
        x = self.ring
        if len(x) < 2048: return f0
        X = np.abs(np.fft.rfft(x * np.hanning(len(x)), 16384)) ** 2
        df = self.fs / 16384
        lo, hi = int((f0 - span) / df), int((f0 + span) / df)
        k = lo + int(np.argmax(X[lo:hi + 1]))
        a, b, c_ = np.log(X[k - 1:k + 2] + 1e-30)
        den = a - 2 * b + c_
        off = 0.5 * (a - c_) / den if den < 0 else 0.0
        return (k + float(np.clip(off, -0.5, 0.5))) * df

    def switch(self, k):
        if self.target is not None and self.out and not self.out.endswith('\n'):
            pass  # (app shows a separator)
        self.target = k; self.challenger = None; self.chal_frames = 0; self.inactive_frames = 0
        self.new_target_state(k)
        self.tone = self.fine_tone(self.freqs[k]) if not getattr(self, 'forced_tone', None) else self.forced_tone
        self.forced_tone = None
        self.demod(self.ring)          # replay the last 1.5 s so the first characters aren't lost
        self.replayed = True

    # ---------- level tracking + gate (v1 logic on normalised dB) ----------
    def new_target_state(self, k):
        self.lo = None; self.hi = None; self.npk = None; self.settle = 0
        self.state = False; self.run = 0; self.since_mark = 0; self.mark_peak = -999; self.off_run = 0
        self.Lh = []; self.Lsm = []
        self.dphase = 0.0; self.dzi = np.zeros((self.dsos.shape[0], 2), complex); self.dacc = np.zeros(0)
        self.izi = [np.zeros(1, complex), np.zeros(1, complex)]
        self.timing = Timing(self.emit, self.manual_wpm)
        self.timing.adaptive = self.adaptive

    def emit(self, ch): self.out += ch

    def level(self, zdb):
        u = self.timing.unit
        k = int(round(min(0.012, max(0.002, 0.25 * u)) / self.dt))
        self.Lsm = (self.Lsm + [10 ** (zdb / 10)])[-max(1, k):]
        L = 10 * np.log10(np.mean(self.Lsm[-k:]))
        self.Lh = (self.Lh + [L])[-5:]
        Ls = min(self.Lh)
        self.settle += 1
        if self.settle <= self.settle_n:
            self.lo = L if self.lo is None else self.lo + (L - self.lo) / self.settle
            self.hi = self.lo + 3; self.npk = self.lo + 6
            return
        span = self.hi - self.lo
        Ahi = 10 ** (self.hi / 20); Alo = 10 ** (self.lo / 20); A = 10 ** (L / 20)
        mid = Alo + 0.5 * (Ahi - Alo); h = 0.1 * (Ahi - Alo)
        on = self.state
        if self.hi < self.npk + (1 if self.state else self.gate) or span < 6: on = False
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
            if self.since_mark * self.dt > 4 * u: self.hi += 0.002 * (self.npk - self.hi)
        self.hi = max(self.hi, self.lo + 3)
        if self.state and not on and self.run * self.dt > 0.012:
            self.hi += 0.5 * (self.mark_peak - self.hi)
        if not on: self.mark_peak = -999
        # Debounce key-up: a dip shorter than ~1/3 dit (AGC reacting to another station, QSB, a noise
        # hole) doesn't end the mark.
        hold = max(2, int(0.3 * u / self.dt)) if self.debounce else 1
        if self.state and not on:
            self.off_run += 1
            if self.off_run < hold:
                self.run += 1
                return
            self.timing.interval(True, (self.run + 1 - self.off_run) * self.dt)
            self.state = False; self.run = self.off_run; self.off_run = 0
            return
        self.off_run = 0
        if on == self.state:
            self.run += 1
            if not on: self.timing.gap_running(self.run * self.dt)
        else:
            self.timing.interval(self.state, self.run * self.dt)
            self.state = on; self.run = 1

if __name__ == '__main__':
    import realsim as r, decoder_v1 as c
    base = r.evaluate(lambda: c.Decoder())
    new = r.evaluate(lambda: Decoder2(), verbose='-v' in __import__('sys').argv)
    print(f"{'scenario':26s}  v1     v2")
    for k in base: print(f'{k:26s} {base[k]:.3f}  {new[k]:.3f}')
    print(f"{'mean':26s} {np.mean(list(base.values())):.3f}  {np.mean(list(new.values())):.3f}")
