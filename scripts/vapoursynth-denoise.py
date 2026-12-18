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

# tunables
# Half-pixel motion (pel=2) keeps the motion search and super clips much
# cheaper than quarter-pixel on this 4K source while preserving the same
# visible detail after denoising.
PEL = 2
SUPER_SHARP = 2
# MVUtensils filter mapping: 1 = bilinear, 2 = cubic.
SUPER_RFILTER = 2

# Build the pyramid over the chroma planes too, so the block matching has
# colour information available.
SUPER_CHROMA = True

BLKSIZE = 8
OVERLAP = 4
# MVUtensils filter mapping: 2 = hexagon.
SEARCH = 2

# Search depth for the block matching, in both Analyse and the Recalculate
# refinement pass.
SEARCHPARAM = 2

RECALC_BLKSIZE = 4
RECALC_OVERLAP = 0
# Explicit recalc threshold, decoupled from the film-grain argument: grain
# synthesis and denoising are independent controls.
RECALC_THSAD = 80

# Number of frames on each side averaged by Degrain. Grain averages down as
# 1/sqrt(n), and MVUtensils' Degrain supports radii beyond the old 5-pair
# MVTools limit.
DEGRAIN_FRAMES = 8

# Degrain thresholds for the nearest references. Higher = smoother.
DEGRAIN_THSAD = 260
DEGRAIN_THSADC = 225

# Thresholds for the furthest references. Keeping these well below the near
# thresholds makes distant frames contribute only where they match really
# well, which removes residual grain in static areas without letting far
# frames smear moving fine detail.
DEGRAIN_THSAD2 = 60
DEGRAIN_THSADC2 = 52

# Vector search settings favouring coherent motion fields over noisy
# per-block vectors.
MVLAMBDA = 1000
LSAD = 1200
PNEW = 50

# Detail re-injection: after temporal denoising, add back a fraction of the
# source's high-frequency detail where real edges live. Flat areas keep the
# fully denoised output, while textured regions (wrinkles, hair, eyes) recover
# the structure the temporal average softened. The gradient mask ramps from 0
# at DETAIL_MASK_LO to full at DETAIL_MASK_HI (10-bit Sobel values).
DETAIL_AMOUNT = 25
DETAIL_SIGMA = 2
DETAIL_MASK_LO = 10
DETAIL_MASK_HI = 40

# source
src = core.bs.VideoSource(input)

# Analyse on an 8-bit copy: vectors store only block geometry and SAD, so the
# lower-depth analysis is valid and noticeably faster on this 4K source.
asrc = core.resize.Bilinear(src, format=vs.YUV420P8)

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
    # SATD block matching is slightly more accurate than plain SAD here and
    # measured better encoded detail at the same settings.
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

# Degrain must fetch reference pixels from the unblurred source. The motion
# vectors only store block geometry and coordinates, so they can be reused with
# a second super clip built from src. onelevel=True is enough because Degrain
# only consumes the base level.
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
lo, hi = DETAIL_MASK_LO, DETAIL_MASK_HI
# MakeDiff stores the difference around a mid-range offset (512 at 10-bit), so
# the offset is subtracted before scaling. Only the luma expression changes;
# chroma is passed through untouched.
luma = (
    f"x y 512 - z {lo} - {hi - lo} / 0 max 1 min * "
    f"{DETAIL_AMOUNT} * 100 / +"
)
de = core.std.Expr([de, hp, grad], [luma, "x", "x"])

de.set_output()
