import sys
import numpy as np
import SimpleITK as sitk


loc_real = sys.argv[1]
loc_imag = sys.argv[2]
loc_phase = sys.argv[3]


real = sitk.ReadImage(loc_real)
imaginary = sitk.ReadImage(loc_imag)

real = sitk.Cast(real, sitk.sitkFloat64)
imaginary = sitk.Cast(imaginary, sitk.sitkFloat64)


# ------------------------------------------------------------
# Detect legacy GE alternating-slice sign convention
# ------------------------------------------------------------

real_array = sitk.GetArrayFromImage(real)

correlations = []

for z in range(real_array.shape[0] - 1):
    slice_a = real_array[z].ravel()
    slice_b = real_array[z + 1].ravel()

    if np.std(slice_a) == 0 or np.std(slice_b) == 0:
        continue

    corr = np.corrcoef(slice_a, slice_b)[0, 1]

    if np.isfinite(corr):
        correlations.append(corr)


if not correlations:
    raise RuntimeError(
        "Could not determine GE adjacent-slice correlation."
    )


median_adjacent_correlation = float(np.median(correlations))

print(
    f"GE real-image median adjacent-slice correlation: "
    f"{median_adjacent_correlation:.3f}"
)


# ------------------------------------------------------------
# Construct complex image
# ------------------------------------------------------------

asComplex = sitk.RealAndImaginaryToComplex(real, imaginary)


# Older GE reconstruction (e.g. MR30.1) alternates the sign of
# the complex signal between adjacent slices.
#
# Newer GE reconstruction (observed with MR31) does not.
#
# Negative adjacent-slice correlation indicates that the legacy
# correction is required.
# ------------------------------------------------------------

if median_adjacent_correlation < 0:
    print(
        "Detected legacy GE alternating-slice sign convention. "
        "Applying odd-slice correction."
    )

    for sliceNo in range(1, asComplex.GetSize()[-1], 2):
        asComplex[:, :, sliceNo] *= -1.0

else:
    print(
        "No GE alternating-slice sign convention detected. "
        "Odd-slice correction skipped."
    )


# ------------------------------------------------------------
# Convert complex signal to phase
# ------------------------------------------------------------

phase = sitk.ComplexToPhase(asComplex)


# GE phase convention requires negation
phase = phase * -1.0


# Keep phase within [-pi, pi)
phase = sitk.Cast(phase, sitk.sitkFloat64)

pi = np.pi

phase += (
    sitk.Cast(phase >= pi, sitk.sitkFloat64)
    * (-2.0 * pi)
)


sitk.WriteImage(phase, loc_phase)