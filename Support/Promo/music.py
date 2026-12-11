#!/usr/bin/env python3
"""Synthesizes the promo video's music: an original 98 BPM house track, 60 beats long, timed to
the video's scenes (promo.swift). Everything is made here from sine waves and noise.

    music.py <out.wav>

Beats (as in promo.swift):  0 hit, intro  ·  4 groove  ·  28 breakdown, roll and riser
·  31 silence  ·  32 drop (lead joins)  ·  52 hit  ·  56 last hit, then its tail.
"""
import sys
import wave

import numpy as np

SR = 44100
BPM = 98
BEAT = 60 / BPM
BEATS = 60
LENGTH = BEATS * BEAT + 0.4
N = int(LENGTH * SR)
rng = np.random.default_rng(7)

drums = np.zeros((2, N))
music = np.zeros((2, N))  # ducked by the kick
fx = np.zeros((2, N))
send = np.zeros((2, N))  # to the reverb


def at(beat):
    return int(round(beat * BEAT * SR))


def add(bus, beat, sig, gain=1.0, pan=0.0, verb=0.0):
    if sig.ndim == 1:
        angle = (pan + 1) * np.pi / 4
        sig = np.vstack([sig * np.cos(angle), sig * np.sin(angle)]) * np.sqrt(2)
    i = at(beat)
    if i >= N:
        return
    end = min(N, i + sig.shape[1])
    bus[:, i:end] += sig[:, : end - i] * gain
    if verb:
        send[:, i:end] += sig[:, : end - i] * gain * verb


def times(seconds):
    return np.arange(int(seconds * SR)) / SR


def filt(x, lo=None, hi=None, order=2):
    """Butterworth-like filter in the frequency domain (zero-padded, so tails don't wrap)."""
    n = len(x)
    X = np.fft.rfft(x, 2 * n)
    f = np.fft.rfftfreq(2 * n, 1 / SR)
    g = np.ones_like(f)
    if hi:
        g /= np.sqrt(1 + (f / hi) ** (2 * order))
    if lo:
        g /= np.sqrt(1 + (lo / np.maximum(f, 1e-3)) ** (2 * order))
    return np.fft.irfft(X * g, 2 * n)[:n]


def norm(x, peak=1.0):
    return x / (np.max(np.abs(x)) + 1e-9) * peak


def hz(midi):
    return 440 * 2 ** ((midi - 69) / 12)


# --- Drums.

def kick():
    t = times(0.5)
    f = 46 + 140 * np.exp(-t * 32)
    body = np.sin(2 * np.pi * np.cumsum(f) / SR) * np.exp(-t * 5.5)
    click = filt(rng.standard_normal(len(t)), lo=2000) * np.exp(-t * 500) * 0.3
    return norm(np.tanh((body + click) * 1.8))


def clap():
    t = times(0.4)
    noise = filt(rng.standard_normal(len(t)), lo=900, hi=6000)
    env = np.zeros(len(t))
    for d in (0, 0.012, 0.024):
        env += (t >= d) * np.exp(-np.maximum(t - d, 0) * (160 if d < 0.02 else 14))
    return norm(noise * env)


def hat(length, decay):
    t = times(length)
    return norm(filt(rng.standard_normal(len(t)), lo=7500) * np.exp(-t * decay))


def crash(length=2.6):
    t = times(length)
    noise = np.vstack([filt(rng.standard_normal(len(t)), lo=3500, hi=15000) for _ in range(2)])
    return noise / np.max(np.abs(noise)) * np.exp(-t * 1.7)


def boom():
    t = times(1.4)
    f = 38 + 60 * np.exp(-t * 8)
    return np.tanh(np.sin(2 * np.pi * np.cumsum(f) / SR) * np.exp(-t * 2.6) * 1.5)


KICK, CLAP = kick(), clap()
HAT, OPEN = hat(0.07, 70), hat(0.3, 13)
CRASH, BOOM = crash(), boom()


def impact(beat, gain=1.0):
    add(drums, beat, KICK, 1.0 * gain)
    add(drums, beat, BOOM, 0.7 * gain)
    add(drums, beat, CRASH, 0.34 * gain, verb=0.4)


# --- Synths (additive, so they're band-limited and filtered by construction).

_cache = {}


def supersaw(midis, length, cutoff, voices=5, cents=14, attack=0.004, decay=None, release=0.03):
    key = (tuple(midis), length, cutoff, voices, cents, attack, decay)
    if key in _cache:
        return _cache[key]
    t = times(length)
    out = np.zeros((2, len(t)))
    for m in midis:
        for v in range(voices):
            spread = (v - (voices - 1) / 2) / ((voices - 1) / 2)
            f = hz(m + spread * cents / 100)
            phase = rng.random() * 2 * np.pi
            wave_ = np.zeros(len(t))
            k = 1
            while k * f < min(cutoff * 5, 16000):
                gain = 1 / k / np.sqrt(1 + (k * f / cutoff) ** 4)
                wave_ += gain * np.sin(2 * np.pi * k * f * t + k * phase)
                k += 1
            angle = (spread * 0.8 + 1) * np.pi / 4
            out[0] += wave_ * np.cos(angle)
            out[1] += wave_ * np.sin(angle)
    env = np.minimum(t / attack, 1)
    if decay:
        env *= np.exp(-t * decay)
    env *= np.minimum((length - t) / release, 1)
    out = out * env / (len(midis) * voices)
    _cache[key] = out
    return out


def pluck(midi, length=0.22):
    t = times(length)
    f = hz(midi)
    x = np.zeros(len(t))
    k = 1
    while k * f < 12000:
        x += np.sin(2 * np.pi * k * f * t) / k * np.exp(-t * (6 + k * 2.2))
        k += 1
    return x * np.minimum(t / 0.002, 1) * np.minimum((length - t) / 0.02, 1)


def bass(midi, length=0.2):
    t = times(length)
    f = hz(midi)
    x = np.sin(2 * np.pi * f * t) * 0.9
    k = 1
    while k * 2 * f < 2400:
        x += np.sin(2 * np.pi * k * 2 * f * t) / k / np.sqrt(1 + (k * 2 * f / 700) ** 4) * 0.5
        k += 1
    env = np.minimum(t / 0.004, 1) * np.exp(-t * 6) * np.minimum((length - t) / 0.02, 1)
    return np.tanh(x * env * 1.4)


def whoosh(beats=0.6):
    t = times(beats * BEAT)
    x = rng.standard_normal(len(t))
    out = np.zeros(len(t))
    chunk = 1024
    for i in range(0, len(t), chunk):
        p = i / len(t)
        out[i : i + chunk] = filt(x[i : i + chunk], lo=400 + 3000 * p, hi=1500 + 7000 * p)
    return norm(out) * (t / t[-1]) ** 2


def riser(beats):
    t = times(beats * BEAT)
    x = rng.standard_normal(len(t))
    out = np.zeros(len(t))
    chunk = 2048
    for i in range(0, len(t), chunk):
        p = i / len(t)
        out[i : i + chunk] = filt(x[i : i + chunk], lo=200 + 2500 * p ** 2, hi=600 + 11000 * p ** 2)
    f = 180 * 2 ** (3 * t / t[-1])
    tone = np.sin(2 * np.pi * np.cumsum(f) / SR) * 0.25
    return (norm(out) + tone) * (t / t[-1]) ** 2.2


# A minor: Am F C G, a bar each.
CHORDS = [[57, 60, 64, 69], [53, 57, 60, 65], [55, 60, 64, 67], [55, 59, 62, 67]]
ROOTS = [33, 29, 36, 31]


def chord(beat):
    return int(beat // 4) % 4


def groove(start, end, lead=False):
    for b in np.arange(start, end, 1.0):
        add(drums, b, KICK, 0.95)
        if int(b) % 2 == 1:
            add(drums, b, CLAP, 0.42, pan=0.05, verb=0.25)
        add(drums, b + 0.5, OPEN, 0.12, pan=0.25)
        for s in (0, 0.25, 0.75):
            add(drums, b + s, HAT, 0.10 if s else 0.06, pan=-0.3)
        add(music, b + 0.5, bass(ROOTS[chord(b)] + 12), 0.5)
    for bar in np.arange(start, end, 4.0):
        c = CHORDS[chord(bar)]
        for s in (0, 0.75, 1.5, 2.5, 3.25):
            if bar + s < end:
                add(music, bar + s, supersaw(c, 0.3 * BEAT * 1.6, 2600, decay=7), 0.55, verb=0.35)
        if lead:
            tones = [c[0] + 12, c[1] + 12, c[2] + 12, c[3] + 12, c[2] + 24]
            pattern = [0, 2, 1, 3, 2, 4, 3, 2, 0, 2, 1, 3, 4, 3, 2, 1]
            for i, n in enumerate(pattern):
                if bar + i * 0.25 < end:
                    add(music, bar + i * 0.25, pluck(tones[n]), 0.16, pan=0.3 if i % 2 else -0.3, verb=0.45)


# --- The arrangement.

impact(0)
add(music, 0, supersaw(CHORDS[0], 4 * BEAT, 1400, attack=0.05, release=0.3), 0.6, verb=0.5)
for i, b in enumerate(np.arange(2, 4, 0.25)):
    add(drums, b, HAT, 0.04 + i * 0.012, pan=-0.3)
add(fx, 2.6, whoosh(1.4), 0.14)

add(drums, 4, CRASH, 0.3, verb=0.4)
groove(4, 28)

# Breakdown: a pad, a roll that speeds up, a riser; then a beat of silence before the drop.
add(music, 28, supersaw(CHORDS[1], 3 * BEAT, 1100, attack=0.08, release=0.2), 0.6, verb=0.6)
roll = [(28, 1.0)] + [(29 + i * 0.5, 0.5) for i in range(2)] + [(30 + i * 0.25, 0.25) for i in range(4)]
for i, (b, _) in enumerate(roll):
    add(drums, b, CLAP, 0.15 + i * 0.04, verb=0.3)
add(fx, 28, riser(4), 0.34)
reverse = CRASH[:, : at(1)][:, ::-1]
add(fx, 31, reverse, 0.3)

impact(32, 1.1)
groove(32, 52, lead=True)
impact(52)
groove(52, 56, lead=True)
impact(56, 1.1)
add(music, 56, supersaw(CHORDS[0], 3.5, 3000, decay=1.2, release=0.4), 0.8, verb=0.7)

# A whoosh into each scene change.
for b in (8, 12, 16, 20, 24, 36, 40, 44, 48):
    add(fx, b - 0.6, whoosh(), 0.1)

# --- Mix: the kick ducks the music; reverb; a soft limiter.

duck = np.ones(N)
kicks = [0, *range(4, 28), *range(32, 56), 56]
t = np.arange(at(1)) / SR
curve = 1 - 0.6 * np.exp(-t / 0.09)
for b in kicks:
    i = at(b)
    end = min(N, i + len(curve))
    duck[i:end] = np.minimum(duck[i:end], curve[: end - i])
music *= duck

impulse_t = times(1.9)
impulse = [filt(rng.standard_normal(len(impulse_t)), hi=6000) * np.exp(-impulse_t * 3.4) for _ in range(2)]
size = 1 << int(np.ceil(np.log2(N + len(impulse_t))))
verb = np.vstack([np.fft.irfft(np.fft.rfft(send[c], size) * np.fft.rfft(impulse[c], size), size)[:N] for c in range(2)])
verb = norm(verb, 0.25) * (duck * 0.5 + 0.5)

mix = drums + music + fx + verb
mix = np.tanh(mix / np.max(np.abs(mix)) * 1.6) / np.tanh(1.6)
fade = np.minimum((N - np.arange(N)) / (0.35 * SR), 1)
mix = norm(mix * fade, 0.92)

with wave.open(sys.argv[1], "wb") as out:
    out.setnchannels(2)
    out.setsampwidth(2)
    out.setframerate(SR)
    out.writeframes((mix.T * 32767).astype("<i2").tobytes())
print(f"{sys.argv[1]}: {LENGTH:.2f} s")
