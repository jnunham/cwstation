# Decoder tools

The Swift decoder (`Sources/CWCore/Decoder/CWDecoder.swift`) mirrors `decoder_reference.py`.
`realsim.py` simulates what reaches the decoder from an FTDX10: radio filter (SSB or CW 500/300 Hz),
receiver AGC, neighbouring stations, QSB, drift, weak signals, and a station appearing mid-stream.

```bash
pip install numpy scipy
gcc -O3 -shared -fPIC -o libagc.so agc.c      # fast AGC model used by realsim.py
python3 decoder_reference.py                  # old vs new decoder, all scenarios
```

Change the decoder here first, check every scenario, then port the change to Swift.
