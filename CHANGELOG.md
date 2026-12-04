# Changelog

## [0.5.0] - 2026-12-04

Requires macOS 27 or later.

### Added

- Dolby TrueHD audio, the lossless track on UHD and Blu-ray remuxes, now
  plays, up to 7.1. TrueHD Atmos plays its lossless 7.1 bed. The decoder is
  written from scratch and bit-exact: it checks its own output against the
  check words in the stream. Files that used to fall back to their lossy
  AC-3 track now open on the TrueHD track.

### Changed

- Seeking is several times faster. On a 4K Blu-ray remux the picture now
  changes 25–80 ms after a seek instead of about 250 ms:
  - the target frame is shown as soon as it is decoded, without waiting for
    audio to restart, and audio teardown no longer delays the video restart;
  - frames before the target that no other frame depends on are skipped
    instead of decoded;
  - frames leave the reorder buffer as early as the stream allows (read from
    the HEVC parameter sets; AV1 needs no reordering) instead of after a
    fixed eight frames. This also shows the first frame of a file sooner.
- The picture follows along while scrubbing or holding an arrow key, with no
  bursts of audio from positions being passed through.
- Audio, the MP4 reader and the AVPlayer path use the macOS 27 AVFoundation
  interfaces: samples are handed to the audio renderer with its async
  receiver, which replaces the polling pump and its watchdog timer.
- TrueHD decoding costs under 1% of one core (133× realtime for 7.1).

### Fixed

- The message shown when the default audio track can't be decoded named the
  fallback track as "/2: …" in files with several audio tracks.

### Verification

- Added `truehd_verify.sh`: decoded PCM must be bit-identical to the ffmpeg
  reference for mono, stereo and 5.1 at 44.1 to 192 kHz with every lossless
  check passing, and corrupted streams must be rejected without crashing. It
  also checks a real file's TrueHD track (`./truehd_verify.sh movie.mkv`).
- Added `seek_verify.sh`: after a seek, the frames shown must be
  pixel-identical to a full decode and in presentation order, on H.264, HEVC
  and AV1 clips with deep B-pyramids, temporal layers and 16 B-frames.

## [0.3.4] - 2026-11-18

### Added

- Black bars baked into the video (4:3 shows pillarboxed in 16:9, widescreen
  films letterboxed in 16:9) are detected and cropped automatically, so Fit
  and Fill work on the real picture. Press C to toggle; the info overlay
  shows when a crop is active.

### Fixed

- The info overlay's MetalFX line no longer mentions a nonexistent filter
  choice.

## [0.3.3] - 2026-11-18

### Fixed

- Files with 5.1 (or other multichannel) AAC audio no longer sit frozen at
  0:00. The AAC magic cookie is now passed to CoreAudio as an MPEG-4
  ES_Descriptor rather than a bare AudioSpecificConfig, and multichannel AAC
  is tagged with AAC's native channel orders.

## [0.3.2] - 2026-10-13

### Added

- Hold Delete and press Return to move the current file to the Trash and
  continue with the next file in the playlist.

## [0.3.1] - 2026-10-04

### Fixed

- Current-file and single-file playlist looping now prebuffer the next pass on
  both playback engines, keeping video and audio running across file boundaries.
- Native playback preserves continuous timestamps and resets DTS decoder history
  at loop boundaries; delayed video frames are drained before the next pass.
- Queued playback retains audio and subtitle selections across loops.
- Replay resumes after the rewind completes; disabling looping removes queued
  repeats and restores normal end-of-file behavior.
- Video details and scale controls keep their intended width.

### Verification

- Added real playback regression checks for AAC and DTS Matroska loops and
  AVPlayer loops, including pause, seek, loop-off, and single-file playlists.


## [0.3.0] - 2026-10-03

Playlists, folder playback, volume controls, and fixes for DTS audio and slow
Matroska seeking. Changes since v0.2.7:

### Added

- **Playlists:** open multiple videos together, choose any entry, add more files,
  and remove entries without deleting the files. The playlist panel highlights
  and scrolls to the current video; playback controls show its position in the list.
- **Folder playback:** open a folder and include videos from its subfolders, in
  natural filename order (`clip2` before `clip10`). Scanning runs off the UI thread
  and excludes hidden files and app-package contents.
- **Shuffle:** play each entry in a shuffled order while keeping the visible list
  stable. Enabling shuffle keeps the current video; Previous retraces that order.
- **Loop modes:** Off, Current File, and Playlist. Playback advances automatically
  at file end; current-file looping reuses the existing playback pipeline. With
  looping off, the final video rewinds and pauses, ready to replay with Space.
- **Playlist persistence:** save M3U8 playlists and open M3U or M3U8 files, including
  relative paths and local `file:` URLs. Duplicate entries are removed.
- **Playlist controls:** Previous/Next buttons, a playlist panel, shuffle and loop
  controls, and a Playback menu. Files that fail to open are skipped when another
  entry is available; an unsuccessful pass stops instead of looping indefinitely.
- **Volume control:** Up/Down adjust volume by 10%, from mute to 100%, with a status
  overlay. Volume applies to both playback engines and carries over between files.
- Explicit Finder/open-panel file-type declarations for WebM and M3U/M3U8 playlists.

### Keyboard changes

- **Q / W:** previous / next file.
- **P:** show or hide the playlist.
- **Up / Down:** raise / lower volume; these keys previously sought by ten seconds.
- **Left / Right:** continue to seek backward / forward by ten seconds.
- **Command-O:** open videos, a folder, or a saved playlist.
- **Shift-Command-O:** open a folder.
- **Option-Command-O:** add files, folders, or saved playlists to the current playlist.

### Fixed

- **DTS dialogue popping and crackling:** decoded PCM now advances on an exact
  sample clock instead of reproducing the tiny gaps and overlaps between rounded
  Matroska timestamps. Real timestamp discontinuities remain intact, and timing
  resets on seeks and sample-rate changes.
- **Slow seeks in long MKV movies:** video seeks now use the video track's index
  entries. Subtitle entries were incorrectly treated as video keyframes, causing
  stalls even on ten-second skips. Later-film seeks in the Lighthouse test dropped
  from roughly 3.1 seconds to 0.16–0.25 seconds on the test machine.
- DTS prediction and synthesis history receive a short warm-up after seeking,
  even when the file does not declare audio pre-roll.
- Laced DTS frames receive codec-derived durations when the container does not
  supply frame durations. Post-seek audio priming uses a shorter buffer than startup.
- **Progress bar and timer jumping backward during seeks:** clicking or dragging
  immediately displays the requested time and keeps it there until playback
  catches up. Old clock updates and obsolete seek completions cannot overwrite it;
  native-engine completion waits for the asynchronous playback-clock time jump.
- **Scale selector appearance:** Off/Fit/Fill now explicitly shows the selected
  option in purple, independently of the system's default segmented-control tint.
- Late seek, end-of-file, and playback-error callbacks from a previous file no
  longer update the newly selected video during rapid playlist navigation.
- Cancelled MP4 setup cannot activate an obsolete playback engine after switching
  files; clearing the playlist tears down playback and releases the sleep assertion.

### Verification

- Added `playback_verify.sh` and regression coverage for mixed subtitle/video cue
  indexes, multiple tracks in one cue point, hour-long PCM timing at 48/44.1 kHz,
  discontinuities, resets, and sample-rate changes.
- Checked the Lighthouse file at 45, 60, 75, and 100 minutes, including ten-second
  seeks; all checked DTS PCM buffers remain contiguous.
- DTS reference-decoder conformance checks pass for all eight existing vectors.
- Playlist checks cover automatic advancement, both loop modes, shuffle, navigation,
  removal, recursive folder scanning, and M3U/M3U8 round trips.

Requires macOS 26 or later and Apple Silicon.

[0.3.0]: https://github.com/dh60/MetalFrame/compare/v0.2.7...v0.3.0

[0.3.1]: https://github.com/dh60/MetalFrame/compare/v0.3.0...v0.3.1
