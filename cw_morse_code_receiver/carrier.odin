package main

import "core:math"
import "core:slice"

// The audio path stays causal. The text detector evaluates the middle of
// each overlapping second, so it can also use the *next* few elements to
// measure carrier frequency, phase and amplitude on acquisition.
TRACK_RATE :: 1200
TRACK_DECIM :: 10
TRACK_HISTORY :: 3*TRACK_RATE
TRACK_N :: 4096
TRACK_HOP :: 48 // 40 ms
TRACK_CENTER :: (TRACK_RATE - TRACK_HOP) / 2

Carrier_Tracker :: struct {
	fft: FFT_Plan,
	ring: [TRACK_HISTORY]complex128,
	work: [TRACK_N]complex128,
	decim: Complex_Decimator,
	pos, filled, hop: int,
	decisions: [TRACK_HOP]f64,
	rhythm: [88]f64,
	hz, peak, quality: f64,
	carrier_density: f64,
	locked: bool,
	hold, low_hops: int,
}

power_of :: #force_inline proc(z: complex128) -> f64 {
	return real(z)*real(z) + imag(z)*imag(z)
}

// Coherent line search. The noise PSD comes from guard bins on the wide
// spectrum BEFORE channel filtering. A narrow filter cannot create a lock
// just by suppressing the comparison bins. Use a short cosine taper to
// suppress leakage without discarding most of the first/last mark.
carrier_acquire :: proc(t: ^Carrier_Tracker, noise_psd, bw, pbt: f64, pool: ^Ultra9_Lockin_Pool) -> bool {
	// For very weak signals, trade some drift tolerance for coherent
	// gain. Keep the decision interval and the audio delay unchanged.
	duration := TRACK_RATE
	if !t.locked || t.carrier_density < 180 { duration = TRACK_HISTORY }
	start := duration - min(duration, t.filled)
	for n in 0 ..< TRACK_N { t.work[n] = 0 }
	taper := min(96, (duration-start)/6)
	energy := 0.0
	for n in start ..< duration {
		d := min(n-start, duration-1-n)
		w := 1.0
		if d < taper { w = 0.5 - 0.5*math.cos(math.PI*f64(d)/f64(taper)) }
		t.work[n] = t.ring[(t.pos+TRACK_HISTORY-duration+n)%TRACK_HISTORY] * complex(w, 0)
		energy += w*w
	}
	fft_execute(&t.fft, t.work[:])
	df :: f64(TRACK_RATE)/TRACK_N
	// One expected bin power for complex white noise. Keep a floor for
	// completely silent input (including SDR resets).
	ref := max(noise_psd*TRACK_RATE*energy, 1e-22)
	lo := max(pbt-bw/2, -150.0)
	hi := min(pbt+bw/2, 150.0)
	best, strength, hz := 0.0, 0.0, 0.0
	for b := int(math.floor(lo/df)); b <= int(math.ceil(hi/df)); b += 1 {
		k := b + TRACK_N
		c := power_of(t.work[k%TRACK_N])
		l := power_of(t.work[(k-1)%TRACK_N])
		r := power_of(t.work[(k+1)%TRACK_N])
		if c <= l || c < r || c < 9*ref { continue }
		delta := 0.5*(l-r)/(l+r-2*c)
		f := (f64(b)+delta)*df
		if f < lo || f > hi { continue }
		// Prefer a station already being copied over its keying sidebands.
		// Favor the dial frequency when multiple carriers are audible.
		value := c / (1 + (f/45)*(f/45))
		if t.locked && math.abs(f-t.hz) < 3 { value *= 3 }
		if pool != nil && pool.locked && math.abs(f-pool.peak_offset_hz) < 5 { value *= 1.5 }
		if value > best {
			best, strength, hz = value, c/ref, f
		}
	}
	near := t.locked && math.abs(hz-t.hz) < 3
	if strength >= 23 || (near && strength >= 9) {
		if near {
			// Only smooth small frequency errors. A drifting signal needs
			// the estimate at the center of this frame.
			t.hz += (hz-t.hz)*clamp(strength/400, 0.04, 0.45)
		} else {
			t.hz, t.peak, t.carrier_density = hz, 0, 0
			t.low_hops, t.rhythm = 0, {}
		}
		t.quality = clamp((strength-9)/40, 0, 1)
		t.locked = true
		t.hold = 8
	} else if t.hold > 0 {
		t.hold -= 1
		t.quality = 0
	} else {
		// Expanding the search back to three seconds after loss of
		// lock must not reacquire the last transmission in stale IQ.
		if t.locked { t.filled = min(t.filled, TRACK_RATE) }
		t.locked = false
		t.hz, t.peak, t.quality, t.carrier_density = 0, 0, 0, 0
	}
	return t.locked
}

// Compute a centered sliding matched filter from complex prefix sums.
// The window has constant delay even as the measured speed changes.
carrier_decide :: proc(t: ^Carrier_Tracker, noise_psd, wpm: f64, acquiring, auto: bool) -> (width: int, sync: bool) {
	prefix: [TRACK_RATE+1]complex128
	omega := -2*math.PI*t.hz/TRACK_RATE
	step := complex(math.cos(omega), math.sin(omega))
	osc: complex128 = 1
	for n in 0 ..< TRACK_RATE {
		prefix[n+1] = prefix[n] + t.ring[(t.pos+TRACK_HISTORY-TRACK_RATE+n)%TRACK_HISTORY]*osc
		osc *= step
	}

	// A robust key-down level from short windows. Keep these short during
	// speed acquisition so 20 ms dots at 60 WPM survive even at a 20 WPM prior.
	dot := TRACK_RATE*1.2/clamp(wpm, 5, 60)
	const_probe :: 18
	levels: [TRACK_RATE/6]f64
	n_levels := 0
	for i := max(0, TRACK_RATE-t.filled); i+const_probe <= TRACK_RATE; i += 6 {
		levels[n_levels] = power_of(prefix[i+const_probe]-prefix[i]) / (const_probe*const_probe)
		n_levels += 1
	}
	slice.sort(levels[:n_levels])
	noise := noise_psd*TRACK_RATE
	p90 := levels[n_levels*9/10]
	// Approximate the upper quantile's noise bias, then smooth over a
	// few hops to avoid shifting the threshold during an individual dot.
	amp := max(math.sqrt(p90) - 0.56*math.sqrt(noise/const_probe), math.sqrt(1.1*noise/const_probe))
	if t.peak <= 0 { t.peak = amp }
	if t.carrier_density == 0 { t.carrier_density = amp*amp/noise_psd }
	t.carrier_density += 0.03*(t.peak*t.peak/noise_psd-t.carrier_density)
	// Hold across spaces but follow a sustained downward level change.
	// Without this release a strong first mark can mute all later text.
	if t.quality > 0 {
		if amp > 0.55*t.peak {
			t.low_hops = 0
			t.peak += (amp-t.peak)*(0.35 if amp > t.peak else 0.09)
		} else {
			t.low_hops += 1
			// Noise alone has a 90th percentile near 2.3 times its mean.
			if t.low_hops > 10 && p90 > 4*noise/const_probe {
				t.peak += 0.12*(amp-t.peak)
			}
		}
	}
	weak := t.peak*t.peak < 9*noise/const_probe
	width = int(clamp(0.84*dot, 14, 176))
	if acquiring { width = min(width, 46) }
	if !weak {
		width = min(width, 20 if acquiring else 36)
	}
	// Average direction over the frame, with a local fallback for keyers
	// that restart their oscillator or signals with sudden phase changes.
	sum := prefix[TRACK_RATE]
	ref := sum / complex(max(math.sqrt(power_of(sum)), 1e-18), 0)
	sync = weak
	deep := t.peak*t.peak < 200*noise_psd
	if deep && acquiring { dot = 0.060*TRACK_RATE }
	if weak && (!acquiring || deep) {
		unit, phase, weight := carrier_clock(t, ref, dot, noise, auto)
		// In weak conditions quantify energy relative to noise over a
		// whole dot instead of using the positive-biased magnitude.
		carrier_sequence(t, prefix[:], ref, unit, noise, phase, weight)
		return
	}
	sigma := math.sqrt(noise/(2*f64(width)))
	threshold := max(t.peak*0.48, 2.12*sigma)
	scale := max(0.09*t.peak, 0.36*sigma)
	for j in 0 ..< TRACK_HOP {
		n := TRACK_CENTER + j - width/2
		z := (prefix[n+width]-prefix[n])/complex(f64(width), 0)
		mag := math.sqrt(power_of(z))
		projection := real(z)*real(ref)+imag(z)*imag(ref)
		level := max(projection, mag-1.6*sigma) if weak else mag
		t.decisions[j] = 1 / (1 + math.exp(clamp((threshold-level)/scale, -20, 20)))
	}
	return
}

carrier_push :: proc(t: ^Carrier_Tracker, x: complex128, noise_psd, wpm, bw, pbt: f64, acquiring, auto: bool, pool: ^Ultra9_Lockin_Pool) -> (decision: f64, width: int, sync: bool) {
	decision = t.decisions[t.hop]
	sample, ready := complex_decimator_push(&t.decim, x)
	if !ready { return }
	t.ring[t.pos] = sample
	t.pos = (t.pos+1) % TRACK_HISTORY
	t.filled = min(t.filled+1, TRACK_HISTORY)
	t.hop += 1
	if t.hop == TRACK_HOP {
		t.hop = 0
		t.decisions = {}
		if noise_psd > 0 && t.filled >= 160 && carrier_acquire(t, noise_psd, bw, pbt, pool) && (t.quality > 0 || t.peak*t.peak > 400*noise_psd) {
			width, sync = carrier_decide(t, noise_psd, wpm, acquiring, auto)
		}
	}
	return
}

// With regular spacing, each mark starts an even number of units after
// the previous one (a mark and a space both have odd length). At half
// the dot rate, both dots and dashes therefore contribute in phase.
// Measure that line independently of the decoded symbols. When the line
// is weak or the keying is irregular, leave all edge times unconstrained.
carrier_clock :: proc(t: ^Carrier_Tracker, ref: complex128, dot, noise: f64, auto: bool) -> (unit, phase, weight: f64) {
	unit = dot
	if t.filled < TRACK_RATE { return }
	df :: f64(TRACK_RATE)/TRACK_N
	start := TRACK_HISTORY-t.filled
	omega := -2*math.PI*t.hz/TRACK_RATE
	step := complex(math.cos(omega), math.sin(omega))
	osc := complex(math.cos(omega*f64(start-2*TRACK_RATE)), math.sin(omega*f64(start-2*TRACK_RATE)))
	t.work = {}
	dc := 0.0
	for i in start ..< TRACK_HISTORY {
		z := t.ring[(t.pos+i)%TRACK_HISTORY]*osc
		a := real(z)*real(ref)+imag(z)*imag(ref)
		t.work[i] = complex(a, 0)
		dc += a
		osc *= step
	}
	for i in start ..< TRACK_HISTORY { t.work[i] -= complex(dc/f64(t.filled), 0) }
	fft_execute(&t.fft, t.work[:])
	best := 0
	peak := 0.0
	for k in 7 ..= 86 {
		value := power_of(t.work[k]) / (0.5*noise*f64(t.filled))
		t.rhythm[k] += 0.035*(value-t.rhythm[k])
		if math.abs(f64(k)*df*dot*2/TRACK_RATE-1) < 0.07 && t.rhythm[k] > peak {
			peak, best = t.rhythm[k], k
		}
	}
	if peak < 7 || best == 0 { return }
	l, r := t.rhythm[best-1], t.rhythm[best+1]
	if l >= peak || r >= peak { return }
	delta := 0.5*(l-r)/(l+r-2*peak)
	f := (f64(best)+delta)*df
	measured := clamp(TRACK_RATE/(2*f), 24, 288)
	if math.abs(measured/dot-1) > 0.07 { return }
	if auto { unit = measured }
	// Reference phase to the beginning of the one-second decision frame.
	c := t.work[best]
	phase = math.atan2(real(c), -imag(c)) + 2*math.PI*(2*f - delta*df*(3-0.5*f64(t.filled)/TRACK_RATE))
	weight = clamp((peak-7)/3, 0, 3) * min(1.0, power_of(c)/(noise*f64(t.filled)*4))
	return
}

// For weak coherent signals, compare complete runs instead of slicing
// each noisy sample independently. Edge times are quantized to 2.5 ms.
// A soft duration penalty favors dits and dahs but leaves room for hand
// keying. A space can continue indefinitely at zero additional cost.
carrier_sequence :: proc(t: ^Carrier_Tracker, prefix: []complex128, ref: complex128, dot, noise, phase, weight: f64) {
	stride :: 3
	N :: TRACK_RATE/stride
	score: [N+1][2]f64
	back: [N+1][2]int
	prev: [N+1][2]int
	evidence, edge: [N+1]f64
	u := dot/stride
	amp := math.sqrt(max(t.peak*t.peak - 0.40*noise/18, 0.55*noise/18))
	// Log likelihood ratio of a constant-amplitude mark vs noise alone.
	for k in 1 ..= N {
		edge[k] = weight*math.cos(phase+math.PI*f64(k)/u)
		z := prefix[k*stride]
		proj := real(z)*real(ref)+imag(z)*imag(ref)
		evidence[k] = (2*amp/noise)*(proj - 0.50*amp*f64(k*stride))
	}
	long_pause := 0
	for k in 1 ..= N {
		// Best score if still idle or extending a long pause.
		score[k][0] = 0
		if k > int(7*u) {
			j := k-int(7*u)
			if score[j][1] > score[long_pause][1] { long_pause = j }
			score[k][0] = score[long_pause][1]
			back[k][0], prev[k][0] = long_pause, 1
		}
		score[k][1] = -1.0e30
		// A continuous tone must be able to stay keyed without being
		// split into imaginary dashes by the duration prior.
		if f64(k-back[k-1][1]) > 4*u {
			score[k][1] = score[k-1][1]+evidence[k]-evidence[k-1]
			back[k][1], prev[k][1] = back[k-1][1], 0
		}
		for length in 1 ..= min(k, int(7.0*u)) {
			j := k-length
			units := f64(length)/u
			if j > 0 && units < 0.50 { continue }
			miss := min(math.abs(units-1), math.abs(units-3)*0.75)
			penalty := min(9.0, 20.0*miss*miss)
			if j == 0 || k == N { penalty = 0 }
			mark := score[j][0] + evidence[k]-evidence[j] - penalty - 2.0
			if j != 0 { mark -= weight-edge[j] }
			if k != N { mark -= weight+edge[k] }
			if mark > score[k][1] {
				score[k][1], back[k][1], prev[k][1] = mark, j, 0
			}
			if units > 4 { penalty = min(penalty, (units-7)*(units-7)*2) }
			space := score[j][1]-penalty
			if space > score[k][0] {
				score[k][0], back[k][0], prev[k][0] = space, j, 1
			}
		}
	}
	state := 1 if score[N][1] > score[N][0] else 0
	for k := N; k*stride > TRACK_CENTER; {
		j := back[k][state]
		if state == 1 {
			for n in max(0, j*stride-TRACK_CENTER) ..< min(TRACK_HOP, k*stride-TRACK_CENTER) {
				t.decisions[n] = 1
			}
		}
		state, k = prev[k][state], j
	}
}
