# ``InHausEQ``

Shape system audio on macOS with headphone correction, a ten-band equalizer, and per-app volume controls.

## Follow the audio path

`AudioController` creates a global Core Audio process tap. When an app needs its own volume, `AppVolumeManager` gives it a separate pipeline and excludes its processes from the global tap. This prevents the same audio from playing twice.

Each `TapPipeline` passes stereo samples to `eq_process` in `DSP/eq_dsp.c`. The engine applies the headphone filters, manual bands, combined preamp, smoothed volume, and a stereo-linked peak limiter. Turning off EQ removes the filters and preamp while keeping volume controls active.

`SpectrumAnalyzer` reads samples from before and after processing. It combines power across pipelines so the graph includes apps with independent volume controls.

## Change a profile

`EQModel` keeps the headphone correction separate from manual adjustments. A slider displays their sum at its frequency. Editing the displayed value changes the manual adjustment. Selecting another profile clears the previous adjustments.

`ProfileStore` saves settings by output device in `~/Library/Application Support/InHausEQ/profiles.json`. `HeadphonePicker` searches the AutoEQ catalog. `StudioProfile` lists the current output’s imports separately. `AutoEQCatalog` keeps imports in `imported-headphones.json` alongside the device profiles.

## Match Apple Music

When matching is enabled, `MusicRate` asks Music for the playing track’s sample rate. The controller requests a change only when the device supports the reported rate and the current rate differs. A rate change rebuilds the pipelines because filter coefficients depend on the sample rate. If matching stalls, check the status below the switch, Automation permission for Music, and the output’s supported rates.

## Verify a change

Run a Debug build and look for `eq_selftest: 7/7 passed` in the Xcode console. These checks exercise the signal processor. To check routing separately, play two apps, mute one, and verify that the other remains audible. Switch outputs and confirm that each device restores its own profile.
