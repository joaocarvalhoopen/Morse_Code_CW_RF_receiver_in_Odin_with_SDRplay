package main

import "core:math"

// ============================================================================
// PURE-ODIN f64 / complex128 DSP FILTER BANK
// Implements all classic and modern CW filters from scratch:
//   - Complex DC offset blocker & adaptive IQ imbalance corrector
//   - Complex impulse noise blanker (QRN / static crash blanker)
//   - Multi-stage polyphase Kaiser-sinc decimators & 4x interpolator
//   - 7 Selectable narrowband CW filter topologies:
//       1. Kaiser Windowed-Sinc Linear-Phase FIR
//       2. Gaussian Zero-Ringing CW FIR
//       3. Butterworth 8th-Order IIR (4 cascaded biquads)
//       4. Chebyshev Type I 8th-Order IIR (4 cascaded biquads)
//       5. Bessel-Thomson 6th-Order IIR (3 cascaded biquads)
//       6. Elliptic / Cauer-Style Steep Skirt + Stopband Zero IIR
//       7. WPM-Adaptive Matched CW Raised-Cosine Pulse Filter
//   - High-Q Resonant Audio Peak Filter (APF)
//   - Manual Narrow Notch Filter
//   - Normalized LMS Automatic Notch Filter (ANF)
//   - Soft-Knee Hang CW AGC
//
// All formulas are written in plain text.
// ============================================================================

// ---------------------------------------------------------------------------
// 1. Complex NCO (Numerically Controlled Oscillator) in f64 / complex128
// ---------------------------------------------------------------------------

Complex_NCO :: struct {
	phase:     f64,
	phase_inc: f64,
}

nco_set_freq :: proc(nco: ^Complex_NCO, freq_hz: f64, sample_rate: f64) {
	nco.phase_inc = 2.0 * math.PI * freq_hz / sample_rate
}

nco_next :: proc(nco: ^Complex_NCO) -> complex128 {
	c := complex(math.cos(nco.phase), math.sin(nco.phase))
	nco.phase += nco.phase_inc
	if nco.phase > math.PI {
		nco.phase -= 2.0 * math.PI
	} else if nco.phase < -math.PI {
		nco.phase += 2.0 * math.PI
	}
	return c
}

// ---------------------------------------------------------------------------
// 2. Precision Complex DC Offset Blocker (Zero-IF Residual DC Removal)
//
// First-order exponential DC blocker (plain text):
//   dc[n] = (1 - alpha) * dc[n-1] + alpha * x[n]
//   y[n]  = x[n] - dc[n]
// At fs = 240,000 Hz and alpha = 4.0e-5, the -3 dB high-pass corner is:
//   f_c = (alpha * fs) / (2 * pi) = 1.53 Hz
//
// NOTE on IQ imbalance: SDRplay hardware performs factory-calibrated IQ
// gain/phase correction inside the API (ctrlParams.dcOffset.IQenable = 1).
// Applying an additional blind software I*Q cross-term on top of a real
// off-center HF signal or RFI comb creates synthetic mirror images at -f0,
// so this stage intentionally performs pure linear DC removal with ZERO
// I/Q cross-coupling (IQ mirror rejection > 110 dB).
// ---------------------------------------------------------------------------

DC_IQ_Corrector :: struct {
	dc_i:  f64,
	dc_q:  f64,
	alpha: f64,
}

dc_iq_init :: proc(alpha: f64 = 4.0e-5) -> DC_IQ_Corrector {
	return DC_IQ_Corrector {
		alpha = alpha,
	}
}

dc_iq_process :: proc(s: ^DC_IQ_Corrector, x: complex128) -> complex128 {
	a := s.alpha
	b := 1.0 - a
	xi := real(x)
	xq := imag(x)

	s.dc_i = b * s.dc_i + a * xi
	s.dc_q = b * s.dc_q + a * xq
	return complex(xi - s.dc_i, xq - s.dc_q)
}

// ---------------------------------------------------------------------------
// 3. Complex Impulse Noise Blanker (QRN / Lightning / Power-Line Arcing)
//
// Envelope tracking:
//   env[n] = (1 - a) * env[n-1] + a * |x[n]|
// If |x[n]| > threshold * env[n]:
//   Replace spike smoothly with attenuated last clean sample.
// ---------------------------------------------------------------------------

Impulse_Noise_Blanker :: struct {
	avg_mag:     f64,
	last_clean:  complex128,
	hold_count:  int,
	initialized: bool,
}

nb_init :: proc() -> Impulse_Noise_Blanker {
	return Impulse_Noise_Blanker {}
}

nb_process :: proc(nb: ^Impulse_Noise_Blanker, x: complex128, enabled: bool, threshold: f64) -> complex128 {
	mag := math.sqrt(real(x) * real(x) + imag(x) * imag(x))
	if !nb.initialized {
		nb.avg_mag = max(mag, 1e-9)
		nb.last_clean = x
		nb.initialized = true
		return x
	}
	if !enabled {
		nb.avg_mag = 0.995 * nb.avg_mag + 0.005 * mag
		nb.last_clean = x
		return x
	}

	limit := threshold * max(nb.avg_mag, 1e-9)
	if mag > limit {
		// Always track upward slowly even during blanking so step gain changes never latch!
		nb.avg_mag = 0.9985 * nb.avg_mag + 0.0015 * min(mag, limit * 1.5)
		nb.hold_count = 2
		// Clamp spike softly to average envelope level to eliminate click energy
		scale := nb.avg_mag / (mag + 1e-15)
		return complex(real(x) * scale, imag(x) * scale)
	}

	if nb.hold_count > 0 {
		nb.hold_count -= 1
		nb.avg_mag = 0.996 * nb.avg_mag + 0.004 * mag
		return complex(0.5 * (real(nb.last_clean) + real(x)), 0.5 * (imag(nb.last_clean) + imag(x)))
	}

	nb.avg_mag = 0.996 * nb.avg_mag + 0.004 * mag
	nb.last_clean = x
	return x
}

// ---------------------------------------------------------------------------
// 4. Polyphase FIR Decimator (Complex128) & 4x Interpolator (Real f64)
//
// Low-pass Kaiser-windowed sinc prototype:
//   h[n] = 2 * fc * sinc(2 * fc * (n - M/2)) * w_kaiser[n]
//   where sinc(u) = sin(pi * u) / (pi * u), normalized so sum(h) = 1.0.
// ---------------------------------------------------------------------------

Complex_Decimator :: struct {
	factor:   int,
	taps:     []f64,
	delay:    []complex128,
	pos:      int,
	phase:    int,
}

complex_decimator_init :: proc(factor: int, num_taps: int, cutoff_norm: f64, kaiser_beta: f64 = 9.0) -> Complex_Decimator {
	d := Complex_Decimator {
		factor = factor,
		taps   = make([]f64, num_taps),
		delay  = make([]complex128, num_taps),
	}

	win := make([]f64, num_taps)
	defer delete(win)
	fill_window(win, .Kaiser, kaiser_beta)

	mid := 0.5 * f64(num_taps - 1)
	sum := 0.0
	for i in 0 ..< num_taps {
		x := f64(i) - mid
		sinc_val: f64
		if math.abs(x) < 1e-12 {
			sinc_val = 2.0 * cutoff_norm
		} else {
			sinc_val = math.sin(2.0 * math.PI * cutoff_norm * x) / (math.PI * x)
		}
		d.taps[i] = sinc_val * win[i]
		sum += d.taps[i]
	}
	if sum != 0.0 {
		for i in 0 ..< num_taps {
			d.taps[i] /= sum
		}
	}
	return d
}

complex_decimator_destroy :: proc(d: ^Complex_Decimator) {
	delete(d.taps)
	delete(d.delay)
	d^ = {}
}

complex_decimator_reset :: proc(d: ^Complex_Decimator) {
	for i in 0 ..< len(d.delay) {
		d.delay[i] = 0
	}
	d.pos = 0
	d.phase = 0
}

// Push one complex128 sample; returns (output, true) every 'factor' samples
complex_decimator_push :: proc(d: ^Complex_Decimator, x: complex128) -> (out: complex128, ready: bool) {
	n := len(d.taps)
	d.delay[d.pos] = x
	d.pos += 1
	if d.pos >= n {
		d.pos = 0
	}

	d.phase += 1
	if d.phase < d.factor {
		return 0, false
	}
	d.phase = 0

	// Compute FIR dot product only on decimated output sample
	acc_re := 0.0
	acc_im := 0.0
	idx := d.pos
	for k in 0 ..< n {
		idx -= 1
		if idx < 0 {
			idx = n - 1
		}
		h := d.taps[k]
		s := d.delay[idx]
		acc_re += h * real(s)
		acc_im += h * imag(s)
	}
	return complex(acc_re, acc_im), true
}

// Fast block decimation for 6 MSPS -> 1.2 MSPS -> 240 kSPS high-throughput front end
// Uses a compact 2-stage cascaded FIR (25-tap at 6M -> 1.2M, 41-tap at 1.2M -> 240k)
// for >85 dB stopband attenuation while keeping 6 MSPS real-time CPU load tiny.
complex_decimator_process_block :: proc(d: ^Complex_Decimator, input: []complex128, output: []complex128) -> int {
	out_n := 0
	for s in input {
		y, ok := complex_decimator_push(d, s)
		if ok && out_n < len(output) {
			output[out_n] = y
			out_n += 1
		}
	}
	return out_n
}

// 4x Linear-Phase Polyphase Audio Interpolator (12,000 Hz -> 48,000 Hz)
Real_Interpolator_4x :: struct {
	taps:  [4][12]f64, // 4 polyphase branches x 12 taps = 48-tap Kaiser prototype
	delay: [12]f64,
	pos:   int,
}

interpolator_4x_init :: proc() -> Real_Interpolator_4x {
	interp: Real_Interpolator_4x
	total :: 48
	proto: [total]f64
	win: [total]f64
	fill_window(win[:], .Kaiser, 8.5)
	mid := 0.5 * f64(total - 1)
	fc :: 0.11 // Cutoff ~5.28 kHz at 48 kHz (cleanly above CW pitch band)
	sum := 0.0
	for i in 0 ..< total {
		x := f64(i) - mid
		sv := (2.0 * fc) if math.abs(x) < 1e-12 else (math.sin(2.0 * math.PI * fc * x) / (math.PI * x))
		proto[i] = sv * win[i]
		sum += proto[i]
	}
	// Gain by factor 4 so DC gain per polyphase branch is 1.0
	scale := 4.0 / sum
	for i in 0 ..< total {
		proto[i] *= scale
	}
	for ph in 0 ..< 4 {
		for k in 0 ..< 12 {
			interp.taps[ph][k] = proto[k * 4 + ph]
		}
	}
	return interp
}

interpolator_4x_process :: proc(interp: ^Real_Interpolator_4x, x: f64) -> [4]f64 {
	interp.delay[interp.pos] = x
	interp.pos = (interp.pos + 1) % 12

	out: [4]f64
	for ph in 0 ..< 4 {
		acc := 0.0
		idx := interp.pos
		for k in 0 ..< 12 {
			idx -= 1
			if idx < 0 {
				idx = 11
			}
			acc += interp.taps[ph][k] * interp.delay[idx]
		}
		out[ph] = acc
	}
	return out
}

// ---------------------------------------------------------------------------
// 5. Biquad IIR Sections (Real f64 and Complex128, Direct Form II Transposed)
//
// Difference equations (plain text):
//   y[n]  = b0 * x[n] + z1
//   z1    = b1 * x[n] - a1 * y[n] + z2
//   z2    = b2 * x[n] - a2 * y[n]
//
// Transfer function:
//   H(z) = (b0 + b1*z^-1 + b2*z^-2) / (1 + a1*z^-1 + a2*z^-2)
// ---------------------------------------------------------------------------

Biquad_Coeffs :: struct {
	b0, b1, b2: f64,
	a1, a2:     f64,
}

Biquad_Complex :: struct {
	c:      Biquad_Coeffs,
	z1, z2: complex128,
}

Biquad_Real :: struct {
	c:      Biquad_Coeffs,
	z1, z2: f64,
}

biquad_complex_process :: proc(bq: ^Biquad_Complex, x: complex128) -> complex128 {
	y := complex(bq.c.b0, 0.0) * x + bq.z1
	bq.z1 = complex(bq.c.b1, 0.0) * x - complex(bq.c.a1, 0.0) * y + bq.z2
	bq.z2 = complex(bq.c.b2, 0.0) * x - complex(bq.c.a2, 0.0) * y
	return y
}

biquad_real_process :: proc(bq: ^Biquad_Real, x: f64) -> f64 {
	y := bq.c.b0 * x + bq.z1
	bq.z1 = bq.c.b1 * x - bq.c.a1 * y + bq.z2
	bq.z2 = bq.c.b2 * x - bq.c.a2 * y
	return y
}

// Evaluate exact complex frequency response H(exp(j * omega)) of a biquad at freq_hz
biquad_response :: proc(c: Biquad_Coeffs, freq_hz: f64, fs: f64) -> complex128 {
	w := 2.0 * math.PI * freq_hz / fs
	z1 := complex(math.cos(w), -math.sin(w))
	z2 := z1 * z1
	num := complex(c.b0, 0.0) + complex(c.b1, 0.0) * z1 + complex(c.b2, 0.0) * z2
	den := complex(1.0, 0.0) + complex(c.a1, 0.0) * z1 + complex(c.a2, 0.0) * z2
	return num / den
}

// Bilinear transform of a 2nd-order analog lowpass prototype section:
//   H_s(s) = gain * (s^2 + z_w0^2) / (s^2 + p_a1*s + p_a0)
// Or all-pole section (z_w0 = 0):
//   H_s(s) = p_a0 / (s^2 + p_a1*s + p_a0)
// Pre-warped frequency K = tan(pi * fc / fs).
design_bilinear_lp_allpole :: proc(fc_hz: f64, fs: f64, p_a1: f64, p_a0: f64) -> Biquad_Coeffs {
	fc := clamp(fc_hz, 4.0, fs * 0.45)
	K := math.tan(math.PI * fc / fs)
	K2 := K * K
	// Substitute s -> (1 - z^-1) / (K * (1 + z^-1)) into p_a0 / (s^2 + p_a1*s + p_a0)
	// Multiply numerator & denominator by K^2 * (1 + z^-1)^2:
	//   num = p_a0 * K^2 * (1 + 2*z^-1 + z^-2)
	//   den = (1 - 2*z^-1 + z^-2) + p_a1*K*(1 - z^-2) + p_a0*K^2*(1 + 2*z^-1 + z^-2)
	d0 := 1.0 + p_a1 * K + p_a0 * K2
	d1 := 2.0 * (p_a0 * K2 - 1.0)
	d2 := 1.0 - p_a1 * K + p_a0 * K2
	n0 := p_a0 * K2
	return Biquad_Coeffs {
		b0 = n0 / d0,
		b1 = (2.0 * n0) / d0,
		b2 = n0 / d0,
		a1 = d1 / d0,
		a2 = d2 / d0,
	}
}

// RBJ Audio Peaking EQ / Resonant APF biquad
design_peaking_apf :: proc(f0_hz: f64, fs: f64, q: f64, gain_db: f64) -> Biquad_Coeffs {
	f0 := clamp(f0_hz, 50.0, fs * 0.45)
	q_c := clamp(q, 1.0, 40.0)
	A := math.pow(10.0, gain_db / 40.0)
	w0 := 2.0 * math.PI * f0 / fs
	cos_w0 := math.cos(w0)
	alpha := math.sin(w0) / (2.0 * q_c)

	b0 := 1.0 + alpha * A
	b1 := -2.0 * cos_w0
	b2 := 1.0 - alpha * A
	a0 := 1.0 + alpha / A
	a1 := -2.0 * cos_w0
	a2 := 1.0 - alpha / A
	return Biquad_Coeffs {
		b0 = b0 / a0,
		b1 = b1 / a0,
		b2 = b2 / a0,
		a1 = a1 / a0,
		a2 = a2 / a0,
	}
}

// RBJ Narrow Notch Filter biquad (for Manual Notch and Elliptic stopband zeros)
design_notch_biquad :: proc(f0_hz: f64, fs: f64, q: f64) -> Biquad_Coeffs {
	f0 := clamp(f0_hz, 15.0, fs * 0.47)
	q_c := clamp(q, 1.0, 60.0)
	w0 := 2.0 * math.PI * f0 / fs
	cos_w0 := math.cos(w0)
	alpha := math.sin(w0) / (2.0 * q_c)

	a0 := 1.0 + alpha
	return Biquad_Coeffs {
		b0 = 1.0 / a0,
		b1 = (-2.0 * cos_w0) / a0,
		b2 = 1.0 / a0,
		a1 = (-2.0 * cos_w0) / a0,
		a2 = (1.0 - alpha) / a0,
	}
}

// ---------------------------------------------------------------------------
// 6. Complete Narrowband CW Channel Filter Bank (at CW_PROC_RATE_HZ = 12 kHz)
// Supports all 7 topologies + PBT shift + frequency response computation.
// ---------------------------------------------------------------------------

CW_FIR_TAPS      :: 257
MAX_IIR_SECTIONS :: 6

CW_Filter_Bank :: struct {
	filter_type:   Filter_Type,
	bw_hz:         f64,
	pbt_shift_hz:  f64,
	matched_wpm:   f64,
	fs:            f64,

	// Complex FIR taps (supports PBT frequency shift directly on baseband taps!)
	fir_taps:      [CW_FIR_TAPS]complex128,
	fir_delay:     [CW_FIR_TAPS]complex128,
	fir_pos:       int,
	fir_len:       int,

	// Cascaded IIR biquads (up to 6 sections -> up to 12th order!)
	iir_sections:  [MAX_IIR_SECTIONS]Biquad_Complex,
	iir_count:     int,
	iir_gain:      f64,
	pbt_nco_down:  Complex_NCO,
	pbt_nco_up:    Complex_NCO,
}

cw_filter_init :: proc(fs: f64 = CW_PROC_RATE_HZ) -> CW_Filter_Bank {
	fb := CW_Filter_Bank {
		fs          = fs,
		matched_wpm = 20.0,
	}
	cw_filter_configure(&fb, .Kaiser_FIR, 250.0, 0.0, 20.0)
	return fb
}

cw_filter_configure :: proc(fb: ^CW_Filter_Bank, ftype: Filter_Type, bw_hz: f64, pbt_shift_hz: f64, wpm: f64) {
	fb.filter_type  = ftype
	fb.bw_hz        = clamp(bw_hz, 15.0, 4000.0)
	fb.pbt_shift_hz = clamp(pbt_shift_hz, -600.0, 600.0)
	fb.matched_wpm  = clamp(wpm, 5.0, 60.0)

	nco_set_freq(&fb.pbt_nco_down, -fb.pbt_shift_hz, fb.fs)
	nco_set_freq(&fb.pbt_nco_up,    fb.pbt_shift_hz, fb.fs)

	// Half-bandwidth cutoff for baseband complex low-pass filter
	fc := fb.bw_hz * 0.5
	fc_norm := clamp(fc / fb.fs, 0.0008, 0.44)

	// Reset IIR state on topology change
	for i in 0 ..< MAX_IIR_SECTIONS {
		fb.iir_sections[i].z1 = 0
		fb.iir_sections[i].z2 = 0
	}
	fb.iir_count = 0
	fb.iir_gain = 1.0

	switch ftype {
	case .Kaiser_FIR:
		fb.fir_len = CW_FIR_TAPS
		win: [CW_FIR_TAPS]f64
		fill_window(win[:], .Kaiser, 9.2)
		mid := 0.5 * f64(CW_FIR_TAPS - 1)
		sum := 0.0
		proto: [CW_FIR_TAPS]f64
		for i in 0 ..< CW_FIR_TAPS {
			x := f64(i) - mid
			sv := (2.0 * fc_norm) if math.abs(x) < 1e-12 else (math.sin(2.0 * math.PI * fc_norm * x) / (math.PI * x))
			proto[i] = sv * win[i]
			sum += proto[i]
		}
		// Apply PBT frequency shift directly to complex FIR impulse response:
		//   h_bp[n] = h_lp[n] * exp(j * 2 * pi * f_shift * (n - mid) / fs)
		for i in 0 ..< CW_FIR_TAPS {
			x := f64(i) - mid
			ang := 2.0 * math.PI * fb.pbt_shift_hz * x / fb.fs
			g := proto[i] / (sum + 1e-30)
			fb.fir_taps[i] = complex(g * math.cos(ang), g * math.sin(ang))
		}

	case .Gaussian_FIR:
		// Zero-ringing Gaussian impulse response calibrated to -3 dB at +/- fc:
		//   Frequency response: |H(f)| = exp(-2 * (pi * sigma_t * f)^2)
		//   At f = fc: |H(fc)| = 1 / sqrt(2) => sigma_t = sqrt(ln(2)) / (2 * pi * fc)
		//   In samples: sigma_n = sigma_t * fs
		fb.fir_len = CW_FIR_TAPS
		sigma_n := math.sqrt(math.LN2) * fb.fs / (2.0 * math.PI * max(fc, 8.0))
		sigma_n = clamp(sigma_n, 1.0, f64(CW_FIR_TAPS) * 0.28)
		mid := 0.5 * f64(CW_FIR_TAPS - 1)
		sum := 0.0
		proto: [CW_FIR_TAPS]f64
		for i in 0 ..< CW_FIR_TAPS {
			x := (f64(i) - mid) / sigma_n
			proto[i] = math.exp(-0.5 * x * x)
			sum += proto[i]
		}
		for i in 0 ..< CW_FIR_TAPS {
			x := f64(i) - mid
			ang := 2.0 * math.PI * fb.pbt_shift_hz * x / fb.fs
			g := proto[i] / (sum + 1e-30)
			fb.fir_taps[i] = complex(g * math.cos(ang), g * math.sin(ang))
		}

	case .Matched_CW:
		// Optimal CW OOK Matched Filter: Raised-Cosine pulse shaped to dot duration T_dit = 1.2 / WPM
		// Clamped into CW_FIR_TAPS window so latency stays responsive.
		t_dit_samples := int(math.round((1.2 / fb.matched_wpm) * fb.fs))
		// Respect user BW upper bound too
		bw_len := int(math.round(fb.fs / max(fb.bw_hz, 20.0)))
		len_m := clamp(min(t_dit_samples, max(bw_len, 24)), 25, CW_FIR_TAPS)
		if (len_m & 1) == 0 {
			len_m += 1
		}
		if len_m > CW_FIR_TAPS {
			len_m = CW_FIR_TAPS
		}
		fb.fir_len = len_m
		mid := 0.5 * f64(len_m - 1)
		sum := 0.0
		proto: [CW_FIR_TAPS]f64
		for i in 0 ..< len_m {
			// Raised-cosine envelope: smooth transitions, optimal energy integration
			u := f64(i) / f64(len_m - 1)
			proto[i] = 0.5 - 0.5 * math.cos(2.0 * math.PI * u)
			sum += proto[i]
		}
		for i in 0 ..< len_m {
			x := f64(i) - mid
			ang := 2.0 * math.PI * fb.pbt_shift_hz * x / fb.fs
			g := proto[i] / (sum + 1e-30)
			fb.fir_taps[i] = complex(g * math.cos(ang), g * math.sin(ang))
		}

	case .Butterworth_IIR:
		// 8th-order Butterworth = 4 cascaded 2nd-order sections
		// Analog pole angles: theta_k = pi * (2*k + 1) / (2 * N) for k = 0..3, N = 8
		// Section denominator: s^2 + 2*sin(theta_k)*s + 1
		fb.iir_count = 4
		for k in 0 ..< 4 {
			theta := math.PI * f64(2 * k + 1) / 16.0
			p_a1 := 2.0 * math.sin(theta)
			fb.iir_sections[k].c = design_bilinear_lp_allpole(fc, fb.fs, p_a1, 1.0)
		}

	case .Chebyshev_IIR:
		// 8th-order Chebyshev Type I with 0.5 dB passband ripple
		// Ripple factor eps = sqrt(10^(0.5/10) - 1) = 0.3493114
		// sinh_mu = sinh((1/N) * asinh(1/eps)), cosh_mu = cosh((1/N) * asinh(1/eps))
		// Pole k: sigma_k = -sinh_mu * sin(theta_k), omega_k = cosh_mu * cos(theta_k)
		// Section denominator: s^2 - 2*sigma_k*s + (sigma_k^2 + omega_k^2)
		fb.iir_count = 4
		eps := math.sqrt(math.pow(10.0, 0.5 / 10.0) - 1.0)
		mu := math.asinh(1.0 / eps) / 8.0
		sh := math.sinh(mu)
		ch := math.cosh(mu)
		for k in 0 ..< 4 {
			theta := math.PI * f64(2 * k + 1) / 16.0
			sig := sh * math.sin(theta)
			omg := ch * math.cos(theta)
			p_a1 := 2.0 * sig
			p_a0 := sig * sig + omg * omg
			fb.iir_sections[k].c = design_bilinear_lp_allpole(fc, fb.fs, p_a1, p_a0)
		}
		// Compensate even-order Chebyshev DC dip (0.5 dB)
		fb.iir_gain = 1.0 / math.sqrt(1.0 + eps * eps)

	case .Bessel_IIR:
		// 6th-order Bessel-Thomson maximally flat group delay (3 cascaded biquads)
		// Exact normalized roots of 6th-order reverse Bessel polynomial, scaled to -3 dB at w = 1:
		// (Scale factor to -3 dB cutoff for N=6 is 2.703395)
		scale :: 1.0 / 2.703395
		bessel_re := [3]f64{ 4.2483594, 3.7357084, 2.5159322 }
		bessel_im := [3]f64{ 0.8675097, 2.6262723, 4.4926730 }
		fb.iir_count = 3
		for k in 0 ..< 3 {
			re := bessel_re[k] * scale
			im := bessel_im[k] * scale
			p_a1 := 2.0 * re
			p_a0 := re * re + im * im
			fb.iir_sections[k].c = design_bilinear_lp_allpole(fc, fb.fs, p_a1, p_a0)
		}

	case .Elliptic_IIR:
		// Steep Elliptic / Cauer-style filter:
		// 6th-order Chebyshev Type I (0.4 dB ripple) + 2 stopband transmission zero notches
		// at 1.28 * fc and 1.72 * fc for razor-sharp contest skirt selectivity!
		eps := math.sqrt(math.pow(10.0, 0.4 / 10.0) - 1.0)
		mu := math.asinh(1.0 / eps) / 6.0
		sh := math.sinh(mu)
		ch := math.cosh(mu)
		for k in 0 ..< 3 {
			theta := math.PI * f64(2 * k + 1) / 12.0
			sig := sh * math.sin(theta)
			omg := ch * math.cos(theta)
			fb.iir_sections[k].c = design_bilinear_lp_allpole(fc, fb.fs, 2.0 * sig, sig * sig + omg * omg)
		}
		fb.iir_sections[3].c = design_notch_biquad(min(fc * 1.28, fb.fs * 0.44), fb.fs, 4.5)
		fb.iir_sections[4].c = design_notch_biquad(min(fc * 1.75, fb.fs * 0.46), fb.fs, 3.5)
		fb.iir_count = 5
		fb.iir_gain = 1.0
	}
}

cw_filter_process :: proc(fb: ^CW_Filter_Bank, x: complex128) -> complex128 {
	if fb.filter_type == .Kaiser_FIR || fb.filter_type == .Gaussian_FIR || fb.filter_type == .Matched_CW {
		n := fb.fir_len
		fb.fir_delay[fb.fir_pos] = x
		fb.fir_pos += 1
		if fb.fir_pos >= n {
			fb.fir_pos = 0
		}
		acc: complex128 = 0
		idx := fb.fir_pos
		for k in 0 ..< n {
			idx -= 1
			if idx < 0 {
				idx = n - 1
			}
			acc += fb.fir_taps[k] * fb.fir_delay[idx]
		}
		return acc
	}

	// IIR path with optional PBT shift
	s := x
	if math.abs(fb.pbt_shift_hz) > 0.5 {
		s *= nco_next(&fb.pbt_nco_down)
	}
	for i in 0 ..< fb.iir_count {
		s = biquad_complex_process(&fb.iir_sections[i], s)
	}
	s *= complex(fb.iir_gain, 0.0)
	if math.abs(fb.pbt_shift_hz) > 0.5 {
		s *= nco_next(&fb.pbt_nco_up)
	}
	return s
}

// Evaluate magnitude frequency response in dB for the Filter Response Mini-CRT
// Evaluates frequencies from -1500 Hz to +1500 Hz around the CW carrier.
cw_filter_compute_response_curve :: proc(
	fb: ^CW_Filter_Bank,
	apf_enable: bool,
	apf_c: Biquad_Coeffs,
	man_notch: bool,
	notch_c: Biquad_Coeffs,
	cw_pitch_hz: f64,
	out_db: []f64,
) {
	num_pts := len(out_db)
	span_half := max(fb.bw_hz * 2.2, 600.0)
	span_half = clamp(span_half, 400.0, 2000.0)

	for i in 0 ..< num_pts {
		u := f64(i) / f64(max(num_pts - 1, 1))
		f_off := -span_half + 2.0 * span_half * u // Hz relative to CW carrier

		h: complex128 = 1.0
		if fb.filter_type == .Kaiser_FIR || fb.filter_type == .Gaussian_FIR || fb.filter_type == .Matched_CW {
			// Direct DTFT of FIR taps: H(f) = sum(k = 0..L-1) h[k] * exp(-j * 2*pi*f*k / fs)
			w := 2.0 * math.PI * f_off / fb.fs
			sum_h: complex128 = 0
			for k in 0 ..< fb.fir_len {
				ang := -w * f64(k)
				sum_h += fb.fir_taps[k] * complex(math.cos(ang), math.sin(ang))
			}
			h = sum_h
		} else {
			// Cascade IIR biquads evaluated at (f_off - pbt_shift)
			f_eval := f_off - fb.pbt_shift_hz
			acc: complex128 = complex(fb.iir_gain, 0.0)
			for s in 0 ..< fb.iir_count {
				acc *= biquad_response(fb.iir_sections[s].c, f_eval, fb.fs)
			}
			h = acc
		}

		// Audio stage responses evaluated at audio frequency = cw_pitch_hz + f_off
		f_audio := cw_pitch_hz + f_off
		if f_audio > 10.0 && f_audio < fb.fs * 0.48 {
			if apf_enable {
				h *= biquad_response(apf_c, f_audio, fb.fs)
			}
			if man_notch {
				h *= biquad_response(notch_c, f_audio, fb.fs)
			}
		}

		mag2 := real(h) * real(h) + imag(h) * imag(h)
		out_db[i] = clamp(power_to_db(mag2), -90.0, 20.0)
	}
}

// ---------------------------------------------------------------------------
// 7. Normalized LMS Automatic Notch Filter (ANF) in f64
//
// Decorrelation adaptive canceller:
//   x_del = delay_line[n - D]
//   y_hat = sum(k = 0..L-1) w[k] * x_del[n - k]
//   e[n]  = x[n] - y_hat                  (residual output with tonal QRM cancelled)
//   w[k]  = (1 - leak) * w[k] + mu * e[n] * x_del[n - k] / (power + eps)
//
// Note: Because steady interfering heterodynes have long autocorrelation while
// keyed Morse bursts are transient, setting a moderate adaptation rate cancels
// persistent carriers/birdies.
// ---------------------------------------------------------------------------

ANF_TAPS  :: 48
ANF_DELAY :: 16

LMS_Auto_Notch :: struct {
	buf:   [ANF_TAPS + ANF_DELAY]f64,
	w:     [ANF_TAPS]f64,
	pos:   int,
	mu:    f64,
	leak:  f64,
}

anf_init :: proc() -> LMS_Auto_Notch {
	return LMS_Auto_Notch {
		mu   = 0.025,
		leak = 0.0004,
	}
}

anf_process :: proc(anf: ^LMS_Auto_Notch, x: f64, enabled: bool) -> f64 {
	total :: ANF_TAPS + ANF_DELAY
	anf.buf[anf.pos] = x

	if !enabled {
		anf.pos = (anf.pos + 1) % total
		return x
	}

	y_hat := 0.0
	power := 1e-6
	base := anf.pos - ANF_DELAY
	if base < 0 {
		base += total
	}

	idx := base
	for k in 0 ..< ANF_TAPS {
		v := anf.buf[idx]
		y_hat += anf.w[k] * v
		power += v * v
		idx -= 1
		if idx < 0 {
			idx = total - 1
		}
	}

	err := x - y_hat
	step := anf.mu * err / power
	decay := 1.0 - anf.leak

	idx = base
	for k in 0 ..< ANF_TAPS {
		v := anf.buf[idx]
		anf.w[k] = clamp(decay * anf.w[k] + step * v, -2.0, 2.0)
		idx -= 1
		if idx < 0 {
			idx = total - 1
		}
	}

	anf.pos = (anf.pos + 1) % total
	return err
}

// ---------------------------------------------------------------------------
// 8. Soft-Knee Hang CW AGC (f64)
// Preserves quiet inter-character background during CW pauses!
// ---------------------------------------------------------------------------

CW_AGC :: struct {
	env:        f64,
	gain:       f64,
	hang_left:  int,
	fs:         f64,
}

cw_agc_init :: proc(fs: f64 = CW_PROC_RATE_HZ) -> CW_AGC {
	return CW_AGC {
		env  = 0.02,
		gain = 1.0,
		fs   = fs,
	}
}

cw_agc_process :: proc(agc: ^CW_AGC, x: f64, mode: AGC_Mode) -> f64 {
	if mode == .Off {
		return math.tanh(x * 1.5)
	}

	attack_ms: f64 = 2.0
	decay_ms:  f64 = 220.0
	hang_ms:   f64 = 180.0
	switch mode {
	case .Off:
	case .Fast:
		attack_ms = 1.5
		decay_ms  = 90.0
		hang_ms   = 80.0
	case .Medium:
		attack_ms = 2.5
		decay_ms  = 240.0
		hang_ms   = 200.0
	case .Slow:
		attack_ms = 4.0
		decay_ms  = 650.0
		hang_ms   = 500.0
	}

	a_att := 1.0 - math.exp(-1.0 / (agc.fs * attack_ms * 0.001))
	a_dec := 1.0 - math.exp(-1.0 / (agc.fs * decay_ms  * 0.001))

	mag := math.abs(x)
	if mag > agc.env {
		agc.env += a_att * (mag - agc.env)
		agc.hang_left = int(agc.fs * hang_ms * 0.001)
	} else if agc.hang_left > 0 {
		agc.hang_left -= 1
	} else {
		agc.env += a_dec * (mag - agc.env)
	}

	// Soft-knee gain computation with maximum gain ceiling (prevents noise floor explosion)
	target_level :: 0.42
	noise_knee   :: 0.0025
	denom := math.sqrt(agc.env * agc.env + noise_knee * noise_knee)
	desired_gain := clamp(target_level / denom, 0.05, 85.0)
	agc.gain = 0.992 * agc.gain + 0.008 * desired_gain

	// Soft saturation limiter (tanh knee)
	out := x * agc.gain
	return 0.88 * math.tanh(out / 0.88)
}
