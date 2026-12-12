"""Decoder v4 reference: three detectors decode in parallel; show the one producing the best copy.

  sensitive : gentle filter, absolute level            (weak signals, open band)
  sharp     : sharp filter, absolute level, debounce   (crowded band: many stations keying nearby)
  levelled  : sharp filter, noise-referenced, debounce (AGC ducking from one strong neighbour, static)

Each has its own timing classifier and word gate. Every finished word is scored on how much it looks
like real CW traffic (callsigns, exchanges, Q-codes, numbers vs. "E T EE" fragments and unknowns);
the detector with the best score over the last 8 s is shown, switching only between words.
"""
import numpy as np
import decoder_reference as d3
from decoder_reference import Path, Decoder3, DT
from decoder_quality import Path4, Timing4, WordGate, Decoder4, plausible, NOISY

NAMES = ['sensitive', 'sharp', 'levelled']


class Channel:
    """One detector's own decoding chain and its quality record."""

    def __init__(self, owner, name, manual_wpm, squelch):
        self.owner = owner; self.name = name
        self.gate = WordGate(squelch)
        self.timing = Timing4(self.on_char, self.on_space, manual_wpm)
        self.word = []
        self.history = []        # (frame, score, accepted_text)

    def on_char(self, ch, snr, terr):
        self.word.append((ch, snr, terr))
        self.gate.char(ch, snr, terr)

    def on_space(self):
        if not self.word: return
        w = ''.join(c for c, _, _ in self.word)
        terr = float(np.mean([t for _, _, t in self.word]))
        before = len(self.gate.shown)
        self.gate.space()
        accepted = self.gate.shown[before:]
        score = word_score(w, terr)
        self.history.append((self.owner.frames, score, accepted))
        self.word = []
        self.owner.word_done(self)

    def score(self, now, window=4000):
        return sum(s for f, s, _ in self.history if now - f < window)


def word_score(w, terr):
    """+ for words that look like real traffic, - for fragments: garbage must cost, not add up."""
    unknown = w.count('*')
    if plausible(w) and not unknown:
        s = 3 + 0.3 * min(len(w), 6)
    elif len(w) <= 2 and all(c in NOISY for c in w):
        s = -2
    else:
        s = -1
    s -= 2 * unknown
    if terr > 0.35: s -= 1
    return s


class Decoder5(Decoder4):
    def __init__(self, pitch=600.0, manual_wpm=None, squelch=3.0, hist_median=True, edge_narrow=True, **kw):
        self.hist_median = hist_median; self.edge_narrow = edge_narrow
        super().__init__(pitch, manual_wpm, 'auto', squelch, **kw)
        self.squelch = squelch
        p_sens, p_sharp, p_lev = Path4(False), Path4(True), Path4(True)
        p_sharp.normalise = False; p_lev.normalise = True; p_sens.normalise = False
        for p in (p_sens, p_sharp, p_lev): p.extra_gate = max(0.0, squelch - 3) * 0.5
        self.paths = {'sensitive': p_sens, 'sharp': p_sharp, 'levelled': p_lev}
        self.new_channels()
        self.leader = 'sensitive'
        self.shown = ''

    def new_channels(self):
        self.ch = {n: Channel(self, n, self.manual_wpm, self.squelch) for n in NAMES}

    # every detector feeds its own channel
    def detect(self, x, refs):
        outs = {name: p.filter(x, self.tone) for name, p in self.paths.items()}
        n = len(outs['sharp'])
        rr = list(refs)[-n:] if n else []
        if len(rr) < n: rr = [rr[0] if rr else 1.0] * (n - len(rr)) + rr
        jumps = list(self.jump_ring)[-n:] if n else []
        if len(jumps) < n: jumps = [False] * (n - len(jumps)) + jumps
        for i in range(n):
            if self.blanker and jumps[i]: self.blank_left = self.nb_hang
            blank = self.blank_left > 0
            if blank: self.blank_left -= 1
            for name, p in self.paths.items():
                c = self.ch[name]
                def sink(is_mark, d, snr=None, c=c):
                    if is_mark is None: c.timing.gap_running(d)
                    else: c.timing.interval(is_mark, d, snr)
                p.level(outs[name][i], rr[i], c.timing.unit, sink, blank=blank)

    def word_done(self, ch):
        now = self.frames
        scores = {n: c.score(now) for n, c in self.ch.items()}
        best = max(scores, key=scores.get)
        if best != self.leader and scores[best] > scores[self.leader] + 2:
            self.leader = best
        if ch.name == self.leader:
            self.shown += ch.history[-1][2]

    @property
    def out(self):
        return self.shown if self.use_gate else self.ch[self.leader].gate.shown

    @out.setter
    def out(self, v): pass

    @property
    def timing(self):
        return self.ch[self.leader].timing if hasattr(self, 'ch') else self._t

    @timing.setter
    def timing(self, v): self._t = v

    def finish(self):
        for c in self.ch.values():
            if c.word: c.on_space()

    def switch(self, k, tone=None):
        self.target = k; self.challenger = None; self.chal_frames = 0; self.inactive_frames = 0
        self.tone = tone if tone is not None else self.fine_tone(self.freqs[k])
        for p in self.paths.values(): p.reset()
        if hasattr(self, 'ch'):
            self.finish()
            self.new_channels()
        self.detect(self.ring, self.ref_ring)
        self.replayed = True

    def maybe_change_path(self): pass


if __name__ == '__main__':
    import realsim as r, sys, json
    from multiprocessing import Pool
    SC = r.CONTEST_SET + ['qrn_8db', 'cw500_agc_3db', 'weak_at_pitch_strong_qrm', 'ssb_agc_m3db',
                          'qrm_strong_180hz', 'sloppy_fist', 'ssb_agc_10db', 'noise_only', 'qrn_noise_only']
    def run(sq):
        class W:
            def __init__(s): s.d = Decoder5(squelch=sq, broadband=True, ref_p10=True)
            def process(s, x): s.d.process(x)
            @property
            def out(s): s.d.finish(); return s.d.out
        return sq, r.quality(W, SC, seeds=range(3))
    with Pool(2) as p: res = dict(p.map(run, [0.0, 3.0]))
    import json; json.dump({str(k): v for k, v in res.items()}, open('/tmp/d5res.json', 'w'))
    print(f"{'scenario':26s}{'squelch 0':>20s}{'squelch 3':>20s}")
    for sc in SC:
        print(f'{sc:26s}' + ''.join(f"{res[q][sc]['wrong_chars']:>11d} {res[q][sc]['recall']:>7.0%} " for q in (0.0, 3.0)))


class Decoder6(Decoder5):
    """Decoder5 + word-by-word voting: words from the three chains that end within 0.3 s of each other
    are compared; a word two chains agree on wins, otherwise the leader's version is shown."""

    SLOT = 150          # frames (0.3 s)

    def __init__(self, *a, **kw):
        self.slots = []                    # list of dicts: {first_frame, words: {name: (raw, accepted)}}
        super().__init__(*a, **kw)

    def word_done(self, ch):
        now = self.frames
        scores = {n: c.score(now) for n, c in self.ch.items()}
        best = max(scores, key=scores.get)
        if best != self.leader and scores[best] > scores[self.leader] + 2:
            self.leader = best
        raw = ch.last_raw; acc = ch.history[-1][2]
        for slot in self.slots:
            if ch.name not in slot['words'] and now - slot['first'] <= self.SLOT:
                slot['words'][ch.name] = (raw, acc); break
        else:
            self.slots.append({'first': now, 'words': {ch.name: (raw, acc)}})
        self.resolve(now)

    def resolve(self, now, force=False):
        while self.slots:
            slot = self.slots[0]
            if not force and len(slot['words']) < len(self.ch) and now - slot['first'] <= self.SLOT:
                break
            self.slots.pop(0)
            words = slot['words']
            votes = {}
            for n, (raw, acc) in words.items(): votes.setdefault(raw, []).append(n)
            agreed = [r for r, ns in votes.items() if len(ns) >= 2]
            if agreed:
                r = agreed[0]
                accs = [words[n][1] for n in votes[r] if words[n][1]]
                self.shown += accs[0] if accs else ''
            elif self.leader in words:
                self.shown += words[self.leader][1]

    def finish(self):
        super().finish()
        self.resolve(self.frames + 10 ** 6, force=True)


_orig_on_space = Channel.on_space
def _on_space(self):
    if self.word: self.last_raw = ''.join(c for c, _, _ in self.word)
    _orig_on_space(self)
Channel.on_space = _on_space
