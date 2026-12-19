#!/usr/bin/env python3

import vapoursynth as vs
import os

core = vs.core

# inputs
inputArg = globals().get('input')
grainArg = globals().get('grain')

if inputArg is None:
    inputArg = os.getenv("INPUT")
if grainArg is None:
    grainArg = os.getenv("GRAIN")

input = inputArg
grain = int(grainArg)

# Single strength variable.
#
# encode passes grain = GRAIN * 10 (--grain 8 -> 80). strength = 1.0 at grain 80,
# the value the defaults below were tuned at, so every source-sensitive tunable
# is defined by this one variable: raise --grain for grainier/more noisy input,
# lower it for cleaner input. The film-grain synthesis level of the encoder is
# driven by the same value, so one number controls the whole pipeline.
GRAIN_BASE = 80
strength = max(grain, 0) / GRAIN_BASE


def sdef(base):
    return max(1, round(base * strength))


# Analysis-only spatial blur that normalises grain-inflated SADs for vector
# search. The grainer the source, the more the search needs it.
if strength <= 1.25:
    ANALYSIS_BLUR = 0
elif strength <= 2.5:
    ANALYSIS_BLUR = 1
else:
    ANALYSIS_BLUR = 2

# Half-pixel motion (pel=2) keeps the motion search and super clips much
# cheaper than quarter-pixel on 4K while preserving the same visible detail.
PEL = 2
SUPER_SHARP = 2
# MVUtensils filter mapping: 1 = bilinear, 2 = cubic.
SUPER_RFILTER = 2
SUPER_CHROMA = True

BLKSIZE = 8
OVERLAP = 4
# MVUtensils filter mapping: 2 = hexagon.
SEARCH = 2
SEARCHPARAM = 2

RECALC_BLKSIZE = 4
RECALC_OVERLAP = 0
# Recalculation threshold scales with strength: grainier input needs a more
# permissive refine pass.
RECALC_THSAD = sdef(80)

# Frames on each side averaged by Degrain.
DEGRAIN_FRAMES = 8

# Degrain thresholds for the nearest references, scaled by strength.
DEGRAIN_THSAD = sdef(260)
DEGRAIN_THSADC = sdef(225)

# Thresholds for the furthest references stay well below the near ones so that
# distant frames contribute only where they match really well: this removes
# residual grain in static areas without smearing moving fine detail.
DEGRAIN_THSAD2 = sdef(60)
DEGRAIN_THSADC2 = sdef(52)

# Scene-change gate, also grain-sensitive: heavily grained frames can otherwise
# be mistaken for scene changes and passed through unprocessed.
DEGRAIN_THSCD1 = min(16000, sdef(400))
DEGRAIN_THSCD2 = 51

# Vector search settings favouring coherent motion fields.
MVLAMBDA = 1000
LSAD = 1200
PNEW = 50

# Detail re-injection. The source's high-frequency band is added back where
# real edges live, weighted by a Sobel mask. The amount shrinks with strength
# (grainier sources would otherwise get their grain re-injected) and the mask
# thresholds grow with strength. Thresholds are expressed for 10-bit Sobel
# values and scaled to the actual bit depth below.
DETAIL_AMOUNT = max(0, round(25 / strength))
DETAIL_SIGMA = 2
DETAIL_MASK_LO = round(10 * strength)
DETAIL_MASK_HI = round(40 * strength)

# source
src = core.bs.VideoSource(input)

# Analyse on an 8-bit copy: vectors store only block geometry and SAD, so the
# lower-depth analysis is valid and noticeably faster on 4K. The chroma
# subsampling must be preserved: Degrain rejects vectors whose subsampling
# does not match the render super (e.g. 4:2:2 or 4:4:4 sources).
if src.format.color_family == vs.GRAY:
    ana_fmt = vs.GRAY8
elif src.format.subsampling_w == 0 and src.format.subsampling_h == 0:
    ana_fmt = vs.YUV444P8
elif src.format.subsampling_w == 1 and src.format.subsampling_h == 0:
    ana_fmt = vs.YUV422P8
else:
    ana_fmt = vs.YUV420P8
asrc = core.resize.Bilinear(src, format=ana_fmt)

if ANALYSIS_BLUR > 0:
    asrc = core.std.BoxBlur(
        asrc,
        hradius=ANALYSIS_BLUR,
        vradius=ANALYSIS_BLUR,
        hpasses=1,
        vpasses=1,
    )

super_ana = core.mvu.Super(
    asrc,
    blksize=BLKSIZE,
    overlap=OVERLAP,
    pel=PEL,
    sharp=SUPER_SHARP,
    rfilter=SUPER_RFILTER,
)

vectors = core.mvu.AnalyseMany(
    super_ana,
    radius=DEGRAIN_FRAMES,
    delta=1,
    blksize=BLKSIZE,
    overlap=OVERLAP,
    search=SEARCH,
    searchparam=SEARCHPARAM,
    mvlambda=MVLAMBDA,
    lsad=LSAD,
    pnew=PNEW,
    chroma=SUPER_CHROMA,
    # SATD block matching measured better encoded detail than plain SAD.
    satd=True,
)

vectors = core.mvu.Recalculate(
    super_ana,
    vectors,
    blksize=RECALC_BLKSIZE,
    overlap=RECALC_OVERLAP,
    search=SEARCH,
    searchparam=SEARCHPARAM,
    thsad=RECALC_THSAD,
    mvlambda=MVLAMBDA,
    pnew=PNEW,
    chroma=SUPER_CHROMA,
)

# Degrain fetches reference pixels from the unblurred source. The vectors only
# store block geometry and coordinates, so they can be reused with a second
# super clip built from src. onelevel=True is enough here.
super_src = core.mvu.Super(
    src,
    blksize=BLKSIZE,
    overlap=OVERLAP,
    pel=PEL,
    sharp=SUPER_SHARP,
    rfilter=SUPER_RFILTER,
    onelevel=True,
)

# temporal denoise
de = core.mvu.Degrain(
    src,
    super_src,
    vectors,
    thsad=[DEGRAIN_THSAD, DEGRAIN_THSADC],
    thsad2=[DEGRAIN_THSAD2, DEGRAIN_THSADC2],
    thscd1=DEGRAIN_THSCD1,
    thscd2=DEGRAIN_THSCD2,
    planes=[0, 1, 2],
)

# Re-inject source high-frequency detail where real edges live.
hp = core.std.MakeDiff(
    src,
    core.std.BoxBlur(
        src,
        hradius=DETAIL_SIGMA,
        vradius=DETAIL_SIGMA,
        hpasses=1,
        vpasses=1,
        planes=[0],
    ),
    planes=[0],
)
grad = core.std.Sobel(src, planes=[0])
# MakeDiff stores the difference around a mid-range offset (128 at 8-bit,
# 512 at 10-bit), and the mask thresholds are defined for 10-bit Sobel values,
# so both are scaled to the actual bit depth of the source.
bits = src.format.bits_per_sample
peak = (1 << bits) - 1
offset = 1 << (bits - 1)
lo = DETAIL_MASK_LO * peak / 1023
hi = DETAIL_MASK_HI * peak / 1023
# Only the luma expression changes; chroma is passed through untouched.
luma = (
    f"x y {offset} - z {lo:.4f} - {hi - lo:.4f} / 0 max 1 min * "
    f"{DETAIL_AMOUNT} * 100 / +"
)
de = core.std.Expr([de, hp, grad], [luma, "x", "x"])

de.set_output()
