# SPDX-License-Identifier: GPL-3.0-or-later
extends Node
class_name UploadDiag
## Diagnose (Punkt 1): Wo steckt die Zeit in set_buffer (21 ms / 64 MiB)?
## Misst je Variante die CPU-Zeit des Set-Aufrufs (Hauptthread) UND die Frame-Zeit
## (Wand, inkl. Render-Thread), jeweils effektive GB/s. Isoliert: Instanz ist unsichtbar,
## damit nur der Upload-/Dirty-Pfad gemessen wird, nicht das Rendering der Halme.

const STRIDE := 20
const MIB := 1024 * 1024

var _root: Node3D
var _mm: MultiMesh
var _mmi: MultiMeshInstance3D
var _src: PackedFloat32Array
var _n := 0
var _bytes := 0
var _sink: PackedFloat32Array
var _aabb := AABB(Vector3(-100, -2, -100), Vector3(200, 24, 200))

func configure(root: Node3D) -> void:
	_root = root

func start() -> void:
	_run()

func _run() -> void:
	for i in 4:
		await get_tree().process_frame
	var mib := 64
	_n = int(mib * MIB / (STRIDE * 4))
	_bytes = _n * STRIDE * 4
	_build()
	_fill()

	print("================ DIAG set_buffer (64 MiB) ================")
	print("thread_model=%s (0=UNSAFE,1=SAFE/sep. Thread,2=SEPARATE)" % str(ProjectSettings.get_setting("rendering/driver/threads/thread_model")))
	print("Instanzen=%d  Bytes=%d (%.1f MiB)  Stride=%d floats" % [_n, _bytes, float(_bytes) / MIB, STRIDE])
	print("%-46s %10s %10s %10s %10s" % ["Variante", "call ms", "call GB/s", "frame ms", "frame GB/s"])

	# A0: echter memcpy (Obergrenze CPU). duplicate() allein ist Copy-on-Write (~0),
	# daher per Schreibzugriff die volle Kopie erzwingen.
	await _variant("A0 memcpy  (duplicate + forcierte Kopie)", func(): _sink = _src.duplicate(); _sink[0] = _sink[0] + 1.0)

	# A1: naiv — MultiMesh.buffer, keine custom_aabb
	_mm.custom_aabb = AABB()
	await _variant("A1 MultiMesh.buffer  (keine custom_aabb)", func(): _mm.buffer = _src)

	# A2: MultiMesh.buffer + MultiMesh.custom_aabb (Resource-Property!)
	_mm.custom_aabb = _aabb
	await _variant("A2 MultiMesh.buffer + MultiMesh.custom_aabb", func(): _mm.buffer = _src)

	# A3: RenderingServer.multimesh_set_buffer direkt, keine custom_aabb
	_mm.custom_aabb = AABB()
	await _variant("A3 RS.multimesh_set_buffer  (keine custom_aabb)", func(): RenderingServer.multimesh_set_buffer(_mm.get_rid(), _src))

	# A4: RS.multimesh_set_buffer direkt + custom_aabb
	_mm.custom_aabb = _aabb
	await _variant("A4 RS.multimesh_set_buffer + custom_aabb", func(): RenderingServer.multimesh_set_buffer(_mm.get_rid(), _src))

	print("=========================================================")
	await _wait(0.2)
	get_tree().quit()

func _build() -> void:
	_mm = MultiMesh.new()
	_mm.transform_format = MultiMesh.TRANSFORM_3D
	_mm.use_colors = true
	_mm.use_custom_data = true
	var q := QuadMesh.new()
	q.size = Vector2(0.05, 1.0)
	_mm.mesh = q
	_mm.instance_count = _n
	_mmi = MultiMeshInstance3D.new()
	_mmi.multimesh = _mm
	_mmi.material_override = StandardMaterial3D.new()
	# Unsichtbar: der Server verarbeitet die Dirty-/AABB-Aktualisierung trotzdem,
	# aber das eigentliche Zeichnen der Halme faellt aus der Messung heraus.
	_mmi.visible = false
	_root.add_child(_mmi)

func _fill() -> void:
	_src = PackedFloat32Array()
	_src.resize(_n * STRIDE)
	var rng := RandomNumberGenerator.new()
	rng.seed = 42
	var half := 70.0
	for i in _n:
		var o := i * STRIDE
		var yaw := rng.randf_range(0.0, TAU)
		var cs := cos(yaw)
		var sn := sin(yaw)
		var h := rng.randf_range(0.6, 1.3)
		_src[o] = cs
		_src[o + 2] = sn
		_src[o + 3] = rng.randf_range(-half, half)
		_src[o + 5] = h
		_src[o + 8] = -sn
		_src[o + 10] = cs
		_src[o + 11] = rng.randf_range(-half, half)
		_src[o + 13] = 0.6
		_src[o + 15] = 1.0
		_src[o + 17] = h

func _variant(vname: String, op: Callable) -> void:
	var vp := _root.get_viewport().get_viewport_rid()
	# Warmup
	for i in 10:
		op.call()
		await get_tree().process_frame
	var iters := 40
	var calls := PackedFloat64Array()
	var frames := PackedFloat64Array()
	var prev := Time.get_ticks_usec()
	for i in iters:
		var t0 := Time.get_ticks_usec()
		op.call()
		var t1 := Time.get_ticks_usec()
		calls.append(float(t1 - t0) / 1000.0)
		await get_tree().process_frame
		var now := Time.get_ticks_usec()
		frames.append(float(now - prev) / 1000.0)
		prev = now
	var cm := _median(calls)
	var fm := _median(frames)
	var call_gbs := (float(_bytes) / (cm / 1000.0) / 1e9) if cm > 0.0 else 0.0
	var frame_gbs := (float(_bytes) / (fm / 1000.0) / 1e9) if fm > 0.0 else 0.0
	print("%-46s %10.2f %10.2f %10.2f %10.2f" % [vname, cm, call_gbs, fm, frame_gbs])

func _median(a: PackedFloat64Array) -> float:
	if a.is_empty():
		return 0.0
	var s := a.duplicate()
	s.sort()
	return s[s.size() / 2]

func _wait(sec: float) -> void:
	var t_end := Time.get_ticks_usec() + int(sec * 1_000_000.0)
	while Time.get_ticks_usec() < t_end:
		await get_tree().process_frame
