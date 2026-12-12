"""Realistic receive-chain simulator: what the decoder actually gets from an FTDX10's USB audio.

Signal(s) -> + white noise -> radio IF filter (CW 500 Hz or SSB 2.4 kHz) -> QSB -> AGC -> output.
SNR is quoted in 2500 Hz, as before.
"""
import numpy as np
from scipy.signal import butter, sosfilt
import decoder_v1 as c
import ctypes, os
_lib = ctypes.CDLL(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'libagc.so'))

FS = 8000

def keyed(text, wpm, tone, fs=FS, jitter=0.0, dahratio=3.0, rng=None, lead=0.6, total=None, amp=1.0):
    rng = rng or np.random.default_rng(1)
    x = c.synth(text, wpm, fs=fs, tone=tone, snr_db=300, jitter=jitter, dahratio=dahratio, rng=rng, lead=lead)
    x = x * amp
    if total is not None:
        x = np.pad(x, (0, max(0, total - len(x))))[:total]
    return x

def radio(sig, snr_db, rng, filt='ssb', pitch=600, agc='fast', qsb=None, qrn=0.0):
    n = len(sig)
    sigma = np.sqrt(0.5 / 10 ** (snr_db / 10) * (FS / 2) / 2500)
    x = sig + rng.standard_normal(n) * sigma
    if qrn:
        # static crashes: Poisson bursts of broadband noise, 1-6 ms decay, 15-35 dB over the noise
        t = 0.0
        while True:
            t += rng.exponential(1 / qrn)
            i = int(t * FS)
            if i >= n: break
            L = int(0.03 * FS)
            tau = rng.uniform(0.001, 0.006) * FS
            amp = sigma * 10 ** (rng.uniform(15, 35) / 20)
            seg = rng.standard_normal(min(L, n - i)) * amp * np.exp(-np.arange(min(L, n - i)) / tau)
            x[i:i + len(seg)] += seg
    if qsb:
        rate, depth = qsb
        t = np.arange(n) / FS
        x = x * 10 ** ((-depth / 2 + depth / 2 * np.sin(2 * np.pi * rate * t + rng.uniform(0, 6))) / 20)
    if filt == 'ssb':
        sos = butter(6, [300, 2700], btype='band', fs=FS, output='sos')
    else:
        w = {'cw500': 250, 'cw300': 150, 'cw250': 125}[filt]
        sos = butter(6, [pitch - w, pitch + w], btype='band', fs=FS, output='sos')
    x = sosfilt(sos, x)
    if agc:
        attack = 1 - np.exp(-1 / (0.002 * FS))
        decay = 1 - np.exp(-1 / ({'fast': 0.08, 'mid': 0.3, 'slow': 1.0}[agc] * FS))
        # peak-follower AGC with a max-gain cap, like a real receiver (C for speed)
        x = np.ascontiguousarray(x, dtype=np.float64); out = np.empty_like(x)
        _lib.agc(x.ctypes.data_as(ctypes.c_void_p), out.ctypes.data_as(ctypes.c_void_p), n,
                 ctypes.c_double(attack), ctypes.c_double(decay))
        x = out
    return (x / (np.max(np.abs(x)) + 1e-9) * 0.5).astype(np.float32)

TEXT = 'CQ POTA DE W1AW W1AW K'
TEXT2 = 'TU 5NN K/1234 73 E E'

def scenario(name, seed):
    rng = np.random.default_rng(seed)
    wpm = rng.uniform(16, 28)
    jit = 0.08
    a = keyed(TEXT, wpm, 600, jitter=jit, rng=rng)
    n = len(a)
    if name == 'ssb_agc_10db':
        return radio(a, 10, rng, 'ssb'), TEXT
    if name == 'cw500_agc_3db':
        return radio(a, 3, rng, 'cw500'), TEXT
    if name == 'ssb_agc_m3db':  # noqa
        return radio(a, -3, rng, 'ssb'), TEXT
    if name == 'ssb_agc_0db':
        return radio(a, 0, rng, 'ssb'), TEXT
    if name == 'qrm_strong_180hz':
        b = keyed(TEXT2 + ' ' + TEXT2, wpm * 1.3, 780, jitter=jit, rng=rng, total=n, amp=2.0)
        return radio(a + b, 8, rng, 'ssb'), TEXT
    if name == 'qsb_12db':
        return radio(a, 8, rng, 'ssb', qsb=(0.25, 12)), TEXT
    if name == 'off_pitch_850':
        a = keyed(TEXT, wpm, 850, jitter=jit, rng=rng)
        return radio(a, 6, rng, 'ssb'), TEXT
    if name == 'sloppy_fist':
        a = keyed(TEXT, wpm, 600, jitter=0.18, dahratio=rng.uniform(2.6, 3.6), rng=rng)
        return radio(a, 8, rng, 'ssb'), TEXT
    if name == 'cw500_agc_10db':
        return radio(a, 10, rng, 'cw500'), TEXT
    if name == 'agc_slow_6db':
        return radio(a, 6, rng, 'ssb', agc='slow'), TEXT
    if name == 'tune_in_late':
        # 4 s of band noise, then the station; then a second over at a different speed
        b = keyed(TEXT2, wpm * 1.4, 600, jitter=jit, rng=rng, lead=0.4)
        sig = np.concatenate([np.zeros(4 * FS), a, b])
        return radio(sig, 6, rng, 'ssb'), TEXT + ' ' + TEXT2
    if name == 'weak_at_pitch_strong_qrm':
        b = keyed(TEXT2 + ' ' + TEXT2, wpm * 1.2, 760, jitter=jit, rng=rng, total=n, amp=4.0)
        return radio(a + b, 6, rng, 'ssb'), TEXT
    if name == 'drift_40hz':
        t = np.arange(n) / FS
        env = np.abs(keyed(TEXT, wpm, 600, jitter=jit, rng=np.random.default_rng(seed))) > 0  # unused
        # re-synthesise with a drifting carrier
        base = c.synth(TEXT, wpm, tone=600, snr_db=300, jitter=jit, rng=np.random.default_rng(seed + 100))
        t = np.arange(len(base)) / FS
        # recover envelope via analytic demod then re-modulate with drift
        from scipy.signal import hilbert
        e = np.abs(hilbert(base))
        f = 600 + 40 * t / t[-1]
        sig = e * np.sin(2 * np.pi * np.cumsum(f) / FS)
        return radio(sig, 8, rng, 'ssb'), TEXT
    if name == 'qrn_8db':
        return radio(a, 8, rng, 'ssb', qrn=4.0), TEXT
    if name == 'qrn_noise_only':
        return radio(np.zeros(20 * FS), 0, rng, 'ssb', qrn=4.0), ''
    if name == 'qsb_deep_3db':
        return radio(a, 3, rng, 'ssb', qsb=(0.2, 20)), TEXT
    if name == 'marginal_m6db':
        return radio(a, -6, rng, 'ssb'), TEXT
    if name == 'undecodable_m10db':
        return radio(a, -10, rng, 'ssb'), TEXT
    if name == 'noise_only':
        return radio(np.zeros(20 * FS), 0, rng, 'ssb'), ''
    raise ValueError(name)

GIBBERISH = ['qrn_8db', 'qrn_noise_only', 'qsb_deep_3db', 'marginal_m6db', 'undecodable_m10db', 'noise_only',
             'weak_at_pitch_strong_qrm', 'cw500_agc_3db', 'ssb_agc_m3db', 'sloppy_fist', 'ssb_agc_10db', 'qrm_strong_180hz']
SCENARIOS = ['ssb_agc_10db', 'cw500_agc_10db', 'cw500_agc_3db', 'ssb_agc_0db', 'agc_slow_6db', 'qrm_strong_180hz',
             'weak_at_pitch_strong_qrm', 'qsb_12db', 'off_pitch_850', 'tune_in_late', 'drift_40hz', 'sloppy_fist', 'noise_only']

def evaluate(make_decoder, seeds=range(4), verbose=False, scenarios=None):
    res = {}
    for sc in scenarios or SCENARIOS:
        errs = []
        for s in seeds:
            x, ref = scenario(sc, s)
            d = make_decoder()
            for k in range(0, len(x), 256):
                d.process(x[k:k + 256])
            out = d.out.strip()
            errs.append(c.cer(ref, out) if ref else min(1.0, len(out.replace(' ', '')) / 20))
            if verbose: print(f'  {sc} s{s}: {out!r}')
        res[sc] = float(np.mean(errs))
    return res

if __name__ == '__main__':
    r = evaluate(lambda: c.Decoder(), verbose=True)
    for k, v in r.items(): print(f'{k:20s} CER={v:.3f}')
    print('mean', np.mean(list(r.values())))


def align_counts(ref, hyp):
    """Levenshtein alignment on non-space characters: (matches, len(ref), len(hyp))."""
    a = ref.replace(' ', ''); b = hyp.replace(' ', '')
    n, m = len(a), len(b)
    D = np.zeros((n + 1, m + 1), int); D[:, 0] = range(n + 1); D[0, :] = range(m + 1)
    for i in range(1, n + 1):
        for j in range(1, m + 1):
            D[i, j] = min(D[i-1, j] + 1, D[i, j-1] + 1, D[i-1, j-1] + (a[i-1] != b[j-1]))
    i, j, match = n, m, 0
    while i > 0 and j > 0:
        if D[i, j] == D[i-1, j-1] + (a[i-1] != b[j-1]):
            match += a[i-1] == b[j-1]; i -= 1; j -= 1
        elif D[i, j] == D[i-1, j] + 1: i -= 1
        else: j -= 1
    return match, n, m

def quality(make_decoder, scenarios, seeds=range(4), attr='out', verbose=False):
    """Per scenario: shown-wrong (gibberish share of displayed chars) and hidden-good (recall loss)."""
    res = {}
    for sc in scenarios:
        M = R = H = 0
        for s in seeds:
            x, ref = scenario(sc, s)
            d = make_decoder()
            for k in range(0, len(x), 256): d.process(x[k:k + 256])
            out = getattr(d, attr).strip()
            m, r, h = align_counts(ref, out); M += m; R += r; H += h
            if verbose: print(f'  {sc} s{s}: {out!r}')
        res[sc] = dict(gibberish=(H - M) / max(1, H), wrong_chars=H - M, recall=M / R if R else 1.0, shown=H)
    return res
