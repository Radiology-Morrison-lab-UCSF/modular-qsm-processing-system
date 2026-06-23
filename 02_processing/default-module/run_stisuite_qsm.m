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

    % Wu et al. (2012) tissue-optimized echo combination
    fprintf('combining echoes using Wu 2012 tissue-optimized weighting...\n');

    TE1_s  = TE(1);
    TE1_ms = 1000 * TE1_s;  % QSM_iLSQR expects TE in ms in this pipeline.

    % Combine the unwrapped phase echoes using the Wu et al. weighted frequency average.
    [fieldmap, N_std, fieldmapAllEchoes, weight, T2starMap, validMask] = combineEchoesWuTissueOptimized(ph, mag, TE, mask);

    fprintf('\nMagnitude diagnostics inside valid voxels:\n');
    for k = 1:size(mag,4)
        m = mag(:,:,:,k);
        vals = m(validMask);
        fprintf('Echo %d: min=%g, median=%g, mean=%g, max=%g, zeros=%d\n', ...
            k, ...
            min(vals), ...
            median(vals), ...
            mean(vals), ...
            max(vals), ...
            nnz(vals==0));
    end

    fprintf('\nT2* diagnostics inside valid voxels:\n');
    t2vals = T2starMap(validMask);
    fprintf('T2*: min=%g, median=%g, mean=%g, max=%g\n', ...
        min(t2vals, [], 'omitnan'), ...
        median(t2vals, 'omitnan'), ...
        mean(t2vals, 'omitnan'), ...
        max(t2vals, [], 'omitnan'));

    fprintf('\nMean weight per echo inside valid voxels:\n');
    for k = 1:size(weight,4)
        w = weight(:,:,:,k);
        fprintf('Echo %d (TE=%.3f ms): %.4f\n', ...
            k, ...
            TE(k)*1000, ...
            mean(w(validMask), 'omitnan'));
        fprintf('Total NaNs in weights: %d\n', nnz(isnan(weight)));
    end

    tissuePhase = fieldmap * TE1_s;
    tissuePhase(~mask) = 0;

    % Save combined outputs for inspection.
    fieldmapN = phNii{1};
    fieldmapN.img = single(fieldmap);
    fieldmapN.hdr.dime.datatype = 16;
    fieldmapN.hdr.dime.bitpix   = 32;
    fieldmapN.hdr.dime.scl_slope = 1;
    fieldmapN.hdr.dime.scl_inter = 0;
    save_untouch_nii(fieldmapN, fullfile(out_dir, 'fieldmap_wu2012.nii'));

    phaseFitN = phNii{1};
    phaseFitN.img = single(tissuePhase);
    phaseFitN.hdr.dime.datatype = 16;
    phaseFitN.hdr.dime.bitpix   = 32;
    phaseFitN.hdr.dime.scl_slope = 1;
    phaseFitN.hdr.dime.scl_inter = 0;
    save_untouch_nii(phaseFitN, fullfile(out_dir, 'phase_TE1_wu2012.nii'));

    if ~isempty(fieldmapAllEchoes)
        allEchoN = phNii{1};
        allEchoN.img = single(fieldmapAllEchoes);
        allEchoN.hdr.dime.datatype = 16;
        allEchoN.hdr.dime.bitpix   = 32;
        allEchoN.hdr.dime.scl_slope = 1;
        allEchoN.hdr.dime.scl_inter = 0;
        save_untouch_nii(allEchoN, fullfile(out_dir, 'phase_all_echoes_wu2012.nii'));
    end


    if ~isempty(T2starMap)
        t2N = phNii{1};
        t2N.img = single(T2starMap);
        t2N.hdr.dime.datatype = 16;
        t2N.hdr.dime.bitpix   = 32;
        t2N.hdr.dime.scl_slope = 1;
        t2N.hdr.dime.scl_inter = 0;
        save_untouch_nii(t2N, fullfile(out_dir, 'T2star_wu2012.nii'));
    end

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
    chi = QSM_iLSQR(tissuePhase_filt, newMask, 'TE', TE1_ms, 'B0', B0, 'H', H, 'padsize', padsize, 'voxelsize', vox);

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


function [totalField, N_std, fieldmapAllEchoes, weights, T2starMap, validMask] = combineEchoesWuTissueOptimized(fieldMap, magn, TE, mask)
    % Wu et al. (2012) tissue-optimized phase/frequency combination.
    %
    % fieldMap      : unwrapped phase image, 4D [x y z echo], rad
    % magn          : magnitude image, 4D [x y z echo]
    % TE            : echo times, seconds
    % mask          : signal mask
    %
    % totalField    : weighted frequency estimate, rad/s
    % N_std         : theoretical noise proxy of the weighted frequency map
    % fieldmapAllEchoes : masked unwrapped echo phase stack, rad
    % weights       : normalized Wu weights
    % T2starMap     : fitted T2* map, seconds
    % validMask     : voxels used for fitting/weighting

    dims = size(fieldMap);
    nEcho = dims(4);

    if size(fieldMap,4) ~= size(magn,4)
        error('Phase and magnitude echo dimensions do not match.');
    end
    if numel(TE) ~= nEcho
        error('TE length (%d) does not match echo dimension (%d).', numel(TE), nEcho);
    end

    % Define valid voxels from the first-echo magnitude inside the signal mask.
    % This keeps background and zero-valued voxels out of the T2* fit.
    signalFrac = 0.01;
    magRef = magn(:,:,:,1);
    refVals = magRef(mask ~= 0);
    refMax = max(refVals(:));
    if ~isfinite(refMax) || refMax <= 0
        refMax = max(magRef(:));
    end
    signalThresh = signalFrac * refMax;
    validMask = (mask ~= 0) & (magRef > signalThresh);
    if ~any(validMask(:))
        warning('No voxels passed the signal threshold; falling back to the input mask.');
        validMask = logical(mask);
    end

    % Keep a copy of all unwrapped echoes for inspection.
    fieldmapAllEchoes = bsxfun(@times, fieldMap, mask);

    % Use a fixed T2* value (10 ms) for Wu et al. (2012) weighting.
    % This avoids unstable voxelwise T2* fitting on low-SNR echoes.
    T2starMap = 0.010 * ones(dims(1:3), 'like', magn);

    % Wu et al. (2012) frequency weights: W_n = TE_n * exp(-TE_n/T2*) / sum_n TE_n * exp(-TE_n/T2*)
    weights = zeros([dims(1:3), nEcho], 'like', magn);
    for k = 1:nEcho
        weights(:,:,:,k) = TE(k) .* exp(-TE(k) ./ max(T2starMap, eps));
    end
    weights(~isfinite(weights)) = 0;
    weightSum = sum(weights, 4);
    weights = bsxfun(@rdivide, weights, max(weightSum, eps));
    weights(~repmat(validMask, [1 1 1 nEcho])) = 0;

    % Weighted frequency map: combine phase/TE from all echoes.
    totalField = zeros(dims(1:3), 'like', fieldMap);
    for k = 1:nEcho
        totalField = totalField + weights(:,:,:,k) .* (fieldMap(:,:,:,k) ./ max(TE(k), eps));
    end
    totalField(~isfinite(totalField)) = 0;
    totalField = bsxfun(@times, totalField, mask);

    % A simple noise proxy consistent with a weighted frequency average.
    sigmaFreq = zeros([dims(1:3), nEcho], 'like', magn);
    for k = 1:nEcho
        sigmaFreq(:,:,:,k) = 1 ./ max(magn(:,:,:,k) .* TE(k), eps);
    end
    N_std = sqrt(sum((weights.^2) .* (sigmaFreq.^2), 4));
    N_std(~isfinite(N_std)) = 0;
    N_std = bsxfun(@times, N_std, mask);
end

function T2starMap = estimateT2starFromMagnitude(magn, TE, validMask)
    % Estimate T2* from a log-linear fit of magnitude decay.
    dims = size(magn);
    nEcho = dims(4);
    Nvox = prod(dims(1:3));

    if numel(TE) ~= nEcho
        error('TE length (%d) does not match echo dimension (%d).', numel(TE), nEcho);
    end

    X = [ones(nEcho,1), TE(:)];
    Y = reshape(max(magn, eps), [Nvox, nEcho]);

    validIdx = find(validMask(:));
    T2starMap = zeros(Nvox,1, 'like', magn);

    if isempty(validIdx)
        T2starMap = reshape(T2starMap, dims(1:3));
        return;
    end

    B = (X \ Y(validIdx,:)')';
    R2s = -B(:,2);
    R2s(~isfinite(R2s) | R2s <= 0) = eps;
    T2starMap(validIdx) = 1 ./ R2s;
    T2starMap = reshape(T2starMap, dims(1:3));
    T2starMap(~isfinite(T2starMap)) = 0;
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
