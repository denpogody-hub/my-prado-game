extends Node3D

@export var korona_glb_path: String = "res://models/korona_peak.glb"
@export var korona_tex_path: String = "res://models/korona_peak_korona_cliff_1.png"
@export var default_position: Vector3 = Vector3(1850.0, 260.0, -1450.0)
@export var default_rotation_y: float = 25.0
@export var default_scale: float = 1.65

const SAVE_PATH := "user://korona_transform.cfg"

var terrain_builder: Node3D
var terrain_mat: ShaderMaterial
var player_node: Node3D
var korona_instance: Node3D
var korona_materials: Array[ShaderMaterial] = []
var last_winter_state: int = -1

var ui_layer: CanvasLayer
var panel: PanelContainer
var info_lbl: Label
var pos_x_spin: SpinBox
var pos_y_spin: SpinBox
var pos_z_spin: SpinBox
var rot_y_slider: HSlider
var rot_y_lbl: Label
var scale_slider: HSlider
var scale_lbl: Label
var status_lbl: Label
var sync_lock: bool = false


func _ready() -> void:
	await get_tree().process_frame
	await get_tree().process_frame
	var root := get_tree().current_scene
	if not root:
		return
	for n in root.find_children("*", "Node3D", true, false):
		if n.has_method("get_terrain_sample_info"):
			terrain_builder = n as Node3D
		elif n is CharacterBody3D:
			player_node = n as Node3D
	if terrain_builder:
		var terrain := terrain_builder.get_node_or_null("SeamlessTerrain") as MeshInstance3D
		if terrain and terrain.material_override is ShaderMaterial:
			terrain_mat = terrain.material_override as ShaderMaterial
	_spawn_or_find_korona()
	_load_saved_transform()
	_build_f10_panel()
	_sync_ui_from_korona()


func _spawn_or_find_korona() -> void:
	for ch in get_children():
		if ch is Node3D and ch.name == "KoronaPeakLandmark":
			korona_instance = ch as Node3D
			break
	if not korona_instance:
		if not ResourceLoader.exists(korona_glb_path):
			push_warning("Korona GLB не найден: " + korona_glb_path)
			return
		var packed: PackedScene = load(korona_glb_path)
		if not packed:
			return
		korona_instance = packed.instantiate()
		korona_instance.name = "KoronaPeakLandmark"
		add_child(korona_instance)
		korona_instance.global_position = default_position
		korona_instance.rotation_degrees.y = default_rotation_y
		korona_instance.scale = Vector3.ONE * default_scale

	var fallback_tex: Texture2D = load(korona_tex_path) if ResourceLoader.exists(korona_tex_path) else null
	korona_materials.clear()
	for node in korona_instance.find_children("*", "MeshInstance3D", true, false):
		var mi := node as MeshInstance3D
		if not mi or not mi.mesh:
			continue
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		for s in range(mi.mesh.get_surface_count()):
			var orig := mi.get_active_material(s)
			var smat := _wrap_korona_material(orig, fallback_tex)
			mi.set_surface_override_material(s, smat)

	# Лёгкая физическая коллизия вместо тяжёлого trimesh на 16k граней (сохраняет 60+ FPS)
	if not korona_instance.has_node("FastKoronaCollider"):
		var sb := StaticBody3D.new()
		sb.name = "FastKoronaCollider"
		var cs := CollisionShape3D.new()
		var cyl := CylinderShape3D.new()
		cyl.radius = 15.5
		cyl.height = 30.0
		cs.shape = cyl
		cs.position = Vector3(0.0, 12.0, 0.0)
		sb.add_child(cs)
		korona_instance.add_child(sb)


func _wrap_korona_material(orig: Material, fallback_tex: Texture2D) -> ShaderMaterial:
	var alb: Texture2D = fallback_tex
	if orig is BaseMaterial3D and (orig as BaseMaterial3D).albedo_texture != null:
		alb = (orig as BaseMaterial3D).albedo_texture
	var sh := Shader.new()
	sh.code = """
shader_type spatial;
render_mode diffuse_lambert, specular_disabled;

uniform sampler2D alb_tex : source_color, filter_linear_mipmap, repeat_enable;
uniform bool has_tex = false;
uniform bool is_winter = false;

varying vec3 v_world_n;
varying vec3 v_local_p;

void vertex() {
	v_world_n = normalize((MODEL_MATRIX * vec4(NORMAL, 0.0)).xyz);
	v_local_p = VERTEX;
}

void fragment() {
	vec3 raw = has_tex ? texture(alb_tex, UV).rgb : vec3(0.46, 0.44, 0.42);
	// Убираем жёлто-оранжевый пересвет и приводим к холодному выветренному сланцу Колымы
	float lum = dot(raw, vec3(0.299, 0.587, 0.114));
	vec3 grey_slate = vec3(lum) * vec3(0.95, 0.96, 1.0);
	vec3 muted_rust = vec3(raw.r * 0.72, raw.g * 0.68, raw.b * 0.66);
	vec3 col = mix(grey_slate, muted_rust, 0.34);
	// Плавное затенение трещин и подножия для объёма без дорогих теней
	float foot_ao = smoothstep(-4.0, 6.0, v_local_p.y);
	col *= mix(0.68, 0.96, foot_ao);
	if (is_winter) {
		float snow_mask = smoothstep(0.46, 0.80, v_world_n.y);
		col = mix(col * 0.92, vec3(0.84, 0.89, 0.95), snow_mask * 0.86);
	}
	ALBEDO = col;
	ROUGHNESS = 0.96;
	SPECULAR = 0.0;
}
"""
	var smat := ShaderMaterial.new()
	smat.shader = sh
	smat.set_shader_parameter("has_tex", alb != null)
	if alb:
		smat.set_shader_parameter("alb_tex", alb)
	korona_materials.append(smat)
	return smat


func _build_f10_panel() -> void:
	ui_layer = CanvasLayer.new()
	ui_layer.name = "KoronaEditorF10"
	add_child(ui_layer)

	panel = PanelContainer.new()
	panel.visible = false
	panel.position = Vector2(24, 24)
	panel.custom_minimum_size = Vector2(360, 0)
	ui_layer.add_child(panel)

	var margin := MarginContainer.new()
	for s in ["margin_left", "margin_right", "margin_top", "margin_bottom"]:
		margin.add_theme_constant_override(s, 14)
	panel.add_child(margin)

	var vbox := VBoxContainer.new()
	vbox.add_theme_constant_override("separation", 8)
	margin.add_child(vbox)

	var title := Label.new()
	title.text = "НАСТРОЙКА ЛОКАЦИИ: ГОРА КОРОНА [F10]"
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	vbox.add_child(title)

	info_lbl = Label.new()
	info_lbl.text = "Игрок: (0, 0, 0)"
	vbox.add_child(info_lbl)

	var btn_front := Button.new()
	btn_front.text = "Поставить перед игроком (в 75 м на склон)"
	btn_front.pressed.connect(_place_in_front_of_player)
	vbox.add_child(btn_front)

	var btn_snap := Button.new()
	btn_snap.text = "Прижать к поверхности земли (утопить на 3 м)"
	btn_snap.pressed.connect(_snap_korona_to_ground)
	vbox.add_child(btn_snap)

	pos_x_spin = _add_coord_row(vbox, "Позиция X (восток-запад):")
	pos_y_spin = _add_coord_row(vbox, "Высота Y (по склону):")
	pos_z_spin = _add_coord_row(vbox, "Позиция Z (север-юг):")

	rot_y_lbl = Label.new()
	rot_y_lbl.text = "Поворот (Yaw): 0° [Q / E]"
	vbox.add_child(rot_y_lbl)

	rot_y_slider = HSlider.new()
	rot_y_slider.min_value = 0.0
	rot_y_slider.max_value = 360.0
	rot_y_slider.step = 1.0
	rot_y_slider.value_changed.connect(_on_rot_scale_changed)
	vbox.add_child(rot_y_slider)

	scale_lbl = Label.new()
	scale_lbl.text = "Масштаб: 1.65x [- / +]"
	vbox.add_child(scale_lbl)

	scale_slider = HSlider.new()
	scale_slider.min_value = 0.5
	scale_slider.max_value = 4.5
	scale_slider.step = 0.05
	scale_slider.value_changed.connect(_on_rot_scale_changed)
	vbox.add_child(scale_slider)

	var hint_lbl := Label.new()
	hint_lbl.text = "Клавиши: Стрелки — сдвиг XZ | PgUp/PgDn — высота\nQ/E — поворот | -/+ — размер | F10 — закрыть"
	vbox.add_child(hint_lbl)

	var btn_save := Button.new()
	btn_save.text = "СОХРАНИТЬ ПОЗИЦИЮ В ИГРЕ"
	btn_save.pressed.connect(_save_transform)
	vbox.add_child(btn_save)

	status_lbl = Label.new()
	status_lbl.text = ""
	vbox.add_child(status_lbl)


func _add_coord_row(parent: VBoxContainer, label_text: String) -> SpinBox:
	var row := HBoxContainer.new()
	parent.add_child(row)
	var lbl := Label.new()
	lbl.text = label_text
	lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	row.add_child(lbl)
	var sb := SpinBox.new()
	sb.min_value = -25000.0
	sb.max_value = 25000.0
	sb.step = 1.0
	sb.custom_minimum_size = Vector2(120, 0)
	sb.value_changed.connect(_on_spin_changed)
	row.add_child(sb)
	return sb


func _sync_ui_from_korona() -> void:
	if not korona_instance or not pos_x_spin:
		return
	sync_lock = true
	var p := korona_instance.global_position
	pos_x_spin.value = p.x
	pos_y_spin.value = p.y
	pos_z_spin.value = p.z
	var ry := fposmod(korona_instance.rotation_degrees.y, 360.0)
	rot_y_slider.value = ry
	rot_y_lbl.text = "Поворот (Yaw): %d° [Q / E]" % int(roundf(ry))
	var sc := korona_instance.scale.x
	scale_slider.value = sc
	scale_lbl.text = "Масштаб: %.2fx [- / +]" % sc
	sync_lock = false


func _on_spin_changed(_v: float) -> void:
	if sync_lock or not korona_instance:
		return
	korona_instance.global_position = Vector3(pos_x_spin.value, pos_y_spin.value, pos_z_spin.value)


func _on_rot_scale_changed(_v: float) -> void:
	if sync_lock or not korona_instance:
		return
	korona_instance.rotation_degrees.y = rot_y_slider.value
	korona_instance.scale = Vector3.ONE * scale_slider.value
	rot_y_lbl.text = "Поворот (Yaw): %d° [Q / E]" % int(roundf(rot_y_slider.value))
	scale_lbl.text = "Масштаб: %.2fx [- / +]" % scale_slider.value


func _place_in_front_of_player() -> void:
	if not korona_instance or not player_node:
		return
	var fwd := -player_node.global_transform.basis.z
	fwd.y = 0.0
	fwd = fwd.normalized() if fwd.length_squared() > 0.01 else Vector3.FORWARD
	var target_xz := Vector2(
		player_node.global_position.x + fwd.x * 75.0,
		player_node.global_position.z + fwd.z * 75.0
	)
	korona_instance.global_position.x = target_xz.x
	korona_instance.global_position.z = target_xz.y
	_snap_korona_to_ground()


func _snap_korona_to_ground() -> void:
	if not korona_instance:
		return
	var p := korona_instance.global_position
	if terrain_builder:
		var info: Dictionary = terrain_builder.call("get_terrain_sample_info", p.x, p.z)
		var gy: float = float(info.get("y", -99999.0))
		if gy > -500.0:
			korona_instance.global_position.y = gy - 3.0
	_sync_ui_from_korona()


func _save_transform() -> void:
	if not korona_instance:
		return
	var cfg := ConfigFile.new()
	cfg.set_value("korona", "pos", korona_instance.global_position)
	cfg.set_value("korona", "rot_y", korona_instance.rotation_degrees.y)
	cfg.set_value("korona", "scale", korona_instance.scale.x)
	cfg.save(SAVE_PATH)
	var p := korona_instance.global_position
	status_lbl.text = "Сохранено! (%.1f, %.1f, %.1f)" % [p.x, p.y, p.z]
	print("КОРОНА СОХРАНЕНА: Pos=", p, " RotY=", korona_instance.rotation_degrees.y, " Scale=", korona_instance.scale.x)


func _load_saved_transform() -> void:
	if not korona_instance:
		return
	var cfg := ConfigFile.new()
	if cfg.load(SAVE_PATH) == OK:
		korona_instance.global_position = cfg.get_value("korona", "pos", default_position)
		korona_instance.rotation_degrees.y = float(cfg.get_value("korona", "rot_y", default_rotation_y))
		var sc := float(cfg.get_value("korona", "scale", default_scale))
		korona_instance.scale = Vector3.ONE * sc


func _process(delta: float) -> void:
	if terrain_mat and not korona_materials.is_empty():
		var w_param = terrain_mat.get_shader_parameter("is_winter")
		var winter_on := bool(w_param) if w_param != null else false
		var w_int := 1 if winter_on else 0
		if w_int != last_winter_state:
			last_winter_state = w_int
			for smat in korona_materials:
				if smat:
					smat.set_shader_parameter("is_winter", winter_on)

	if panel and panel.visible and korona_instance:
		if player_node and info_lbl:
			var pp := player_node.global_position
			info_lbl.text = "Игрок: X=%.0f, Y=%.0f, Z=%.0f" % [pp.x, pp.y, pp.z]
		var step_m := (25.0 if Input.is_key_pressed(KEY_SHIFT) else 5.0) * delta
		var moved := false
		if Input.is_key_pressed(KEY_LEFT):
			korona_instance.global_position.x -= step_m
			moved = true
		if Input.is_key_pressed(KEY_RIGHT):
			korona_instance.global_position.x += step_m
			moved = true
		if Input.is_key_pressed(KEY_UP):
			korona_instance.global_position.z -= step_m
			moved = true
		if Input.is_key_pressed(KEY_DOWN):
			korona_instance.global_position.z += step_m
			moved = true
		if Input.is_key_pressed(KEY_PAGEUP):
			korona_instance.global_position.y += step_m
			moved = true
		if Input.is_key_pressed(KEY_PAGEDOWN):
			korona_instance.global_position.y -= step_m
			moved = true
		if Input.is_key_pressed(KEY_Q):
			korona_instance.rotation_degrees.y -= 35.0 * delta
			moved = true
		if Input.is_key_pressed(KEY_E):
			korona_instance.rotation_degrees.y += 35.0 * delta
			moved = true
		if Input.is_key_pressed(KEY_EQUAL) or Input.is_key_pressed(KEY_KP_ADD):
			korona_instance.scale += Vector3.ONE * (0.45 * delta)
			moved = true
		if Input.is_key_pressed(KEY_MINUS) or Input.is_key_pressed(KEY_KP_SUBTRACT):
			var ns := maxf(0.3, korona_instance.scale.x - 0.45 * delta)
			korona_instance.scale = Vector3.ONE * ns
			moved = true
		if moved:
			_sync_ui_from_korona()


func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo:
		if event.keycode == KEY_F10 and panel:
			panel.visible = not panel.visible
			if panel.visible:
				_sync_ui_from_korona()
				Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
			else:
				Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
