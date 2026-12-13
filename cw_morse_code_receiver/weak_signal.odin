package main

import "core:math"
import "core:os"
import "core:slice"
import "core:sync"
import "core:thread"

// The band radiometer estimates local noise and identifies candidates.
// A short parallel lock-in bank supplies a frequency hint to carrier.odin.
// Monitor processing shares filtered IQ with the detector, but spectral
// denoising and audio gain never drive the key decisions.

// ---------------------------------------------------------------------------
// 1. Full-Band Deep Integration Radiometer
// ---------------------------------------------------------------------------

Band_Radiometer :: struct {
	n_bins:         int,
	p_inst:         []f64,    // Instantaneous linear power spectrum (FFT-shifted)
	p_peak:         []f64,    // Peak-hold linear power
	p_int:          []f64,    // Time-integrated mean linear power
	p_int_sq:       []f64,    // Time-integrated mean squared power (for modulation variance)
	noise_mu:       []f64,    // Local trimmed noise floor mean per bin
	noise_sigma:    []f64,    // Local noise floor std dev per bin
	z_score:        []f64,    // Radiometer detection Z-score per bin
	is_steady_spur: []bool,   // Narrow steady unmodulated RFI comb/birdie mask (for optional RFI CLN)
	extra_comb_count: int,   // Additional repeated offsets in the current analysis span
	weight_sum:     f64,
	weight_sq:      f64,
	frames_count:   f64,      // Effective integrated frames M_eff
	elapsed_sec:    f64,
	frame_dt_sec:   f64,
}

radiometer_init :: proc(n_bins: int, frame_dt_sec: f64) -> Band_Radiometer {
	return Band_Radiometer {
		n_bins         = n_bins,
		p_inst         = make([]f64, n_bins),
		p_peak         = make([]f64, n_bins),
		p_int          = make([]f64, n_bins),
		p_int_sq       = make([]f64, n_bins),
		noise_mu       = make([]f64, n_bins),
		noise_sigma    = make([]f64, n_bins),
		z_score        = make([]f64, n_bins),
		is_steady_spur = make([]bool, n_bins),
		frame_dt_sec   = frame_dt_sec,
	}
}

radiometer_destroy :: proc(r: ^Band_Radiometer) {
	delete(r.p_inst)
	delete(r.p_peak)
	delete(r.p_int)
	delete(r.p_int_sq)
	delete(r.noise_mu)
	delete(r.noise_sigma)
	delete(r.z_score)
	delete(r.is_steady_spur)
	r^ = {}
}

radiometer_reset :: proc(r: ^Band_Radiometer) {
	for i in 0 ..< r.n_bins {
		r.p_inst[i]         = 0.0
		r.p_peak[i]         = 0.0
		r.p_int[i]          = 0.0
		r.p_int_sq[i]       = 0.0
		r.noise_mu[i]       = 0.0
		r.noise_sigma[i]    = 0.0
		r.z_score[i]        = 0.0
		r.is_steady_spur[i] = false
	}
	r.extra_comb_count = 0
	r.weight_sum, r.weight_sq = 0, 0
	r.frames_count = 0.0
	r.elapsed_sec  = 0.0
}

// Median of 64 guard bins, spaced by three FFT bins. Ignore the central
// +/- 12 bins so CW modulation sidebands stay out of the noise estimate.
local_noise_power :: proc(power: []f64, bin: int) -> f64 {
	training: [64]f64
	for j in 0 ..< 32 {
		delta := 13 + 3*j
		training[2*j]   = power[clamp(bin-delta, 0, len(power)-1)]
		training[2*j+1] = power[clamp(bin+delta, 0, len(power)-1)]
	}
	slice.sort(training[:])
	return max(0.5*(training[31]+training[32]), 1e-20)
}

peak_bin_offset :: proc(p: []f64, k: int) -> f64 {
	l := power_to_db(p[k-1])
	c := power_to_db(p[k])
	r := power_to_db(p[k+1])
	curvature := l-2*c+r
	if curvature >= -1e-9 { return 0 }
	return clamp(0.5*(l-r)/curvature, -0.5, 0.5)
}

// Some clock interference has a family of sidebands with the same offset
// in many successive kHz. Individual weak teeth can vary as much as keyed
// signals. Vote on the measured fractional kHz over the entire spectrum
// in use. Protect common round-kHz operating frequencies and sparse groups.
mark_repeated_offsets :: proc(r: ^Band_Radiometer, center: f64, lo, hi: int) {
	hist: [1000]int
	cells: [BAND_FFT_SIZE/4]int
	residue: [BAND_FFT_SIZE/4]int
	total := 0
	for k in lo+6 ..< hi-6 {
		if r.z_score[k] < 6 || r.p_int[k] < 1.5*r.noise_mu[k] { continue }
		if r.p_int[k] < 0.595*(r.p_int[k-6]+r.p_int[k+6]) { continue }
		peak := true
		for d in 1 ..= 4 {
			if r.p_int[k-d] >= r.p_int[k] || r.p_int[k+d] > r.p_int[k] {
				peak = false
				break
			}
		}
		if !peak { continue }
		f := center + (f64(k-r.n_bins/2)+peak_bin_offset(r.p_int,k))*BAND_BIN_HZ
		offset := int(math.round(f))%1000
		if offset < 5 || offset > 995 { continue }
		// Local maxima are at least five FFT bins apart, so a 5 Hz
		// histogram window can contain only one vote per kHz.
		cells[total], residue[total] = k, offset
		total += 1
		hist[offset] += 1
	}
	expected := f64(total)*5/1000
	required := max(8, int(math.ceil(expected+6*math.sqrt(expected))))
	for i in 0 ..< total {
		off := residue[i]
		votes := 0
		for j in off-2 ..= off+2 { votes += hist[j] }
		if votes < required { continue }
		k := cells[i]
		if !r.is_steady_spur[k] { r.extra_comb_count += 1 }
		for j in k-1 ..= k+1 { r.is_steady_spur[j] = true }
	}
}

// Update radiometer with one new shifted linear power spectrum frame
radiometer_update :: proc(
	r: ^Band_Radiometer,
	power_frame: []f64,
	window_sec: f64,
	center_hz: f64,
	cw_start_hz: f64,
	cw_end_hz: f64,
	spur_reject: bool,
	dbm_offset: f64,
	stations_out: []Detected_Station,
	reject_lo_dc := true,
	check_repeated_offsets := true,
) -> (found_count: int, median_noise_dbfs: f64) {
	n := r.n_bins
	assert(len(power_frame) >= n)

	// Normalize the exponential weights during warm-up. Otherwise the first
	// spectrum still has 85% of the weight ten seconds into a 60 s setting.
	retain := 0.0
	if window_sec > 0 { retain = math.exp(-r.frame_dt_sec/window_sec) }
	first_frame := r.weight_sum == 0
	r.weight_sum = 1 + retain*r.weight_sum
	r.weight_sq = 1 + retain*retain*r.weight_sq
	alpha := 1 / r.weight_sum
	// Account for correlated power in 75% overlapped Blackman-Harris frames.
	independent := r.weight_sum*r.weight_sum/r.weight_sq
	r.frames_count = max(1.0, independent / (1 + 0.43*retain))
	r.elapsed_sec += r.frame_dt_sec
	if window_sec == 0 { r.elapsed_sec = r.frame_dt_sec }

	// Update instantaneous, peak-hold, integrated mean and second moment
	for k in 0 ..< n {
		p := power_frame[k]
		r.p_inst[k] = p
		if first_frame {
			r.p_peak[k]   = p
			r.p_int[k]    = p
			r.p_int_sq[k] = p * p
		} else {
			r.p_peak[k]   = max(p, r.p_peak[k] * 0.965)
			r.p_int[k]    = (1.0 - alpha) * r.p_int[k] + alpha * p
			r.p_int_sq[k] = (1.0 - alpha) * r.p_int_sq[k] + alpha * (p * p)
		}
	}

	// Determine bin range covering the CW sub-band + full display guard margin
	half := n / 2
	band_margin_hz := max((cw_end_hz - cw_start_hz) * 0.12, 5000.0)
	bin_lo := clamp(half + int(math.floor((cw_start_hz - band_margin_hz - center_hz) / BAND_BIN_HZ)), 40, n - 41)
	bin_hi := clamp(half + int(math.ceil((cw_end_hz + band_margin_hz - center_hz) / BAND_BIN_HZ)), bin_lo + 1, n - 40)

	// Clear steady-spur mask before evaluating this frame
	for k in 0 ..< n {
		r.is_steady_spur[k] = false
	}

	// Estimate a shared floor per small group of bins. Subsample on
	// either side of the test cells to avoid the main lobe of a strong
	// neighbor pulling up the reference. Approximate the bias of the
	// median of averaged exponential powers (ln(2) for a single frame).
	group :: 12
	floors: [BAND_FFT_SIZE/group+2]f64
	count := 0
	bias := 1 - (1-math.LN2)/r.frames_count
	sigma_scale := 1 / math.sqrt(r.frames_count)
	for k := bin_lo; k < bin_hi; k += group {
		mu := local_noise_power(r.p_int, k+group/2) / bias
		sigma := max(mu*sigma_scale, 1e-22)
		floors[count] = mu
		count += 1
		for j in k ..< min(k+group, bin_hi) {
			r.noise_mu[j] = mu
			r.noise_sigma[j] = sigma
			r.z_score[j] = (r.p_int[j]-mu)/sigma
		}
	}
	slice.sort(floors[:count])
	median_noise_dbfs = power_to_db(floors[count/2])

	// Identify external RFI spurs & periodic RFI combs across the full visible span:
	//   Rule 1 (Single steady birdie): constant tone in complex Gaussian noise has bin ratio
	//     R = P_int / noise_mu and theoretical mod_idx_steady(R) = sqrt(2*R - 1) / R.
	//     Keyed CW toggles ON/OFF (mod_idx ~ 0.80 .. 1.25). Any narrow peak with R >= 8 (+9 dB)
	//     and mod_idx < clamp(1.30 * mod_idx_steady, 0.24, 0.48) is a steady unmodulated spur.
	//   Rule 2 (Periodic RFI comb, e.g., USB 2.0 1 kHz / 8 kHz or SMPS harmonic lattice):
	//     4 or more non-CW narrow peaks (mod_idx < 0.78) falling on an exact arithmetic lattice
	//     f_m = f_0 + m * P (500 Hz <= P <= 40,000 Hz, residual <= 25 Hz) are flagged as RFI comb teeth.
	if r.frames_count > 20.0 {
		MAX_COMB_CANDS :: 96
		comb_bins:  [MAX_COMB_CANDS]int
		comb_freqs: [MAX_COMB_CANDS]f64
		n_comb := 0

		for k := bin_lo + 6; k < bin_hi - 6; k += 1 {
			z := r.z_score[k]
			if z < 4.5 {
				continue
			}
			is_pk := true
			for d in -4 ..= 4 {
				if d != 0 && r.p_int[k + d] > r.p_int[k] {
					is_pk = false
					break
				}
			}
			if !is_pk {
				continue
			}
			shoulder := 0.5 * (r.p_int[k - 6] + r.p_int[k + 6])
			if r.p_int[k] < shoulder * 1.19 {
				continue
			}
			n_mu := max(r.noise_mu[k], 1e-20)
			ratio := r.p_int[k] / n_mu
			if ratio < 6.0 {
				continue
			}
			var_p := max(r.p_int_sq[k] - r.p_int[k] * r.p_int[k], 0.0)
			mod_idx := math.sqrt(var_p) / max(r.p_int[k], 1e-20)
			steady_thresh := clamp(1.30 * math.sqrt(max(2.0 * ratio - 1.0, 1.0)) / ratio, 0.24, 0.48)
			if ratio >= 8.0 && mod_idx < steady_thresh {
				for d in -3 ..= 3 {
					idx := k + d
					if idx >= 0 && idx < n {
						r.is_steady_spur[idx] = true
					}
				}
			}
			if mod_idx < 0.78 && n_comb < MAX_COMB_CANDS {
				delta := peak_bin_offset(r.p_int, k)
				comb_bins[n_comb]  = k
				comb_freqs[n_comb] = (f64(k - half) + delta) * BAND_BIN_HZ
				n_comb += 1
			}
		}

		if n_comb >= 4 {
			for i in 0 ..< n_comb - 1 {
				for j in i + 1 ..< n_comb {
					period := comb_freqs[j] - comb_freqs[i]
					if period < 500.0 || period > 40_000.0 {
						continue
					}
					// Count how many non-CW narrow peaks lie on f_i + m * period within +/- 25 Hz
					match_cnt := 0
					for m in 0 ..< n_comb {
						df := comb_freqs[m] - comb_freqs[i]
						step := math.round(df / period)
						if math.abs(step) <= 24.0 && math.abs(df - step * period) <= 25.0 {
							match_cnt += 1
						}
					}
					if match_cnt >= 4 {
						for m in 0 ..< n_comb {
							df := comb_freqs[m] - comb_freqs[i]
							step := math.round(df / period)
							if math.abs(step) <= 24.0 && math.abs(df - step * period) <= 25.0 {
								kb := comb_bins[m]
								for d in -3 ..= 3 {
									idx := kb + d
									if idx >= 0 && idx < n {
										r.is_steady_spur[idx] = true
									}
								}
							}
						}
					}
				}
			}
		}
	}

	r.extra_comb_count = 0
	if check_repeated_offsets && r.frames_count > 20 {
		mark_repeated_offsets(r, center_hz, bin_lo, bin_hi)
	}

	// Include the bins straddling both limits. The interpolated frequency,
	// not the bin center, determines membership in the half-open window.
	cw_bin_lo := clamp(half + int(math.floor((cw_start_hz - center_hz) / BAND_BIN_HZ)), bin_lo + 6, bin_hi - 7)
	cw_bin_hi := clamp(half + int(math.ceil((cw_end_hz - center_hz) / BAND_BIN_HZ)) + 1, cw_bin_lo + 1, bin_hi - 6)

	// Z-score threshold tightened cleanly so high urban noise floors don't spawn false triggers
	// Short averages have heavier tails than a Gaussian. Also require a
	// minimum fractional excess to avoid tagging passband ripple.
	z_thresh := max(6.0 + 14.0*sigma_scale, 0.24/sigma_scale)
	min_sep_bins :: 10 // ~73 Hz minimum separation between distinct CW stations

	found := 0
	for k := cw_bin_lo; k < cw_bin_hi; k += 1 {
		z := r.z_score[k]
		if z < z_thresh {
			continue
		}
		// Must be a local maximum over +/- 4 bins (~+/- 30 Hz)
		is_peak := true
		for d in -4 ..= 4 {
			if d != 0 && r.p_int[k + d] > r.p_int[k] {
				is_peak = false
				break
			}
		}
		if !is_peak {
			continue
		}

		// A rejected steady tone can land right on one of the shoulder
		// bins (~44 Hz away). In that case compare against the clean
		// side and the local noise floor. Keep the two-sided test if
		// neither side is clean, or if spur rejection is disabled.
		shoulder := 0.5 * (r.p_int[k - 6] + r.p_int[k + 6])
		if spur_reject && r.is_steady_spur[k-6] != r.is_steady_spur[k+6] {
			other := k+6 if r.is_steady_spur[k-6] else k-6
			shoulder = max(r.noise_mu[k], r.p_int[other])
		}
		if r.p_int[k] < shoulder * 1.19 {
			continue
		}

		// Parabolic sub-bin interpolation in log-power for exact Hz center
		delta := peak_bin_offset(r.p_int, k)
		exact_bin := f64(k - half) + delta
		off_hz := exact_bin * BAND_BIN_HZ
		freq_hz := center_hz + off_hz
		if freq_hz < cw_start_hz || freq_hz >= cw_end_hz { continue }

		// Skip Zero-IF DC LO spur within +/- 12 Hz of hardware center_hz
		if reject_lo_dc && math.abs(off_hz) < 12.0 {
			continue
		}

		noise_mu := max(r.noise_mu[k], 1e-20)
		inst_db  := power_to_db(r.p_inst[k])
		int_db   := power_to_db(r.p_int[k])
		noise_db := power_to_db(noise_mu)

		// Excess carrier power above noise floor -> equivalent peak CW SNR in standard 2500 Hz SSB ref BW.
		// Compensate for typical ~42% Morse keying duty cycle so reported SNR matches true peak carrier SNR.
		carrier_p := max(r.p_int[k] - noise_mu, 1e-22) / 0.42
		noise_2500 := noise_mu * (2500.0 / (2.0 * BAND_BIN_HZ))
		snr_2500_db := power_to_db(carrier_p / max(noise_2500, 1e-22))
		peak_dbm := power_to_db(carrier_p + noise_mu) + dbm_offset

		// Keying modulation index: sqrt(Var(P)) / Mean(P)
		// Steady unmodulated PC/USB/SMPS spurs follow mod_idx ~ sqrt(2*R - 1)/R (<= 0.48),
		// whereas true On-Off Keyed CW signals toggle ON/OFF (mod_idx >= 0.55..1.35)!
		var_p := max(r.p_int_sq[k] - r.p_int[k] * r.p_int[k], 0.0)
		mod_idx := math.sqrt(var_p) / max(r.p_int[k], 1e-20)
		ratio := r.p_int[k] / noise_mu
		steady_thresh := clamp(1.30 * math.sqrt(max(2.0 * ratio - 1.0, 1.0)) / max(ratio, 1.0), 0.24, 0.48)

		if spur_reject && r.frames_count > 12.0 && ((ratio >= 8.0 && mod_idx < steady_thresh) || r.is_steady_spur[k]) {
			continue
		}

		// Mark as sub-noise-floor if peak carrier SNR in 2.5 kHz audio BW is below -1.0 dB!
		is_sub := snr_2500_db < -1.0

		cand := Detected_Station {
			freq_hz      = freq_hz,
			offset_hz    = off_hz,
			inst_db      = inst_db,
			int_db       = int_db,
			dbm          = peak_dbm,
			noise_db     = noise_db,
			snr_db       = snr_2500_db,
			z_score      = z,
			cw_mod_index = mod_idx,
			is_sub_noise = is_sub,
			active       = true,
		}

		// Merge if within min_sep_bins of previously accepted station (keep higher Z-score)
		merged := false
		for s in 0 ..< found {
			if math.abs(stations_out[s].freq_hz - freq_hz) < f64(min_sep_bins) * BAND_BIN_HZ {
				if z > stations_out[s].z_score {
					stations_out[s] = cand
				}
				merged = true
				break
			}
		}

		if !merged {
			if found < len(stations_out) {
				stations_out[found] = cand
				found += 1
			} else {
				min_idx := 0
				for s in 1 ..< found {
					if stations_out[s].z_score < stations_out[min_idx].z_score {
						min_idx = s
					}
				}
				if z > stations_out[min_idx].z_score {
					stations_out[min_idx] = cand
				}
			}
		}
	}

	// Sort detected stations by ascending frequency (insertion sort)
	for i in 1 ..< found {
		key := stations_out[i]
		j := i - 1
		for j >= 0 && stations_out[j].freq_hz > key.freq_hz {
			stations_out[j + 1] = stations_out[j]
			j -= 1
		}
		stations_out[j + 1] = key
	}

	return found, median_noise_dbfs
}

// ---------------------------------------------------------------------------
// 2. Multi-Core Parallel Coherent Lock-In Frequency Bank (Intel Core Ultra 9)
// Evaluates 151 fine frequency hypotheses (-150..+150 Hz, step 2 Hz) in
// parallel across worker threads on the 24-core Ultra 9 285K!
// ---------------------------------------------------------------------------

LOCKIN_WIN_LEN   :: 1024     // 85.33 ms at 12,000 Hz (two 42.67 ms halves -> ~12 Hz resolution!)
LOCKIN_STEP_HZ   :: 2.0
LOCKIN_MIN_HZ    :: -150.0
MAX_DSP_WORKERS  :: 16

Lockin_Worker_Task :: struct {
	pool:        ^Ultra9_Lockin_Pool,
	worker_idx:  int,
	ch_start:    int,
	ch_end:      int,
}

Ultra9_Lockin_Pool :: struct {
	worker_count:  int,
	threads:       [MAX_DSP_WORKERS]^thread.Thread,
	tasks:         [MAX_DSP_WORKERS]Lockin_Worker_Task,

	// Precomputed complex128 reference oscillators for all 151 channels x 512 samples
	// Memory: 151 * 512 * 16 bytes = ~1.2 MB (fits right inside Ultra 9's 40 MB L2 cache!)
	ref_osc:       []complex128,
	window:        [LOCKIN_WIN_LEN]f64,

	// Current input block shared read-only with workers during a batch
	input_block:   [LOCKIN_WIN_LEN]complex128,

	// Per-channel outputs written to disjoint slices by each worker (zero false sharing!)
	coh_instant:   [LOCKIN_BANK_CHANNELS]f64,
	coh_avg:       [LOCKIN_BANK_CHANNELS]f64,
	mag_avg:       [LOCKIN_BANK_CHANNELS]f64,

	// Synchronization barrier for lockstep parallel execution
	mutex:         sync.Mutex,
	cond_start:    sync.Cond,
	cond_done:     sync.Cond,
	job_gen:       u64,
	workers_done:  int,
	shutdown:      bool,

	// Tracked peak result
	peak_offset_hz: f64,
	peak_coherence: f64,
	locked:         bool,
}

lockin_worker_proc :: proc(t: ^thread.Thread) {
	task := (^Lockin_Worker_Task)(t.data)
	pool := task.pool
	my_gen: u64 = 0

	half :: LOCKIN_WIN_LEN / 2

	for {
		sync.mutex_lock(&pool.mutex)
		for pool.job_gen == my_gen && !pool.shutdown {
			sync.cond_wait(&pool.cond_start, &pool.mutex)
		}
		if pool.shutdown {
			sync.mutex_unlock(&pool.mutex)
			return
		}
		my_gen = pool.job_gen
		sync.mutex_unlock(&pool.mutex)

		// Parallel coherent correlation across this worker's channel range [ch_start .. ch_end)
		for ch in task.ch_start ..< task.ch_end {
			base := ch * LOCKIN_WIN_LEN
			c1_re, c1_im := 0.0, 0.0
			c2_re, c2_im := 0.0, 0.0

			for n in 0 ..< half {
				x := pool.input_block[n]
				r := pool.ref_osc[base + n]
				// Complex multiply x * r
				c1_re += real(x) * real(r) - imag(x) * imag(r)
				c1_im += real(x) * imag(r) + imag(x) * real(r)
			}
			for n in half ..< LOCKIN_WIN_LEN {
				x := pool.input_block[n]
				r := pool.ref_osc[base + n]
				c2_re += real(x) * real(r) - imag(x) * imag(r)
				c2_im += real(x) * imag(r) + imag(x) * real(r)
			}

			inv_half := 1.0 / f64(half)
			c1_re *= inv_half
			c1_im *= inv_half
			c2_re *= inv_half
			c2_im *= inv_half

			// Split-window phase-coherent cross-power:
			//   R_coh = Re(C1 * conj(C2)) = c1_re*c2_re + c1_im*c2_im
			// Keep UNRECTIFIED R_coh when averaging so zero-mean Gaussian noise cancels to 0.0,
			// while a true phase-coherent CW carrier accumulates a towering spike even at -17 dB!
			r_coh := c1_re * c2_re + c1_im * c2_im
			mag2 := 0.5 * ((c1_re * c1_re + c1_im * c1_im) + (c2_re * c2_re + c2_im * c2_im))

			pool.coh_instant[ch] = r_coh
			pool.coh_avg[ch] = 0.985 * pool.coh_avg[ch] + 0.015 * r_coh
			pool.mag_avg[ch] = 0.970 * pool.mag_avg[ch] + 0.030 * mag2
		}

		// Signal completion of this worker slice
		sync.mutex_lock(&pool.mutex)
		pool.workers_done += 1
		if pool.workers_done >= pool.worker_count {
			sync.cond_signal(&pool.cond_done)
		}
		sync.mutex_unlock(&pool.mutex)
	}
}

lockin_pool_init :: proc(fs: f64 = CW_PROC_RATE_HZ) -> ^Ultra9_Lockin_Pool {
	pool := new(Ultra9_Lockin_Pool)

	// Automatically scale worker count to Intel Core Ultra 9 285K (24 cores -> 16 workers)
	cores := os.get_processor_core_count()
	pool.worker_count = clamp(cores - 4, 1, MAX_DSP_WORKERS)

	// Symmetric Hann window on EACH half separately so C1 and C2 have balanced centroids
	half :: LOCKIN_WIN_LEN / 2
	fill_window(pool.window[:half], .Hann)
	fill_window(pool.window[half:], .Hann)

	// Precompute complex128 reference vectors w[n] * exp(-j * 2*pi*f_ch*n / fs)
	pool.ref_osc = make([]complex128, LOCKIN_BANK_CHANNELS * LOCKIN_WIN_LEN)
	for ch in 0 ..< LOCKIN_BANK_CHANNELS {
		f_hz := LOCKIN_MIN_HZ + f64(ch) * LOCKIN_STEP_HZ
		w_step := -2.0 * math.PI * f_hz / fs
		base := ch * LOCKIN_WIN_LEN
		for n in 0 ..< LOCKIN_WIN_LEN {
			ang := w_step * f64(n)
			win := pool.window[n]
			pool.ref_osc[base + n] = complex(win * math.cos(ang), win * math.sin(ang))
		}
	}

	// Partition 151 channels evenly across worker threads
	base_chunk := LOCKIN_BANK_CHANNELS / pool.worker_count
	rem := LOCKIN_BANK_CHANNELS % pool.worker_count
	cur := 0
	for w in 0 ..< pool.worker_count {
		cnt := base_chunk + (1 if w < rem else 0)
		pool.tasks[w] = Lockin_Worker_Task {
			pool       = pool,
			worker_idx = w,
			ch_start   = cur,
			ch_end     = cur + cnt,
		}
		cur += cnt
		t := thread.create(lockin_worker_proc)
		t.data = &pool.tasks[w]
		pool.threads[w] = t
		thread.start(t)
	}

	return pool
}

lockin_pool_destroy :: proc(pool: ^Ultra9_Lockin_Pool) {
	if pool == nil {
		return
	}
	sync.mutex_lock(&pool.mutex)
	pool.shutdown = true
	sync.cond_broadcast(&pool.cond_start)
	sync.mutex_unlock(&pool.mutex)

	for w in 0 ..< pool.worker_count {
		if pool.threads[w] != nil {
			thread.join(pool.threads[w])
			thread.destroy(pool.threads[w])
		}
	}
	delete(pool.ref_osc)
	free(pool)
}

lockin_pool_reset :: proc(pool: ^Ultra9_Lockin_Pool) {
	for ch in 0 ..< LOCKIN_BANK_CHANNELS {
		pool.coh_instant[ch] = 0.0
		pool.coh_avg[ch] = 0.0
		pool.mag_avg[ch] = 0.0
	}
	pool.peak_offset_hz = 0.0
	pool.peak_coherence = 0.0
	pool.locked = false
}

// Run one parallel multi-core lock-in sweep over 1024 baseband complex128 samples
// max_search_hz restricts peak acquisition strictly inside the active narrowband filter passband
// so strong out-of-band spurs or adjacent stations can NEVER hijack the carrier lock!
lockin_pool_evaluate :: proc(pool: ^Ultra9_Lockin_Pool, samples: []complex128, max_search_hz: f64) {
	assert(len(samples) >= LOCKIN_WIN_LEN)
	for i in 0 ..< LOCKIN_WIN_LEN {
		pool.input_block[i] = samples[i]
	}

	// Wake all worker threads simultaneously
	sync.mutex_lock(&pool.mutex)
	pool.workers_done = 0
	pool.job_gen += 1
	sync.cond_broadcast(&pool.cond_start)
	for pool.workers_done < pool.worker_count {
		sync.cond_wait(&pool.cond_done, &pool.mutex)
	}
	sync.mutex_unlock(&pool.mutex)

	// Restrict search strictly to [-max_search_hz .. +max_search_hz] inside active filter passband
	lim_hz := clamp(max_search_hz, 24.0, 146.0)
	ch_lo := clamp(int(math.floor(((-lim_hz) - LOCKIN_MIN_HZ) / LOCKIN_STEP_HZ)), 0, LOCKIN_BANK_CHANNELS - 1)
	ch_hi := clamp(int(math.ceil((lim_hz - LOCKIN_MIN_HZ) / LOCKIN_STEP_HZ)), ch_lo, LOCKIN_BANK_CHANNELS - 1)

	// Find peak coherent channel inside [ch_lo .. ch_hi] and robust background RMS across full bank
	best_ch := LOCKIN_BANK_CHANNELS / 2
	best_val: f64 = -1.0e30
	for ch in ch_lo ..= ch_hi {
		v := pool.coh_avg[ch]
		if v > best_val {
			best_val = v
			best_ch = ch
		}
	}

	// Compute robust background RMS strictly across in-band channels (so narrow stopband zeros
	// cannot artificially inflate z_peak on pure high-noise bands!), falling back if BW is very narrow.
	sum_sq := 0.0
	cnt_bg := 0
	for ch in ch_lo ..= ch_hi {
		if math.abs(ch - best_ch) > 8 {
			v := pool.coh_avg[ch]
			sum_sq += v * v
			cnt_bg += 1
		}
	}
	if cnt_bg < 10 {
		sum_sq = 0.0
		cnt_bg = 0
		for ch in 0 ..< LOCKIN_BANK_CHANNELS {
			if math.abs(ch - best_ch) > 10 {
				v := pool.coh_avg[ch]
				sum_sq += v * v
				cnt_bg += 1
			}
		}
	}
	bg_rms := math.sqrt(sum_sq / f64(max(cnt_bg, 1)))
	z_peak := best_val / max(bg_rms, 1e-22)

	// Sub-bin parabolic interpolation around best_ch for < 0.3 Hz precision
	delta := 0.0
	if best_ch > 0 && best_ch < LOCKIN_BANK_CHANNELS - 1 {
		y0 := pool.coh_avg[best_ch - 1]
		y1 := pool.coh_avg[best_ch]
		y2 := pool.coh_avg[best_ch + 1]
		den := y0 - 2.0 * y1 + y2
		if math.abs(den) > 1e-24 {
			delta = clamp(0.5 * (y0 - y2) / den, -0.5, 0.5)
		}
	}

	cand_hz := LOCKIN_MIN_HZ + (f64(best_ch) + delta) * LOCKIN_STEP_HZ
	coh_norm := clamp((z_peak - 2.5) / 10.0, 0.0, 1.0)
	pool.peak_coherence = coh_norm

	if z_peak > 3.6 && best_val > 1e-18 {
		if !pool.locked {
			pool.peak_offset_hz = cand_hz
		} else {
			pool.peak_offset_hz = 0.82 * pool.peak_offset_hz + 0.18 * cand_hz
		}
		pool.locked = true
	} else {
		pool.locked = false
		pool.peak_offset_hz *= 0.95
	}
}

// ---------------------------------------------------------------------------
// 3. STFT Ephraim-Malah MMSE-LSA Spectral Noise Reduction (complex128)
//
// Operates at CW_PROC_RATE_HZ = 12,000 Hz, N = 512, Hop = 128 (75% overlap).
// Plain-text algorithm per frequency bin k:
//   gamma[k] = |Y[k]|^2 / noise_psd[k]              (a posteriori SNR)
//   xi[k]    = alpha_dd * (G_prev[k]^2 * gamma_prev[k]) + (1 - alpha_dd) * max(gamma[k] - 1, 0)
//   v[k]     = (xi[k] / (1 + xi[k])) * gamma[k]
//   G_lsa[k] = (xi[k] / (1 + xi[k])) * exp(0.5 * E1(v[k]))   (approximated cleanly in f64)
//   X_hat[k] = G[k] * Y[k]
// ---------------------------------------------------------------------------

STFT_N   :: 512
STFT_HOP :: 128

Spectral_NR :: struct {
	fft:          FFT_Plan,
	in_ring:      [STFT_N]complex128,
	out_accum:    [STFT_N]complex128,
	out_ready:    [STFT_HOP]complex128,
	work:         [STFT_N]complex128,
	prev_gain:    [STFT_N]f64,
	prev_gamma:   [STFT_N]f64,
	hop_pos:      int,
}

spectral_nr_init :: proc() -> Spectral_NR {
	s := Spectral_NR {
		fft = fft_plan_init(STFT_N, .Periodic_Hann),
	}
	for k in 0 ..< STFT_N {
		s.prev_gain[k]  = 1.0
		s.prev_gamma[k] = 1.0
	}
	return s
}

spectral_nr_destroy :: proc(s: ^Spectral_NR) {
	fft_plan_destroy(&s.fft)
}

spectral_nr_reset :: proc(s: ^Spectral_NR) {
	for i in 0 ..< STFT_N {
		s.in_ring[i]    = 0
		s.out_accum[i]  = 0
		s.prev_gain[i]  = 1.0
		s.prev_gamma[i] = 1.0
	}
	for i in 0 ..< STFT_HOP {
		s.out_ready[i] = 0
	}
	s.hop_pos = 0
}

// Fast accurate Exponential Integral E1(v) approximation in f64 for Ephraim-Malah LSA
// E1(v) = integral(t = v .. inf) (exp(-t) / t) dt, for v > 0
expint_e1 :: proc(v: f64) -> f64 {
	if v <= 1e-6 {
		return 13.2
	}
	if v < 1.0 {
		// Series expansion: E1(v) = -gamma_euler - ln(v) - sum((-1)^k * v^k / (k * k!))
		gamma_e :: 0.5772156649015329
		return -gamma_e - math.ln(v) + v - 0.25 * v * v + (1.0 / 18.0) * v * v * v
	}
	// Rational approximation (Abramowitz & Stegun 5.1.56) for v >= 1
	a1 :: 8.5733287401
	a2 :: 18.0590169730
	a3 :: 8.6347608925
	a4 :: 0.2677737343
	b1 :: 9.5733223454
	b2 :: 25.6329561486
	b3 :: 21.0996530827
	b4 :: 3.9584969228
	v2 := v * v
	v3 := v2 * v
	v4 := v2 * v2
	num := v4 + a1 * v3 + a2 * v2 + a3 * v + a4
	den := v4 + b1 * v3 + b2 * v2 + b3 * v + b4
	return (math.exp(-v) / v) * (num / den)
}

// Process one complex128 sample through overlap-add Ephraim-Malah MMSE-LSA Spectral NR
spectral_nr_process :: proc(s: ^Spectral_NR, x: complex128, enabled: bool, strength, noise_density: f64) -> complex128 {
	// Shift input buffer and push sample
	out := s.out_ready[s.hop_pos]
	s.in_ring[STFT_N - STFT_HOP + s.hop_pos] = x
	s.hop_pos += 1

	if s.hop_pos >= STFT_HOP {
		s.hop_pos = 0

		// Apply analysis Hann window
		for i in 0 ..< STFT_N {
			w := s.fft.window[i]
			s.work[i] = complex(real(s.in_ring[i]) * w, imag(s.in_ring[i]) * w)
		}

		if enabled && strength > 0.01 && noise_density > 0 {
			fft_execute(&s.fft, s.work[:], false)

			alpha_dd :: 0.96
			g_min := math.pow(10.0, -(6.0 + 22.0 * clamp(strength, 0.0, 1.0)) / 20.0)

			// Expected in-band noise at the unnormalized FFT output. Taking
			// the mean across a mostly empty filtered spectrum severely
			// underestimates noise inside the passband.
			bin_noise := max(noise_density * CW_PROC_RATE_HZ * s.fft.win_pow, 1e-24)
			for k in 0 ..< STFT_N {
				c := s.work[k]
				gamma := clamp(power_of(c)/bin_noise, 0.01, 200.0)
				xi := alpha_dd * (s.prev_gain[k] * s.prev_gain[k] * s.prev_gamma[k]) +
				      (1.0 - alpha_dd) * max(gamma - 1.0, 0.0)
				xi = clamp(xi, 1e-4, 200.0)

				v := (xi / (1.0 + xi)) * gamma
				g_lsa := (xi / (1.0 + xi)) * math.exp(0.5 * expint_e1(min(v, 30.0)))
				// Blend with strength parameter
				g := clamp(g_lsa, g_min, 1.0)
				s.prev_gain[k] = g
				s.prev_gamma[k] = gamma
				g = 1 + strength*(g-1)
				s.work[k] = complex(real(c) * g, imag(c) * g)
			}

			fft_execute(&s.fft, s.work[:], true)
		}

		// Overlap-add with synthesis Hann window
		// For 75% overlap (hop = N/4) with Hann^2: sum(w^2) = 1.5 -> normalize by 1/1.5 = 2/3
		ola_scale :: 2.0 / 3.0
		for i in 0 ..< STFT_N {
			w := s.fft.window[i] * ola_scale
			s.out_accum[i] += complex(real(s.work[i]) * w, imag(s.work[i]) * w)
		}

		// Copy completed hop to output buffer and shift accumulator & input ring
		for i in 0 ..< STFT_HOP {
			s.out_ready[i] = s.out_accum[i]
		}
		for i in 0 ..< STFT_N - STFT_HOP {
			s.out_accum[i] = s.out_accum[i + STFT_HOP]
			s.in_ring[i]   = s.in_ring[i + STFT_HOP]
		}
		for i in STFT_N - STFT_HOP ..< STFT_N {
			s.out_accum[i] = 0
		}
	}

	return out
}

// ---------------------------------------------------------------------------
// 4. Live audio and delayed coherent key decisions
// ---------------------------------------------------------------------------

AUDIO_MATCH_RING :: 2048

Coherent_CW_Enhancer :: struct {
	fs:               f64,
	track_nco:        Complex_NCO,
	bfo_nco:          Complex_NCO,
	lockin_buf:       [LOCKIN_WIN_LEN]complex128,
	lockin_pos:       int,
	lockin_hop_cnt:   int,
	tracker:          Carrier_Tracker,
	// Keep the STFT audio, matched audio, and tracking oscillator aligned.
	audio_ring:       [AUDIO_MATCH_RING]complex128,
	mixer_ring:       [AUDIO_MATCH_RING]complex128,
	pos:              int,
	box_sum:          complex128,
	box_len:          int,
	key_prob:         f64,
	regen_env:        f64,
	blend:            f64,
	raw_snr_db:       f64,
	enhanced_snr_db:  f64,
	snr_gain_db:      f64,
	carrier_off_hz:   f64,
	carrier_locked:   bool,
}

coherent_enhancer_init :: proc(fs: f64 = CW_PROC_RATE_HZ) -> Coherent_CW_Enhancer {
	e := Coherent_CW_Enhancer{fs = fs, box_len = 240}
	e.tracker.fft = fft_plan_init(TRACK_N, .Hann)
	e.tracker.decim = complex_decimator_init(TRACK_DECIM, 105, 0.05, 9.5)
	return e
}

coherent_enhancer_reset :: proc(e: ^Coherent_CW_Enhancer) {
	plan, decim := e.tracker.fft, e.tracker.decim
	complex_decimator_reset(&decim)
	e^ = Coherent_CW_Enhancer{fs = e.fs, box_len = 240, bfo_nco = e.bfo_nco}
	e.tracker.fft, e.tracker.decim = plan, decim
}

coherent_enhancer_step :: proc(
	e: ^Coherent_CW_Enhancer, pool: ^Ultra9_Lockin_Pool,
	linear_filtered_iq, nr_filtered_iq: complex128,
	cfg: ^Receiver_Config, noise_psd, wpm: f64, acquiring: bool,
) -> (enhanced_audio: f64, key_prob: f64) {
	e.lockin_buf[e.lockin_pos] = linear_filtered_iq
	e.lockin_pos = (e.lockin_pos+1) % LOCKIN_WIN_LEN
	e.lockin_hop_cnt += 1
	if e.lockin_hop_cnt >= 256 && pool != nil {
		e.lockin_hop_cnt = 0
		ordered: [LOCKIN_WIN_LEN]complex128
		for i in 0 ..< LOCKIN_WIN_LEN {
			ordered[i] = e.lockin_buf[(e.lockin_pos+i) % LOCKIN_WIN_LEN]
		}
		lockin_pool_evaluate(pool, ordered[:], cfg.filter_bw_hz*0.5 + math.abs(cfg.pbt_shift_hz))
	}

	t := &e.tracker
	prob, width, synchronous := carrier_push(t, linear_filtered_iq, noise_psd, wpm,
		cfg.filter_bw_hz, cfg.pbt_shift_hz, acquiring, cfg.decoder_auto_wpm, pool)
	e.key_prob = prob
	e.carrier_locked = t.locked
	e.carrier_off_hz = t.hz
	if width > 0 {
		e.raw_snr_db = clamp(power_to_db(t.peak*t.peak/max(2500*noise_psd, 1e-24)), -40, 80)
		enbw := f64(TRACK_RATE)/f64(width) * (0.5 if synchronous else 1.0)
		e.snr_gain_db = power_to_db(2500/enbw)
		e.enhanced_snr_db = e.raw_snr_db + e.snr_gain_db
	} else if !t.locked {
		e.raw_snr_db, e.enhanced_snr_db, e.snr_gain_db = -40, -40, 0
	}

	// AFC controls the monitor pitch. The decoder always measures the
	// received carrier, including when the operator wants to hear drift.
	freq := t.hz if cfg.coherent_track else 0.0
	nco_set_freq(&e.track_nco, -freq, e.fs)
	mixer := nco_next(&e.track_nco)
	e.mixer_ring[e.pos] = mixer
	e.audio_ring[e.pos] = linear_filtered_iq*mixer
	center := e.pos + AUDIO_MATCH_RING - STFT_N
	want := int(clamp(0.65*e.fs*1.2/wpm, 128, 960))
	if !cfg.coherent_track && math.abs(t.hz) > 5 {
		want = min(want, int(0.35*e.fs/math.abs(t.hz)))
	}
	if math.abs(want-e.box_len) > 12 {
		e.box_len = want
		e.box_sum = 0
		for j in 0 ..< e.box_len {
			e.box_sum += e.audio_ring[(center+e.box_len/2-j)%AUDIO_MATCH_RING]
		}
	} else {
		end := center+e.box_len/2
		e.box_sum += e.audio_ring[end%AUDIO_MATCH_RING] - e.audio_ring[(end-e.box_len)%AUDIO_MATCH_RING]
	}
	z := e.box_sum/complex(f64(e.box_len), 0)
	delayed_mix := e.mixer_ring[center%AUDIO_MATCH_RING]
	e.pos = (e.pos+1) % AUDIO_MATCH_RING
	nco_set_freq(&e.bfo_nco, cfg.cw_pitch_hz, e.fs)
	bfo := nco_next(&e.bfo_nco)
	raw := real(nr_filtered_iq*bfo)

	// A smooth live envelope drives the regenerated tone. No regeneration
	// on an empty channel. Keep the natural monitor audible while acquiring.
	env := 0.0
	if t.locked {
		rms := math.sqrt(noise_psd*e.fs/f64(e.box_len))
		threshold := max(t.peak*0.5, 1.95*rms)
		env = clamp(0.5 + (math.sqrt(power_of(z))-threshold)/max(0.30*t.peak, rms), 0, 1)
	}
	e.regen_env += (env-e.regen_env) / (e.fs*0.0045)
	e.blend += ((1.0 if t.locked else 0.0)-e.blend) / (e.fs*0.010)
	switch cfg.enhance_mode {
	case .Off:
		return raw, prob
	case .Coherent_MMSE:
		coh := real((0.65*z + 0.35*nr_filtered_iq*delayed_mix)*bfo)
		gate := 0.25 + 0.75*e.regen_env
		return raw*(1-e.blend) + e.blend*coh*gate, prob
	case .ByEar_Regen:
		b := clamp(cfg.regen_blend, 0, 1)
		tone := real(bfo)*e.regen_env*max(2*t.peak, 0.20)
		return b*tone + (1-b)*real(z*bfo)*(0.12 + 0.88*e.regen_env), prob
	}
	return raw, prob
}
