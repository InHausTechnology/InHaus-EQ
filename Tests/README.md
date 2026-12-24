# InHaus EQ checks

Run `bash Tests/run.sh` from the repository root on macOS with Xcode selected.
It checks the DSP, spectrum, compact and wide layouts, headphone imports, process
routing, failed taps, stereo callback bounds and update version comparison. It uses temporary data and synthetic audio.
Real output switching, calls, and Apple Music matching still need a live device test.

## Audio quality checks

Run from the repository root on macOS.

```sh
clang -O2 -Wall -Wextra -IInHausEQ/DSP Tests/audio_quality.c InHausEQ/DSP/eq_dsp.c -o /tmp/inhaus-quality
/tmp/inhaus-quality
```

For memory and undefined behavior checks add `-fsanitize=address,undefined`. Run separately with `-fsanitize=thread` for concurrent updates. To compare against the previous engine, compile with its C file and header directory and add `-DBASELINE` to omit tests for the new headroom API. The old engine is expected to exit with a nonzero status.

## Recorded comparison

The original baseline was taken from commit ec7e675. Tests use stereo 32-bit float samples at 48 kHz unless otherwise stated.

| Measurement | Original | Updated |
| --- | ---: | ---: |
| 1 kHz residual at −1.01 dBFS | 0% | 0% |
| 1 kHz residual at −0.50 dBFS | 0.137050% | 0% |
| 1 kHz residual at −0.10 dBFS | 0.744310% | 0% |
| 1 kHz residual at 0 dBFS | 0.984849% | 0% |
| Full-scale output peak | 0.97366917 | 1.00000000 |
| Added 12 kHz component on 19 + 20 kHz input | −59.19 dBFS | None |
| Largest adjacent sample step during −12 dB preamp change | 0.37437826 | 0.00489004 |
| Largest adjacent sample step when removing +6 dB low shelf | 0.22775793 | 0.00830515 |
| Stereo output for input (+2, −0.5) | (+0.999, −0.5) | (+1, −0.25) |

Residual is the RMS error after fitting a linear gain to the input, relative to the fitted signal. The test also compares the actual float bytes, so an unintended gain change fails even with zero residual. The two-tone test uses two equal cosine waves and measures the 12 kHz component of the output minus the input.

Transition checks use an 80 Hz cosine at half scale and a 100 Hz shelf. The maximum step includes the normal slope of the waveform. It is a discontinuity check, not a listening score.

The suite also checks linked overload recovery, volume and mute, 50,000 concurrent edits, and combined +9 dB headroom compensation and return to flat at 44.1, 48, 96 and 192 kHz. Tests exercise individual DSP engines. They do not measure the Core Audio mix, hardware, codec, or analog output.
