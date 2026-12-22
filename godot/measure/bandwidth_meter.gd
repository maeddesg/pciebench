# SPDX-License-Identifier: GPL-3.0-or-later
extends RefCounted
class_name BandwidthMeter
## Sammelt pro Frame: Frametime, CPU-Zeit fuers set_buffer, Render-CPU- und Render-GPU-Zeit.
## Liefert Bandbreite = N x FPS (GB/s = 10^9 B/s), Oe-FPS, Frametime Oe und 1%-Low.

var _bytes_per_frame := 0
var _frames := 0
var _elapsed := 0.0
var _dts: PackedFloat64Array = PackedFloat64Array()
var _cpu_set := 0.0
var _rcpu := 0.0
var _rgpu := 0.0

func begin(bytes_per_frame: int) -> void:
	_bytes_per_frame = bytes_per_frame
	_frames = 0
	_elapsed = 0.0
	_dts = PackedFloat64Array()
	_cpu_set = 0.0
	_rcpu = 0.0
	_rgpu = 0.0

func add(dt: float, cpu_set_ms: float, rcpu_ms: float, rgpu_ms: float) -> void:
	_frames += 1
	_elapsed += dt
	_dts.append(dt)
	_cpu_set += cpu_set_ms
	_rcpu += rcpu_ms
	_rgpu += rgpu_ms

func result() -> Dictionary:
	var fps := 0.0
	var ft_mean := 0.0
	if _frames > 0 and _elapsed > 0.0:
		fps = float(_frames) / _elapsed
		ft_mean = _elapsed / float(_frames) * 1000.0

	var low_ft := 0.0
	var low_fps := 0.0
	if _dts.size() > 0:
		var sorted := _dts.duplicate()
		sorted.sort()
		var idx := int(ceil(float(sorted.size()) * 0.99)) - 1
		idx = clampi(idx, 0, sorted.size() - 1)
		low_ft = sorted[idx] * 1000.0
		if sorted[idx] > 0.0:
			low_fps = 1.0 / sorted[idx]

	return {
		"frames": _frames,
		"fps_mean": fps,
		"frametime_ms_mean": ft_mean,
		"frametime_ms_1pct_low": low_ft,
		"fps_1pct_low": low_fps,
		"bandwidth_gbs": float(_bytes_per_frame) * fps / Config.GB,
		"cpu_set_ms_mean": (_cpu_set / float(_frames)) if _frames > 0 else 0.0,
		"render_cpu_ms_mean": (_rcpu / float(_frames)) if _frames > 0 else 0.0,
		"render_gpu_ms_mean": (_rgpu / float(_frames)) if _frames > 0 else 0.0,
	}
