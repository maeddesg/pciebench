# SPDX-License-Identifier: GPL-3.0-or-later
extends Node3D
class_name GrassSection
## Abschnitt 1 "Wiese": sehr viele Grashalme als MultiMesh.
## Pro Frame wird der komplette Instanz-Buffer (Position, Biegung/Hoehe, Farbe) neu
## hochgeladen (Upload-Weg A). Instanzzahl skaliert mit N (Stufen A).

const FIELD_M := 140.0
const FLOATS_PER_INSTANCE := 20   # 12 Transform + 4 Farbe + 4 Custom

var _mmi: MultiMeshInstance3D
var _mm: MultiMesh
var _sets: Array[PackedFloat32Array] = []
var _instance_count := 0
var _set_index := 0
var _rng := RandomNumberGenerator.new()
var _layout_ok := false
var gen_progress := 0.0
var _mode_optimized := true

func section_title() -> String:
	return "Wiese"

func field_aabb() -> AABB:
	return AABB(Vector3(-FIELD_M, -4.0, -FIELD_M), Vector3(FIELD_M * 2.0, 30.0, FIELD_M * 2.0))

## A-optimiert: feste MultiMesh.custom_aabb -> Server rechnet die AABB NICHT je Buffer-Set
## ueber alle Instanzen neu. A-naiv: keine custom_aabb -> teure Neuberechnung.
func set_mode_optimized(on: bool) -> void:
	_mode_optimized = on
	if _mm:
		_mm.custom_aabb = field_aabb() if on else AABB()

func mode_name() -> String:
	return "A-optimiert" if _mode_optimized else "A-naiv"

func layout_ok() -> bool:
	return _layout_ok

func setup(_root: Node3D) -> void:
	_mm = MultiMesh.new()
	_mm.transform_format = MultiMesh.TRANSFORM_3D
	_mm.use_colors = true
	_mm.use_custom_data = true
	_mm.mesh = _build_blade_mesh()

	_mmi = MultiMeshInstance3D.new()
	_mmi.multimesh = _mm
	var mat := ShaderMaterial.new()
	mat.shader = load("res://shaders/grass.gdshader")
	_mmi.material_override = mat
	# Gross genug, dass der Feldumfang nie wegge-cullt wird.
	_mmi.custom_aabb = AABB(Vector3(-FIELD_M, -2, -FIELD_M), Vector3(FIELD_M * 2, 20, FIELD_M * 2))
	add_child(_mmi)

	_verify_layout()

# --- Buffer-Packing (row-major 3x4 Transform, dann Farbe, dann Custom) ---
func _write_instance(buf: PackedFloat32Array, o: int, cs: float, sn: float, h: float,
		px: float, pz: float, cr: float, cg: float, cb: float, phase: float) -> void:
	# Basis = Rotation um Y (yaw) mit Spalte Y um h skaliert -> Zeilen des 3x3:
	# row0 = (cos, 0, sin), row1 = (0, h, 0), row2 = (-sin, 0, cos)
	buf[o + 0] = cs
	buf[o + 1] = 0.0
	buf[o + 2] = sn
	buf[o + 3] = px
	buf[o + 4] = 0.0
	buf[o + 5] = h
	buf[o + 6] = 0.0
	buf[o + 7] = 0.0
	buf[o + 8] = -sn
	buf[o + 9] = 0.0
	buf[o + 10] = cs
	buf[o + 11] = pz
	buf[o + 12] = cr
	buf[o + 13] = cg
	buf[o + 14] = cb
	buf[o + 15] = 1.0
	buf[o + 16] = phase   # Wind-Phase
	buf[o + 17] = h       # Hoehe fuer Shader
	buf[o + 18] = 0.0
	buf[o + 19] = 0.0

## Selbsttest: eigenes Packing gegen Godots set_instance_* vergleichen. Kein Raten —
## bei Abweichung Abbruch (Runner prueft layout_ok()).
func _verify_layout() -> void:
	var tmp := MultiMesh.new()
	tmp.transform_format = MultiMesh.TRANSFORM_3D
	tmp.use_colors = true
	tmp.use_custom_data = true
	tmp.mesh = _mm.mesh
	tmp.instance_count = 4
	var mine := PackedFloat32Array()
	mine.resize(4 * FLOATS_PER_INSTANCE)
	var rng := RandomNumberGenerator.new()
	rng.seed = 7
	for i in 4:
		var yaw := rng.randf_range(0.0, TAU)
		var cs := cos(yaw)
		var sn := sin(yaw)
		var h := rng.randf_range(0.5, 1.5)
		var px := rng.randf_range(-5.0, 5.0)
		var pz := rng.randf_range(-5.0, 5.0)
		var cr := rng.randf()
		var cg := rng.randf()
		var cb := rng.randf()
		var phase := rng.randf_range(0.0, TAU)
		_write_instance(mine, i * FLOATS_PER_INSTANCE, cs, sn, h, px, pz, cr, cg, cb, phase)
		# Gegenprobe ueber Transform3D (Basis-Konstruktor nimmt SPALTEN).
		var basis := Basis(Vector3(cs, 0.0, -sn), Vector3(0.0, h, 0.0), Vector3(sn, 0.0, cs))
		var t := Transform3D(basis, Vector3(px, 0.0, pz))
		tmp.set_instance_transform(i, t)
		tmp.set_instance_color(i, Color(cr, cg, cb, 1.0))
		tmp.set_instance_custom_data(i, Color(phase, h, 0.0, 0.0))
	var ref := tmp.buffer
	_layout_ok = ref.size() == mine.size()
	if _layout_ok:
		for k in mine.size():
			if absf(ref[k] - mine[k]) > 0.001:
				_layout_ok = false
				push_error("Layout-Mismatch idx %d: ref=%f mine=%f" % [k, ref[k], mine[k]])
				break
	if _layout_ok:
		print("LAYOUT ok: MultiMesh 3D+Farbe+Custom = %d floats/Instanz" % FLOATS_PER_INSTANCE)
	else:
		push_error("MultiMesh-Bufferlayout nicht wie erwartet — Abbruch, kein Raten.")
		print("LAYOUT ref=", ref)
		print("LAYOUT mine=", mine)

func build_stage_async(stage_mib: int, progress_cb: Callable) -> Dictionary:
	free_stage()
	gen_progress = 0.0
	var target_bytes := stage_mib * Config.MIB
	_instance_count = int(target_bytes / Config.BYTES_PER_INSTANCE)
	var actual_bytes := _instance_count * Config.BYTES_PER_INSTANCE
	var floats := _instance_count * FLOATS_PER_INSTANCE
	var gen_usec := 0

	var base := PackedFloat32Array()
	base.resize(floats)
	_rng.seed = 918273
	var half := FIELD_M * 0.5
	var i := 0
	var chunk := 250000
	while i < _instance_count:
		var t0 := Time.get_ticks_usec()
		var upto: int = mini(i + chunk, _instance_count)
		while i < upto:
			var o := i * FLOATS_PER_INSTANCE
			var yaw := _rng.randf_range(0.0, TAU)
			var cs := cos(yaw)
			var sn := sin(yaw)
			var h := _rng.randf_range(0.55, 1.35)
			var px := _rng.randf_range(-half, half)
			var pz := _rng.randf_range(-half, half)
			var g := _rng.randf_range(0.35, 0.72)
			var phase := _rng.randf_range(0.0, TAU)
			_write_instance(base, o, cs, sn, h, px, pz, g * 0.45, g, g * 0.22, phase)
			i += 1
		gen_usec += Time.get_ticks_usec() - t0
		gen_progress = float(i) / float(_instance_count) * 0.7
		if progress_cb.is_valid():
			progress_cb.call(gen_progress)
		await Engine.get_main_loop().process_frame

	_sets.clear()
	_sets.append(base)
	# Weitere Saetze: schnelle Kopie + sichtbare Teil-Variation (damit "pro Frame neu"
	# sichtbar ist), Upload-Groesse bleibt identisch N.
	for s in range(1, Config.data_sets):
		var t0b := Time.get_ticks_usec()
		var copy := base.duplicate()
		var limit: int = int(_instance_count * 0.25)
		var tr := 0.15 + 0.5 * float(s)
		var tg := 0.65 - 0.2 * float(s)
		var tb := 0.85 - 0.35 * float(s)
		var j := 0
		while j < limit:
			var o2 := j * FLOATS_PER_INSTANCE
			copy[o2 + 12] = tr
			copy[o2 + 13] = tg
			copy[o2 + 14] = tb
			copy[o2 + 16] = copy[o2 + 16] + float(s) * 1.7
			j += 1
		gen_usec += Time.get_ticks_usec() - t0b
		_sets.append(copy)
		gen_progress = 0.7 + 0.3 * float(s) / float(maxi(1, Config.data_sets - 1))
		if progress_cb.is_valid():
			progress_cb.call(gen_progress)
		await Engine.get_main_loop().process_frame

	_mm.instance_count = _instance_count
	_mm.visible_instance_count = _instance_count
	set_mode_optimized(_mode_optimized)
	_set_index = 0
	_mm.buffer = _sets[0]
	gen_progress = 1.0
	return {
		"instance_count": _instance_count,
		"bytes": actual_bytes,
		"gen_ms": float(gen_usec) / 1000.0,
	}

func upload_frame() -> float:
	_set_index = (_set_index + 1) % _sets.size()
	var t0 := Time.get_ticks_usec()
	_mm.buffer = _sets[_set_index]
	return float(Time.get_ticks_usec() - t0) / 1000.0

func hold_static() -> void:
	_set_index = 0
	_mm.buffer = _sets[0]

func current_set_index() -> int:
	return _set_index

func free_stage() -> void:
	_sets.clear()
	_instance_count = 0
	if _mm:
		_mm.instance_count = 0

func _build_blade_mesh() -> ArrayMesh:
	# Minimaler Halm: 4 Vertices, 2 Dreiecke, sich nach oben verjuengend.
	var w := 0.045
	var verts := PackedVector3Array([
		Vector3(-w, 0.0, 0.0), Vector3(w, 0.0, 0.0),
		Vector3(-w * 0.35, 1.0, 0.0), Vector3(w * 0.35, 1.0, 0.0),
	])
	var normals := PackedVector3Array([
		Vector3(0, 0, 1), Vector3(0, 0, 1), Vector3(0, 0, 1), Vector3(0, 0, 1),
	])
	var idx := PackedInt32Array([0, 2, 1, 1, 2, 3])
	var arr := []
	arr.resize(Mesh.ARRAY_MAX)
	arr[Mesh.ARRAY_VERTEX] = verts
	arr[Mesh.ARRAY_NORMAL] = normals
	arr[Mesh.ARRAY_INDEX] = idx
	var m := ArrayMesh.new()
	m.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
	return m
