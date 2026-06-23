function run_stisuite_qsm(anat_dir, mask_nii_gz, out_dir, stisuite_dir)
% STI Suite QSM runner for multi-echo GRE magnitude/phase NIfTIs.

    fprintf('STI Suite QSM runner\n');
    fprintf('anat_dir: %s\nmask: %s\nout_dir: %s\nstisuite: %s\n', anat_dir, mask_nii_gz, out_dir, stisuite_dir);

    addpath(genpath(stisuite_dir));

    assert(~isempty(which('load_untouch_nii')), 'STI load_untouch_nii not found.');
    assert(~isempty(which('save_untouch_nii')), 'STI save_untouch_nii not found.');
    assert(~isempty(which('MRPhaseUnwrap')), 'MRPhaseUnwrap not found.');
    assert(~isempty(which('V_SHARP')), 'V_SHARP not found.');
    assert(~isempty(which('QSM_iLSQR')), 'QSM_iLSQR not found.');

    phase_json = dir(fullfile(anat_dir, '*echo-*_part-phase_MEGRE.json'));
    assert(~isempty(phase_json), 'No phase JSON files found in: %s', anat_dir);

    echoNums = arrayfun(@(d) parseEchoNum(d.name), phase_json);
    [echoNums, idx] = sort(echoNums);
    phase_json = phase_json(idx);

    nE = numel(phase_json);
    fprintf('Found %d echoes: %s\n', nE, mat2str(echoNums));

    magNii = cell(nE,1);
    phNii  = cell(nE,1);
    TE     = zeros(nE,1);

    unwrapped_dir = fullfile(out_dir, 'unwrapped_phase');
    if ~exist(unwrapped_dir,'dir')
        mkdir(unwrapped_dir);
    end
    raw_phase_dir = fullfile(out_dir, 'raw_phase');
    if ~exist(raw_phase_dir, 'dir')
    mkdir(raw_phase_dir);
    end

    for i = 1:nE
        phJsonPath = fullfile(anat_dir, phase_json(i).name);
        phNiiPath  = strrep(phJsonPath, '.json', '.nii');
        magNiiPath = strrep(phNiiPath, 'part-phase', 'part-mag');
        fprintf('Processing echo %d using:\n  phase=%s\n  mag=%s\n', ...
        echoNums(i), phNiiPath, magNiiPath);

        assert(exist(phNiiPath,'file')==2, 'Missing phase NIfTI: %s', phNiiPath);
        assert(exist(magNiiPath,'file')==2, 'Missing mag NIfTI: %s', magNiiPath);

        TE(i) = readEchoTimeSeconds(phJsonPath);
        fprintf('Echo %d: TE = %.6f s\n', echoNums(i), TE(i));

        phNii{i}  = load_untouch_nii(phNiiPath);
        magNii{i} = load_untouch_nii(magNiiPath);

        % GA Save original files to output directory
        copyfile(phNiiPath, fullfile(raw_phase_dir, sprintf('echo%d_phase.nii', echoNums(i))));
        copyfile(magNiiPath, fullfile(raw_phase_dir, sprintf('echo%d_mag.nii', echoNums(i))));
        copyfile(phJsonPath, fullfile(raw_phase_dir, sprintf('echo%d_phase.json', echoNums(i))));

        assert(isequal(size(phNii{i}.img), size(magNii{i}.img)), ...
            'Phase/Mag size mismatch at echo %d', echoNums(i));
    end

    % load mask 
    maskPath = mask_nii_gz;
    if endsWith(maskPath,'.gz')
        fprintf('Unzipping mask...\n');
        gunzip(maskPath);
        maskPath = maskPath(1:end-3);
    end
    fprintf('loading mask: %s\n', maskPath);
    assert(exist(maskPath,'file')==2, 'mask not found after unzip: %s', maskPath);

    maskN = load_untouch_nii(maskPath);
    mask  = maskN.img > 0;

    % GA Save mask to output directory
    copyfile(maskPath, fullfile(raw_phase_dir, 'brain_mask.nii'));

    % ---- Voxel size
    pixdim = phNii{1}.hdr.dime.pixdim;
    vox = double(pixdim(2:4));
    fprintf('voxel size (mm): [%.4f %.4f %.4f]\n', vox(1), vox(2), vox(3));

    % ---- Parameters
    B0 = 3;           % Tesla
    H  = [0 0 1];     % assume z
    padsize = 8;
    smvsize = 12;
    padsize_unwrap = 8;

    % ---- Build unwrapped phase stack
    ph  = zeros([size(phNii{1}.img), nE], 'double');
    mag = zeros([size(magNii{1}.img), nE], 'double');


    for i = 1:nE
        phJsonPath = fullfile(anat_dir, phase_json(i).name);
        phNiiPath  = strrep(phJsonPath, '.json', '.nii');
        magNiiPath = strrep(phNiiPath, 'part-phase', 'part-mag');

        rawPh  = double(phNii{i}.img);
        rawMag = double(magNii{i}.img);

        % --- Auto-detect phase storage format ---
        phVals = rawPh(mask);
        phVals = phVals(isfinite(phVals));

        if isempty(phVals)
            error('No valid phase voxels found for echo %d.', echoNums(i));
        end

        vmin = min(phVals);
        vmax = max(phVals);

        fprintf('Echo %d phase range in mask: [%g, %g]\n', echoNums(i), vmin, vmax);

        % If phase already appears to be in radians, keep it
        if vmin >= -pi - 0.25 && vmax <= pi + 0.25
            fprintf('Echo %d detected as already-radian phase; skipping conversion.\n', echoNums(i));
            phRad = rawPh;
            fullscale = vmax;
        else
            % TEST MODE: per-volume max scaling
            use_per_volume_max = false;  % set to true to test per-volume max scaling instead of fixed fullscale

            if use_per_volume_max
                fullscale = vmax;
                fprintf('Echo %d using per-volume max fullscale = %g\n', echoNums(i), fullscale);

                if fullscale <= 0
                    error('Echo %d has invalid fullscale value %g.', echoNums(i), fullscale);
                end

                phRad = (rawPh / fullscale) * (2*pi) - pi;
                phRad = angle(exp(1i * phRad));  % wrap to [-pi, pi)

            else
                % Fixed fullscale fallback for GE
                if vmax > 4096
                    fullscale = 16384;
                else
                    fullscale = 4096;
                end

                fprintf('Echo %d using fixed fullscale = %d\n', echoNums(i), fullscale);
                phRad = (rawPh / fullscale) * (2*pi) - pi;
                phRad = angle(exp(1i * phRad));
            end
        end

        tmpRaw = phNii{i};
        tmpRaw.img = single(phRad);
        tmpRaw.hdr.dime.datatype = 16;
        tmpRaw.hdr.dime.bitpix = 32;
        save_untouch_nii(tmpRaw, fullfile(raw_phase_dir, sprintf('echo%d_phase_wrapped.nii', echoNums(i))));

        if i == 1
            fprintf('Echo1 raw phase in mask: [%g, %g]; phRad(mask) ~ [%g, %g]\n', ...
                min(rawPh(mask)), max(rawPh(mask)), min(phRad(mask)), max(phRad(mask)));
        end

        fprintf('unwrapping echo %d from file %s with MRPhaseUnwrap...\n', echoNums(i), phNiiPath);
        phUnw = MRPhaseUnwrap(phRad, 'voxelsize', vox);
        fprintf('echo %d unwrap stats: raw=[%g,%g], unw=[%g,%g]\n', ...
            echoNums(i), min(phRad(mask)), max(phRad(mask)), min(phUnw(mask)), max(phUnw(mask)));

        phUnw(~mask) = 0;

        % Ensure unwrapped phase has the same dimensions as the input volume.
        rawSz = size(rawPh);
        unwSz = size(phUnw);
        if ~isequal(rawSz, unwSz)
            warning('MRPhaseUnwrap output size mismatch for echo %d (%s): input %s, output %s.', echoNums(i), phNiiPath, mat2str(rawSz), mat2str(unwSz));
            if numel(rawSz) ~= numel(unwSz)
                error('Unexpected dimensionality difference between raw phase and unwrapped phase for %s.', phNiiPath);
            end
            if numel(rawSz) ~= 3
                error('Unexpected raw phase dimensionality for %s.', phNiiPath);
            end
            % Allowed mismatch: difference only in slices and at most 1 slice difference.
            diffSz = rawSz - unwSz;
            if any(diffSz(1:2) ~= 0) || abs(diffSz(3)) > 1
                error('Unhandled phase size mismatch for %s: raw %s, unwrapped %s.', phNiiPath, mat2str(rawSz), mat2str(unwSz));
            end
            % Copy overlapping region and zero-pad/crop to raw size
            phTmp = zeros(rawSz);
            copySz = min(rawSz, unwSz);
            phTmp(1:copySz(1), 1:copySz(2), 1:copySz(3)) = phUnw(1:copySz(1), 1:copySz(2), 1:copySz(3));
            phUnw = phTmp;
            unwSz = size(phUnw);
            if ~isequal(rawSz, unwSz)
                error('Could not adjust unwrapped phase to raw phase size for %s.', phNiiPath);
            end
        end

        ph(:,:,:,i)  = phUnw;
        mag(:,:,:,i) = rawMag;

        % save per-echo unwrapped phase for debugging/inspection
        tmpN = phNii{i};
        tmpN.img = single(phUnw);
        tmpN.hdr.dime.datatype = 16;
        tmpN.hdr.dime.bitpix = 32;
        tmpN.hdr.dime.scl_slope = 1;
        tmpN.hdr.dime.scl_inter = 0;
        outUnw = fullfile(unwrapped_dir, sprintf('echo%d_phase_unwrapped.nii', echoNums(i)));
        
        save_untouch_nii(tmpN, outUnw);
    end

    if ~exist(out_dir,'dir'); mkdir(out_dir); end

    % save echo1 unwrapped for sanity check (also in root output)
    tmpN = phNii{1};
    tmpN.img = single(ph(:,:,:,1));
    tmpN.hdr.dime.datatype = 16;
    tmpN.hdr.dime.bitpix = 32;
    save_untouch_nii(tmpN, fullfile(out_dir, 'echo1_phase_unwrapped.nii'));

    % fit phase vs TE
    fprintf('fitting phase vs TE to estimate slope (rad/s)...\n');
    sz   = size(phNii{1}.img);
    Nvox = prod(sz);
    Y    = reshape(ph, [Nvox, nE]);

    X = [ones(nE,1), TE(:)];
    XtX_inv = inv(X' * X);

    beta = zeros(Nvox,2);
    idxV = find(mask(:));
    Ymask = Y(idxV,:);
    B = (XtX_inv * (X' * Ymask'))';
    beta(idxV,:) = B;

    slope_rad_per_s = reshape(beta(:,2), sz);

    TE1 = TE(1);
    TE2 = TE(2);
    TE3 = TE(3);
    
    tissuePhase = slope_rad_per_s * TE2;
    tissuePhase(~mask) = 0;

    % V-SHARP
    fprintf('applying V_SHARP background removal...\n');
    try
        [tissuePhase_filt, newMask] = V_SHARP(tissuePhase, mask, 'voxelsize', vox, 'smvsize', smvsize);
    catch ME
        warning('V_SHARP failed (%s). proceeding without BFR.', ME.message);
        tissuePhase_filt = tissuePhase;
        newMask = mask;
    end

    % iLSQR
    fprintf('running QSM_iLSQR...\n');
    TE1= 1000*TE1;  % GA convert to ms for iLSQR
    % chi = QSM_iLSQR(tissuePhase_filt, newMask, 'TE', TE1, 'B0', B0, 'H', H, 'padsize', padsize, 'voxelsize', vox);
    
    fprintf('applying V_SHARP background removal to first echo only...\n');
    try
        [echo1_phase_filt, echo1Mask] = V_SHARP(ph(:,:,:,1), mask, 'voxelsize', vox, 'smvsize', smvsize);
    catch ME
        warning('V_SHARP failed on first echo (%s). proceeding without BFR.', ME.message);
        echo1_phase_filt = ph(:,:,:,1);
        echo1Mask = mask;
    end

    fprintf('applying V_SHARP background removal to first echo only...\n');
    try
        [echo2_phase_filt, echo2Mask] = V_SHARP(ph(:,:,:,2), mask, 'voxelsize', vox, 'smvsize', smvsize);
    catch ME
        warning('V_SHARP failed on first echo (%s). proceeding without BFR.', ME.message);
        echo2_phase_filt = ph(:,:,:,2);
        echo2Mask = mask;
    end

    fprintf('applying V_SHARP background removal to first echo only...\n');
    try
        [echo3_phase_filt, echo3Mask] = V_SHARP(ph(:,:,:,3), mask, 'voxelsize', vox, 'smvsize', smvsize);
    catch ME
        warning('V_SHARP failed on first echo (%s). proceeding without BFR.', ME.message);
        echo3_phase_filt = ph(:,:,:,3);
        echo3Mask = mask;
    end 

    chi1 = QSM_iLSQR(echo1_phase_filt, echo1Mask, 'TE', TE1, 'B0', B0, 'H', H, 'padsize', padsize, 'voxelsize', vox);
    chi2 = QSM_iLSQR(echo2_phase_filt, echo2Mask, 'TE', TE2, 'B0', B0, 'H', H, 'padsize', padsize, 'voxelsize', vox);
    chi3 = QSM_iLSQR(echo3_phase_filt, echo3Mask, 'TE', TE3, 'B0', B0, 'H', H, 'padsize', padsize, 'voxelsize', vox);
    chi = (chi1 + chi2 + chi3) / 3;

    if isempty(chi); error('chi output is empty.'); end

    outN = phNii{1};
    outN.img = single(chi);
    outN.hdr.dime.datatype = 16;
    outN.hdr.dime.bitpix   = 32;
    outN.hdr.dime.scl_slope = 1;
    outN.hdr.dime.scl_inter = 0;

    outBase = fullfile(out_dir, 'chi_iLSQR');      % NO extension
    outNii  = [outBase '.nii'];
    outGz   = [outNii '.gz'];

    % Save output with expected extensions robustly.
    fprintf('saving QSM output to %s\n', outGz);
    try
        save_untouch_nii(outN, outGz);
    catch
        warning('Could not write .nii.gz directly; writing .nii then gzipping.');
        save_untouch_nii(outN, outNii);
        gzip(outNii);
        delete(outNii);
    end

    % Ensure expected output exists; fallback for odd naming behavior.
    if ~exist(outGz,'file')
        altOut = [outBase '.nii.nii'];
        if exist(altOut,'file')
            warning('Found fallback output %s; renaming to %s.', altOut, outGz);
            movefile(altOut, outNii);
            gzip(outNii);
            delete(outNii);
        else
            warning('Expected output not found at %s. Searching for chi_iLSQR* in %s', outGz, out_dir);
            f = dir(fullfile(out_dir, 'chi_iLSQR*'));
            if ~isempty(f)
                fprintf('Found %d candidate(s):\n', length(f));
                for i = 1:length(f)
                    fprintf('  %s\n', f(i).name);
                end
            end
        end
    end

    fprintf('done.\n');
end

function n = parseEchoNum(fname)
    tok = regexp(fname, 'echo-(\d+)_', 'tokens', 'once');
    assert(~isempty(tok), 'could not parse echo number from %s', fname);
    n = str2double(tok{1});
end

function te = readEchoTimeSeconds(jsonPath)
    j = jsondecode(fileread(jsonPath));
    assert(isfield(j,'EchoTime'), 'EchoTime missing in %s', jsonPath);
    te = double(j.EchoTime);
end
