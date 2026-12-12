import realsim as r, decoder_parallel as d5, numpy as np, json
from multiprocessing import Pool
SC = r.CONTEST_SET + ['qrn_8db', 'cw500_agc_3db', 'weak_at_pitch_strong_qrm', 'ssb_agc_m3db', 'ssb_agc_0db',
                      'qrm_strong_180hz', 'sloppy_fist', 'ssb_agc_10db', 'tune_in_late', 'drift_40hz', 'off_pitch_850',
                      'noise_only', 'qrn_noise_only']
def run(args):
    cls, sq = args
    class W:
        def __init__(s): s.d = getattr(d5, cls)(squelch=sq, broadband=True, ref_p10=True)
        def process(s, x): s.d.process(x)
        @property
        def out(s): s.d.finish(); return s.d.out
    return f'{cls} sq{sq:g}', r.quality(W, SC, seeds=range(3))
jobs = [('Decoder6', 0.0), ('Decoder6', 2.0), ('Decoder5', 2.0)]
with Pool(2) as p: res = dict(p.map(run, jobs))
names = list(res)
print(f"{'scenario':26s}" + ''.join(f'{n:>22s}' for n in names))
for sc in SC:
    print(f'{sc:26s}' + ''.join(f"{res[n][sc]['wrong_chars']:>12d} {res[n][sc]['recall']:>7.0%}  " for n in names))
for n in names:
    dec = [k for k in SC if k not in ('noise_only', 'qrn_noise_only', 'cw50_weak')]
    print(f"{n:16s} wrong chars total {sum(v['wrong_chars'] for v in res[n].values()):4d}   mean copy {np.mean([res[n][k]['recall'] for k in dec]):.1%}")
