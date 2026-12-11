# CW Station

A native macOS app for operating CW on a Yaesu FTDX10 over its single USB cable. It decodes received CW, sends keyboard CW with macros, and controls frequency and mode. You don't need Hamlib, flrig, a WinKeyer or a DigiRig.

**Download:** every push to `main` is tested and built by GitHub Actions and published as the **Latest build** pre-release (`CWStation-macOS.zip`). Tag `vX.Y.Z` for a versioned release. The app is ad-hoc signed, so on first launch right-click it and choose **Open** (or run `xattr -dr com.apple.quarantine CWStation.app`).

## Why transmit works the way it does

The FTDX10 CAT reference manual shows that `KY` **cannot send free text**. It only plays stored memories: `KM1<text>;` loads up to 50 characters, then `KY6;` plays them. The manual also documents **no command that stops** `KY` playback once it starts. WRL is right to refuse it, and this app doesn't use it to send.

The radio's USB cable carries two serial ports:

| Port | Role in this app |
|---|---|
| Enhanced COM port (CP2105 interface 0) | CAT: frequency, mode, TX status, keyer speed, break-in |
| Standard COM port (CP2105 interface 1) | CW keying on its **DTR** (or RTS) line, set in menu **PC KEYING** |

The app times every dit and dah itself and keys the radio through DTR. STOP drops the line at once, on the thread that pressed it, without waiting for the keyer.

## Safety design

- **Nothing transmits on connect or reconnect.** CAT discovery only sends `ID;` and read commands, and never `TX1`, `MX1` or `KY`. A unit test checks this.
- **Discovery never opens the keying port.** Opening a serial port can briefly raise DTR, so automatic discovery only probes CP2105 interface 0.
- **Transmit has to be armed.** The keying port opens only when you flip the **TX** switch. It closes automatically if the radio disconnects.
- **Stop paths:** the STOP button, the Esc key (works even while typing), the Transmit menu, disarming, and losing the radio connection.
- **Watchdog:** a separate timer forces key-up if the line stays down longer than 12 dits (minimum 0.5 s). No real Morse element is that long. A test simulates a stalled keyer thread to check this.
- **Process exit:** both lines are cleared on open and on close. The port uses HUPCL, so the driver drops DTR/RTS even if the app crashes.

## Radio setup (one time)

1. Connect the FTDX10's rear USB port to the Mac. On recent macOS the Silicon Labs CP2105 needs no driver. If no ports appear, install the Silicon Labs VCP driver.
2. On the radio, set **PC KEYING** (CW settings, menu 02-16) to **DTR**.
3. Note the **CAT RATE** setting. The app tries 38400, 4800, 9600 and 19200 baud automatically.
4. Turn on **BK-IN** (break-in). Without it, keying produces sidetone only. The app warns about this and offers a button to turn it on.
5. Set **USB OUT LEVEL** so the receive audio doesn't clip.

## Building

Requires macOS 14+ and Xcode 15+ (Swift 5.9).

```bash
cd CWStation
swift test                 # Morse, CAT protocol, simulated radio, keyer timing/stop/watchdog, decoder accuracy
swift run CWStation        # quick run without a bundle
./scripts/build-app.sh     # builds build/CWStation.app (universal, ad-hoc signed, with microphone permission text)
open build/CWStation.app
```

You can also open `Package.swift` in Xcode. Use the bundled `.app` for real use, because macOS needs the Info.plist microphone description to grant audio access.

**Try it without the radio:** Settings → Radio → **Demo radio** uses a simulated FTDX10 for CAT. Keying goes to a recorder instead of the transmitter.

## First on-air checklist

Work through these in order, at low power or into a dummy load:

1. The connection pill turns green and the frequency follows the VFO knob.
2. Changing CW/CW-R and typing a new frequency (click the frequency) both work.
3. Arm TX with BK-IN **off**, type `E E E`, and check you hear sidetone. This confirms DTR keying with no RF.
4. Turn BK-IN on, send `TEST`, and press **Esc** in the middle of a long dah run (`TTTTTTTT`). RF should stop immediately.
5. Check that the WPM display follows the radio's speed knob, and the other way round.
6. Tune to a CW signal. The decoder should lock on and print text. Click the waterfall to choose a different signal.

If anything misbehaves, **Window → Diagnostics** shows every CAT command and response. "Copy all" copies the log for a bug report.

## Decoder

Signal path, at 8 kHz:

1. **Tone acquisition:** finds a spectral peak that persists across 4 frames, or uses the tone you click on the waterfall. Automatic frequency control follows slow drift.
2. **Demodulation:** quadrature mix to baseband, then two one-pole low-pass filters. Bandwidth is selectable from 50 to 250 Hz.
3. **Adaptive levels:** noise floor, mark level (updated per element, so it follows QSB), and a noise gate set at about the 98th percentile of noise level. Noise alone never prints letters.
4. **Speed:** a robust search for the dit length that best explains the last 20 marks. It tolerates glitches and heavy or light weighting. The first 6 elements are buffered and replayed once the speed is known, so the first callsign isn't lost.
5. **Confidence:** a blend of signal-to-noise, how well the timing fits, and the rate of unrecognised characters.

Reference-model results on synthetic signals (40-character POTA exchange; SNR measured in 2.5 kHz):

| Condition | Character error rate |
|---|---|
| 12–40 WPM, clean or 0 dB SNR | 0 % |
| 20 WPM, −3 dB SNR | 3–5 % |
| 15 % timing jitter (sloppy fist) | 4–6 % |
| Heavy (3.6:1) or light (2.4:1) weighting | ~1 % |
| 15 dB QSB fades at 10 dB SNR | ~20 % (an area to improve) |

Before adding machine learning, the next step is to evaluate on **recorded** on-air audio. Recorded-audio playback for decoder testing is on the roadmap.

## Project layout

```
Sources/CWCore/        testable, no UI
  Morse/               alphabet, prosigns, PARIS/Farnsworth timing
  Decoder/             CWDecoder, SpectrumAnalyzer + ToneDetector (vDSP), SignalSynth
  Radio/               SerialPort (POSIX), SerialPortScanner (IOKit), YaesuCAT, FTDX10Profile,
                       CATController (serialised queue, polling, reconnect), SimulatedFTDX10
  Keyer/               KeyLine (DTR/RTS), CWKeyer (timing thread, stop, watchdog)
  Macros/              macros and {VARIABLE} expansion
Sources/CWStation/     SwiftUI app: AppModel, AudioInput (AVAudioEngine), views
Tests/CWCoreTests/     unit tests with a simulated radio and synthetic CW audio
Tools/                 decoder_reference.py (NumPy model used to tune the decoder)
```

**Adding another radio** (FT-891, FT-710, FTX-1…): create a new `RadioProfile` with its ID, baud rates and mode codes from *that radio's* CAT manual. Then confirm its USB keying menu. Don't assume the commands match the FTDX10's.

## Keyboard

- **Esc:** stop sending and clear the queue
- **F1–F12:** macros. On a laptop keyboard you may need fn, or turn on "Use F1, F2, etc. keys as standard function keys".
- **Return:** sends the line (when "Send as I type" is off)
- **⇧⌘T:** arm or disarm transmit
- **⇧⌘C / ⌘S / ⌘K:** copy, save or clear decoded text

## Roadmap

Recorded-audio playback for decoder testing, callsign extraction and highlighting, ADIF logging, Wavelog, POTA spots, multi-signal decoding, practice mode.
