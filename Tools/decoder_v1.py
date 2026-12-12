"""Reference model of the Swift decoder. Mirrors CWDecoder.swift step for step."""
import numpy as np

MORSE = {
 'A':'.-','B':'-...','C':'-.-.','D':'-..','E':'.','F':'..-.','G':'--.','H':'....','I':'..','J':'.---',
 'K':'-.-','L':'.-..','M':'--','N':'-.','O':'---','P':'.--.','Q':'--.-','R':'.-.','S':'...','T':'-',
 'U':'..-','V':'...-','W':'.--','X':'-..-','Y':'-.--','Z':'--..',
 '0':'-----','1':'.----','2':'..---','3':'...--','4':'....-','5':'.....','6':'-....','7':'--...','8':'---..','9':'----.',
 '/':'-..-.','?':'..--..','.':'.-.-.-',',':'--..--','=':'-...-','+':'.-.-.',
}
REV = {v:k for k,v in MORSE.items()}

def synth(text, wpm, fs=8000, tone=600, snr_db=10, jitter=0.0, dahratio=3.0, rng=None, lead=0.5):
    rng = rng or np.random.default_rng(1)
    dot = 1.2/wpm
    segs = [(False, lead)]
    for wi, word in enumerate(text.split(' ')):
        if wi: segs.append((False, 7*dot*(1+jitter*rng.standard_normal())))
        for ci, ch in enumerate(word):
            if ci: segs.append((False, 3*dot*(1+jitter*rng.standard_normal())))
            for ei, el in enumerate(MORSE[ch]):
                if ei: segs.append((False, dot*(1+jitter*rng.standard_normal())))
                d = dot if el=='.' else dahratio*dot
                segs.append((True, max(0.2*dot, d*(1+jitter*rng.standard_normal()))))
    segs.append((False, lead))
    env = np.concatenate([np.full(int(d*fs), 1.0 if on else 0.0) for on,d in segs])
    # 5 ms raised-cosine edges
    k = int(0.005*fs); w = np.hanning(2*k)[:k]; w = w/w.sum()*0+w
    env = np.convolve(env, np.ones(k)/k, mode='same')
    t = np.arange(len(env))/fs
    sig = env*np.sin(2*np.pi*tone*t)
    # SNR defined in 2500 Hz noise bandwidth (ham convention), signal power = 0.5
    noise_power_total = 0.5/10**(snr_db/10) * (fs/2)/2500
    noise = rng.standard_normal(len(sig))*np.sqrt(noise_power_total)
    return (sig+noise).astype(np.float32)

class Decoder:
    def __init__(self, fs=8000, bandwidth=100.0, hop=16):
        self.fs=fs; self.hop=hop; self.tone=None; self.bw=bandwidth
        self.phase=0.0
        self.alpha = 1-np.exp(-2*np.pi*(bandwidth/2)/fs)
        self.zi=None; self.acc=np.zeros(0)
        self.lo=None; self.hi=None
        self.state=False; self.run=0
        self.frame_dt = hop/fs
        self.dot=None; self.marks=[]
        self.sym=''; self.out=''; self.space_emitted=0
        self.fft_buf=np.zeros(0,dtype=np.float32); self.spec=None
        self.hist=[]; self.since_mark=0; self.warm=None
    def detect_tone(self, x):
        # needs a peak that persists in the same place across several spectra
        self.fft_buf=np.concatenate([self.fft_buf,x])
        while len(self.fft_buf)>=1024:
            seg=self.fft_buf[:1024]; self.fft_buf=self.fft_buf[512:]
            p=np.abs(np.fft.rfft(seg*np.hanning(1024)))**2
            self.spec = p if self.spec is None else 0.7*self.spec+0.3*p
            f=np.arange(len(p))*self.fs/1024
            band=(f>=250)&(f<=1200)
            idx=int(np.argmax(np.where(band,self.spec,0)))
            med=np.median(self.spec[band])
            strong = self.spec[idx] > 10*med
            if strong and getattr(self,'cand',None) is not None and abs(idx-self.cand)<=1:
                self.cand_n+=1
            else:
                self.cand=idx if strong else None; self.cand_n=1 if strong else 0
            if self.cand_n>=4:
                # parabolic interpolation for sub-bin accuracy
                a,b,cc=np.log(self.spec[idx-1:idx+2]+1e-20)
                off=0.5*(a-cc)/(a-2*b+cc)
                self.tone=(idx+off)*self.fs/1024
    def process(self, x):
        from scipy.signal import lfilter
        if self.tone is None:
            self.pre=np.concatenate([getattr(self,'pre',np.zeros(0)),x])[-int(1.5*self.fs):]
            self.detect_tone(x)
            if self.tone is None: return
            x=self.pre; self.pre=np.zeros(0)
        n=np.arange(1,len(x)+1); w=2*np.pi*self.tone/self.fs
        ph=self.phase+w*n; self.phase=ph[-1]%(2*np.pi)
        z=x*np.exp(-1j*ph)
        a=self.alpha; b=[a]; den=[1,-(1-a)]
        if self.zi is None: self.zi=[np.zeros(1,complex),np.zeros(1,complex)]
        z,self.zi[0]=lfilter(b,den,z,zi=self.zi[0]); z,self.zi[1]=lfilter(b,den,z,zi=self.zi[1])
        self.acc=np.concatenate([self.acc,np.abs(z)**2])
        while len(self.acc)>=self.hop:
            self.frame(self.acc[:self.hop].mean()); self.acc=self.acc[self.hop:]
    def frame(self, p):
        # post-detection matched smoothing ~0.4 dot
        u=self.unit(); k=int(round(min(0.012,max(0.002,0.25*u))/self.frame_dt))
        self.hist.append(p); self.hist=self.hist[-64:]
        L=10*np.log10(np.mean(self.hist[-k:])+1e-12)
        self.Lh=(getattr(self,'Lh',[])+[L])[-5:]
        Ls=min(self.Lh)   # sustained level over ~10 ms: ignores noise spikes
        self.nf=getattr(self,'nf',0)+1
        if self.nf<=50:   # 100 ms settle: learn the noise floor, decide nothing
            self.lo = L if self.lo is None else self.lo+(L-self.lo)/self.nf
            self.hi = self.lo+3; self.npk=self.lo+6
            return
        span=self.hi-self.lo
        Ahi=10**(self.hi/20); Alo=10**(self.lo/20); A=10**(L/20)
        mid=Alo+0.5*(Ahi-Alo); h=0.1*(Ahi-Alo)
        on=self.state
        if self.hi < self.npk+(3 if not self.state else 1) or span<6: on=False
        elif A>mid+h: on=True
        elif A<mid-h: on=False
        # decision-directed level tracking
        if on:
            self.hi += (0.3*(Ls-self.hi) if Ls>self.hi else 0.02*(L-self.hi))
            self.since_mark=0
        else:
            self.lo += 0.02*(L-self.lo)
            # ~98th-percentile tracker of noise level: the squelch gate
            self.npk += 0.01 if Ls>self.npk else -0.0002
            self.npk = min(max(self.npk,self.lo+3),self.lo+10)
            if Ls>self.hi: self.hi += 0.3*(Ls-self.hi)
            self.since_mark+=1
            if self.since_mark*self.frame_dt>4*self.unit(): self.hi += 0.002*((self.npk)-self.hi)
        self.hi=max(self.hi,self.lo+3)
        if on: self.mark_peak=max(getattr(self,'mark_peak',-999),Ls)
        if self.state and not on and self.run*self.frame_dt>0.012:
            self.hi += 0.5*(self.mark_peak-self.hi)   # follow QSB element by element
        if not on: self.mark_peak=-999
        if on==self.state:
            self.run+=1
            if not on: self.check_space()
        else:
            self.transition(self.run*self.frame_dt)
            self.state=on; self.run=1
    def unit(self):
        return self.dot if self.dot else 0.06
    WARMUP=6
    def transition(self, dur):
        if self.dot is None or getattr(self,'warm',None) is not None:
            # warm-up: collect events until the speed is known, then replay them
            if self.warm is None: self.warm=[]
            if self.state and dur<0.012: return
            self.warm.append((self.state,dur))
            if self.state:
                self.marks.append(dur)
            if len(self.marks)>=self.WARMUP:
                self.dot=0.06; self.update_dot(force=True)
                ev=self.warm; self.warm=None
                for st,d in ev:
                    if st: self.classify_mark(d)
                    else: self.classify_gap(d)
            return
        if self.state:
            if dur < 0.35*self.unit(): return
            self.marks.append(dur); self.marks=self.marks[-20:]
            self.update_dot()
            self.classify_mark(dur)
    def classify_mark(self, dur):
        self.sym += '.' if dur < 2.0*self.unit() else '-'
        self.space_emitted=0
    def classify_gap(self, gap):
        u=self.unit()
        if self.sym and gap>2.0*u:
            c=REV.get(self.sym,'*') if len(self.sym)<=7 else '*'
            self.out += c; self.sym=''; self.space_emitted=1
        if self.space_emitted==1 and gap>5.0*u:
            self.out+=' '; self.space_emitted=2
    def check_space(self):
        if self.dot is None or getattr(self,'warm',None) is not None: return
        self.classify_gap(self.run*self.frame_dt)
    GRID=np.exp(np.linspace(np.log(0.02),np.log(0.24),80))
    def update_dot(self, force=False):
        m=np.array([v for v in self.marks if v>=0.012])
        if len(m)==0: return
        if len(m)<3: return
        l=np.log(m)[None,:]; g=np.log(self.GRID)[:,None]
        e=np.minimum(np.abs(l-g),np.abs(l-g-np.log(3.0)))
        cost=np.minimum(e*e/0.09,1.0).sum(axis=1)
        # mild preference for the previous estimate, breaks all-dit/all-dah ties
        prev=np.log(self.dot if self.dot else 0.06)
        cost+=(0.0 if force else 0.3)*np.abs(np.log(self.GRID)-prev)
        est=self.GRID[int(np.argmin(cost))]
        r=est/(self.dot or est)
        self.dot = est if (force or r>1.4 or r<0.7) else 0.7*self.dot+0.3*est

def cer(ref, hyp):
    d=list(range(len(hyp)+1))
    for i,a in enumerate(ref,1):
        p=d[:]; d[0]=i
        for j,b in enumerate(hyp,1):
            d[j]=min(p[j]+1,d[j-1]+1,p[j-1]+(a!=b))
    return d[-1]/len(ref)

if __name__=='__main__':
    text='CQ POTA DE W1AW K W1AW 5NN K-1234 TU 73'.replace('-','/')
    for wpm in (12,20,30,40):
        for snr in (20,6,0,-3):
            for jit in (0.0,0.15):
                errs=[]
                for seed in range(3):
                    x=synth(text,wpm,snr_db=snr,jitter=jit,rng=np.random.default_rng(seed))
                    d=Decoder();
                    for k in range(0,len(x),256): d.process(x[k:k+256])
                    errs.append(cer(text,d.out.strip()))
                print(f'wpm={wpm:2d} snr={snr:3d} jit={jit:.2f} CER={np.mean(errs):.3f}  e.g. {d.out.strip()!r}')
