"""Decoder v3 reference: v2 + noise blanker + per-character quality + word gate + squelch.

Noise blanker: a static crash raises every channel at once; CW raises only its own. When the
quiet-channel reference jumps well above its recent median, the next few frames are blanked
(detectors hold their state instead of seeing a fake mark).

Per character we record the mean mark SNR (dB above the detector's noise level) and how far its
elements are from ideal dit/dah lengths. Words are shown only if they pass the gate (see WordGate).
"""
import re
import numpy as np
import decoder_reference as d3
from decoder_reference import Path, Decoder3, DT
from decoder_timing import Timing, REV

# ------------------------------------------------------------------ vocabulary
VOCAB = set("""CQ DE K KN BK SK AR TU TNX TKS 73 72 88 GM GA GE GN UR RST NAME QTH RIG ANT PWR WX HR ES FB OM YL XYL
DR OP AGN PSE QSL QRZ QRL QRM QRN QSB QRP QRO QRS QRQ QSY QTH QSO QRT QRV QRX QRU QSK CFM CUL BURO LOTW EQSL
POTA SOTA WWFF IOTA TEST CONTEST NR R RR ROGER ABT ALL BTU CPY COPY FER GUD HPE HW INFO MNI NIL NW PSE SRI
TEMP WID WKD WRK YRS VY 5NN 599 59 579 589 559 569 549 539 529 449 559 TU DX P2P REF PARK SIG HI
UP DN DWN QRP TIA""".split())
STATES = set("""AL AK AZ AR CA CO CT DE FL GA HI ID IL IN IA KS KY LA ME MD MA MI MN MS MO MT NE NV NH NJ NM NY NC ND OH OK OR
PA RI SC SD TN TX UT VT VA WA WV WI WY DC AB BC MB NB NL NS ON PE QC SK NT NU YT""".split())
CALL = re.compile(r'^([A-Z0-9]{1,3}/)?[A-Z]{0,2}[0-9]?[A-Z]{1,2}[0-9][A-Z0-9]{0,3}[A-Z](/[A-Z0-9]{1,4})?$')
PARK = re.compile(r'^[A-Z]{1,2}-?[0-9]{4,5}$')
NUMBER = re.compile(r'^[0-9NTOA]{1,4}$')        # serials/RST incl. cut numbers (N=9, T=0, A=1, O=0)
NOISY = set('ETIANMS')                          # what noise usually decodes as (short patterns)


def plausible(word):
    w = word.strip('?/.,=')
    if not w: return '?' in word          # "?" on its own means "repeat" in contests
    if word.endswith('?') and (w in VOCAB or CALL.match(w)): return True
    if w in VOCAB or w in STATES: return True
    if CALL.match(w) or PARK.match(w): return True
    if NUMBER.match(w) and any(ch.isdigit() for ch in w): return True
    if w.isdigit(): return True
    return False


class WordGate:
    """Decides which words to show. squelch (dB) raises the bar."""

    def __init__(self, squelch=0.0):
        self.squelch = squelch
        self.chars = []                         # (ch, snr, terr)
        self.shown = ''

    def char(self, ch, snr, terr):
        self.chars.append((ch, snr, terr))

    def space(self):
        if not self.chars: return
        word = ''.join(c for c, _, _ in self.chars)
        if self.accept(self.chars):
            self.shown += word.replace('*', '') + ' '
        self.chars = []

    def flush(self):
        self.space()

    def accept(self, chars):
        word = ''.join(c for c, _, _ in chars)
        n = len(chars)
        unknown = word.count('*')
        snr = float(np.mean([s for _, s, _ in chars]))
        terr = float(np.mean([t for _, _, t in chars]))
        good = plausible(word)
        q = self.squelch                         # 0 = off (show all) … 10 = only solid copy; 3 default
        if q <= 0: return True
        if unknown and (unknown / n > 0.25 or n <= 3): return False
        if good:
            return snr >= 2 + 0.7 * q and terr <= 0.45
        # not a known word, callsign or number: needs a clean, strong signal and tidy timing
        if all(ch in NOISY for ch in word) and n <= 3 and snr < 13 + q: return False
        return snr >= 6 + q and terr <= 0.30


class Path4(Path):
    """Path that also reports mark SNR and can hold through blanked frames."""

    def reset(self):
        super().reset()
        self.snr_acc = 0.0; self.snr_n = 0

    def level(self, pw, ref, unit, sink, blank=False):
        if blank and self.settle > 25:
            self.run += 1                       # hold: neither a new mark nor a gap edge
            if not self.state: sink(None, self.run * DT)
            return
        state_before = self.state
        super().level(pw, ref, unit, self._wrap(sink))
        if self.state and self.lo is not None and self.Lh:
            self.snr_acc += self.Lh[-1] - self.lo; self.snr_n += 1

    def _wrap(self, sink):
        def w(is_mark, d):
            if self.robust:      # the sharp filter shortens marks / lengthens gaps by ~4 ms
                d = d + 0.004 if is_mark is True else max(0.0, d - 0.004)
            if is_mark is True:
                snr = self.snr_acc / self.snr_n if self.snr_n else 0.0
                self.snr_acc = 0.0; self.snr_n = 0
                sink(True, d, snr)
            else:
                sink(is_mark, d)
        return w


class Timing4(Timing):
    """Timing that tracks per-element SNR/timing error and emits (char, snr, terr)."""

    def __init__(self, emit_char, emit_space, manual_wpm=None):
        self.emit_char = emit_char; self.emit_space = emit_space
        super().__init__(self._emit, manual_wpm)
        self.el = []

    def interval(self, is_mark, d, snr=None):
        if is_mark and snr is not None:
            self._pending_snr = snr
        super().interval(is_mark, d)

    def mark(self, d):
        super().mark(d)
        u = self.unit
        terr = min(abs(np.log(d / u)), abs(np.log(d / (3 * u))))
        self.el.append((getattr(self, '_pending_snr', 0.0), terr))

    def _emit(self, ch):
        if ch == ' ':
            self.emit_space(); return
        if self.el:
            snr = float(np.mean([s for s, _ in self.el])); terr = float(np.mean([t for _, t in self.el]))
        else:
            snr, terr = 0.0, 1.0
        self.el = []
        self.emit_char(ch, snr, terr)


class Decoder4(Decoder3):
    def __init__(self, pitch=600.0, manual_wpm=None, mode='auto', squelch=3.0, blanker=True, gate=True, nb_k=8.0, nb_hang=12, ref_p10=False, broadband=False, ref_len=10, normalise=True):
        self.ref_p10 = ref_p10; self.broadband = broadband; self.ref_len = ref_len
        self.nb_k = nb_k; self.nb_hang = nb_hang
        self.gate = WordGate(squelch); self.use_gate = gate; self.squelch = squelch
        self.blanker = blanker; self.blank_left = 0; self.raw = ''
        super().__init__(pitch, manual_wpm, mode)
        self.paths = {'sensitive': Path4(False), 'robust': Path4(True)}
        for pth in self.paths.values(): pth.extra_gate = max(0.0, squelch - 3) * 0.7
        for pth in self.paths.values(): pth.normalise = normalise
        self.timing = self.new_timing()

    def new_timing(self):
        return Timing4(self.on_char, self.on_space, self.manual_wpm)

    def on_char(self, ch, snr, terr):
        self.raw += ch
        self.gate.char(ch, snr, terr)

    def on_space(self):
        self.raw += ' '
        self.gate.space()

    @property
    def out(self):
        if not self.use_gate: return self.raw
        return self.gate.shown + ''.join(  # include a finished-but-unterminated last word, gated
            '' for _ in [0])

    @out.setter
    def out(self, v): pass

    def finish(self):
        self.gate.flush()

    # --- blanker: detect broadband bursts from the instantaneous reference
    def frame(self, p):
        super().frame(p)

    def detect(self, x, refs):
        outs = {name: p.filter(x, self.tone) for name, p in self.paths.items()}
        n = len(outs['robust'])
        rr = list(refs)[-n:] if n else []
        if len(rr) < n: rr = [rr[0] if rr else 1.0] * (n - len(rr)) + rr
        inst = list(self.inst_ring)[-n:] if n else []
        if len(inst) < n: inst = [None] * (n - len(inst)) + inst
        jumps = list(self.jump_ring)[-n:] if n else []
        if len(jumps) < n: jumps = [False] * (n - len(jumps)) + jumps
        for i in range(n):
            blank = False
            if self.blanker and jumps[i]:
                self.blank_left = self.nb_hang
            if self.blank_left > 0:
                blank = True; self.blank_left -= 1
            for name, p in self.paths.items():
                sink = self.sink if name == self.active else (lambda *a: None)
                p.level(outs[name][i], rr[i], self.timing.unit, sink, blank=blank)
            self.maybe_change_path()

    def sink(self, is_mark, d, snr=None):
        if is_mark is None: self.timing.gap_running(d)
        else: self.timing.interval(is_mark, d, snr)

    def update_wanted(self):
        super().update_wanted()
        if getattr(self, 'qrn', False): self.wanted = 'robust'

    def switch(self, k, tone=None):
        for pth in self.paths.values(): pth.normalise = getattr(self.paths['robust'], 'normalise', True)
        self.target = k; self.challenger = None; self.chal_frames = 0; self.inactive_frames = 0
        self.tone = tone if tone is not None else self.fine_tone(self.freqs[k])
        for p in self.paths.values(): p.reset()
        self.gate.flush()
        self.timing = self.new_timing()
        self.update_wanted()
        self.active = self.wanted if self.force_mode == 'auto' else self.force_mode
        self.detect(self.ring, self.ref_ring)
        self.replayed = True


# instantaneous (unsmoothed) reference ring, needed by the blanker
_orig_frame = Decoder3.frame
def _frame_with_inst(self, p):
    _orig_frame(self, p)
    if not hasattr(self, 'inst_ring'): self.inst_ring = []
    self.inst_ring = (self.inst_ring + [self.ref_hist[-1]])[-int(1.6 / DT):]
    if not hasattr(self, 'base_ring'): self.base_ring = []; self.base = self.ref_hist[-1]
    if self.frames % 10 == 0:
        self.base = float(np.median(self.inst_ring[-100:]))
    self.base_ring = (self.base_ring + [self.base])[-int(1.6 / DT):]
    # Static crash = the quiet channels jump >= nb_k within 8 ms (AGC recovery rises far slower).
    ir = self.inst_ring
    if getattr(self, 'edge_narrow', False) and self.narrow:
        jump = False                       # behind a narrow filter the radio has already confined crashes
    elif getattr(self, 'broadband', False):
        # Static crash = most passband channels jump >= nb_k within 8 ms. A station keying lifts a few.
        ph = self.p_hist
        if len(ph) >= 5:
            prev = np.min(np.array(ph[:-1]), axis=0)
            jumped = (ph[-1] > self.nb_k * prev) & self.passband
            jump = jumped.sum() >= 0.6 * max(1, self.passband.sum())
        else:
            jump = False
    else:
        jump = len(ir) > 5 and ir[-1] > self.nb_k * min(ir[-5:-1]) and ir[-1] > self.nb_k / 2 * self.base
    if not hasattr(self, 'jump_ring'): self.jump_ring = []; self.jump_frames = []
    self.jump_ring = (self.jump_ring + [jump])[-int(1.6 / DT):]
    if jump and (not self.jump_frames or self.frames - self.jump_frames[-1] > 10):
        self.jump_frames.append(self.frames)
    self.jump_frames = [f for f in self.jump_frames if self.frames - f < 2500]   # last 5 s
    self.qrn = len(self.jump_frames) >= 3
    if self.qrn and self.force_mode == 'auto': self.wanted = 'robust'
Decoder4.frame = _frame_with_inst


if __name__ == '__main__':
    import realsim as r, sys
    from multiprocessing import Pool
    cfgs = {'v2 (current)': dict(blanker=False, gate=False), 'squelch 0 (+blanker)': dict(squelch=0),
            'squelch 3 (default)': dict(squelch=3), 'squelch 6': dict(squelch=6)}
    def run(name):
        def mk():
            d = Decoder4(**cfgs[name]); return d
        class W:
            def __init__(s): s.d = mk()
            def process(s, x): s.d.process(x)
            @property
            def out(s): s.d.finish(); return s.d.out
        return name, r.quality(W, r.GIBBERISH)
    with Pool(2) as p: res = dict(p.map(run, cfgs))
    names = list(cfgs)
    print(f"{'scenario':26s} " + ' '.join(f'{n:>22s}' for n in names))
    print(f"{'':26s} " + ' '.join(f'{"wrong/recall":>22s}' for n in names))
    for sc in r.GIBBERISH:
        print(f'{sc:26s} ' + ' '.join(f"{res[n][sc]['wrong_chars']:>12d} {res[n][sc]['recall']:>8.0%}" for n in names))
    for n in names:
        tot_wrong = sum(v['wrong_chars'] for v in res[n].values())
        rec = np.mean([v['recall'] for k, v in res[n].items() if k not in ('noise_only', 'qrn_noise_only', 'undecodable_m10db', 'marginal_m6db')])
        print(f'{n:22s} total wrong chars shown: {tot_wrong:4d}   mean recall (decodable): {rec:.1%}')
