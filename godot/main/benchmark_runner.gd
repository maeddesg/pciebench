# SPDX-License-Identifier: GPL-3.0-or-later
extends Node
class_name BenchmarkRunner
## Ablaufsteuerung. Je Stufe: Daten erzeugen -> je Modus (A-optimiert / A-naiv) Warm-up +
## Messung -> Kontrolle (static) ueber GPU-Timestamps. Verdict pro Modus aus Teilzeiten
## (CPU-Kopie / PCIe / Rendering), ohne "PCIe-Proxy"-Label. Am Ende pciebench-Referenz.

var _grass: GrassSection
var _link: PcieLinkMonitor
var _hud
var _camera

var current := {
	"phase": "init", "section": "", "stage_mib": 0, "bytes": 0, "mode": "",
	"fps": 0.0, "frametime_ms": 0.0, "bandwidth_gbs": 0.0,
	"set_index": 0, "cpu_set_ms": 0.0, "gpu_ms": 0.0,
}
var results := {}
var finished := false

const MODE_SPECS := [["A-optimiert", true], ["A-naiv", false]]

func configure(grass: GrassSection, link: PcieLinkMonitor, hud, camera) -> void:
	_grass = grass
	_link = link
	_hud = hud
	_camera = camera

func start() -> void:
	_run()

func _vp() -> RID:
	return get_viewport().get_viewport_rid()

func _run() -> void:
	for i in 3:
		await get_tree().process_frame
	if not _grass.layout_ok():
		current["phase"] = "FEHLER: MultiMesh-Layout nicht verifiziert — Abbruch"
		push_error("Abbruch: MultiMesh-Layout nicht verifiziert.")
		print("SUMMARY FEHLER: Layout nicht verifiziert")
		return
	if Config.screenshot_mode:
		await _run_screenshots()
	else:
		await _run_measurement()

# ---------------------------------------------------------------- Messung
func _run_measurement() -> void:
	current["phase"] = "VSync-/Takt-Probe …"
	var vprobe := await _probe_vsync()
	current["phase"] = "CPU-memcpy-Referenz …"
	var memref := _cpu_memcpy_ref(64 * Config.MIB)
	var theo_gbs: float = Config.theoretical_link_gbs(_link.baseline.get("speed_gts", 0.0), int(_link.baseline.get("width", 0)))

	results = {
		"tool": "pciebench-godot",
		"version": "0.2-prototype-wiese",
		"timestamp": Time.get_datetime_string_from_system(),
		"godot": Engine.get_version_info()["string"],
		"method": "MultiMesh.buffer pro Frame; Instanzzahl ~ N. Modi: A-optimiert (+MultiMesh.custom_aabb), A-naiv (ohne).",
		"source_notes": {
			"aabb": "mesh_storage.cpp:2194 _multimesh_re_create_aabb nur wenn custom_aabb==AABB() -> A-naiv teuer.",
			"upload_path": "rendering_device.cpp:1201 memcpy in Host-Staging + GPU-Copy; kein BAR-Direktschreiben (storage buffer, kein DYNAMIC_PERSISTENT).",
			"gpu_timestamps": "renderer_viewport.cpp capture_timestamp nur um _draw_viewport -> Upload-Transfer NICHT im Messfenster.",
		},
		"gb_unit": "GB/s = 1e9 B/s (wie pciebench)",
		"bytes_per_instance": Config.BYTES_PER_INSTANCE,
		"data_sets": Config.data_sets,
		"warmup_s": Config.warmup_s,
		"measure_s": Config.measure_s,
		"staging_buffer": {
			"max_size_mb": ProjectSettings.get_setting("rendering/rendering_device/staging_buffer/max_size_mb"),
			"block_size_kb": ProjectSettings.get_setting("rendering/rendering_device/staging_buffer/block_size_kb"),
		},
		"vsync_probe": vprobe,
		"cpu_memcpy_ref": memref,
		"link_max": _link.max_caps,
		"link_baseline": _link.baseline,
		"link_baseline_below_max": _link.baseline_below_max(),
		"link_theoretical_gbs": theo_gbs,
		"stages": [],
	}

	for mib in Config.stages:
		var stage_res := await _run_stage(mib, theo_gbs, vprobe)
		results["stages"].append(stage_res)

	if Config.run_reference:
		current["phase"] = "pciebench Referenz (h2d) laeuft …"
		await get_tree().process_frame
		await get_tree().process_frame
		var ref: Dictionary = PciebenchReference.run_h2d()
		results["reference_pciebench"] = ref
		_check_reference(ref)

	results["link_events"] = _link.events
	results["link_final"] = _link.current

	var path := ResultsWriter.save(results)
	results["saved_to"] = path
	finished = true
	current["phase"] = "fertig"
	_print_summary(path)

	if Config.quick or Config.auto_quit:
		await _wait(2.5)
		get_tree().quit()

func _run_stage(mib: int, theo_gbs: float, vprobe: Dictionary) -> Dictionary:
	_grass.free_stage()
	current["section"] = _grass.section_title()
	current["stage_mib"] = mib

	current["phase"] = "Stufe %d MiB: Daten erzeugen" % mib
	_link.context = {"section": _grass.section_title(), "stage_mib": mib, "phase": "build"}
	var info: Dictionary = await _grass.build_stage_async(mib, func(_p): pass)
	var bytes: int = info["bytes"]
	current["bytes"] = bytes

	var theo_dma_ms := 0.0
	if theo_gbs > 0.0:
		theo_dma_ms = float(bytes) / (theo_gbs * 1e9) * 1000.0

	var modes := {}
	for spec in MODE_SPECS:
		var mname: String = spec[0]
		_grass.set_mode_optimized(spec[1])
		current["mode"] = mname
		_link.context["phase"] = "warmup_" + mname
		current["phase"] = "Stufe %d MiB / %s: Warm-up" % [mib, mname]
		await _upload_loop(Config.warmup_s, null)
		_link.context["phase"] = "measure_" + mname
		current["phase"] = "Stufe %d MiB / %s: Messung" % [mib, mname]
		var m := BandwidthMeter.new()
		m.begin(bytes)
		await _upload_loop(Config.measure_s, m)
		modes[mname] = m.result()

	# Kontrolle (static, Modus optimiert) -> reine Render-GPU-Zeit via Timestamps
	_grass.set_mode_optimized(true)
	_grass.hold_static()
	_link.context["phase"] = "measure_static"
	current["phase"] = "Stufe %d MiB: Kontrolle (static, GPU-Timestamps)" % mib
	await get_tree().process_frame
	var st := BandwidthMeter.new()
	st.begin(bytes)
	await _static_loop(Config.measure_s, st)
	var static_res := st.result()
	var static_gpu_ms: float = static_res["render_gpu_ms_mean"]

	# Ableitungen + Verdict je Modus
	for mname in modes.keys():
		var r: Dictionary = modes[mname]
		var cpu_copy_gbs := 0.0
		if r["cpu_set_ms_mean"] > 0.0:
			cpu_copy_gbs = float(bytes) / (r["cpu_set_ms_mean"] / 1000.0) / Config.GB
		r["cpu_copy_gbs"] = cpu_copy_gbs
		r["bw_wall_gbs"] = r["bandwidth_gbs"]
		r["bw_wall_vsync_capped"] = r["fps_mean"] >= float(vprobe["max_fps"]) * 0.92
		r["verdict"] = _mode_verdict(r, theo_dma_ms, static_gpu_ms)

	_grass.free_stage()
	return {
		"stage_mib": mib,
		"instance_count": info["instance_count"],
		"bytes": bytes,
		"gen_ms": info["gen_ms"],
		"theoretical_dma_ms": theo_dma_ms,
		"static_control": {
			"render_gpu_ms_mean": static_gpu_ms,
			"render_cpu_ms_mean": static_res["render_cpu_ms_mean"],
			"fps_mean": static_res["fps_mean"],
			"frametime_ms_mean": static_res["frametime_ms_mean"],
		},
		"modes": modes,
	}

func _mode_verdict(r: Dictionary, theo_dma_ms: float, static_gpu_ms: float) -> Dictionary:
	var cpu_set: float = r["cpu_set_ms_mean"]
	var gpu: float = r["render_gpu_ms_mean"]
	var frame: float = r["frametime_ms_mean"]
	# Was dominiert die FRAMEZEIT (nur zwischen CPU-set_buffer und Render-Pass unterscheidbar).
	var dominant := "gemischt"
	if cpu_set >= 0.5 * frame and cpu_set >= gpu:
		dominant = "set_buffer (CPU)"
	elif gpu >= 0.5 * frame:
		dominant = "Render-Pass (GPU)"
	var pcie_note := ""
	if theo_dma_ms > 0.0:
		pcie_note = "set_buffer %.2f ms vs. rechnerische DMA-Zeit %.2f ms (nur Vergleich, kein Beweis)." % [cpu_set, theo_dma_ms]
	return {
		"frame_ms": frame,
		"cpu_set_ms": cpu_set,
		"viewport_gpu_ms": gpu,
		"theoretical_dma_ms": theo_dma_ms,
		"dominant_frame_cost": dominant,
		# GPU-Upload-Zeit ist NICHT gemessen (Viewport-Timestamps umfassen nur Render-Passes).
		"gpu_upload_measured": false,
		"gpu_upload_note": "Viewport-Timestamps (renderer_viewport.cpp capture_timestamp um _draw_viewport) umfassen nur Render-Passes; Godots Upload-Transfer liegt ausserhalb -> GPU-Upload-Zeit nicht gemessen.",
		"source_mechanism": "rendering_device.cpp _buffer_update: memcpy in Host-Staging (Z.1201) + separate GPU-Copy; kein DYNAMIC_PERSISTENT/BAR-Direktschreiben. set_buffer-CPU-Zeit ist somit eine RAM-Kopie; die PCIe-DMA ist die asynchrone GPU-Copy.",
		"verdict": "unklar: CPU-Kopie in Host-Staging (Quellcode-belegt) vs. ob PCIe die Framezeit begrenzt — per --link-test klaeren.",
		"pcie_note": pcie_note,
	}

func _upload_loop(dur: float, meter) -> void:
	var vp := _vp()
	var t_end := Time.get_ticks_usec() + int(dur * 1_000_000.0)
	var prev := Time.get_ticks_usec()
	while Time.get_ticks_usec() < t_end:
		var cpu_set := _grass.upload_frame()
		await get_tree().process_frame
		var now := Time.get_ticks_usec()
		var dt := float(now - prev) / 1_000_000.0
		prev = now
		var rgpu := RenderingServer.viewport_get_measured_render_time_gpu(vp)
		var rcpu := RenderingServer.viewport_get_measured_render_time_cpu(vp)
		if meter != null:
			meter.add(dt, cpu_set, rcpu, rgpu)
		current["set_index"] = _grass.current_set_index()
		current["cpu_set_ms"] = cpu_set
		current["gpu_ms"] = rgpu
		current["frametime_ms"] = dt * 1000.0
		current["fps"] = (1.0 / dt) if dt > 0.0 else 0.0
		current["bandwidth_gbs"] = float(current["bytes"]) * current["fps"] / Config.GB

func _static_loop(dur: float, meter) -> void:
	var vp := _vp()
	var t_end := Time.get_ticks_usec() + int(dur * 1_000_000.0)
	var prev := Time.get_ticks_usec()
	while Time.get_ticks_usec() < t_end:
		await get_tree().process_frame
		var now := Time.get_ticks_usec()
		var dt := float(now - prev) / 1_000_000.0
		prev = now
		var rgpu := RenderingServer.viewport_get_measured_render_time_gpu(vp)
		var rcpu := RenderingServer.viewport_get_measured_render_time_cpu(vp)
		if meter != null:
			meter.add(dt, 0.0, rcpu, rgpu)
		current["frametime_ms"] = dt * 1000.0
		current["fps"] = (1.0 / dt) if dt > 0.0 else 0.0

# ---------------------------------------------------------------- VSync-/CPU-Proben
func _probe_vsync() -> Dictionary:
	# minimale Last -> maximal erreichbare FPS. Zeigt, ob der Compositor (KWin) trotz
	# vsync_mode=disabled auf die Bildwiederholrate deckelt.
	var prev := Time.get_ticks_usec()
	var dts := PackedFloat64Array()
	var t_end := Time.get_ticks_usec() + 800_000
	# erste Frames verwerfen
	for i in 5:
		await get_tree().process_frame
		prev = Time.get_ticks_usec()
	while Time.get_ticks_usec() < t_end:
		await get_tree().process_frame
		var now := Time.get_ticks_usec()
		dts.append(float(now - prev) / 1_000_000.0)
		prev = now
	var med := 0.0
	if dts.size() > 0:
		dts.sort()
		med = dts[dts.size() / 2]
	var fps := (1.0 / med) if med > 0.0 else 0.0
	return {
		"vsync_setting": DisplayServer.window_get_vsync_mode(),
		"median_frame_ms": med * 1000.0,
		"max_fps": fps,
		"likely_compositor_capped": fps < 160.0,
	}

func _cpu_memcpy_ref(bytes: int) -> Dictionary:
	# Faire CPU-Kopie-Obergrenze. Hinweis: GDScript hat kein memcpy in einen vorab
	# belegten Packed-Puffer; duplicate() ist Copy-on-Write, daher Kopie per Schreibzugriff
	# erzwingen. Median ueber mehrere Laeufe, der Allokator verwendet den freigegebenen
	# Block warm wieder -> nahe an reiner Kopierbandbreite.
	var n := bytes / 4
	var src := PackedFloat32Array()
	src.resize(n)  # resize initialisiert mit 0 -> Seiten werden angefasst
	var sink: PackedFloat32Array
	var times := PackedFloat64Array()
	for i in 15:
		var t0 := Time.get_ticks_usec()
		sink = src.duplicate()
		sink[0] = sink[0] + 1.0
		times.append(float(Time.get_ticks_usec() - t0) / 1000.0)
	times.sort()
	var med: float = times[times.size() / 2]
	var gbs := 0.0
	if med > 0.0:
		gbs = float(bytes) / (med / 1000.0) / Config.GB
	return {
		"bytes": bytes,
		"median_ms": med,
		"gbs": gbs,
		"note": "duplicate()+forcierte Kopie (CoW), warm; kein echtes memcpy in vorbelegten Puffer in GDScript moeglich.",
	}

func _check_reference(ref: Dictionary) -> void:
	if not ref.get("ok", false):
		return
	var h: Dictionary = ref.get("h2d", {})
	var refbw: float = h.get("mean_gbs", 0.0)
	if refbw <= 0.0:
		return
	for s in results["stages"]:
		for mname in s["modes"].keys():
			var r: Dictionary = s["modes"][mname]
			var val: float = maxf(r["bw_wall_gbs"], r["cpu_copy_gbs"])
			if val > refbw * 1.02:
				r["verdict"]["WARNUNG"] = "Wert %.2f GB/s ueber DMA-Referenz %.2f GB/s — unplausibel, pruefen." % [val, refbw]

# ---------------------------------------------------------------- Screenshots
func _run_screenshots() -> void:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(Config.SCREENSHOT_DIR))
	for mib in Config.stages:
		current["section"] = _grass.section_title()
		current["stage_mib"] = mib
		current["phase"] = "Screenshot Stufe %d MiB" % mib
		_link.context = {"section": _grass.section_title(), "stage_mib": mib, "phase": "screenshot"}
		var info: Dictionary = await _grass.build_stage_async(mib, func(_p): pass)
		current["bytes"] = info["bytes"]
		for f in 10:
			_grass.upload_frame()
			current["set_index"] = _grass.current_set_index()
			await get_tree().process_frame
		await _capture("%s/wiese_%04dMiB_a.png" % [Config.SCREENSHOT_DIR, mib])
		_grass.upload_frame()
		current["set_index"] = _grass.current_set_index()
		await get_tree().process_frame
		await _capture("%s/wiese_%04dMiB_b.png" % [Config.SCREENSHOT_DIR, mib])
		_grass.free_stage()
	finished = true
	current["phase"] = "Screenshots fertig"
	print("SUMMARY Screenshots gespeichert nach ", ProjectSettings.globalize_path(Config.SCREENSHOT_DIR))
	await _wait(0.3)
	get_tree().quit()

func _capture(path: String) -> void:
	await RenderingServer.frame_post_draw
	var img := get_viewport().get_texture().get_image()
	var abs_path := ProjectSettings.globalize_path(path)
	var err := img.save_png(abs_path)
	print("SHOT %s (err=%d, %dx%d)" % [abs_path, err, img.get_width(), img.get_height()])

# ---------------------------------------------------------------- Helfer
func _wait(sec: float) -> void:
	var t_end := Time.get_ticks_usec() + int(sec * 1_000_000.0)
	while Time.get_ticks_usec() < t_end:
		await get_tree().process_frame

func _print_summary(path: String) -> void:
	print("==================== SUMMARY ====================")
	print("Godot: ", Engine.get_version_info()["string"])
	var v: Dictionary = results["vsync_probe"]
	print("VSync-Probe: max %.0f FPS (%.2f ms/Frame) | Compositor-Deckel wahrscheinlich: %s" % [v["max_fps"], v["median_frame_ms"], str(v["likely_compositor_capped"])])
	var mr: Dictionary = results["cpu_memcpy_ref"]
	print("CPU-memcpy-Referenz (64 MiB): %.2f ms -> %.2f GB/s (%s)" % [mr["median_ms"], mr["gbs"], mr["note"]])
	print("Link Baseline: ", _link.baseline, " max: ", _link.max_caps, " theoretisch %.2f GB/s" % results["link_theoretical_gbs"])
	for s in results["stages"]:
		print("--- Stufe %d MiB | %s Instanzen | gen %.0f ms | rechn. DMA %.2f ms | static-GPU %.2f ms" % [
			s["stage_mib"], str(s["instance_count"]), s["gen_ms"], s["theoretical_dma_ms"], s["static_control"]["render_gpu_ms_mean"]])
		for mname in s["modes"].keys():
			var r: Dictionary = s["modes"][mname]
			print("    %-12s wall %.2f GB/s%s | cpu-copy %.2f GB/s | FPS %.1f | set_buffer %.2f ms | viewport-GPU %.2f ms | dominiert: %s" % [
				mname, r["bw_wall_gbs"], (" [vsync-capped]" if r["bw_wall_vsync_capped"] else ""),
				r["cpu_copy_gbs"], r["fps_mean"], r["cpu_set_ms_mean"], r["render_gpu_ms_mean"], r["verdict"]["dominant_frame_cost"]])
			print("        Verdict: ", r["verdict"]["verdict"])
			if r["verdict"].has("WARNUNG"):
				print("        WARNUNG: ", r["verdict"]["WARNUNG"])
	if results.has("reference_pciebench"):
		var ref: Dictionary = results["reference_pciebench"]
		if ref.get("ok", false):
			print("Referenz pciebench h2d: %.2f GB/s (mean), theoretisch %.2f GB/s" % [
				float(ref.get("h2d", {}).get("mean_gbs", 0.0)), float(ref.get("h2d", {}).get("theoretical_gbs", 0.0))])
		else:
			print("Referenz pciebench: FEHLER ", ref.get("error", "?"))
	print("Link-Events (Downgrades unter Baseline): ", results.get("link_events", []).size())
	print("JSON: ", path)
	print("=================================================")
