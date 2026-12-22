# SPDX-License-Identifier: GPL-3.0-or-later
extends Node3D
## Aufbau der Welt + Verdrahtung der Bausteine. Prozedural, keine Fremd-Assets.

var _camera: Camera3D
var _grass: GrassSection
var _link: PcieLinkMonitor
var _hud: Hud
var _runner: BenchmarkRunner
var _t := 0.0
var _freeze_cam := false

func _ready() -> void:
	Config.apply_cli()
	Engine.max_fps = 0
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)

	_build_world()
	# GPU/CPU-Renderzeit-Messung des Viewports aktivieren (Godot misst per Timestamp-Queries).
	RenderingServer.viewport_set_measure_render_time(get_viewport().get_viewport_rid(), true)

	if Config.diag:
		var diag := UploadDiag.new()
		diag.name = "UploadDiag"
		add_child(diag)
		diag.configure(self)
		diag.start()
		return

	_grass = GrassSection.new()
	_grass.name = "GrassSection"
	add_child(_grass)
	_grass.setup(self)

	_link = PcieLinkMonitor.new()
	_link.name = "LinkMonitor"
	add_child(_link)

	_hud = Hud.new()
	_hud.name = "Hud"
	add_child(_hud)

	if Config.link_test:
		var lt := LinkTest.new()
		lt.name = "LinkTest"
		add_child(lt)
		_hud.runner = lt
		_hud.link = _link
		_hud.grass = _grass
		_freeze_cam = true
		lt.configure(_grass, _link, _hud)
		lt.start()
		return

	_runner = BenchmarkRunner.new()
	_runner.name = "Runner"
	add_child(_runner)

	_hud.runner = _runner
	_hud.link = _link
	_hud.grass = _grass

	_freeze_cam = Config.screenshot_mode
	_runner.configure(_grass, _link, _hud, _camera)
	_runner.start()

func _build_world() -> void:
	var env := Environment.new()
	var sky := Sky.new()
	var sky_mat := ProceduralSkyMaterial.new()
	sky_mat.sky_top_color = Color(0.35, 0.52, 0.80)
	sky_mat.sky_horizon_color = Color(0.72, 0.80, 0.88)
	sky_mat.ground_horizon_color = Color(0.55, 0.60, 0.55)
	sky_mat.ground_bottom_color = Color(0.25, 0.30, 0.22)
	sky.sky_material = sky_mat
	env.background_mode = Environment.BG_SKY
	env.sky = sky
	env.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	env.ambient_light_energy = 0.6
	env.fog_enabled = true
	env.fog_mode = Environment.FOG_MODE_DEPTH
	env.fog_density = 0.0035
	env.fog_light_color = Color(0.75, 0.82, 0.90)
	env.glow_enabled = true
	env.glow_intensity = 0.5
	var we := WorldEnvironment.new()
	we.environment = env
	add_child(we)

	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-52, -40, 0)
	sun.light_energy = 1.1
	sun.light_color = Color(1.0, 0.96, 0.88)
	add_child(sun)

	var ground := MeshInstance3D.new()
	var pm := PlaneMesh.new()
	pm.size = Vector2(GrassSection.FIELD_M * 1.2, GrassSection.FIELD_M * 1.2)
	ground.mesh = pm
	var gmat := StandardMaterial3D.new()
	gmat.albedo_color = Color(0.10, 0.16, 0.07)
	gmat.roughness = 1.0
	ground.material_override = gmat
	add_child(ground)

	_camera = Camera3D.new()
	_camera.far = 2500.0
	add_child(_camera)
	_camera.position = Vector3(0, 7, GrassSection.FIELD_M * 0.45)
	_camera.look_at(Vector3(0, 1.0, 0), Vector3.UP)

func _input(event: InputEvent) -> void:
	# ESC beendet in jedem Modus (Fenster muss fokussiert sein).
	if event is InputEventKey and event.pressed and not event.echo and event.keycode == KEY_ESCAPE:
		get_tree().quit()

func _process(delta: float) -> void:
	if _freeze_cam or _camera == null:
		return
	_t += delta
	var r := GrassSection.FIELD_M * 0.45
	_camera.position = Vector3(sin(_t * 0.12) * r * 0.4, 7.0, cos(_t * 0.12) * r + r * 0.1)
	_camera.look_at(Vector3(0, 1.0, 0), Vector3.UP)
