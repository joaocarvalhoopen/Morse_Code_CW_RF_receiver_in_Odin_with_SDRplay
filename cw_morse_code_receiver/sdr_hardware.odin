package main

import "core:fmt"
import "core:math"
import "core:sync"
import "core:time"

import sdr "../SDRplay_API_Odin_bindings/sdrplay_api_bindings"

// ============================================================================
// SDRPLAY 6.000 MSPS 14-BIT IQ HARDWARE DRIVER & MULTI-STATION HF CW SIMULATOR
//
// SDRplay Best Dynamic-Range Mode:
//   On RSPdx / RSPdx-R2 / RSP1A / RSP1B, the ADC operates at full 14-bit
//   resolution up to 6.048 MSPS. We configure:
//     fsFreq.fsHz         = 6,000,000.0 Hz (14-bit ADC mode)
//     ifType              = .IF_Zero       (direct complex I/Q)
//     bwType              = .BW_1_536      (analog IF anti-aliasing filter, or BW_5_000)
//     decimation.enable   = 0              (zero hardware decimation; all decimation
//                                           runs in our f64/complex128 DSP pipeline!)
//
// USB callback pushes raw i16 I/Q pairs into a lock-free SPSC ring buffer
// (2,097,152 complex samples = ~350 ms cushion at 6 MSPS) with zero mutex blocking.
// ============================================================================

SDR_RING_CAPACITY :: 1 << 21 // 2,097,152 complex i16 pairs (~350 ms at 6 MSPS)
SDR_RING_MASK     :: SDR_RING_CAPACITY - 1

SDR_Hardware :: struct {
	// Lock-free SPSC ring buffer written by SDRplay USB callback, read by DSP thread
	ring_i:        []i16,
	ring_q:        []i16,
	gap_before:    []bool, // Only published together with the corresponding I/Q pair
	gap_pending:   bool,   // Callback-owned until the next sample fits
	write_idx:     u64,  // Atomic
	read_idx:      u64,  // Atomic
	callbacks:     u64,  // Atomic
	total_samples: u64,  // Atomic
	dropped:       u64,  // Atomic: ring buffer overflow sample count
	usb_gaps:      u64,  // Atomic: USB firstSampleNum discontinuity count
	last_first_sn: u32,  // Expected next params.firstSampleNum (USB callback thread only)
	have_first_sn: bool, // True after first valid callback
	overload_flag: i32,  // Atomic
	device_lost:   i32,  // Atomic
	// Live hardware gain calibration updated from SDRplay GainChange callback (millidB atomic -> exact dBm!)
	curr_gain_mdb: i32, // Atomic: currGain * 1000
	curr_gr_db:    i32, // Atomic
	curr_lna_gr:   i32, // Atomic

	// SDRplay API handles
	api_opened:      bool,
	device_selected: bool,
	streaming:       bool,
	dev:             sdr.DeviceT,
	params:          ^sdr.DeviceParamsT,
	hw_ver:          u8,

	// Cached last applied hardware state (to send Update only when changed)
	cur_center_hz:   f64,
	cur_antenna:     SDR_Antenna,
	cur_gr_db:       i32,
	cur_lna_state:   i32,
	cur_agc:         bool,
	cur_hdr:         bool,
	cur_rf_notch:    bool,
	cur_dab_notch:   bool,
	cur_bias_t:      bool,
	cur_if_bw_idx:   int,

	// Device info strings
	device_name:     [64]u8,
	device_name_len: int,
	serial_buf:      [64]u8,
	serial_len:      int,
}

// Global pointer used by C event callback to acknowledge overloads
g_active_sdr: ^SDR_Hardware

sdr_stream_cb :: proc "c" (
	xi:         [^]i16,
	xq:         [^]i16,
	params:     ^sdr.StreamCbParamsT,
	numSamples: u32,
	reset:      u32,
	cbContext:  rawptr,
) {
	hw := (^SDR_Hardware)(cbContext)
	if hw == nil || numSamples == 0 {
		return
	}

	if reset != 0 || (params != nil && (params.rfChanged != 0 || params.fsChanged != 0)) {
		hw.gap_pending = true
	}

	// Verify continuous sample sequence from USB driver (detect any dropped USB packets)
	if params != nil {
		if reset != 0 || !hw.have_first_sn {
			hw.last_first_sn = params.firstSampleNum + numSamples
			hw.have_first_sn = true
		} else {
			if params.firstSampleNum != hw.last_first_sn {
				sync.atomic_add_explicit(&hw.usb_gaps, 1, .Relaxed)
				hw.gap_pending = true
			}
			hw.last_first_sn = params.firstSampleNum + numSamples
		}
	}

	w := sync.atomic_load_explicit(&hw.write_idx, .Relaxed)
	r := sync.atomic_load_explicit(&hw.read_idx, .Acquire)
	avail := u64(SDR_RING_CAPACITY) - (w - r)
	n := u64(numSamples)

	if n > avail {
		sync.atomic_add_explicit(&hw.dropped, n - avail, .Relaxed)
		n = avail
	}

	for i in u64(0) ..< n {
		idx := (w + i) & SDR_RING_MASK
		hw.gap_before[idx] = i == 0 && hw.gap_pending
		hw.ring_i[idx] = xi[i]
		hw.ring_q[idx] = xq[i]
	}

	hw.gap_pending = n != u64(numSamples)
	sync.atomic_store_explicit(&hw.write_idx, w + n, .Release)
	sync.atomic_add_explicit(&hw.callbacks, 1, .Relaxed)
	sync.atomic_add_explicit(&hw.total_samples, u64(numSamples), .Relaxed)
}

sdr_event_cb :: proc "c" (
	eventId:   sdr.EventT,
	tuner:     sdr.TunerSelectT,
	params:    ^sdr.EventParamsT,
	cbContext: rawptr,
) {
	hw := (^SDR_Hardware)(cbContext)
	if hw == nil {
		hw = g_active_sdr
	}
	if hw == nil {
		return
	}

	#partial switch eventId {
	case .GainChange:
		if params != nil {
			gp := params.gainParams
			sync.atomic_store_explicit(&hw.curr_gain_mdb, i32(gp.currGain * 1000.0), .Relaxed)
			sync.atomic_store_explicit(&hw.curr_gr_db,    i32(gp.gRdB), .Relaxed)
			sync.atomic_store_explicit(&hw.curr_lna_gr,   i32(gp.lnaGRdB), .Relaxed)
		}
	case .PowerOverloadChange:
		if params != nil {
			if params.powerOverloadParams.powerOverloadChangeType == .Overload_Detected {
				sync.atomic_store_explicit(&hw.overload_flag, 1, .Relaxed)
			} else {
				sync.atomic_store_explicit(&hw.overload_flag, 0, .Relaxed)
			}
		}
		sdr.sdrplay_api_Update(hw.dev.dev, hw.dev.tuner, .Ctrl_OverloadMsgAck, .None)
	case .DeviceRemoved, .DeviceFailure:
		sync.atomic_store_explicit(&hw.device_lost, 1, .Relaxed)
	}
}

sdr_hardware_create :: proc() -> ^SDR_Hardware {
	hw := new(SDR_Hardware)
	hw.ring_i = make([]i16, SDR_RING_CAPACITY)
	hw.ring_q = make([]i16, SDR_RING_CAPACITY)
	hw.gap_before = make([]bool, SDR_RING_CAPACITY)
	return hw
}

sdr_hardware_destroy :: proc(hw: ^SDR_Hardware) {
	if hw == nil {
		return
	}
	sdr_hardware_stop(hw)
	delete(hw.ring_i)
	delete(hw.ring_q)
	delete(hw.gap_before)
	free(hw)
}

sdr_map_antenna :: proc(a: SDR_Antenna) -> sdr.RspDx_AntennaSelectT {
	switch a {
	case .Ant_A: return .RspDx_ANTENNA_A
	case .Ant_B: return .RspDx_ANTENNA_B
	case .Ant_C: return .RspDx_ANTENNA_C
	}
	return .RspDx_ANTENNA_A
}

sdr_map_if_bw :: proc(idx: int) -> sdr.Bw_MHzT {
	switch clamp(idx, 0, 4) {
	case 0: return .BW_0_200
	case 1: return .BW_0_300
	case 2: return .BW_0_600
	case 3: return .BW_1_536
	case 4: return .BW_5_000
	}
	return .BW_0_600
}

sdr_get_live_gain_db :: proc(hw: ^SDR_Hardware, cfg: ^Receiver_Config) -> f64 {
	if hw != nil && hw.streaming {
		mdb := sync.atomic_load_explicit(&hw.curr_gain_mdb, .Relaxed)
		if mdb > 1000 {
			return f64(mdb) * 0.001
		}
		if hw.params != nil && hw.params.rxChannelA != nil {
			c := f64(hw.params.rxChannelA.tunerParams.gain.gainVals.curr)
			if c > 1.0 {
				return c
			}
		}
	}
	// Fallback estimate from gRdB & LNAstate (RSPdx max gain ~90 dB at LNA=0, gRdB=0)
	return clamp(90.0 - f64(cfg.sdr_rf_gr_db) - f64(cfg.sdr_lna_state) * 3.5, 5.0, 95.0)
}

// Attempt to open, select, configure (6 MSPS 14-bit IQ), and start SDRplay streaming
sdr_hardware_start :: proc(hw: ^SDR_Hardware, cfg: ^Receiver_Config, require_port_a := false) -> bool {
	if hw.streaming {
		return true
	}

	g_active_sdr = hw
	sync.atomic_store_explicit(&hw.write_idx, 0, .Relaxed)
	sync.atomic_store_explicit(&hw.read_idx, 0, .Relaxed)
	sync.atomic_store_explicit(&hw.callbacks, 0, .Relaxed)
	sync.atomic_store_explicit(&hw.total_samples, 0, .Relaxed)
	sync.atomic_store_explicit(&hw.dropped, 0, .Relaxed)
	sync.atomic_store_explicit(&hw.usb_gaps, 0, .Relaxed)
	hw.gap_pending = false
	sync.atomic_store_explicit(&hw.curr_gain_mdb, 0, .Relaxed)
	hw.last_first_sn = 0
	hw.have_first_sn = false
	sync.atomic_store_explicit(&hw.overload_flag, 0, .Relaxed)
	sync.atomic_store_explicit(&hw.device_lost, 0, .Relaxed)

	err := sdr.sdrplay_api_Open()
	if err != .Success {
		fmt.eprintfln("[SDRplay] sdrplay_api_Open failed: %s", sdr.error_string(err))
		g_active_sdr = nil
		return false
	}
	hw.api_opened = true

	ver: f32
	if sdr.sdrplay_api_ApiVersion(&ver) == .Success {
		fmt.printfln("[SDRplay] API v%.2f opened", ver)
	}

	devices: [sdr.SDRPLAY_MAX_DEVICES]sdr.DeviceT
	num_devs: u32
	err = sdr.sdrplay_api_GetDevices(&devices[0], &num_devs, sdr.SDRPLAY_MAX_DEVICES)
	if err != .Success || num_devs == 0 {
		fmt.eprintln("[SDRplay] No SDRplay RSP device found")
		sdr_hardware_stop(hw)
		return false
	}

	// Prefer RSPdx-R2 / RSPdx, otherwise first valid RSP
	found := false
	for i in 0 ..< int(num_devs) {
		if devices[i].valid != 0 && (devices[i].hwVer == sdr.SDRPLAY_RSPdxR2_ID || devices[i].hwVer == sdr.SDRPLAY_RSPdx_ID) {
			hw.dev = devices[i]
			found = true
			break
		}
	}
	if !found && require_port_a {
		fmt.eprintln("[SDRplay] No available RSPdx or RSPdx-R2 with selectable port A")
		sdr_hardware_stop(hw)
		return false
	}
	if !found {
		for i in 0 ..< int(num_devs) {
			if devices[i].valid != 0 {
				hw.dev = devices[i]
				found = true
				break
			}
		}
	}
	if !found {
		fmt.eprintln("[SDRplay] No valid available SDRplay device")
		sdr_hardware_stop(hw)
		return false
	}

	err = sdr.sdrplay_api_SelectDevice(&hw.dev)
	if err != .Success {
		fmt.eprintfln("[SDRplay] SelectDevice failed: %s", sdr.error_string(err))
		sdr_hardware_stop(hw)
		return false
	}
	hw.device_selected = true
	hw.hw_ver = hw.dev.hwVer

	// Copy device name & serial
	dname := sdr.hw_version_name(hw.dev.hwVer)
	hw.device_name_len = min(len(dname), len(hw.device_name))
	for i in 0 ..< hw.device_name_len { hw.device_name[i] = dname[i] }

	ser := sdr.serial_string(&hw.dev)
	hw.serial_len = min(len(ser), len(hw.serial_buf))
	for i in 0 ..< hw.serial_len { hw.serial_buf[i] = ser[i] }

	sdr.sdrplay_api_DebugEnable(hw.dev.dev, .Disable)

	err = sdr.sdrplay_api_GetDeviceParams(hw.dev.dev, &hw.params)
	if err != .Success || hw.params == nil || hw.params.devParams == nil || hw.params.rxChannelA == nil {
		fmt.eprintln("[SDRplay] GetDeviceParams failed")
		sdr_hardware_stop(hw)
		return false
	}

	// Configure optimal 6.000 MSPS 14-bit IQ Zero-IF reception BEFORE Init
	dp := hw.params.devParams
	ch := hw.params.rxChannelA

	dp.fsFreq.fsHz = SDR_SAMPLE_RATE_HZ // 6,000,000.0 Hz -> full 14-bit ADC mode!
	dp.ppm         = 0.0

	// RSPdx / RSPdx-R2 settings
	if hw.hw_ver == sdr.SDRPLAY_RSPdx_ID || hw.hw_ver == sdr.SDRPLAY_RSPdxR2_ID {
		dp.rspDxParams.antennaSel       = sdr_map_antenna(cfg.sdr_antenna)
		dp.rspDxParams.hdrEnable        = 1 if (cfg.sdr_hdr_enable && cfg.center_freq_hz < 2_000_000.0) else 0
		dp.rspDxParams.biasTEnable      = 1 if cfg.sdr_bias_t else 0
		dp.rspDxParams.rfNotchEnable    = 1 if cfg.sdr_rf_notch else 0
		dp.rspDxParams.rfDabNotchEnable = 1 if cfg.sdr_dab_notch else 0
		ch.rspDxTunerParams.hdrBw       = .HDRMODE_BW_1_700
	} else if hw.hw_ver == sdr.SDRPLAY_RSP1A_ID || hw.hw_ver == sdr.SDRPLAY_RSP1B_ID {
		dp.rsp1aParams.rfNotchEnable    = 1 if cfg.sdr_rf_notch else 0
		dp.rsp1aParams.rfDabNotchEnable = 1 if cfg.sdr_dab_notch else 0
		ch.rsp1aTunerParams.biasTEnable = 1 if cfg.sdr_bias_t else 0
	}

	ch.tunerParams.rfFreq.rfHz = clamp(cfg.center_freq_hz, 1_000.0, 2_000_000_000.0)
	ch.tunerParams.bwType      = sdr_map_if_bw(cfg.sdr_if_bw_idx)
	ch.tunerParams.ifType      = .IF_Zero
	ch.tunerParams.loMode      = .LO_Auto

	// MAXIMUM SENSITIVITY: EXTENDED_MIN_GR allows full 0..59 dB IF gain range + LNAstate 0!
	ch.tunerParams.gain.minGr    = .EXTENDED_MIN_GR
	ch.tunerParams.gain.gRdB     = clamp(cfg.sdr_rf_gr_db, 0, 59)
	ch.tunerParams.gain.LNAstate = u8(clamp(cfg.sdr_lna_state, 0, 27))

	ch.tunerParams.dcOffsetTuner.dcCal           = 3
	ch.tunerParams.dcOffsetTuner.speedUp         = 0
	ch.tunerParams.dcOffsetTuner.trackTime       = 1
	ch.tunerParams.dcOffsetTuner.refreshRateTime = 2048

	// Control: DC/IQ correction enabled, NO hardware decimation (full 6 MSPS 14-bit to our f64/c128 DSP!)
	// Use standard AGC_50HZ (SDRuno HF/CW default!) with -30 dBfs setpoint so AGC tracks cleanly without stalling!
	ch.ctrlParams.dcOffset.DCenable           = 1
	ch.ctrlParams.dcOffset.IQenable           = 1
	ch.ctrlParams.decimation.enable           = 0
	ch.ctrlParams.decimation.decimationFactor = 1
	ch.ctrlParams.decimation.wideBandSignal   = 0
	ch.ctrlParams.agc.enable                  = .AGC_50HZ if cfg.sdr_agc_enable else .AGC_DISABLE
	ch.ctrlParams.agc.setPoint_dBfs           = -30
	ch.ctrlParams.agc.attack_ms               = 500
	ch.ctrlParams.agc.decay_ms                = 500
	ch.ctrlParams.agc.decay_delay_ms          = 200
	ch.ctrlParams.agc.decay_threshold_dB      = 5
	ch.ctrlParams.adsbMode                    = .DECIMATION

	cb_fns := sdr.CallbackFnsT {
		StreamACbFn = sdr_stream_cb,
		StreamBCbFn = nil,
		EventCbFn   = sdr_event_cb,
	}

	err = sdr.sdrplay_api_Init(hw.dev.dev, &cb_fns, hw)
	if err != .Success {
		fmt.eprintfln("[SDRplay] Init failed: %s", sdr.error_string(err))
		sdr_hardware_stop(hw)
		return false
	}
	hw.streaming = true

	// Cache applied config
	hw.cur_center_hz = cfg.center_freq_hz
	hw.cur_antenna   = cfg.sdr_antenna
	hw.cur_gr_db     = cfg.sdr_rf_gr_db
	hw.cur_lna_state = cfg.sdr_lna_state
	hw.cur_agc       = cfg.sdr_agc_enable
	hw.cur_hdr       = cfg.sdr_hdr_enable && cfg.center_freq_hz < 2_000_000
	hw.cur_rf_notch  = cfg.sdr_rf_notch
	hw.cur_dab_notch = cfg.sdr_dab_notch
	hw.cur_bias_t    = cfg.sdr_bias_t
	hw.cur_if_bw_idx = cfg.sdr_if_bw_idx

	fmt.printfln("[SDRplay] LIVE STREAMING: %s at 6.000 MSPS 14-bit Zero-IF, LO=%.6f MHz, LNA=%d, GR=%ddB",
		dname, cfg.center_freq_hz * 1e-6, cfg.sdr_lna_state, cfg.sdr_rf_gr_db)
	return true
}

sdr_hardware_stop :: proc(hw: ^SDR_Hardware) {
	if hw == nil {
		return
	}
	if hw.streaming {
		err := sdr.sdrplay_api_Uninit(hw.dev.dev)
		if err == .StopPending {
			time.sleep(250 * time.Millisecond)
			sdr.sdrplay_api_Uninit(hw.dev.dev)
		}
		hw.streaming = false
	}
	if hw.device_selected {
		sdr.sdrplay_api_ReleaseDevice(&hw.dev)
		hw.device_selected = false
	}
	if hw.api_opened {
		sdr.sdrplay_api_Close()
		hw.api_opened = false
	}
	hw.params = nil
	if g_active_sdr == hw {
		g_active_sdr = nil
	}
}

// Report stream restarts so no downstream state spans a device reset.
sdr_hardware_apply_updates :: proc(hw: ^SDR_Hardware, cfg: ^Receiver_Config) -> bool {
	if hw == nil || !hw.streaming || hw.params == nil {
		return false
	}
	dp := hw.params.devParams
	ch := hw.params.rxChannelA
	if dp == nil || ch == nil {
		return false
	}

	reason := u32(0)
	ext1   := u32(0)

	if math.abs(cfg.center_freq_hz - hw.cur_center_hz) > 1.0 {
		ch.tunerParams.rfFreq.rfHz = clamp(cfg.center_freq_hz, 1_000.0, 2_000_000_000.0)
		reason |= u32(sdr.ReasonForUpdateT.Tuner_Frf)
		hw.cur_center_hz = cfg.center_freq_hz
	}

	if cfg.sdr_rf_gr_db != hw.cur_gr_db || cfg.sdr_lna_state != hw.cur_lna_state {
		ch.tunerParams.gain.gRdB     = clamp(cfg.sdr_rf_gr_db, 0, 59)
		ch.tunerParams.gain.LNAstate = u8(clamp(cfg.sdr_lna_state, 0, 27))
		reason |= u32(sdr.ReasonForUpdateT.Tuner_Gr)
		hw.cur_gr_db     = cfg.sdr_rf_gr_db
		hw.cur_lna_state = cfg.sdr_lna_state
	}

	if cfg.sdr_agc_enable != hw.cur_agc {
		ch.ctrlParams.agc.enable = .AGC_50HZ if cfg.sdr_agc_enable else .AGC_DISABLE
		reason |= u32(sdr.ReasonForUpdateT.Ctrl_Agc)
		hw.cur_agc = cfg.sdr_agc_enable
	}

	if cfg.sdr_if_bw_idx != hw.cur_if_bw_idx {
		ch.tunerParams.bwType = sdr_map_if_bw(cfg.sdr_if_bw_idx)
		reason |= u32(sdr.ReasonForUpdateT.Tuner_BwType)
		hw.cur_if_bw_idx = cfg.sdr_if_bw_idx
	}

	is_rspdx := hw.hw_ver == sdr.SDRPLAY_RSPdx_ID || hw.hw_ver == sdr.SDRPLAY_RSPdxR2_ID
	if is_rspdx {
		if cfg.sdr_antenna != hw.cur_antenna {
			dp.rspDxParams.antennaSel = sdr_map_antenna(cfg.sdr_antenna)
			ext1 |= u32(sdr.ReasonForUpdateExtension1T.RspDx_AntennaControl)
			hw.cur_antenna = cfg.sdr_antenna
		}
		want_hdr := cfg.sdr_hdr_enable && cfg.center_freq_hz < 2_000_000.0
		if want_hdr != hw.cur_hdr {
			dp.rspDxParams.hdrEnable = 1 if want_hdr else 0
			ext1 |= u32(sdr.ReasonForUpdateExtension1T.RspDx_HdrEnable)
			hw.cur_hdr = want_hdr
		}
		if cfg.sdr_rf_notch != hw.cur_rf_notch {
			dp.rspDxParams.rfNotchEnable = 1 if cfg.sdr_rf_notch else 0
			ext1 |= u32(sdr.ReasonForUpdateExtension1T.RspDx_RfNotchControl)
			hw.cur_rf_notch = cfg.sdr_rf_notch
		}
		if cfg.sdr_dab_notch != hw.cur_dab_notch {
			dp.rspDxParams.rfDabNotchEnable = 1 if cfg.sdr_dab_notch else 0
			ext1 |= u32(sdr.ReasonForUpdateExtension1T.RspDx_RfDabNotchControl)
			hw.cur_dab_notch = cfg.sdr_dab_notch
		}
		if cfg.sdr_bias_t != hw.cur_bias_t {
			dp.rspDxParams.biasTEnable = 1 if cfg.sdr_bias_t else 0
			ext1 |= u32(sdr.ReasonForUpdateExtension1T.RspDx_BiasTControl)
			hw.cur_bias_t = cfg.sdr_bias_t
		}
	}

	if hw.hw_ver == sdr.SDRPLAY_RSP1A_ID || hw.hw_ver == sdr.SDRPLAY_RSP1B_ID {
		if cfg.sdr_rf_notch != hw.cur_rf_notch {
			dp.rsp1aParams.rfNotchEnable = 1 if cfg.sdr_rf_notch else 0
			reason |= u32(sdr.ReasonForUpdateT.Rsp1a_RfNotchControl)
			hw.cur_rf_notch = cfg.sdr_rf_notch
		}
		if cfg.sdr_dab_notch != hw.cur_dab_notch {
			dp.rsp1aParams.rfDabNotchEnable = 1 if cfg.sdr_dab_notch else 0
			reason |= u32(sdr.ReasonForUpdateT.Rsp1a_RfDabNotchControl)
			hw.cur_dab_notch = cfg.sdr_dab_notch
		}
	}

	if reason != 0 || ext1 != 0 {
		err := sdr.sdrplay_api_Update(
			hw.dev.dev,
			hw.dev.tuner,
			sdr.ReasonForUpdateT(reason),
			sdr.ReasonForUpdateExtension1T(ext1),
		)
		if err != .Success {
			fmt.eprintfln("[SDRplay] Update failed (%s), restarting the stream", sdr.error_string(err))
			sdr_hardware_stop(hw)
			sdr_hardware_start(hw, cfg)
			return true
		} else if (reason & u32(sdr.ReasonForUpdateT.Tuner_Frf)) != 0 {
			// Old queued samples belong to the previous LO.
			w := sync.atomic_load_explicit(&hw.write_idx, .Acquire)
			sync.atomic_store_explicit(&hw.read_idx, w, .Release)
		}
	}
	return false
}

// Pop up to max_samples complex128 samples from the 6 MSPS lock-free ring buffer
sdr_hardware_read_complex128 :: proc(hw: ^SDR_Hardware, dst: []complex128) -> (int, bool) {
	w := sync.atomic_load_explicit(&hw.write_idx, .Acquire)
	r := sync.atomic_load_explicit(&hw.read_idx, .Relaxed)
	avail := int(w - r)
	if avail <= 0 || len(dst) == 0 {
		return 0, false
	}
	n := min(avail, len(dst))
	// Scale 14-bit/16-bit signed ADC samples directly into normalized f64 [-1.0, +1.0]
	inv_scale :: 1.0 / 32768.0
	for i in 0 ..< n {
		idx := (r + u64(i)) & SDR_RING_MASK
		// Stop before a discontinuity. The next read starts a new epoch.
		if i > 0 && hw.gap_before[idx] {
			n = i
			break
		}
		dst[i] = complex(f64(hw.ring_i[idx]) * inv_scale, f64(hw.ring_q[idx]) * inv_scale)
	}
	gap := hw.gap_before[r & SDR_RING_MASK]
	sync.atomic_store_explicit(&hw.read_idx, r + u64(n), .Release)
	return n, gap
}

// ---------------------------------------------------------------------------
// High-Fidelity Multi-Station HF CW Band Simulator (complex128 at 240 kSPS)
// Includes worldwide + Portuguese CW stations with Maidenhead Grid Squares
// AND ultra-weak sub-noise-floor DX stations (-9 dB, -14 dB, -17 dB in 2.5 kHz)!
// ---------------------------------------------------------------------------

NUM_SIM_STATIONS :: 10

Sim_CW_Station :: struct {
	rel_pos:       f64,    // Relative position inside [cw_start_hz, cw_end_hz] (0.0 .. 1.0)
	wpm:           f64,
	snr_2500_db:   f64,    // True SNR in 2500 Hz SSB reference bandwidth (negative = sub-noise!)
	qsb_rate_hz:   f64,    // Ionospheric fading speed (Hz)
	qsb_depth:     f64,    // 0..0.5
	message:       string,

	// Runtime synthesis state
	nco:           Complex_NCO,
	qsb_phase:     f64,
	env:           f64,
	key_state:     bool,
	bit_stream:    [2048]u8, // 1 = key down for 1 dit unit, 0 = key up for 1 dit unit
	bit_len:       int,
	bit_pos:       int,
	dit_timer:     f64,
}

HF_CW_Simulator :: struct {
	stations:      [NUM_SIM_STATIONS]Sim_CW_Station,
	noise_sigma:   f64,    // Complex Gaussian noise sigma per I/Q component
	qrn_countdown: int,    // Simulated atmospheric static crash interval
	rng_state:     u64,    // Fast xorshift64* + Box-Muller in f64
}

sim_compile_message_bits :: proc(st: ^Sim_CW_Station) {
	pos := 0
	push_bits :: proc(st: ^Sim_CW_Station, pos: ^int, val: u8, count: int) {
		for _ in 0 ..< count {
			if pos^ < len(st.bit_stream) {
				st.bit_stream[pos^] = val
				pos^ += 1
			}
		}
	}

	for i in 0 ..< len(st.message) {
		ch := st.message[i]
		if ch == ' ' {
			// Word space: add 4 more units (total 7 with trailing char space)
			push_bits(st, &pos, 0, 4)
			continue
		}
		code := char_to_morse(ch)
		if len(code) == 0 {
			continue
		}
		for k in 0 ..< len(code) {
			if code[k] == '.' {
				push_bits(st, &pos, 1, 1)
			} else {
				push_bits(st, &pos, 1, 3)
			}
			// Intra-character space (1 unit)
			if k < len(code) - 1 {
				push_bits(st, &pos, 0, 1)
			}
		}
		// Inter-character space (3 units)
		push_bits(st, &pos, 0, 3)
	}
	// Pause before repeating message
	push_bits(st, &pos, 0, 10)
	st.bit_len = max(pos, 1)
	st.bit_pos = 0
}

sim_next_u64 :: proc(sim: ^HF_CW_Simulator) -> u64 {
	x := sim.rng_state
	x ~= x >> 12
	x ~= x << 25
	x ~= x >> 27
	sim.rng_state = x
	return x * 2685821657736338717
}

sim_gaussian_pair :: proc(sim: ^HF_CW_Simulator) -> (g1, g2: f64) {
	// Box-Muller transform in f64
	inv_max :: 1.0 / 9007199254740992.0 // 2^-53
	u1 := max(f64(sim_next_u64(sim) >> 11) * inv_max, 1e-15)
	u2 := f64(sim_next_u64(sim) >> 11) * inv_max
	r := math.sqrt(-2.0 * math.ln(u1))
	theta := 2.0 * math.PI * u2
	return r * math.cos(theta), r * math.sin(theta)
}

cw_simulator_init :: proc() -> HF_CW_Simulator {
	sim := HF_CW_Simulator {
		// Calibrate noise floor so 240 kHz broadband thermal floor sits around -98 dBFS/bin
		noise_sigma   = 0.008,
		qrn_countdown = 120_000,
		rng_state     = 0xC0DE_285E_1944_158F,
	}

	// 10 Realistic Worldwide & Portuguese Amateur CW Stations spanning strong -> sub-noise-floor DX!
	specs := [NUM_SIM_STATIONS]Sim_CW_Station {
		// 0: Local Portuguese Station (Lisbon)
		{ rel_pos = 0.09, wpm = 20.0, snr_2500_db = +14.0, qsb_rate_hz = 0.05, qsb_depth = 0.08,
		  message = "CQ CQ DE CT1POR CT1POR IM58KR LISBON PORTUGAL K " },
		// 1: Transatlantic USA East Coast (New York / ARRL W1AW)
		{ rel_pos = 0.21, wpm = 22.0, snr_2500_db = +6.5, qsb_rate_hz = 0.11, qsb_depth = 0.18,
		  message = "CQ DX DE W1AW W1AW FN31 NEW YORK QTH FN31 K " },
		// 2: Germany (Berlin)
		{ rel_pos = 0.32, wpm = 24.0, snr_2500_db = +9.0, qsb_rate_hz = 0.08, qsb_depth = 0.12,
		  message = "CQ CQ DE DL3KWR DL3KWR JO62QM BERLIN K " },
		// 3: Portuguese Madeira Island Beacon
		{ rel_pos = 0.41, wpm = 17.0, snr_2500_db = +4.5, qsb_rate_hz = 0.09, qsb_depth = 0.15,
		  message = "VVV DE CS3B CS3B IM12 MADEIRA BEACON K " },
		// 4: Default tuned station — Brazil (Rio de Janeiro) clear CW right near center!
		{ rel_pos = 0.45, wpm = 19.0, snr_2500_db = +7.5, qsb_rate_hz = 0.07, qsb_depth = 0.14,
		  message = "CQ DX DE PY1AA PY1AA GG87 RIO BRAZIL K " },
		// 5: United Kingdom (London)
		{ rel_pos = 0.56, wpm = 21.0, snr_2500_db = +10.0, qsb_rate_hz = 0.06, qsb_depth = 0.10,
		  message = "CQ CQ DE G3LDI G3LDI IO91 LONDON K " },
		// 6: Portuguese Azores Islands
		{ rel_pos = 0.65, wpm = 18.0, snr_2500_db = +2.5, qsb_rate_hz = 0.12, qsb_depth = 0.20,
		  message = "CQ DX DE CU2DX CU2DX HM58 AZORES PT K " },
		// 7: SUB-NOISE WEAK DX — Tokyo, Japan (-9 dB in 2.5 kHz!)
		{ rel_pos = 0.74, wpm = 18.0, snr_2500_db = -9.0, qsb_rate_hz = 0.08, qsb_depth = 0.12,
		  message = "CQ DX DE JA1XYZ JA1XYZ PM95 TOKYO JAPAN K " },
		// 8: DEEP SUB-NOISE ANTIPODAL DX — Sydney, Australia (-14 dB in 2.5 kHz!)
		{ rel_pos = 0.84, wpm = 16.0, snr_2500_db = -14.0, qsb_rate_hz = 0.06, qsb_depth = 0.10,
		  message = "CQ DX DE VK2CW VK2CW QF56 SYDNEY K " },
		// 9: ULTRA-DEEP SUB-NOISE DX — Cape Town, South Africa (-16.5 dB in 2.5 kHz!)
		{ rel_pos = 0.92, wpm = 15.0, snr_2500_db = -16.5, qsb_rate_hz = 0.05, qsb_depth = 0.08,
		  message = "CQ DX DE ZS1CW ZS1CW JF96 CAPE TOWN K " },
	}

	for i in 0 ..< NUM_SIM_STATIONS {
		sim.stations[i] = specs[i]
		sim_compile_message_bits(&sim.stations[i])
		// Stagger starting bit position so stations don't key identically
		sim.stations[i].bit_pos = (i * 19) % sim.stations[i].bit_len
		sim.stations[i].key_state = sim.stations[i].bit_stream[sim.stations[i].bit_pos] != 0
		sim.stations[i].qsb_phase = f64(i) * 0.73
	}
	return sim
}

// Synthesize a block of complex128 IQ samples at BAND_IQ_RATE_HZ (240,000 Hz)
cw_simulator_generate :: proc(sim: ^HF_CW_Simulator, band: CW_Band, center_hz: f64, out: []complex128) {
	fs :: BAND_IQ_RATE_HZ
	dt :: 1.0 / fs
	sigma := sim.noise_sigma

	// Broadband complex noise power = 2 * sigma^2 across 240,000 Hz.
	// Noise power inside a 2,500 Hz reference bandwidth = 2 * sigma^2 * (2500 / 240000).
	// For a CW carrier with amplitude A (complex power A^2):
	//   SNR_2500_lin = A^2 / (2 * sigma^2 * 2500 / fs)
	//   => A = sqrt(SNR_2500_lin * 2 * sigma^2 * (2500 / fs))
	noise_p_2500 := 2.0 * sigma * sigma * (2500.0 / fs)

	// Update station frequencies for the active amateur CW band
	cw_span := band.cw_end_hz - band.cw_start_hz
	amps: [NUM_SIM_STATIONS]f64
	for s in 0 ..< NUM_SIM_STATIONS {
		f_st := band.cw_start_hz + sim.stations[s].rel_pos * cw_span
		off_hz := f_st - center_hz
		nco_set_freq(&sim.stations[s].nco, off_hz, fs)
		snr_lin := math.pow(10.0, sim.stations[s].snr_2500_db / 10.0)
		amps[s] = math.sqrt(snr_lin * noise_p_2500) if math.abs(off_hz) < fs/2 else 0
	}

	// Fill with complex white Gaussian thermal noise (+ occasional QRN static spikes)
	for i in 0 ..< len(out) {
		gi, gq := sim_gaussian_pair(sim)
		sample := complex(gi * sigma, gq * sigma)

		sim.qrn_countdown -= 1
		if sim.qrn_countdown <= 0 {
			// Brief atmospheric lightning static impulse (tests Impulse Noise Blanker!)
			sim.qrn_countdown = 160_000 + int(sim_next_u64(sim) % 240_000)
			sample += complex(gi * sigma * 9.0, gq * sigma * 9.0)
		}
		out[i] = sample
	}

	// Smooth 5 ms raised-cosine-like key shaping coefficient at 240 kHz
	a_env := 1.0 - math.exp(-dt / 0.0045)

	// Mix all 10 CW stations into the complex128 baseband IQ stream
	for s in 0 ..< NUM_SIM_STATIONS {
		st := &sim.stations[s]
		dit_sec := 1.2 / st.wpm
		amp := amps[s]
		qsb_inc := 2.0 * math.PI * st.qsb_rate_hz * dt

		for i in 0 ..< len(out) {
			st.dit_timer += dt
			if st.dit_timer >= dit_sec {
				st.dit_timer -= dit_sec
				st.bit_pos = (st.bit_pos + 1) % st.bit_len
				st.key_state = st.bit_stream[st.bit_pos] != 0
			}

			target := 1.0 if st.key_state else 0.0
			st.env += a_env * (target - st.env)

			st.qsb_phase += qsb_inc
			if st.qsb_phase > 2.0 * math.PI {
				st.qsb_phase -= 2.0 * math.PI
			}
			qsb := 1.0 - st.qsb_depth * (0.5 + 0.5 * math.sin(st.qsb_phase))

			osc := nco_next(&st.nco)
			gain := amp * st.env * qsb
			out[i] += complex(real(osc) * gain, imag(osc) * gain)
		}
	}
}
