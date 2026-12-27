extends Node3D

const USER_OBJECTS_DIR := "res://user_objects/"
const MODELS_DIR := "res://models/"
const SAVE_USER := "user://karamken_world_layout.json"
const SAVE_RES := "res://terrain_data/karamken_placed_objects.json"
const LOAD_CANDIDATES := [
	"user://karamken_world_layout.json",
	"res://terrain_data/karamken_placed_objects.json",
	"res://terrain_data/karamken_world_layout.json"
]

var build_mode := false
var cam_rig: Node3D
var fly_cam: Camera3D
var preview_root: Node3D
var placed_root: Node3D
var terrain_builder: Node3D
var player_ref: Node3D
var prev_cam: Camera3D

var catalog: Array[Dictionary] = []
var pack_cache: Dictionary = {}
var selected_idx: int = 0
var custom_yaw: float = 0.0
var custom_scale: float = 1.0
var align_to_slope: bool = true
var free_look: bool = false
var placed_records: Array = []

var hud: CanvasLayer
var catalog_list: ItemList
var status_label: Label
var diag_label: Label
var info_label: Label
var slope_btn: Button
var look_btn: Button

var has_hit := false
var hit_xf := Transform3D()
var hit_pos := Vector3.ZERO
var fly_speed: float = 30.0
var pad := {"f": false, "b": false, "l": false, "r": false, "u": false, "d": false, "fast": false}
var mouse_delta := Vector2.ZERO


func _ready() -> void:
	set_process(false)
	set_physics_process(false)
	var root := get_tree().current_scene
	if not root:
		return
	for _i in range(60):
		terrain_builder = _find_terrain(root)
		if terrain_builder and "baked_heights" in terrain_builder and not terrain_builder.baked_heights.is_empty():
			break
		await get_tree().process_frame
	player_ref = _find_player(root)

	placed_root = Node3D.new()
	placed_root.name = "UserPlacedWorldObjects"
	add_child(placed_root)

	preview_root = Node3D.new()
	preview_root.name = "ArchitectPreview"
	preview_root.visible = false
	add_child(preview_root)

	cam_rig = Node3D.new()
	cam_rig.name = "ArchitectCamRig"
	add_child(cam_rig)
	fly_cam = Camera3D.new()
	fly_cam.name = "ArchitectFlyCam"
	fly_cam.far = 45000.0
	fly_cam.near = 0.15
	fly_cam.current = false
	cam_rig.add_child(fly_cam)

	_build_hud()
	_load_layout()
	set_process(true)
	set_physics_process(true)


func _find_terrain(root: Node) -> Node3D:
	for n in root.find_children("*", "Node3D", true, false):
		if n.has_method("_sample_surface_y"):
			return n as Node3D
	return null


func _find_player(root: Node) -> Node3D:
	for ch in root.find_children("*", "CharacterBody3D", true, false):
		if ch is Node3D:
			return ch as Node3D
	return null


func _exit_tree() -> void:
	_release_player()


func _grab_player() -> void:
	if not player_ref or not is_instance_valid(player_ref):
		player_ref = _find_player(get_tree().current_scene)
	if player_ref and is_instance_valid(player_ref):
		player_ref.set_process_input(false)
		player_ref.set_process_unhandled_input(false)
		player_ref.set_process_unhandled_key_input(false)


func _release_player() -> void:
	if player_ref and is_instance_valid(player_ref):
		player_ref.set_process_input(true)
		player_ref.set_process_unhandled_input(true)
		player_ref.set_process_unhandled_key_input(true)


func _toggle_mode() -> void:
	build_mode = not build_mode
	hud.visible = build_mode
	preview_root.visible = false
	has_hit = false
	mouse_delta = Vector2.ZERO
	for k: String in pad.keys():
		pad[k] = false

	if build_mode:
		_grab_player()
		prev_cam = get_viewport().get_camera_3d()
		var start := Vector3.ZERO
		if prev_cam and prev_cam != fly_cam:
			start = prev_cam.global_position
			cam_rig.rotation = Vector3(0.0, prev_cam.global_rotation.y, 0.0)
		elif player_ref:
			start = player_ref.global_position
		cam_rig.global_position = start + Vector3(0.0, 12.0, 0.0)
		fly_cam.rotation = Vector3(deg_to_rad(-25.0), 0.0, 0.0)
		fly_cam.make_current()
		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
		_scan_catalog()
		_rebuild_preview()
		_status("Режим архитектора включён. Выбери объект слева, наведи на землю и поставь.")
	else:
		_release_player()
		fly_cam.current = false
		if prev_cam and is_instance_valid(prev_cam):
			prev_cam.make_current()
		else:
			var root := get_tree().current_scene
			if root:
				for c: Camera3D in root.find_children("*", "Camera3D", true, false):
					if c != fly_cam:
						c.make_current()
						break
		Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
	get_viewport().gui_release_focus()


func _input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo:
		var k := event as InputEventKey
		if k.keycode == KEY_F9:
			_toggle_mode()
			get_viewport().set_input_as_handled()
			return
		if not build_mode:
			return
		match k.keycode:
			KEY_ESCAPE:
				_toggle_mode()
				get_viewport().set_input_as_handled()
			KEY_T:
				_toggle_slope()
			KEY_R:
				custom_yaw += deg_to_rad(15.0)
			KEY_F5:
				_scan_catalog()
			KEY_F:
				_toggle_look()
			KEY_BRACKETLEFT:
				_scale_by(-0.2)
			KEY_BRACKETRIGHT:
				_scale_by(0.2)
			KEY_Z:
				if k.ctrl_pressed:
					_undo()
	if not build_mode:
		return
	if event is InputEventMouseMotion:
		var mm := event as InputEventMouseMotion
		if free_look or Input.is_mouse_button_pressed(MOUSE_BUTTON_RIGHT):
			mouse_delta += mm.relative


func _unhandled_input(event: InputEvent) -> void:
	if not build_mode:
		return
	if event is InputEventMouseButton and event.pressed:
		var mb := event as InputEventMouseButton
		match mb.button_index:
			MOUSE_BUTTON_WHEEL_UP:
				if Input.is_key_pressed(KEY_SHIFT):
					_scale_by(0.2)
				else:
					custom_yaw += deg_to_rad(10.0)
			MOUSE_BUTTON_WHEEL_DOWN:
				if Input.is_key_pressed(KEY_SHIFT):
					_scale_by(-0.2)
				else:
					custom_yaw -= deg_to_rad(10.0)
			MOUSE_BUTTON_LEFT:
				_place()


func _physics_process(_d: float) -> void:
	if not build_mode or not fly_cam:
		return
	var mouse_pos := get_viewport().get_mouse_position()
	var from := fly_cam.project_ray_origin(mouse_pos)
	var dir := fly_cam.project_ray_normal(mouse_pos)
	var hit: Dictionary = {}
	var space := get_world_3d().direct_space_state
	if space:
		var q := PhysicsRayQueryParameters3D.create(from, from + dir * 25000.0)
		q.collide_with_areas = false
		hit = space.intersect_ray(q)
	if hit.is_empty() and terrain_builder and dir.y < -0.001:
		var t: float = (0.0 - from.y) / dir.y
		if t > 0.0 and t < 25000.0:
			var p := from + dir * t
			if terrain_builder.has_method("get_terrain_sample_info"):
				var info: Dictionary = terrain_builder.call("get_terrain_sample_info", p.x, p.z)
				var sy := float(info.get("y", -99999.0))
				if sy > -500.0:
					var nrm: Vector3 = info.get("normal", Vector3.UP)
					hit = {"position": Vector3(p.x, sy, p.z), "normal": nrm}
	if hit.has("position"):
		has_hit = true
		hit_pos = hit["position"]
		preview_root.visible = true
		preview_root.global_position = hit_pos
		var hit_nrm: Vector3 = hit.get("normal", Vector3.UP)
		_apply_xf(preview_root, hit_nrm)
		hit_xf = preview_root.global_transform
	else:
		has_hit = false
		preview_root.visible = false


func _process(delta: float) -> void:
	if not build_mode or not fly_cam:
		return
	if Input.mouse_mode != Input.MOUSE_MODE_VISIBLE:
		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	if not fly_cam.current:
		fly_cam.make_current()

	if mouse_delta != Vector2.ZERO:
		cam_rig.rotate_y(-mouse_delta.x * 0.003)
		fly_cam.rotate_x(-mouse_delta.y * 0.003)
		fly_cam.rotation.x = clampf(fly_cam.rotation.x, deg_to_rad(-88.0), deg_to_rad(88.0))
		mouse_delta = Vector2.ZERO

	var fwd := -fly_cam.global_transform.basis.z
	var right := fly_cam.global_transform.basis.x
	var mv := Vector3.ZERO
	if Input.is_key_pressed(KEY_W) or Input.is_key_pressed(KEY_UP) or pad["f"]: mv += fwd
	if Input.is_key_pressed(KEY_S) or Input.is_key_pressed(KEY_DOWN) or pad["b"]: mv -= fwd
	if Input.is_key_pressed(KEY_D) or Input.is_key_pressed(KEY_RIGHT) or pad["r"]: mv += right
	if Input.is_key_pressed(KEY_A) or Input.is_key_pressed(KEY_LEFT) or pad["l"]: mv -= right
	if Input.is_key_pressed(KEY_E) or Input.is_key_pressed(KEY_SPACE) or pad["u"]: mv += Vector3.UP
	if Input.is_key_pressed(KEY_Q) or pad["d"]: mv -= Vector3.UP

	fly_speed = 30.0
	if Input.is_key_pressed(KEY_SHIFT) or pad["fast"]:
		fly_speed = 160.0
	elif Input.is_key_pressed(KEY_ALT):
		fly_speed = 7.0
	if mv.length_squared() > 0.0001:
		cam_rig.global_position += mv.normalized() * fly_speed * delta

	var cp := cam_rig.global_position
	if has_hit:
		_status("Земля X %d  Z %d  H %.1f  |  масштаб %.1fx  |  поворот %d°  |  объектов %d" % [
			int(hit_pos.x), int(hit_pos.z), hit_pos.y, custom_scale,
			int(roundf(rad_to_deg(custom_yaw))) % 360, placed_records.size()])
	else:
		_status("Наведи курсор на рельеф. Объектов в сцене: %d" % placed_records.size())
	if diag_label:
		diag_label.text = "КАМЕРА X %d  Y %d  Z %d   |   скорость %d м/с   |   земля: %s" % [
			int(cp.x), int(cp.y), int(cp.z), int(fly_speed), "ЕСТЬ" if has_hit else "нет"]
	if info_label:
		info_label.text = "Масштаб %.1fx    Поворот %d°" % [custom_scale, int(roundf(rad_to_deg(custom_yaw))) % 360]


func _apply_xf(node: Node3D, nrm: Vector3) -> void:
	node.scale = Vector3.ONE * custom_scale
	if align_to_slope and nrm.y > 0.35:
		var up := nrm.normalized()
		var f := Vector3(sin(custom_yaw), 0.0, cos(custom_yaw))
		var r := up.cross(f)
		if r.length_squared() < 0.0001:
			r = Vector3.RIGHT
		r = r.normalized()
		f = r.cross(up).normalized()
		node.global_transform.basis = Basis(r, up, f).scaled(Vector3.ONE * custom_scale)
	else:
		node.rotation = Vector3(0.0, custom_yaw, 0.0)


func _scale_by(d: float) -> void:
	custom_scale = clampf(custom_scale + d, 0.1, 12.0)


func _toggle_slope() -> void:
	align_to_slope = not align_to_slope
	if slope_btn:
		slope_btn.text = "Наклон по рельефу: ВКЛ" if align_to_slope else "Наклон по рельефу: ВЫКЛ"


func _toggle_look() -> void:
	free_look = not free_look
	if look_btn:
		look_btn.text = "Обзор мышью: ВКЛ (F)" if free_look else "Обзор мышью: ПКМ (F)"


func _go_to_player() -> void:
	if not player_ref or not is_instance_valid(player_ref):
		player_ref = _find_player(get_tree().current_scene)
	if player_ref:
		cam_rig.global_position = player_ref.global_position + Vector3(0.0, 14.0, 0.0)
		_status("Камера возвращена к игроку.")


func _load_pack(path: String) -> PackedScene:
	if pack_cache.has(path):
		return pack_cache[path] as PackedScene
	var ps: PackedScene = null
	if ResourceLoader.exists(path):
		var r := load(path)
		if r is PackedScene:
			ps = r as PackedScene
	pack_cache[path] = ps
	return ps


func _scan_catalog() -> void:
	catalog.clear()
	catalog.append({"name": "◆ Колымский валун", "type": "builtin_boulder"})
	catalog.append({"name": "◆ Бревенчатый настил", "type": "builtin_bridge"})
	catalog.append({"name": "◆ Дорожный столбик", "type": "builtin_post"})

	for dir_path: String in [USER_OBJECTS_DIR, MODELS_DIR]:
		DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(dir_path))
		var d := DirAccess.open(dir_path)
		if not d:
			continue
		d.list_dir_begin()
		var f := d.get_next()
		while f != "":
			if not d.current_is_dir():
				var low := f.to_lower()
				if low.ends_with(".glb") or low.ends_with(".gltf") or low.ends_with(".tscn") or low.ends_with(".obj"):
					var full: String = dir_path + f
					var ps := _load_pack(full)
					if ps:
						var tmp := ps.instantiate()
						var subs: Array[String] = []
						for n in tmp.find_children("*", "MeshInstance3D", true, false):
							var mi := n as MeshInstance3D
							if mi and mi.mesh:
								subs.append(String(mi.name))
						tmp.queue_free()
						if subs.size() <= 1:
							catalog.append({"name": f, "type": "pack", "path": full, "node": ""})
						else:
							for sn: String in subs:
								catalog.append({"name": f.get_basename() + " / " + sn, "type": "pack", "path": full, "node": sn})
					else:
						catalog.append({"name": f, "type": "pack", "path": full, "node": ""})
			f = d.get_next()
		d.list_dir_end()

	if catalog_list:
		catalog_list.clear()
		for it: Dictionary in catalog:
			catalog_list.add_item(str(it["name"]))
		selected_idx = clampi(selected_idx, 0, maxi(0, catalog.size() - 1))
		if not catalog.is_empty():
			catalog_list.select(selected_idx)
	_status("Каталог обновлён: %d объектов." % catalog.size())


func _make_instance(item: Dictionary, preview: bool) -> Node3D:
	var root_n := Node3D.new()
	var kind := str(item.get("type", "builtin_boulder"))
	if kind == "pack":
		var ps := _load_pack(str(item.get("path", "")))
		if ps:
			var want := str(item.get("node", ""))
			var inst := ps.instantiate()
			if want == "":
				if inst is Node3D:
					root_n.add_child(inst)
				else:
					inst.queue_free()
			else:
				var found: MeshInstance3D = null
				for n in inst.find_children("*", "MeshInstance3D", true, false):
					if String(n.name) == want:
						found = n as MeshInstance3D
						break
				if found:
					var mi := MeshInstance3D.new()
					mi.mesh = found.mesh
					for s in range(found.mesh.get_surface_count()):
						var m := found.get_active_material(s)
						if m:
							mi.set_surface_override_material(s, m)
					root_n.add_child(mi)
				inst.queue_free()
	elif kind == "builtin_boulder":
		var mi := MeshInstance3D.new()
		var sm := SphereMesh.new()
		sm.radius = 1.4
		sm.height = 1.9
		mi.mesh = sm
		mi.position.y = 0.65
		var mat := StandardMaterial3D.new()
		mat.albedo_color = Color(0.30, 0.29, 0.27)
		mat.roughness = 0.94
		mi.material_override = mat
		root_n.add_child(mi)
	elif kind == "builtin_bridge":
		var mi := MeshInstance3D.new()
		var bm := BoxMesh.new()
		bm.size = Vector3(4.2, 0.28, 6.0)
		mi.mesh = bm
		mi.position.y = 0.14
		var mat := StandardMaterial3D.new()
		mat.albedo_color = Color(0.28, 0.21, 0.14)
		mat.roughness = 0.90
		mi.material_override = mat
		root_n.add_child(mi)
	elif kind == "builtin_post":
		var mi := MeshInstance3D.new()
		var cm := CylinderMesh.new()
		cm.top_radius = 0.08
		cm.bottom_radius = 0.10
		cm.height = 1.8
		mi.mesh = cm
		mi.position.y = 0.9
		var mat := StandardMaterial3D.new()
		mat.albedo_color = Color(0.90, 0.48, 0.14)
		mi.material_override = mat
		root_n.add_child(mi)
	if not preview:
		for ch in root_n.find_children("*", "MeshInstance3D", true, false):
			var m3 := ch as MeshInstance3D
			if m3 and m3.mesh and m3.mesh.get_surface_count() > 0:
				m3.create_trimesh_collision()
	return root_n


func _rebuild_preview() -> void:
	for ch in preview_root.get_children():
		preview_root.remove_child(ch)
		ch.queue_free()
	if catalog.is_empty():
		return
	preview_root.add_child(_make_instance(catalog[clampi(selected_idx, 0, catalog.size() - 1)], true))


func _place() -> void:
	if catalog.is_empty():
		return
	if not has_hit:
		_status("Нет точки на земле — наведи курсор на рельеф.")
		return
	var item: Dictionary = catalog[clampi(selected_idx, 0, catalog.size() - 1)]
	var inst := _make_instance(item, false)
	placed_root.add_child(inst)
	inst.global_transform = hit_xf
	var b := hit_xf.basis
	var e := b.get_euler()
	placed_records.append({
		"name": item.get("name", "Объект"),
		"type": item.get("type", "builtin_boulder"),
		"path": item.get("path", ""),
		"node": item.get("node", ""),
		"pos": [hit_xf.origin.x, hit_xf.origin.y, hit_xf.origin.z],
		"basis": [b.x.x, b.x.y, b.x.z, b.y.x, b.y.y, b.y.z, b.z.x, b.z.y, b.z.z],
		"rot": [e.x, e.y, e.z],
		"scale": custom_scale
	})
	_save()
	_status("Поставлено: %s   |   всего %d" % [str(item.get("name", "")), placed_records.size()])
	get_viewport().gui_release_focus()


func _undo() -> void:
	if placed_records.is_empty():
		_status("Отменять нечего.")
		return
	placed_records.pop_back()
	if placed_root.get_child_count() > 0:
		var last := placed_root.get_child(placed_root.get_child_count() - 1)
		placed_root.remove_child(last)
		last.queue_free()
	_save()
	_status("Удалён последний. Осталось %d" % placed_records.size())


func _clear_all() -> void:
	placed_records.clear()
	for ch in placed_root.get_children():
		placed_root.remove_child(ch)
		ch.queue_free()
	_save()
	_status("Все объекты удалены.")


func _save() -> void:
	var txt := JSON.stringify(placed_records, "\t")
	var f := FileAccess.open(SAVE_USER, FileAccess.WRITE)
	if f:
		f.store_string(txt)
		f.close()
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path("res://terrain_data"))
	var f2 := FileAccess.open(SAVE_RES, FileAccess.WRITE)
	if f2:
		f2.store_string(txt)
		f2.close()


func _load_layout() -> void:
	var parsed = null
	for p: String in LOAD_CANDIDATES:
		if not FileAccess.file_exists(p):
			continue
		var f := FileAccess.open(p, FileAccess.READ)
		if not f:
			continue
		var t = JSON.parse_string(f.get_as_text())
		f.close()
		if t is Array and not (t as Array).is_empty():
			parsed = t
			break
	if parsed == null:
		return
	placed_records = parsed
	var n := 0
	for rec_v in placed_records:
		if not (rec_v is Dictionary):
			continue
		var rec: Dictionary = rec_v
		var pa: Array = rec.get("pos", rec.get("position", []))
		if pa.size() < 3:
			continue
		var pv := Vector3(float(pa[0]), float(pa[1]), float(pa[2]))
		var inst := _make_instance(rec, false)
		placed_root.add_child(inst)
		var ba: Array = rec.get("basis", [])
		if ba.size() == 9:
			var bb := Basis(
				Vector3(float(ba[0]), float(ba[1]), float(ba[2])),
				Vector3(float(ba[3]), float(ba[4]), float(ba[5])),
				Vector3(float(ba[6]), float(ba[7]), float(ba[8])))
			inst.global_transform = Transform3D(bb, pv)
		else:
			var ra: Array = rec.get("rot", rec.get("rotation", [0, 0, 0]))
			var sc := float(rec.get("scale", 1.0))
			inst.global_position = pv
			if ra.size() >= 3:
				inst.global_rotation = Vector3(float(ra[0]), float(ra[1]), float(ra[2]))
			inst.scale = Vector3.ONE * sc
		n += 1
	print("=== АРХИТЕКТОР: восстановлено объектов %d ===" % n)


func _btn(parent: Node, txt: String, cb: Callable) -> Button:
	var b := Button.new()
	b.text = txt
	b.focus_mode = Control.FOCUS_NONE
	b.custom_minimum_size = Vector2(0, 28)
	b.pressed.connect(cb)
	parent.add_child(b)
	return b


func _hold_btn(parent: Node, txt: String, key: String) -> void:
	var b := Button.new()
	b.text = txt
	b.focus_mode = Control.FOCUS_NONE
	b.custom_minimum_size = Vector2(46, 34)
	b.button_down.connect(func() -> void: pad[key] = true)
	b.button_up.connect(func() -> void: pad[key] = false)
	b.mouse_exited.connect(func() -> void: pad[key] = false)
	parent.add_child(b)


func _build_hud() -> void:
	hud = CanvasLayer.new()
	hud.layer = 90
	hud.visible = false
	add_child(hud)

	var top := Panel.new()
	top.mouse_filter = Control.MOUSE_FILTER_IGNORE
	top.anchor_right = 1.0
	top.offset_left = 10.0
	top.offset_top = 6.0
	top.offset_right = -10.0
	top.offset_bottom = 62.0
	hud.add_child(top)
	var tl := Label.new()
	tl.mouse_filter = Control.MOUSE_FILTER_IGNORE
	tl.text = "АРХИТЕКТОР  •  F9 / Esc — выход  •  WASD или кнопки справа — полёт  •  Q / E — вниз / вверх  •  Shift — быстро\nПКМ + мышь или F — обзор  •  ЛКМ по земле — поставить  •  колесо — поворот  •  Shift+колесо — масштаб  •  T — наклон"
	tl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	tl.set_anchors_preset(Control.PRESET_FULL_RECT)
	tl.offset_left = 10.0
	tl.offset_top = 6.0
	tl.offset_right = -10.0
	tl.offset_bottom = -6.0
	tl.add_theme_font_size_override("font_size", 12)
	top.add_child(tl)

	var panel := PanelContainer.new()
	panel.offset_left = 12.0
	panel.offset_top = 72.0
	panel.offset_right = 344.0
	panel.offset_bottom = 500.0
	hud.add_child(panel)
	var mg := MarginContainer.new()
	for s: String in ["margin_left", "margin_right", "margin_top", "margin_bottom"]:
		mg.add_theme_constant_override(s, 8)
	panel.add_child(mg)
	var vb := VBoxContainer.new()
	vb.add_theme_constant_override("separation", 5)
	mg.add_child(vb)

	var ttl := Label.new()
	ttl.text = "ОБЪЕКТЫ — выбери мышью"
	ttl.add_theme_font_size_override("font_size", 13)
	vb.add_child(ttl)

	catalog_list = ItemList.new()
	catalog_list.custom_minimum_size = Vector2(0, 140)
	catalog_list.size_flags_vertical = Control.SIZE_EXPAND_FILL
	catalog_list.allow_reselect = true
	catalog_list.focus_mode = Control.FOCUS_NONE
	catalog_list.item_selected.connect(func(i: int) -> void:
		selected_idx = i
		_rebuild_preview()
		_status("Выбрано: %s" % str(catalog[i].get("name", "")))
		get_viewport().gui_release_focus())
	vb.add_child(catalog_list)

	info_label = Label.new()
	info_label.text = "Масштаб 1.0x    Поворот 0°"
	info_label.add_theme_font_size_override("font_size", 11)
	vb.add_child(info_label)

	var r1 := HBoxContainer.new()
	vb.add_child(r1)
	_btn(r1, "Меньше", func() -> void: _scale_by(-0.2)).size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_btn(r1, "Больше", func() -> void: _scale_by(0.2)).size_flags_horizontal = Control.SIZE_EXPAND_FILL
	var r2 := HBoxContainer.new()
	vb.add_child(r2)
	_btn(r2, "Поворот −15°", func() -> void: custom_yaw -= deg_to_rad(15.0)).size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_btn(r2, "Поворот +15°", func() -> void: custom_yaw += deg_to_rad(15.0)).size_flags_horizontal = Control.SIZE_EXPAND_FILL

	slope_btn = _btn(vb, "Наклон по рельефу: ВКЛ", _toggle_slope)
	look_btn = _btn(vb, "Обзор мышью: ПКМ (F)", _toggle_look)
	_btn(vb, "ПОСТАВИТЬ ОБЪЕКТ", _place)
	_btn(vb, "Отменить последний", _undo)
	_btn(vb, "Обновить каталог (F5)", _scan_catalog)
	_btn(vb, "Камера к игроку", _go_to_player)
	_btn(vb, "Удалить ВСЕ объекты", _clear_all)
	_btn(vb, "ВЫЙТИ (F9)", _toggle_mode)

	var pad_panel := PanelContainer.new()
	pad_panel.anchor_left = 1.0
	pad_panel.anchor_top = 1.0
	pad_panel.anchor_right = 1.0
	pad_panel.anchor_bottom = 1.0
	pad_panel.offset_left = -232.0
	pad_panel.offset_top = -212.0
	pad_panel.offset_right = -12.0
	pad_panel.offset_bottom = -56.0
	hud.add_child(pad_panel)
	var pm := MarginContainer.new()
	for s: String in ["margin_left", "margin_right", "margin_top", "margin_bottom"]:
		pm.add_theme_constant_override(s, 8)
	pad_panel.add_child(pm)
	var pv := VBoxContainer.new()
	pv.add_theme_constant_override("separation", 4)
	pm.add_child(pv)
	var pl := Label.new()
	pl.text = "ПОЛЁТ (зажать)"
	pl.add_theme_font_size_override("font_size", 12)
	pv.add_child(pl)
	var pr1 := HBoxContainer.new()
	pv.add_child(pr1)
	_hold_btn(pr1, "◤", "l")
	_hold_btn(pr1, "ВПЕРЁД", "f")
	_hold_btn(pr1, "◥", "r")
	var pr2 := HBoxContainer.new()
	pv.add_child(pr2)
	_hold_btn(pr2, "ВВЕРХ", "u")
	_hold_btn(pr2, "НАЗАД", "b")
	_hold_btn(pr2, "ВНИЗ", "d")
	var fast := Button.new()
	fast.text = "УСКОРЕНИЕ (зажать)"
	fast.focus_mode = Control.FOCUS_NONE
	fast.custom_minimum_size = Vector2(0, 30)
	fast.button_down.connect(func() -> void: pad["fast"] = true)
	fast.button_up.connect(func() -> void: pad["fast"] = false)
	fast.mouse_exited.connect(func() -> void: pad["fast"] = false)
	pv.add_child(fast)

	var bot := Panel.new()
	bot.mouse_filter = Control.MOUSE_FILTER_IGNORE
	bot.anchor_top = 1.0
	bot.anchor_right = 1.0
	bot.anchor_bottom = 1.0
	bot.offset_left = 10.0
	bot.offset_top = -48.0
	bot.offset_right = -10.0
	bot.offset_bottom = -6.0
	hud.add_child(bot)
	status_label = Label.new()
	status_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	status_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	status_label.set_anchors_preset(Control.PRESET_FULL_RECT)
	status_label.offset_left = 10.0
	status_label.offset_top = 4.0
	status_label.offset_right = -10.0
	status_label.offset_bottom = -20.0
	status_label.add_theme_font_size_override("font_size", 12)
	bot.add_child(status_label)
	diag_label = Label.new()
	diag_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	diag_label.set_anchors_preset(Control.PRESET_FULL_RECT)
	diag_label.offset_left = 10.0
	diag_label.offset_top = 22.0
	diag_label.offset_right = -10.0
	diag_label.offset_bottom = -4.0
	diag_label.add_theme_font_size_override("font_size", 11)
	bot.add_child(diag_label)


func _status(t: String) -> void:
	if status_label:
		status_label.text = t
