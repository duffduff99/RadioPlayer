#!/usr/bin/liquidsoap
# RadioPlayer audio engine.
#
# Plays shuffled folders from an SMB share, runs an FM-style processing chain
# (AGC -> EQ -> multiband compression -> limiter -> 15 kHz low-pass -> safety
# clip -> output trim) and never goes silent: if the selected playlist is
# unavailable it falls back to the whole library, then to a local emergency
# folder on the SD card.
#
# Do not edit settings here. They come from /etc/radioplayer/config.yaml via
# `radioplayer generate`, which writes the file included below.
#
# Tested against Liquidsoap 2.2.x and 2.3.x.

%include "/var/lib/radioplayer/generated.liq"

settings.log.stdout := true
settings.log.file := false
settings.log.level := 3
settings.init.allow_root := true
settings.frame.audio.samplerate := 44100
# Frame size comes from the engine profile (config.yaml, engine.low_cpu):
# large frames cut per-frame overhead on slow boards, small ones make
# controls react faster.
settings.frame.duration := rp_frame_seconds
settings.harbor.bind_addrs := [rp_http_bind]

log.important(label="radioplayer", "Starting RadioPlayer engine")

# --------------------------------------------------------------------------
# Runtime state (changed over HTTP, persisted to rp_state_file)
# --------------------------------------------------------------------------

current_playlist = ref(rp_initial_playlist)
volume_db = ref(rp_initial_volume_db)
current_preset = ref(rp_initial_preset)
# "off", "tone" (calibration) or "sweep" (measurement); never persisted.
signal_mode = ref("off")
signal_started = ref(0.)

def clamp(lo, hi, x) =
  if x < lo then lo elsif x > hi then hi else x end
end

def save_state() =
  data = json.stringify(compact=true, {
    playlist = current_playlist(),
    volume_db = volume_db(),
    preset = current_preset()
  })
  try
    file.write(data=data, rp_state_file)
  catch err do
    log.severe(label="radioplayer", "Could not write state file: #{err}")
  end
end

# --------------------------------------------------------------------------
# Sources
# --------------------------------------------------------------------------

# Tag every track with the name of the source it came from, so status can
# report whether we are on the requested playlist or a fallback.
def tag(name, s) =
  metadata.map(fun (_) -> [("rp_source", name)], s)
end

# Track leveling: each song gets one fixed gain from its ReplayGain, read
# from tags or measured when the song is first queued. Boosts are capped so
# quiet songs aren't pushed into the limiter.
#
# Measuring decodes the whole file, and Liquidsoap runs all its threads on
# one core, so the stock enable_replaygain_metadata() (which measures every
# time a song is queued, often twice, as fast as it can) competes with the
# audio and can make it fall behind on a slow CPU. Instead: measure each
# file once, at 10x real time (a 4-minute song takes ~24 s while the
# previous one plays), and keep the result in rp_gains_file across restarts.
gains = ref([])

def gains_load() =
  lines = try
    string.split(separator="\n", file.contents(rp_gains_file))
  catch _ do
    []
  end
  def parse(l) =
    p = string.split(separator="\t", l)
    if list.length(p) == 2 then [(list.nth(p, 0), list.nth(p, 1))] else [] end
  end
  gains := list.flatten(list.map(parse, lines))
  log.important(label="leveling", "#{list.length(gains())} measured songs remembered")
end

def gain_metadata(~metadata=_, file_name) =
  tags = file.metadata(exclude=decoder.metadata.reentrant(), file_name)
  g = metadata.replaygain(tags)
  if g != null() then
    [("replaygain_track_gain", "#{null.get(g)} dB")]
  else
    known = list.assoc(default="", file_name, gains())
    if known != "" then
      [("replaygain_track_gain", known)]
    else
      t = time()
      g = file.replaygain.compute(ratio=10., file_name)
      if g != null() then
        v = "#{null.get(g)} dB"
        gains := (file_name, v)::gains()
        try
          file.write(append=true, data="#{file_name}\t#{v}\n", rp_gains_file)
        catch _ do
          ()
        end
        log.info(label="leveling", "Measured #{path.basename(file_name)}: #{v} (#{time() - t} s)")
        [("replaygain_track_gain", v)]
      else
        []
      end
    end
  end
end

if rp_leveling == "track" then
  gains_load()
  decoder.metadata.add(reentrant=true, "replaygain_track_gain", gain_metadata)
end

def track_gain(s) =
  def adjust(m) =
    raw = m["replaygain_track_gain"]
    if raw == "" then
      []
    else
      g = string.to_float(default=0., list.hd(default="0", string.split(separator=" ", string.trim(raw))))
      g = g + rp_track_gain_offset
      g = if g > rp_track_gain_max then rp_track_gain_max else g end
      [("replaygain_track_gain", "#{g} dB")]
    end
  end
  replaygain(metadata.map(adjust, s))
end

# One shuffled folder. "randomize" plays every file once in random order
# before reshuffling, so songs do not repeat until the folder is exhausted.
# Tracks with long silence (hidden tracks, long fade tails) are skipped.
reloaders = ref([])

# Song spacing. "randomize" alone starts a fresh shuffle at every reload
# and engine restart, so a song can come right back; and different
# recordings of the same song are different files. So the engine keeps a
# list of the songs it played (rp_history_file, kept across restarts) and
# passes over a candidate if the same file is among the last
# rp_spacing_song songs played, or the same title (by any artist) among the
# last rp_spacing_title. Both are capped at half the folder's size, so a
# small folder always has songs that qualify.
spacing_history = ref([])   # newest first: [(file, title key)]
# Songs just picked (each playlist queues its next song as the current one
# starts), with the time they were picked: they count as played for 2
# minutes, so two playlists can't queue the same song at once, but aren't
# saved, since a queued song may never play.
spacing_pending = ref([])
spacing_keep = max(rp_spacing_song, rp_spacing_title)
spacing_max_skips = 50
audio_ext = ["mp3", "flac", "ogg", "oga", "opus", "m4a", "aac", "wav", "wma", "aif", "aiff"]

# "Happy Xmas (War Is Over) [Remastered]" -> "happyxmas". Untagged files use
# the file name, minus a leading track number and an "Artist - " prefix.
def title_key(title, uri) =
  t = if title != "" then title else
    parts = string.split(separator=" - ", path.remove_extension(path.basename(uri)))
    r/^[0-9]+[ ._-]*/.replace(fun (_) -> "", list.last(default="", parts))
  end
  t = string.case(lower=true, t)
  t = r/\([^)]*\)|\[[^\]]*\]/g.replace(fun (_) -> "", t)
  r/[^a-z0-9]/g.replace(fun (_) -> "", t)
end

def spacing_save() =
  try
    file.write(data=string.concat(list.map(fun (e) -> "#{fst(e)}\t#{snd(e)}\n", list.rev(spacing_history()))),
               rp_history_file)
  catch err do
    log.important(label="spacing", "Could not write #{rp_history_file}: #{err}")
  end
end

# Called when a song starts playing.
def spacing_played(uri, title) =
  if spacing_keep > 0 and uri != "" then
    spacing_pending := list.filter(fun (e) -> fst(snd(e)) != uri, spacing_pending())
    spacing_history := list.prefix(spacing_keep, (uri, title_key(title, uri))::spacing_history())
    spacing_save()
  end
end

def spacing_load() =
  lines = try
    string.split(separator="\n", file.contents(rp_history_file))
  catch _ do
    []
  end
  def parse(l) =
    p = string.split(separator="\t", l)
    if list.length(p) == 2 then [(list.nth(p, 0), list.nth(p, 1))] else [] end
  end
  spacing_history := list.prefix(spacing_keep, list.rev(list.flatten(list.map(parse, lines))))
  log.important(label="spacing", "Remembering the last #{list.length(spacing_history())} songs played")
end
if spacing_keep > 0 then spacing_load() end

def count_audio_files(dir) =
  files = try file.ls(recursive=true, dir) catch _ do [] end
  def is_audio(f) =
    list.mem(string.case(lower=true, file.extension(leading_dot=false, f)), audio_ext)
  end
  list.length(list.filter(is_audio, files))
end

# check_next for one folder; size() is the folder's number of songs.
def spacing_check(size) =
  skips = ref(0)
  fun (r) -> begin
    uri = request.uri(r)
    # A missing file (share down) is left to the playlist to fail; holding
    # it as "queued" would block it once the share is back.
    if spacing_keep <= 0 or not file.exists(uri) then true else
      title = try
        # Tags only: without the exclude, reading metadata would also run
        # the (reentrant) loudness measurement on every candidate.
        list.assoc(default="", "title", file.metadata(exclude=decoder.metadata.reentrant(), uri))
      catch _ do
        ""
      end
      key = title_key(title, uri)
      t = time()
      spacing_pending := list.filter(fun (e) -> t - fst(e) < 120., spacing_pending())
      half = size() / 2
      recent_songs = list.prefix(min(rp_spacing_song, half), spacing_history())
      recent_titles = list.prefix(min(rp_spacing_title, half), spacing_history())
      pending = list.map(snd, spacing_pending())
      too_soon = list.exists(fun (e) -> fst(e) == uri, recent_songs)
        or (key != "" and list.exists(fun (e) -> snd(e) == key, recent_titles))
        or list.exists(fun (e) -> fst(e) == uri or (key != "" and snd(e) == key), pending)
      if too_soon and skips() < spacing_max_skips then
        skips := skips() + 1
        log.info(label="spacing", "Passing over #{path.basename(uri)}: played recently")
        false
      else
        if too_soon then
          log.info(label="spacing", "Nothing qualifies; playing #{path.basename(uri)} anyway")
        end
        skips := 0
        spacing_pending := list.append(spacing_pending(), [(t, (uri, key))])
        true
      end
    end
  end
end

# The emergency folder holds a sample of the whole library, each file named
# after its top-level folder ("Christmas__song.mp3"). While it is on air,
# songs from the selected playlist's folders are preferred, so a share
# outage doesn't turn the Christmas playlist into a mix of everything.
def top_folder(f) =
  n = string.length(rp_music_root)
  rel = if string.length(f) > n + 1 and string.contains(prefix="#{rp_music_root}/", f) then
    string.sub(f, start=n + 1, length=string.length(f) - n - 1)
  else
    ""
  end
  list.hd(default="", string.split(separator="/", rel))
end

def emergency_wanted() =
  tops = list.map(top_folder, list.assoc(default=[], current_playlist(), rp_playlists))
  # A playlist of the whole library (All Music) wants everything.
  if list.mem("", tops) then [] else tops end
end

def emergency_matches(wanted, name) =
  wanted == [] or list.exists(fun (t) -> string.contains(prefix="#{t}__", name), wanted)
end

def emergency_check(size) =
  spacing = spacing_check(size)
  skips = ref(0)
  fun (r) -> begin
    wanted = emergency_wanted()
    if emergency_matches(wanted, path.basename(request.uri(r))) then
      skips := 0
      spacing(r)
    else
      files = try file.ls(rp_emergency_dir) catch _ do [] end
      if skips() < 500 and list.exists(fun (f) -> emergency_matches(wanted, path.basename(f)), files) then
        skips := skips() + 1
        false
      else
        # Nothing from this playlist was copied: play anything.
        skips := 0
        spacing(r)
      end
    end
  end
end

def folder(~emergency=false, id, path) =
  size = ref(if spacing_keep > 0 then count_audio_files(path) else 0 end)
  s = playlist(
    id=id,
    check_next=if emergency then emergency_check(size) else spacing_check(size) end,
    on_reload=fun (_) -> if spacing_keep > 0 then size := count_audio_files(path) end,
    mode="randomize",
    reload_mode="seconds",
    reload=rp_reload_seconds,
    path
  )
  reloaders := list.append(reloaders(), [fun () -> s.reload()])
  s = blank.skip(threshold=-45., max_blank=rp_max_blank, s)
  if rp_leveling == "track" then track_gain(s) else s end
end

# A playlist made of one or more folders. Multiple folders are picked
# between at random on each track (equal chance per folder).
def make_playlist(index, name, folders) =
  sources = list.mapi(fun (j, f) -> folder("pl_#{index}_#{j}", f), folders)
  s = if list.length(sources) == 1 then list.hd(sources) else random(id="pl_#{index}", sources) end
  tag(name, s)
end

playlist_sources = list.mapi(fun (i, p) -> (fst(p), make_playlist(i, fst(p), snd(p))), rp_playlists)

def playlist_exists(name) =
  list.assoc.mem(name, playlist_sources)
end

if not playlist_exists(current_playlist()) then
  current_playlist := fst(list.hd(playlist_sources))
end

# Selection changes take effect immediately (not at the end of the song).
# The change starts a new track, so the crossfade below smooths it.
selected = switch(
  id="selected",
  track_sensitive=false,
  list.map(fun (p) -> ({current_playlist() == fst(p)}, snd(p)), playlist_sources)
)

chain = [selected]
chain = if rp_fallback_to_all then list.append(chain, [tag("all", folder("all", rp_music_root))]) else chain end
chain = list.append(chain, [tag("emergency", folder(emergency=true, "emergency", rp_emergency_dir))])

music = fallback(id="music", track_sensitive=false, chain)
music_fallback = music

# Recover from a share outage. Folders re-read while the share was down come
# back empty, and would stay that way until the hourly reload: while the
# selected playlist has nothing to play, re-read every folder each minute.
thread.run(delay=60., every=60., fun () -> begin
  if not selected.is_ready() then
    log.important(label="radioplayer", "Selected playlist has nothing to play; re-reading folders")
    list.iter(fun (f) -> f(), reloaders())
  end
end)

music = if rp_crossfade > 0. then
  crossfade(duration=rp_crossfade, fade_in=rp_crossfade, fade_out=rp_crossfade, music)
else
  music
end

# Last resort so the output never stops. If we get here both the SMB share
# and the local emergency folder failed.
music = mksafe(music)

# Cut the source graph here and after the multiband compressor. Every frame
# Liquidsoap checks readiness by walking the whole graph, and the multiband
# split makes each walk revisit everything upstream once per branch; without
# these buffers the full chain costs several times more CPU (measured on
# Liquidsoap 2.3: 56% vs 8% of a desktop core). Each adds rp_cut_buffer
# seconds of latency. Do not set buffer()'s max: audio arrives in bursts, and
# a low cap makes the buffer drop audio and then run dry every few seconds.
def graph_cut(s) =
  mksafe(buffer(buffer=rp_cut_buffer, s))
end
music = graph_cut(music)

# --------------------------------------------------------------------------
# Processing chain (parameters are refs so presets can change them live)
# --------------------------------------------------------------------------

p_drive = ref(0.)
p_bass = ref(0.)
p_presence = ref(0.)
p_air = ref(0.)
p_limiter_drive = ref(0.)
wide = {threshold = ref(0.), ratio = ref(1.), gain = ref(0.)}

# Band crossovers (Hz). Four bands: < c1, c1-c2, c2-c3, > c3.
band_refs = list.map(fun (_) -> {threshold = ref(0.), ratio = ref(1.), gain = ref(0.)}, [1, 2, 3, 4])

def apply_preset(name) =
  p = list.assoc(default=snd(list.hd(rp_presets)), name, rp_presets)
  p_drive := p.drive
  p_bass := p.bass
  p_presence := p.presence
  p_air := p.air
  p_limiter_drive := p.limiter_drive
  wide.threshold := p.wideband.threshold
  wide.ratio := p.wideband.ratio
  wide.gain := p.wideband.gain
  list.iteri(fun (i, b) -> begin
    cfg = list.nth(p.bands, i)
    b.threshold := cfg.threshold
    b.ratio := cfg.ratio
    b.gain := cfg.gain
  end, band_refs)
  current_preset := name
end

if not list.assoc.mem(current_preset(), rp_presets) then
  current_preset := fst(list.hd(rp_presets))
end
apply_preset(current_preset())

# Input level meter for the watchdog below.
music = peak(id="meter_in", duration=1., music)
# Mono output (output.mono): the same mix on both channels, before any
# processing so the limiter and protection see exactly what is sent.
s = if rp_mono then audio_to_stereo(mean(music)) else music end

# 1. Slow AGC: rides gain so quiet and loud masters come out similar.
#    up/down are time constants in seconds: rise slowly (no pumping), fall
#    faster. Not reset per track, like a broadcast AGC. Below -40 dB (fades,
#    silence) the gain is held so silence is not boosted.
s = if rp_leveling == "agc" and rp_processing_mode != "minimal" then
  normalize(target=rp_agc_target, up=10., down=1., window=1., gain_min=-10., gain_max=10.,
            threshold=-40., track_sensitive=false, s)
else
  s
end

# Filters are built from RBJ biquads. (filter.iir.butterworth fails to start
# on Liquidsoap 2.2.4.) A biquad with q=0.7071 is a 2nd-order Butterworth;
# two in series is a 4th-order Linkwitz-Riley.
def lp2(f, s) = filter.iir.eq.low(frequency=f, q=0.7071, s) end
def hp2(f, s) = filter.iir.eq.high(frequency=f, q=0.7071, s) end
def lr_low(f, s) = lp2(f, lp2(f, s)) end
def lr_high(f, s) = hp2(f, hp2(f, s)) end

# 8th-order Butterworth low-pass as four biquads with the standard Q values.
def lp8(f, s) =
  s = filter.iir.eq.low(frequency=f, q=0.5098, s)
  s = filter.iir.eq.low(frequency=f, q=0.6013, s)
  s = filter.iir.eq.low(frequency=f, q=0.9000, s)
  filter.iir.eq.low(frequency=f, q=2.5629, s)
end

def band_comp(b, attack, release, s) =
  compress(
    attack=attack, release=release, knee=3.,
    threshold={b.threshold()}, ratio={b.ratio()}, gain={b.gain()},
    s
  )
end

# 2-5, "full" mode: high-pass, 3-band EQ, four-band compressor. Bands are
# split with Linkwitz-Riley crossovers so they sum back close to flat.
def full_chain(s) =
  # Remove sub-sonic content the modulator cannot pass (spec: 30 Hz - 15 kHz).
  s = hp2(rp_highpass_hz, s)

  s = filter.iir.eq.peak(frequency=80., q=0.7, gain={p_bass()}, s)
  s = filter.iir.eq.peak(frequency=3000., q=1., gain={p_presence()}, s)
  s = filter.iir.eq.peak(frequency=10000., q=0.8, gain={p_air()}, s)

  s = amplify({lin_of_dB(p_drive())}, s)

  c1 = rp_crossovers.c1
  c2 = rp_crossovers.c2
  c3 = rp_crossovers.c3

  b1 = band_comp(list.nth(band_refs, 0), 40., 400., lr_low(c1, s))
  rest = lr_high(c1, s)
  b2 = band_comp(list.nth(band_refs, 1), 20., 250., lr_low(c2, rest))
  rest = lr_high(c2, rest)
  b3 = band_comp(list.nth(band_refs, 2), 10., 150., lr_low(c3, rest))
  b4 = band_comp(list.nth(band_refs, 3), 5., 100., lr_high(c3, rest))

  add(normalize=false, [b1, b2, b3, b4])
end

# 2-5, "lite" mode for slower boards (e.g. Raspberry Pi 2/3): high-pass,
# the same 3-band EQ, one wide-band compressor (the preset's "wideband").
def lite_chain(s) =
  s = hp2(rp_highpass_hz, s)
  s = filter.iir.eq.peak(frequency=80., q=0.7, gain={p_bass()}, s)
  s = filter.iir.eq.peak(frequency=3000., q=1., gain={p_presence()}, s)
  s = filter.iir.eq.peak(frequency=10000., q=0.8, gain={p_air()}, s)
  s = amplify({lin_of_dB(p_drive())}, s)
  band_comp(wide, 20., 250., s)
end

# "minimal" (for slow boards such as a Pi 3B): no AGC, EQ or compressor;
# the limiter, low-pass, pre-emphasis protection and ceiling below still run.
s = if rp_processing_mode == "lite" then lite_chain(s)
    elsif rp_processing_mode == "minimal" then s
    else full_chain(s) end
s = graph_cut(s)

ceiling = lin_of_dB(rp_ceiling_db)

# Measurement sweep: stepped tones 25 dB below the ceiling, for measuring the
# transmitter chain from a recording. It replaces the music after the
# AGC/EQ/compressor but before the correction filters and the protection
# stages, so a recording shows the corrected chain exactly as listeners get
# it. Low level, so the limiter and pre-emphasis protection stay out of the
# way even with large correction boosts. Each slot is 2.25 s: 2 s of tone, 0.25 s of silence; 0 means a silent
# slot. Loops. Only reachable via the CLI/HTTP API.
sweep_slots = [0., 1000., 1000., 30., 50., 80., 125., 200., 315., 500., 800., 1000.,
               1250., 2000., 3150., 5000., 6300., 8000., 10000., 12500., 14000.,
               15000., 0., 0.]

def sweep_position() =
  t = time() - signal_started()
  slot = int_of_float(t / 2.25)
  {index = slot mod list.length(sweep_slots), within = t - float_of_int(slot) * 2.25}
end

def sweep_frequency() =
  f = list.nth(sweep_slots, sweep_position().index)
  if f == 0. then 1000. else f end
end

def sweep_amplitude() =
  p = sweep_position()
  # 25 dB under the ceiling at the DAC whatever the preset: undo the
  # preset's limiter_drive, which the sweep passes through.
  if list.nth(sweep_slots, p.index) == 0. or p.within > 2. then 0.
  else ceiling * lin_of_dB(-25.) / lin_of_dB(p_limiter_drive()) end
end

sweep = tag("measurement_sweep", sine(amplitude=sweep_amplitude, sweep_frequency))
s = switch(id="sweep_switch", track_sensitive=false, [
  ({signal_mode() == "sweep"}, sweep),
  ({true}, s)
])

# 5b. Fixed correction filters for the transmitter chain (processing.correction
#     or a modulator profile), defined in generated.liq. Before the limiter,
#     so whatever they boost is still limited and protected.
s = rp_correction(s)

def clip_at(level, s) =
  amplify(level, clip(amplify(1. / level, s)))
end

# 6. Limiter. The preset's limiter_drive pushes into it: more drive means
#    louder and denser. No lookahead: on Liquidsoap 2.2.4 compress() with
#    lookahead intermittently outputs NaN from startup on. The clip after it
#    catches the few milliseconds the limiter is too slow for.
s = amplify({lin_of_dB(p_limiter_drive())}, s)
s = compress(attack=1., release=80., knee=1., ratio=20., threshold=rp_ceiling_db - 2., s)
s = clip_at(lin_of_dB(rp_ceiling_db - 1.), s)

# 7. Keep audio, including clip distortion, out of the 19 kHz stereo pilot
#    (the modulator passes 15 kHz). Low-passing after the clip is why this
#    comes here and not earlier.
s = lp8(rp_lowpass_hz, s)

# 7b. Pre-emphasis protection. FM transmitters boost treble before modulating
#     (75 us in the US: +17 dB at 15 kHz), so bright material can over-deviate
#     even when the input level is fine. Limit the signal as the transmitter
#     will see it: apply the same emphasis, limit, then exactly undo it.
#
#     Built from one-pole low-passes (filter.rc; its rc is 1/frequency, and
#     its output is wetness*LP(x) + (1-wetness)*x):
#       emphasis    P(x) = (1+k)x - k*LP(tau_p)(x)   wetness -k, zero at tau_z
#       de-emphasis D(x) = x/(1+k) + k/(1+k)*LP(tau_z)(x)   exactly 1/P
#     with tau_p = tau_z/(1+k). rp_emphasis_tau/k are fitted (in generate.py)
#     so P is within 1 dB of the real curve from 200 Hz to 15 kHz.
#     (Mixing x with LP(x) via add() instead costs ~40% of a CPU core here.)
def emphasis(s) =
  k = rp_emphasis_k
  filter.rc(frequency=(1. + k) / rp_emphasis_tau, mode="low", wetness=0. - k, s)
end

def deemphasis(s) =
  k = rp_emphasis_k
  filter.rc(frequency=1. / rp_emphasis_tau, mode="low", wetness=k / (1. + k), s)
end

#     The limiter handles sustained treble; the clip catches fast transients
#     (cymbals, "s" sounds) it is too slow for. De-emphasis then turns down
#     the clip's distortion, and a second low-pass keeps it off the pilot.
#
#     On servers the limiter works on the treble only (above 2.5 kHz), so a
#     cymbal or "s" no longer turns down the bass and vocals with it: in
#     tests that removed all audible ducking below 1 kHz (up to 2-3 dB
#     before) for ~2% of a CPU core. Low-CPU mode keeps the cheaper
#     full-band limiter. Either way the clip on the whole emphasized signal
#     is the backstop that keeps peaks under the ceiling.
s = if rp_emphasis_tau > 0. then
  e = if rp_low_cpu then
    # Emphasis leaves bass at ~unity gain, so this level also caps bass:
    # just under the main ceiling keeps nearly all of its headroom.
    compress(attack=0.5, release=40., knee=1., ratio=20., threshold=rp_ceiling_db - 1.5, emphasis(s))
  else
    hi = lr_high(2500., s)
    hi = deemphasis(compress(attack=0.5, release=40., knee=1., ratio=20., threshold=rp_ceiling_db - 3., emphasis(hi)))
    emphasis(add(normalize=false, [lr_low(2500., s), hi]))
  end
  # Treble peaks can overshoot by ~1 dB after de-emphasis and the low-pass.
  e = clip_at(lin_of_dB(rp_ceiling_db - 0.5), e)
  lp8(rp_lowpass_hz, deemphasis(e))
else
  s
end

# Pre-clip meter for the watchdog (the clip would hide a NaN as silence).
s = peak(id="meter_out", duration=1., s)
meter_out = s

# 8. Safety clip: the low-pass can overshoot the first clip by a dB or so;
#    nothing above the ceiling ever reaches the DAC.
s = clip_at(ceiling, s)

# Calibration tone: a 400 Hz sine exactly at the ceiling, i.e. the loudest
# the processed audio can ever be, for setting levels with a multimeter (many
# meters only read AC accurately up to a few hundred Hz). Inserted after all
# processing so nothing alters it; the output trim below still applies. Only
# reachable via the CLI/HTTP API, not Home Assistant, so it cannot go on air
# by accident.
tone = tag("calibration_tone", amplify(ceiling, sine(400.)))
s = switch(id="tone_switch", track_sensitive=false, [
  ({signal_mode() == "tone"}, tone),
  ({true}, s)
])

# 9. Output trim (the HA volume). Always <= max_volume_db, applied after the
#    clip, so peaks at the DAC are at most ceiling + max_volume_db.
s = amplify({lin_of_dB(volume_db())}, s)

# --------------------------------------------------------------------------
# Watchdog: if the processing chain ever produces NaN, or goes silent while
# music is coming in, exit so the supervisor (systemd or Docker) restarts
# the engine.
# --------------------------------------------------------------------------

dead_seconds = ref(0)

# True for NaN and infinities. Written as a range check because NaN
# comparisons differ between Liquidsoap 2.2 and 2.3.
def not_finite(x) =
  not (x >= 0. and x < 1000000.)
end

def watchdog() =
  i = music.peak()
  o = meter_out.peak()
  if not_finite(o) then
    log.severe(label="watchdog", "Processing output is NaN; restarting engine")
    shutdown(code=2)
  elsif i > 0.01 and o < 0.0001 then
    dead_seconds := dead_seconds() + 1
    if dead_seconds() >= rp_watchdog_seconds then
      log.severe(label="watchdog", "Input has audio but output is silent for #{dead_seconds()}s; restarting engine")
      shutdown(code=2)
    end
  else
    dead_seconds := 0
  end
end
thread.run(delay=5., every=1., watchdog)

# --------------------------------------------------------------------------
# Now playing
# --------------------------------------------------------------------------

now = ref({title = "", artist = "", album = "", filename = "", source = ""})

def on_meta(m) =
  if m["filename"] != now().filename then spacing_played(m["filename"], m["title"]) end
  now := {
    title = m["title"],
    artist = m["artist"],
    album = m["album"],
    filename = m["filename"],
    source = m["rp_source"]
  }
end
# Read song info where the playlists hand songs over, not at the output: on
# Liquidsoap 2.3 metadata doesn't reliably pass through the crossfade plus
# the graph-cut buffers, which left "now playing" stuck on an old song. This
# reports a song a second or two before it is heard.
music_fallback.on_metadata(on_meta)

# --------------------------------------------------------------------------
# Output
# --------------------------------------------------------------------------

if rp_output == "alsa" then
  # Defined in generated.liq: the right call for this Liquidsoap version.
  rp_output_alsa(s)
elsif rp_output == "wav" then
  # For testing and measurement: record exactly what would go to the DAC.
  output.file(id="out", %wav(stereo=true, samplesize=24), rp_output_file, s)
else
  # "dummy" is for testing without a sound card.
  output.dummy(id="out", s)
end

# --------------------------------------------------------------------------
# HTTP control API (localhost only by default; used by the MQTT bridge)
# --------------------------------------------------------------------------

def json_response(data) =
  http.response(content_type="application/json", data=data)
end

def error_response(code, msg) =
  http.response(status_code=code, content_type="application/json",
                data=json.stringify(compact=true, {error = msg}))
end

def status_json() =
  n = now()
  json.stringify(compact=true, {
    playlist = current_playlist(),
    playlists = list.map(fst, playlist_sources),
    preset = current_preset(),
    presets = list.map(fst, rp_presets),
    volume_db = volume_db(),
    min_volume_db = rp_min_volume_db,
    max_volume_db = rp_max_volume_db,
    tone = signal_mode() == "tone",
    signal = signal_mode(),
    title = n.title,
    artist = n.artist,
    album = n.album,
    filename = n.filename,
    source = n.source
  })
end

def h_status(_) =
  json_response(status_json())
end

def h_skip(_) =
  log.important(label="radioplayer", "Skip requested")
  music_fallback.skip()
  json_response(status_json())
end

def h_playlist(req) =
  name = list.assoc(default="", "name", req.query)
  if not playlist_exists(name) then
    error_response(404, "unknown playlist: #{name}")
  else
    if name != current_playlist() then
      log.important(label="radioplayer", "Switching playlist to #{name}")
      # Start the new playlist on a fresh song rather than resuming
      # wherever it was left the last time it was selected.
      source.skip(list.assoc(name, playlist_sources))
      current_playlist := name
      save_state()
    end
    json_response(status_json())
  end
end

def h_volume(req) =
  # -1000 is a sentinel for "not a number"; real values are clamped anyway.
  v = string.to_float(default=-1000., list.assoc(default="", "db", req.query))
  if v == -1000. then
    error_response(400, "db must be a number")
  else
    volume_db := clamp(rp_min_volume_db, rp_max_volume_db, v)
    save_state()
    json_response(status_json())
  end
end

def h_preset(req) =
  name = list.assoc(default="", "name", req.query)
  if not list.assoc.mem(name, rp_presets) then
    error_response(404, "unknown preset: #{name}")
  else
    log.important(label="radioplayer", "Processing preset #{name}")
    apply_preset(name)
    save_state()
    json_response(status_json())
  end
end

# Re-read every folder now instead of waiting for the hourly reload.
def h_reload(_) =
  log.important(label="radioplayer", "Reloading all folders")
  list.iter(fun (f) -> f(), reloaders())
  json_response(status_json())
end

# Exit so the supervisor (systemd or Docker) restarts the engine, which
# regenerates its settings from config.yaml on the way up. Used by "Rescan
# music library" when folders were added or removed.
def h_restart(_) =
  log.important(label="radioplayer", "Restart requested")
  thread.run(delay=0.5, fun () -> shutdown(code=0))
  json_response(status_json())
end

def set_signal(mode) =
  signal_started := time()
  signal_mode := mode
  log.important(label="radioplayer", "Test signal: #{mode}")
end

def h_signal(req) =
  mode = list.assoc(default="", "mode", req.query)
  if mode == "off" or mode == "tone" or mode == "sweep" then
    set_signal(mode)
    json_response(status_json())
  else
    error_response(400, "mode must be off, tone or sweep")
  end
end

harbor.http.register.simple(port=rp_http_port, method="GET", "/status", h_status)
harbor.http.register.simple(port=rp_http_port, method="POST", "/skip", h_skip)
harbor.http.register.simple(port=rp_http_port, method="POST", "/playlist", h_playlist)
harbor.http.register.simple(port=rp_http_port, method="POST", "/volume", h_volume)
harbor.http.register.simple(port=rp_http_port, method="POST", "/preset", h_preset)
harbor.http.register.simple(port=rp_http_port, method="POST", "/signal", h_signal)
harbor.http.register.simple(port=rp_http_port, method="POST", "/reload", h_reload)
harbor.http.register.simple(port=rp_http_port, method="POST", "/restart", h_restart)
