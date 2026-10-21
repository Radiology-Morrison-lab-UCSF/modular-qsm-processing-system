#!/usr/bin/env python3

"""
Create a hybrid FGATIR + QSM DICOM series.

FGATIR is used as the background image.
The final FGATIR-aligned, rescaled QSM DICOM is used as the foreground.

Hybrid image:
    hybrid = (1 - qsm_opacity) * FGATIR + qsm_opacity * QSM

The output DICOMs inherit their spatial geometry and patient/study
information from the original FGATIR DICOM series.
"""

import argparse
import copy
import glob
import os

import numpy as np
import pydicom
from pydicom.uid import generate_uid


def get_dicom_files(directory):
    """Find DICOM files in a directory."""

    files = []

    for pattern in ("*.dcm", "*.DCM", "*.IMA", "*.ima"):
        files.extend(glob.glob(os.path.join(directory, pattern)))

    files = sorted(set(files))

    if not files:
        raise RuntimeError(
            f"No DICOM files found in: {directory}"
        )

    return files


def physical_position(ds):
    """
    Calculate the physical position of a slice along its slice normal.
    """

    try:
        iop = np.asarray(
            ds.ImageOrientationPatient,
            dtype=np.float64
        )

        ipp = np.asarray(
            ds.ImagePositionPatient,
            dtype=np.float64
        )

        row = iop[:3]
        col = iop[3:6]

        normal = np.cross(row, col)

        return float(
            np.dot(ipp[:3], normal)
        )

    except Exception:
        return None


def instance_number(ds):
    """Return DICOM InstanceNumber when available."""

    try:
        return int(ds.InstanceNumber)
    except Exception:
        return None


def load_and_sort_dicoms(directory):
    """
    Load DICOM headers and sort slices.

    Physical slice position is preferred.
    InstanceNumber is used as a fallback.
    """

    paths = get_dicom_files(directory)

    records = []

    for path in paths:

        ds = pydicom.dcmread(
            path,
            force=True,
            stop_before_pixels=True
        )

        records.append(
            {
                "path": path,
                "position": physical_position(ds),
                "instance": instance_number(ds),
            }
        )

    # Use physical position if available for all slices.
    if all(
        r["position"] is not None
        for r in records
    ):

        records.sort(
            key=lambda r: (
                r["position"],
                r["instance"]
                if r["instance"] is not None
                else 10**9,
                r["path"],
            )
        )

        print(
            f"Sorted {directory} by physical slice position."
        )

    else:

        records.sort(
            key=lambda r: (
                r["instance"]
                if r["instance"] is not None
                else 10**9,
                r["path"],
            )
        )

        print(
            f"Sorted {directory} by InstanceNumber."
        )

    return records


def first_value(value):
    """
    DICOM WindowCenter and WindowWidth may contain multiple values.
    Use the first value.
    """

    try:

        if (
            hasattr(value, "__len__")
            and not isinstance(value, (str, bytes))
        ):
            return value[0]

    except Exception:
        pass

    return value


def displayed_image(ds):
    """
    Convert a DICOM slice into normalized display values from 0 to 1.

    This approximately reproduces normal DICOM viewer display:

      stored pixel values
            ↓
      RescaleSlope / RescaleIntercept
            ↓
      WindowCenter / WindowWidth
            ↓
          0 ... 1
    """

    arr = ds.pixel_array.astype(
        np.float32
    )

    slope = float(
        getattr(ds, "RescaleSlope", 1.0)
    )

    intercept = float(
        getattr(ds, "RescaleIntercept", 0.0)
    )

    arr = (
        arr * slope
        + intercept
    )

    use_dicom_window = False

    try:

        wc = float(
        first_value(ds.WindowCenter)
        )

        ww = float(
        first_value(ds.WindowWidth)
        )

        if (
        np.isfinite(wc)
        and np.isfinite(ww)
        and ww > 0
        ):

                # WindowCenter/WindowWidth in our QSM-rescaled DICOMs
                # are stored in the original stored-pixel domain.
                #
                # Since 'arr' above has already had RescaleSlope and
                # RescaleIntercept applied, transform the window into
                # the same rescaled intensity domain.
                wc = wc * slope + intercept
                ww = ww * abs(slope)

                lo = wc - ww / 2.0
                hi = wc + ww / 2.0

                use_dicom_window = True

    except Exception:
        use_dicom_window = False

    # If no valid DICOM window exists,
    # use a robust percentile display range.
    if not use_dicom_window:

        finite = arr[
            np.isfinite(arr)
        ]

        if finite.size == 0:
            raise RuntimeError(
                "DICOM contains no finite pixel values."
            )

        lo, hi = np.percentile(
            finite,
            [0.5, 99.5]
        )

        lo = float(lo)
        hi = float(hi)

    if hi <= lo:
        hi = lo + 1.0

    arr = np.clip(
        arr,
        lo,
        hi
    )

    arr = (
        (arr - lo)
        / (hi - lo)
    )

    # Handle MONOCHROME1 images.
    if (
        getattr(
            ds,
            "PhotometricInterpretation",
            ""
        )
        == "MONOCHROME1"
    ):
        arr = 1.0 - arr

    return arr


def create_hybrid(
    fgatir_dir,
    qsm_dir,
    output_dir,
    qsm_opacity
):

    if not 0.0 <= qsm_opacity <= 1.0:

        raise ValueError(
            "QSM opacity must be between 0 and 1."
        )

    os.makedirs(
        output_dir,
        exist_ok=True
    )

    print("")
    print(
        "============================================================"
    )
    print(
        "FGATIR + QSM HYBRID DICOM GENERATION"
    )
    print(
        "============================================================"
    )

    print(
        f"FGATIR directory : {fgatir_dir}"
    )

    print(
        f"QSM directory    : {qsm_dir}"
    )

    print(
        f"Output directory : {output_dir}"
    )

    print(
        f"QSM opacity      : {qsm_opacity:.3f}"
    )

    print(
        f"FGATIR opacity   : {1.0 - qsm_opacity:.3f}"
    )

    print("")

    # ----------------------------------------------------------
    # Load and sort both DICOM series
    # ----------------------------------------------------------

    fg_records = load_and_sort_dicoms(
        fgatir_dir
    )

    qsm_records = load_and_sort_dicoms(
        qsm_dir
    )

    if len(fg_records) != len(qsm_records):

        raise RuntimeError(
            "FGATIR/QSM slice count mismatch: "
            f"FGATIR={len(fg_records)}, "
            f"QSM={len(qsm_records)}"
        )

    print(
        f"Number of slices: {len(fg_records)}"
    )

    # New DICOM SeriesInstanceUID for the hybrid.
    series_uid = generate_uid()

    qsm_percent = int(
        round(qsm_opacity * 100)
    )

    series_description = (
        f"FGATIR-QSM-Hybrid-{qsm_percent:02d}pctQSM"
    )

    print(
        f"SeriesDescription: {series_description}"
    )

    print("")

    # ----------------------------------------------------------
    # Process corresponding FGATIR and QSM slices
    # ----------------------------------------------------------

    for i, (fg_record, qsm_record) in enumerate(
        zip(fg_records, qsm_records)
    ):

        fg_ds = pydicom.dcmread(
            fg_record["path"],
            force=True
        )

        qsm_ds = pydicom.dcmread(
            qsm_record["path"],
            force=True
        )

        # Check image dimensions.
        if (
            int(fg_ds.Rows) != int(qsm_ds.Rows)
            or
            int(fg_ds.Columns) != int(qsm_ds.Columns)
        ):

            raise RuntimeError(
                f"Slice {i}: image size mismatch. "
                f"FGATIR={fg_ds.Rows}x{fg_ds.Columns}, "
                f"QSM={qsm_ds.Rows}x{qsm_ds.Columns}"
            )

        # Convert both images to displayed grayscale 0..1.
        fg = displayed_image(
            fg_ds
        )

        qsm = displayed_image(
            qsm_ds
        )

        if fg.shape != qsm.shape:

            raise RuntimeError(
                f"Slice {i}: pixel array mismatch: "
                f"FGATIR={fg.shape}, "
                f"QSM={qsm.shape}"
            )

        # ------------------------------------------------------
        # Hybrid blending
        #
        # FGATIR = background
        # QSM     = foreground
        #
        # For qsm_opacity = 0.30:
        #
        #     hybrid = 0.70 * FGATIR + 0.30 * QSM
        # ------------------------------------------------------

        hybrid = (
            (1.0 - qsm_opacity) * fg
            + qsm_opacity * qsm
        )

        hybrid = np.clip(
            hybrid,
            0.0,
            1.0
        )

        # Convert normalized image to unsigned 16-bit.
        hybrid_u16 = np.round(
            hybrid * 65535.0
        ).astype(
            np.uint16
        )

        # ------------------------------------------------------
        # Use the FGATIR DICOM as the template.
        #
        # This preserves FGATIR geometry and patient/study
        # information.
        # ------------------------------------------------------

        out_ds = copy.deepcopy(
            fg_ds
        )

        # New series UID.
        out_ds.SeriesInstanceUID = (
            series_uid
        )

        # New SOP UID for every hybrid slice.
        out_ds.SOPInstanceUID = (
            generate_uid()
        )

        if getattr(
            out_ds,
            "file_meta",
            None
        ) is not None:

            out_ds.file_meta.MediaStorageSOPInstanceUID = (
                out_ds.SOPInstanceUID
            )

        # ------------------------------------------------------
        # Identify the derived hybrid series
        # ------------------------------------------------------

        out_ds.SeriesDescription = (
            series_description
        )

        out_ds.ProtocolName = (
            series_description
        )

        out_ds.SequenceName = (
            "FGATIR-QSM-Hybrid"
        )

        out_ds.ImageType = [
            "DERIVED",
            "SECONDARY",
            "OTHER"
        ]

        out_ds.InstanceNumber = (
            i + 1
        )

        # ------------------------------------------------------
        # Pixel format
        # ------------------------------------------------------

        out_ds.Rows = (
            hybrid_u16.shape[0]
        )

        out_ds.Columns = (
            hybrid_u16.shape[1]
        )

        out_ds.SamplesPerPixel = 1

        out_ds.PhotometricInterpretation = (
            "MONOCHROME2"
        )

        out_ds.BitsAllocated = 16
        out_ds.BitsStored = 16
        out_ds.HighBit = 15
        out_ds.PixelRepresentation = 0

        # Hybrid pixels are already display-scaled.
        out_ds.RescaleSlope = "1"
        out_ds.RescaleIntercept = "0"

        out_ds.WindowCenter = "32768"
        out_ds.WindowWidth = "65535"

        # Remove inherited min/max pixel-value tags.
        # Their VR may reflect the signed FGATIR pixel representation,
        # while the hybrid pixels are unsigned 16-bit.
        if "SmallestImagePixelValue" in out_ds:
            del out_ds.SmallestImagePixelValue

        if "LargestImagePixelValue" in out_ds:
            del out_ds.LargestImagePixelValue

        # Replace FGATIR pixels with hybrid pixels.
        out_ds.PixelData = (
            np.ascontiguousarray(
                hybrid_u16
            ).tobytes()
        )

        output_path = os.path.join(
            output_dir,
            f"{i}.dcm"
        )

        out_ds.save_as(
            output_path,
            write_like_original=False
        )

    print("")
    print(
        f"Successfully created {len(fg_records)} "
        "hybrid DICOM slices."
    )

    print(
        f"Hybrid DICOM directory: {output_dir}"
    )

    print(
        "============================================================"
    )


def main():

    parser = argparse.ArgumentParser(
        description=(
            "Create an FGATIR + QSM hybrid DICOM series."
        )
    )

    parser.add_argument(
        "fgatir_dir",
        help=(
            "Directory containing the original FGATIR DICOM series."
        )
    )

    parser.add_argument(
        "qsm_dir",
        help=(
            "Directory containing the final aligned/rescaled "
            "QSM DICOM series."
        )
    )

    parser.add_argument(
        "output_dir",
        help=(
            "Directory where hybrid DICOMs will be written."
        )
    )

    parser.add_argument(
        "--qsm-opacity",
        type=float,
        default=0.30,
        help=(
            "QSM foreground opacity between 0 and 1. "
            "Default: 0.30"
        )
    )

    args = parser.parse_args()

    create_hybrid(
        args.fgatir_dir,
        args.qsm_dir,
        args.output_dir,
        args.qsm_opacity
    )


if __name__ == "__main__":
    main()