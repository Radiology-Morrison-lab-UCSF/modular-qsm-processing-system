import SimpleITK
import argparse, sys, os, shutil
import ants
from run_executable import RunExecutable
import tempfile

class QSMPostProcessor():

    def __init__(self, dir_input_qsmxt:str, dir_input_dicoms:str, dir_output:str, filename_qsm:str, loc_dcm2niix:str):
        self.dir_output = dir_output
        self.loc_qsm = os.path.join(dir_input_qsmxt,  filename_qsm)
        self.loc_t1_qsmSpace = os.path.join(dir_input_qsmxt,  "t1.nii")
        self.loc_qsm_brainmask = os.path.join(dir_input_qsmxt,  "qsm-brainmask.nii.gz")
        self.loc_registration_mask = os.path.join(dir_input_qsmxt, "t1-derived-qsm-mask.nii.gz")
        self.loc_t1ToQSM_mat = os.path.join(dir_input_qsmxt, "t1-to-qsm.mat") 
        self.loc_t1_resampled_qsmSpace = os.path.join(dir_output, "t1-resampled-to-qsm.nii")
        self.dir_fgatir_dicoms = os.path.join(dir_input_dicoms, "fgatir")
        self.dir_qsm_dicoms = os.path.join(dir_input_dicoms, "qsm")

        self.loc_qsm_fgatirSpace = os.path.join(dir_output, "qsm-post-processed.nii")
        self.loc_mag_fgatirSpace = os.path.join(dir_output, "mag-fgatirSpace.nii")
        self.loc_magToFgatir_mat = os.path.join(dir_output, "mag-to-fgatir.mat") 
        self.loc_fgatir = os.path.join(dir_output, "fgatir.nii.gz")
        self.loc_t1ToFgatir_mat = os.path.join(dir_output, "t1-to-fgatir.mat") 
        self.loc_t1_fgatirSpace = os.path.join(dir_output, "t1-fgatirSpace.nii.gz") 

        self.loc_dcm2niix = loc_dcm2niix

        self.loc_qsm = self._resolve_qsm_file(dir_input_qsmxt, filename_qsm)

        self._AssertExists(self.dir_fgatir_dicoms)
        self._AssertExists(self.loc_qsm_brainmask)
        self._AssertExists(self.loc_t1_qsmSpace)

    def _resolve_qsm_file(self, directory: str, filename: str) -> str:
        candidate = os.path.join(directory, filename)
        if os.path.exists(candidate):
            return candidate
        # Try the most common alternate extensions
        alternates = []
        if candidate.endswith('.nii.gz'):
            alternates.append(candidate[:-3])
        elif candidate.endswith('.nii'):
            alternates.append(candidate + '.gz')
        else:
            alternates.extend([candidate + '.nii.gz', candidate + '.nii'])

        for alt in alternates:
            if os.path.exists(alt):
                print(f"Info: using alternate QSM file: {alt}")
                return alt

        # Fallback: look for any chi_iLSQR file in directory
        base = os.path.basename(filename)
        candidates = [f for f in os.listdir(directory) if 'chi_iLSQR' in f]
        if candidates:
            chosen = os.path.join(directory, sorted(candidates, key=lambda x: len(x))[0])
            print(f"Info: using best chi_iLSQR fallback: {chosen}")
            return chosen

        found = [f for f in os.listdir(directory) if base.split('.')[0] in f]
        msg = [f"Expected: {candidate}"]
        msg += [f"Alternate: {a}" for a in alternates]
        msg += [f"Found files: {found}"]
        raise FileNotFoundError("Missing QSM file. " + "; ".join(msg))


    def _AssertExists(self, loc):
        if not os.path.exists(loc):
            raise FileNotFoundError("Missing " + loc)


    def Process(self):
        qsm = self.ReadQSMIm()
        SimpleITK.WriteImage(qsm, os.path.join(self.dir_output, "debug_qsm_read.nii.gz"))
        # Clamp extreme values as these can ruin our ability to make dicoms
        # because the dicoms contain Int16 values and normalisation will then
        # fail to deliver dynamic range
        # GA qsm = SimpleITK.Clamp(qsm, lowerBound=-0.35, upperBound=0.35)
        # SimpleITK.WriteImage(qsm, os.path.join(self.dir_output, "debug_qsm_clamped.nii.gz"))
        self.ConvertFGATIRDicoms()
        self.RegisterToFGATIR(qsm, self.loc_qsm_fgatirSpace)


    def ReadQSMIm(self) -> SimpleITK.Image:
        return SimpleITK.ReadImage(self.loc_qsm)


    def GetQSMMag(self) -> SimpleITK.Image:
        origFiles = os.listdir(self.dir_qsm_dicoms)
        RunExecutable(self.loc_dcm2niix, ["-z", "y", 
                                    "-b", "n", 
                                    self.dir_qsm_dicoms], suppress_warnings=True)
        new_files = [f for f in os.listdir(self.dir_qsm_dicoms) if f not in origFiles]
        try:
            mag_0 = os.path.join(self.dir_qsm_dicoms, [f for f in new_files if f.endswith("_e1.nii.gz")][0])
            return SimpleITK.ReadImage(mag_0)
        finally:
            for fn in new_files:
                os.remove(os.path.join(self.dir_qsm_dicoms,fn))


    def ConvertFGATIRDicoms(self):
        if os.path.exists(self.loc_fgatir):
            print("Found:", self.loc_fgatir, "- not regenerated")
            return
        
        RunExecutable(self.loc_dcm2niix, ["-z", "y", 
                                    "-b", "n", 
                                    self.dir_fgatir_dicoms], suppress_warnings=True)

        locs_niftis = [f for f in os.listdir(self.dir_fgatir_dicoms) if f.endswith(".nii.gz")]
        if len(locs_niftis) != 1:
            raise Exception("Expected single nifti when converting fgatir but got:" + " ".join(locs_niftis))
        
        shutil.move(os.path.join(self.dir_fgatir_dicoms, locs_niftis[0]), self.loc_fgatir)


    def SkullstripFGATIR(self):
        if os.path.exists(self.loc_fgatir_brainmask):
            print("found:", self.loc_fgatir_brainmask, "- not regenerated")
            return
        

    def ITKToAntsIm(self, itkIm:SimpleITK.Image):
        '''
        Converts ITK Image to an Ants image
        '''
        # Get temp file name ending in .nii
        loc_temp = tempfile.mktemp(suffix='.nii')

        try:
            # Write to temp file name location 
            SimpleITK.WriteImage(itkIm, loc_temp)

            return ants.image_read(loc_temp)    
        finally:
            if os.path.exists(loc_temp):
                os.remove(loc_temp)


    def RegisterQSMMagToFGATIR(self, mag):
        if os.path.exists(self.loc_mag_fgatirSpace):
            print("found:", self.loc_mag_fgatirSpace, " - Not regenerated")
            return

        fixed = ants.image_read(self.loc_t1_fgatirSpace)

        moving = self.ITKToAntsIm(mag)
        #moving_mask = ants.image_read(self.loc_qsm_brainmask)

        # initialise with the t1 --> fgatir which should be very close to perfect
        # we are just recalculating because of errors seen in some cases between
        # t1 -> mag in earlier stages

        result = ants.registration(fixed, moving, "Rigid",
                                initial_transform=self.loc_t1ToFgatir_mat,
                                verbose=True, 
                                aff_iterations = (1200, 50, 50),
                                aff_shrink_factors = (2, 1, 1),
                                aff_smoothing_sigmas = (1, 1, 0)                                
                                )

        mag_aligned_to_fgatir:ants.ants_image.ANTsImage = result["warpedmovout"]

        ants.image_write(mag_aligned_to_fgatir, self.loc_mag_fgatirSpace)
        
        transform = result["fwdtransforms"][0] 
        shutil.move(transform, self.loc_magToFgatir_mat)


    def RegisterT1ToFGATIR(self) -> ants.ANTsTransform:
        if os.path.exists(self.loc_t1ToFgatir_mat):
            print("found:", self.loc_t1ToFgatir_mat, " - Not regenerated")
        else:

            print("Registering T1 to fgatir")

            fixed = ants.image_read(self.loc_fgatir)
            moving = ants.image_read(self.loc_t1_qsmSpace)
            moving_mask = ants.image_read(self.loc_registration_mask)

            # ----------------------------------------------------------
            # Compatibility fix for QSMxT
            #
            # If the T1 is still in native space, resample it into the
            # QSM grid using the existing T1->QSM transform.
            #
            # STI already provides T1 in QSM space, so this block is
            # skipped automatically.
            # ----------------------------------------------------------
            qsm = self.ITKToAntsIm(self.ReadQSMIm())

            if moving.shape != qsm.shape or moving.spacing != qsm.spacing:
                print("Detected native-space T1. Resampling into QSM space...")
                print("Looking for T1->QSM transform:")
                print("Expected:", self.loc_t1ToQSM_mat)
                print("Exists?", os.path.exists(self.loc_t1ToQSM_mat))
                print("Contents of input directory:", os.listdir(os.path.dirname(self.loc_t1_qsmSpace)))
                print("Contents of output directory:", os.listdir(self.dir_output))
                
                transform = ants.read_transform(self.loc_t1ToQSM_mat)
                # Apply directly, matching the container T1 brainmask resampling.

                moving = ants.apply_ants_transform_to_image(
                    transform,
                    moving,
                    qsm,
                    interpolation="linear"
                )

                # Save the corrected T1 to its own file (never overwrite the
                # QSMxT-produced t1.nii - a fixed, reused working directory
                # combined with QSMxT's "skip if output already exists" cache
                # check could otherwise cause a later run to treat this
                # resampled file as fresh QSMxT output).
                ants.image_write(moving, self.loc_t1_resampled_qsmSpace)
                self.loc_t1_qsmSpace = self.loc_t1_resampled_qsmSpace

                print("Finished resampling T1.")
                print("New geometry:")
                print("  shape:", moving.shape)
                print("  spacing:", moving.spacing)

            # Register T1 to FGATIR
            result = ants.registration(
                fixed,
                moving,
                "Affine",
                moving_mask=moving_mask,
                mask_all_stages=True,
                verbose=True
            )

            t1_aligned_to_fgatir = result["warpedmovout"]

            ants.image_write(
                t1_aligned_to_fgatir,
                self.loc_t1_fgatirSpace
            )

            shutil.move(
                result["fwdtransforms"][0],
                self.loc_t1ToFgatir_mat
            )


    def RegisterToFGATIR(self, im, loc_qsm_fgatirSpace) -> SimpleITK.Image:
        if os.path.exists(loc_qsm_fgatirSpace):
            print("found:", loc_qsm_fgatirSpace, " - Not regenerated")
            return
        
        print("Registering to fgatir")

        # Align the T1 to fgatir
        # This should work well.     
        print("T1 --> FGATIR")
        self.RegisterT1ToFGATIR()

        # The above T1 is often already aligned to the QSM
        # but this initial regisration isn't always perfect
        # so use that initial registration to initiate a
        # registration with the fgatir and recompute
        mag = self.GetQSMMag()
        #self.RegisterToFGATIR(mag, self.loc_mag_fgatirSpace)
        print("QSM --> FGATIR")
        self.RegisterQSMMagToFGATIR(mag)

        transform = ants.read_transform(self.loc_magToFgatir_mat)


        moving = self.ITKToAntsIm(im)
        fixed = ants.image_read(self.loc_fgatir)
         # ---- DEBUG: print geometry info ----
        print("\n===== DEBUG: IMAGE GEOMETRY =====")

        # QSM (moving)
        print("QSM (moving):")
        print("  shape:", moving.shape)
        print("  spacing:", moving.spacing)
        print("  origin:", moving.origin)

        # FGATIR (fixed)
        print("FGATIR (fixed):")
        print("  shape:", fixed.shape)
        print("  spacing:", fixed.spacing)
        print("  origin:", fixed.origin)

        # T1 (in QSM space)
        t1 = ants.image_read(self.loc_t1_qsmSpace)
        print("T1 (QSM space):")
        print("  shape:", t1.shape)
        print("  spacing:", t1.spacing)
        print("  origin:", t1.origin)

        # Brainmask
        mask = ants.image_read(self.loc_qsm_brainmask)
        print("Brainmask:")
        print("  shape:", mask.shape)
        print("  spacing:", mask.spacing)
        print("  origin:", mask.origin)

        print("=================================\n")

        qsm_aligned_to_fgatir = ants.apply_ants_transform_to_image(transform, moving, fixed)
        #GA debug 
        qsm_arr = qsm_aligned_to_fgatir.numpy()
        print("aligned qsm stats:",
            qsm_arr.min(), qsm_arr.max(), qsm_arr.mean())
        ants.image_write(qsm_aligned_to_fgatir, os.path.join(self.dir_output, "debug_qsm_aligned.nii.gz"))
        # GA debug end

        ants.image_write(qsm_aligned_to_fgatir, loc_qsm_fgatirSpace)




    # def Denoise(self, im: SimpleITK.Image) -> SimpleITK.Image:
    #     print("Denoising")
    #     return SimpleITK.PatchBasedDenoising(im)


    def SaveResult(self, im: SimpleITK.Image):
        print("Saving to ", self.loc_qsm_fgatirSpace)
        SimpleITK.WriteImage(im, self.loc_qsm_fgatirSpace, useCompression=self.loc_qsm_fgatirSpace[-3:]==".gz")


def parse_args():
    p = argparse.ArgumentParser(description="""Process qsm xt results to prepare for dicom creation.""")
    p.add_argument("--dir_input_dicoms", help="Path to directory containing fgatir and qsm subdirectories (each holding dicoms only)")
    p.add_argument("--dir_input_qsmxt", help="Path to directory containing all qsm xt results")
    p.add_argument("--qsm_filename", help="Filename (no path) of the QSM image to use within the input directory")
    p.add_argument("--output_dir", help="Path to output directory")
    p.add_argument("--dcm2niix", help="Path to dcm2niix")

    if len(sys.argv) == 1:
        p.print_help()
        sys.exit(1)

    return p.parse_args()


def check_cmd(cmd):
    '''Checks a command can be found'''
    if not shutil.which(cmd, mode=os.F_OK | os.X_OK):
        print(f"Error: '{cmd}' not found in PATH. Did you run install?")
        sys.exit(1)


def check_inputs_and_env(args):
    '''Checks user arguments are OK and needed resources can be found'''
    if not os.path.isdir(args.dir_input_qsmxt):
        print(f"Error: input directory '{args.dir_input_qsmxt}' does not exist.")
        sys.exit(1)
    if not os.path.isdir(args.dir_input_dicoms):
        print(f"Error: input directory '{args.dir_input_dicoms}' does not exist.")
        sys.exit(1)
    if not os.path.isdir(args.output_dir):
        print(f"Error: output directory '{args.output_dir}' does not exist.")
        sys.exit(1)

    check_cmd(args.dcm2niix)


if __name__ == "__main__":
    if len(sys.argv) == 1:
        print("Use -h or --help for usage.")
        sys.exit(1)

    args = parse_args()
    check_inputs_and_env(args)
    QSMPostProcessor(args.dir_input_qsmxt, args.dir_input_dicoms, args.output_dir, args.qsm_filename, args.dcm2niix).Process()