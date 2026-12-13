package main

import "core:math"

// ============================================================================
// PURE-ODIN HIGH-PRECISION FFT / IFFT & WINDOW LIBRARY (f64 / complex128)
// Built 100% from scratch without external DSP libraries.
//
// Discrete Fourier Transform (plain-text formula):
//   X[k] = sum(n = 0 .. N-1) x[n] * exp(-j * 2 * pi * k * n / N)
//
// Inverse Discrete Fourier Transform (plain-text formula):
//   x[n] = (1 / N) * sum(k = 0 .. N-1) X[k] * exp(+j * 2 * pi * k * n / N)
//
// Cooley-Tukey iterative radix-2 decimation-in-time algorithm:
//   Complexity: O(N * log2(N))
//   Butterfly at stage width m = 2^s, half = m / 2:
//     W = exp(sign * j * 2 * pi * r / m)
//     t = W * X[i + r + half]
//     u = X[i + r]
//     X[i + r]        = u + t
//     X[i + r + half] = u - t
// ============================================================================

FFT_Plan :: struct {
	n:         int,
	log2_n:    int,
	bit_rev:   []int,
	tw_fwd:    []complex128, // Precomputed twiddle factors for forward FFT
	tw_inv:    []complex128, // Precomputed twiddle factors for inverse FFT
	window:    []f64,        // Analysis window coefficients
	win_sum:   f64,          // Coherent gain sum: sum(w[n])
	win_enbw:  f64,          // Equivalent noise bandwidth in bins: N * sum(w^2) / (sum(w))^2
	win_pow:   f64,          // Power normalization sum: sum(w[n]^2)
}

Window_Kind :: enum {
	Hann,
	Periodic_Hann,
	Hamming,
	Blackman_Harris,
	Kaiser,
}

fft_plan_init :: proc(n: int, win_kind: Window_Kind = .Blackman_Harris, kaiser_beta: f64 = 10.0) -> FFT_Plan {
	assert(n > 0 && (n & (n - 1)) == 0, "FFT size must be a power of two")

	p := FFT_Plan {
		n = n,
	}
	tmp := n
	for tmp > 1 {
		p.log2_n += 1
		tmp >>= 1
	}

	p.bit_rev = make([]int, n)
	for i in 0 ..< n {
		rev := 0
		val := i
		for _ in 0 ..< p.log2_n {
			rev = (rev << 1) | (val & 1)
			val >>= 1
		}
		p.bit_rev[i] = rev
	}

	// Precompute twiddle factors for all stages packed linearly:
	// Stage s (half = 1, 2, 4, ..., n/2) starts at offset (half - 1) and has 'half' entries.
	// Total entries = n - 1.
	p.tw_fwd = make([]complex128, n)
	p.tw_inv = make([]complex128, n)
	half := 1
	for half < n {
		m := half * 2
		ang_step := 2.0 * math.PI / f64(m)
		base := half - 1
		for r in 0 ..< half {
			theta := ang_step * f64(r)
			c := math.cos(theta)
			s := math.sin(theta)
			p.tw_fwd[base + r] = complex(c, -s)
			p.tw_inv[base + r] = complex(c, s)
		}
		half <<= 1
	}

	p.window = make([]f64, n)
	fill_window(p.window, win_kind, kaiser_beta)

	sum_w := 0.0
	sum_w2 := 0.0
	for w in p.window {
		sum_w += w
		sum_w2 += w * w
	}
	p.win_sum = sum_w
	p.win_pow = sum_w2
	if sum_w > 0.0 {
		p.win_enbw = f64(n) * sum_w2 / (sum_w * sum_w)
	} else {
		p.win_enbw = 1.0
	}

	return p
}

fft_plan_destroy :: proc(p: ^FFT_Plan) {
	delete(p.bit_rev)
	delete(p.tw_fwd)
	delete(p.tw_inv)
	delete(p.window)
	p^ = {}
}

// In-place complex128 FFT (inverse = false) or IFFT (inverse = true)
fft_execute :: proc(p: ^FFT_Plan, buf: []complex128, inverse: bool = false) {
	n := p.n
	assert(len(buf) >= n)

	// Bit-reversal permutation
	for i in 0 ..< n {
		j := p.bit_rev[i]
		if i < j {
			buf[i], buf[j] = buf[j], buf[i]
		}
	}

	tw := p.tw_inv if inverse else p.tw_fwd

	// Iterative butterfly stages
	half := 1
	for half < n {
		step := half << 1
		base := half - 1
		for i := 0; i < n; i += step {
			for r in 0 ..< half {
				w := tw[base + r]
				u := buf[i + r]
				v := buf[i + r + half]
				// Complex multiply: t = w * v
				t := w * v
				buf[i + r] = u + t
				buf[i + r + half] = u - t
			}
		}
		half = step
	}

	if inverse {
		inv_n := 1.0 / f64(n)
		for i in 0 ..< n {
			buf[i] = complex(real(buf[i]) * inv_n, imag(buf[i]) * inv_n)
		}
	}
}

// Compute FFT-shifted power spectrum in linear power (normalized so unit sine -> 1.0)
// Bin 0 in power_out corresponds to -Fs/2, Bin N/2 corresponds to DC (0 Hz).
fft_power_spectrum_shifted :: proc(p: ^FFT_Plan, input: []complex128, work: []complex128, power_out: []f64) {
	n := p.n
	half := n / 2

	for i in 0 ..< n {
		w := p.window[i]
		work[i] = complex(real(input[i]) * w, imag(input[i]) * w)
	}

	fft_execute(p, work, false)

	// Normalization by coherent gain squared: (sum(w[n]))^2
	// A pure complex tone A * exp(j*w*n) produces peak power = A^2.
	inv_norm := 1.0 / (p.win_sum * p.win_sum + 1e-30)

	for k in 0 ..< n {
		// FFT shift: negative frequencies first, then DC and positive frequencies
		src := (k + half) & (n - 1)
		c := work[src]
		mag2 := real(c) * real(c) + imag(c) * imag(c)
		power_out[k] = mag2 * inv_norm
	}
}

// Modified Bessel function of the first kind, order 0: I0(x)
// Power series formula (plain text):
//   I0(x) = sum(k = 0 .. inf) ((x / 2)^k / k!)^2
bessel_i0 :: proc(x: f64) -> f64 {
	sum := 1.0
	term := 1.0
	half_x := 0.5 * x
	for k in 1 ..< 40 {
		ratio := half_x / f64(k)
		term *= ratio * ratio
		sum += term
		if term < 1e-16 * sum {
			break
		}
	}
	return sum
}

// Generate window function of length len(out) in f64
fill_window :: proc(out: []f64, kind: Window_Kind, kaiser_beta: f64 = 10.0) {
	n := len(out)
	if n == 0 {
		return
	}
	if n == 1 {
		out[0] = 1.0
		return
	}
	denom := f64(n - 1)

	switch kind {
	case .Hann, .Periodic_Hann:
		if kind == .Periodic_Hann { denom = f64(n) }
		// w[n] = 0.5 * (1 - cos(2 * pi * n / (N - 1)))
		for i in 0 ..< n {
			out[i] = 0.5 * (1.0 - math.cos(2.0 * math.PI * f64(i) / denom))
		}
	case .Hamming:
		// w[n] = 0.54 - 0.46 * cos(2 * pi * n / (N - 1))
		for i in 0 ..< n {
			out[i] = 0.54 - 0.46 * math.cos(2.0 * math.PI * f64(i) / denom)
		}
	case .Blackman_Harris:
		// 4-term minimum Blackman-Harris window (-92 dB sidelobes):
		// w[n] = a0 - a1*cos(2*pi*n/(N-1)) + a2*cos(4*pi*n/(N-1)) - a3*cos(6*pi*n/(N-1))
		a0 :: 0.35875
		a1 :: 0.48829
		a2 :: 0.14128
		a3 :: 0.01168
		for i in 0 ..< n {
			t := 2.0 * math.PI * f64(i) / denom
			out[i] = a0 - a1 * math.cos(t) + a2 * math.cos(2.0 * t) - a3 * math.cos(3.0 * t)
		}
	case .Kaiser:
		// w[n] = I0(beta * sqrt(1 - (2*n/(N-1) - 1)^2)) / I0(beta)
		inv_i0 := 1.0 / bessel_i0(kaiser_beta)
		for i in 0 ..< n {
			r := 2.0 * f64(i) / denom - 1.0
			arg := 1.0 - r * r
			if arg < 0.0 {
				arg = 0.0
			}
			out[i] = bessel_i0(kaiser_beta * math.sqrt(arg)) * inv_i0
		}
	}
}

// Convert linear power to dBFS safely
power_to_db :: proc(p: f64) -> f64 {
	if p <= 1e-20 {
		return -200.0
	}
	return 10.0 * math.log10(p)
}
