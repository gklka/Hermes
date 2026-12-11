#!/bin/sh
# Makes the promo video, build/Promo/Hermes-promo.mp4: 1080×1920 at 60 fps, about 37 s, for
# Reels, TikTok, Shorts and X. The pictures are clips recorded from the app (record.py, into
# build/Promo/clips); the music is synthesized by music.py. Needs ffmpeg and numpy.
set -e
cd "$(dirname "$0")/../.."
OUT=build/Promo
mkdir -p "$OUT"
python3 Support/Promo/music.py "$OUT/music.wav"
xcrun swiftc -O -o "$OUT/promo" Support/Promo/promo.swift
"$OUT/promo" . | ffmpeg -hide_banner -loglevel error -y \
    -f rawvideo -pixel_format bgra -video_size 1080x1920 -framerate 60 -i - \
    -i "$OUT/music.wav" \
    -c:v libx264 -preset slow -crf 17 -pix_fmt yuv420p -profile:v high -tag:v avc1 \
    -c:a aac -b:a 256k -shortest -movflags +faststart \
    "$OUT/Hermes-promo.mp4"
echo "$OUT/Hermes-promo.mp4"
