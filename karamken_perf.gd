extends Node

const PRESET_NAMES := ["МИН", "НИЗК", "СРЕД", "ВЫС", "ОРИГ"]
const PRESET_FULL := ["МИНИМУМ", "НИЗКОЕ", "СРЕДНЕЕ", "ВЫСОКОЕ", "ОРИГИНАЛ"]

# dens, ring_cap, far_ring_cap, far_dens, larch_mult, variants, scale, shadow, atlas, fog, glow
const PRESETS := [
	[0.12, 1, 2, 0.30, 0.35, 2, 0.60, 50.0, 1024, false, false],
	[0.22, 2, 3, 0.50, 0.50, 3, 0.72, 80.0, 2048, false, false],
	[0.45, 3, 4, 0.75, 0.75, 4, 0.85, 120.0, 2048, false, true],
	[0.75, 4, 5, 1.00, 1.00, 6, 1.00, 160.0, 4096, true, true],
	[1.00, 9, 9, 1.00, 1.00, 99, 1.00, 160.0, 4096, true, true]
]

const PENDING_PROPS := ["pending_cells", "pending_grass_cells", "far_pending_cells", "ridge_pending_cells"]
const FLIGHT_PROPS := ["in_flight_cells", "in_flight_near", "in_flight_far", "in_flight_grass", "ridge_in_flight"]
const CFG_PATH := "user://karamken_perf.cfg"
const SCALE_FLOOR := 0.50

var managers: Array[Dictionary] = []
var world_env: WorldEnvironment
var sun: DirectionalLight3D
var world_ready: bool = false
var rebuilding: bool = false
var is_forward_plus: bool = true
var render_method: String = "forward_plus"

var quality_idx: int = 1
var render_scale: float = 0.72
var max_scale: float = 1.0
var shadow_dist: float = 80.0
var shadow_atlas: int = 2048
var fog_on: bool = false
var glow_on: bool = false
var extra_density: float = 1.0

var auto_res: bool = true
var target_fps: float = 45.0
var degrade_level: int = 0
var _acc: float = 0.0
var _frames: int = 0
var _cooldown: float = 0.0
var _warmup: float = 2.0
var _measured_fps: float = 0.0

var hud: CanvasLayer
var panel: PanelContainer
var info_lbl: Label
var live_lbl: Label
var state_lbl: Label
var scale_lbl: Label
var shadow_lbl: Label
var dens_lbl: Label
var target_lbl: Label
var fog_btn: Button
var glow_btn: Button
var auto_btn: Button
var rebuild_btn: Button
var preset_btns: Array[Button] = []
var panel_open: bool = false


func _ready() -> void:
	process_priority = 100
	render_method = str(ProjectSettings.get_setting("rendering/renderer/rendering_method", "forward_plus"))
	is_forward_plus = (render_method == "forward_plus")
	var root := get_tree().current_scene
	if not root:
		return
	_find_env_and_sun(root)
	var vp := get_viewport()
	if vp:
		vp.scaling_3d_mode = Viewport.SCALING_3D_MODE_BILINEAR
		vp.msaa_3d = Viewport.MSAA_DISABLED
	_collect_managers(root)
	_build_hud()
	_load_cfg()
	_apply_preset(quality_idx, false)
	_sync_controls()
	_wait_world_ready()


func _find_env_and_sun(root: Node) -> void:
	if not world_env:
		for n: Node in root.find_children("*", "WorldEnvironment", true, false):
			world_env = n as WorldEnvironment
			break
	if not sun:
		for n: Node in root.find_children("*", "DirectionalLight3D", true, false):
			sun = n as DirectionalLight3D
			break


func _find_terrain(root: Node) -> Node3D:
	for n: Node in root.find_children("*", "Node3D", true, false):
		if n.has_method("_sample_surface_y"):
			return n as Node3D
	return null


func _wait_world_ready() -> void:
	for _i in range(900):
		await get_tree().process_frame
		var root := get_tree().current_scene
		if not root:
			continue
		_find_env_and_sun(root)
		var tb := _find_terrain(root)
		if tb and "baked_heights" in tb:
			var bh: PackedFloat32Array = tb.get("baked_heights")
			if not bh.is_empty():
				world_ready = true
				break
	if world_ready:
		RenderingServer.directional_shadow_atlas_set_size(shadow_atlas, true)
		_set_state("Мир готов. Авто-качество работает.", Color(0.55, 0.95, 0.55))
		if rebuild_btn:
			rebuild_btn.disabled = false
		print("=== PERF: систем %d | пресет %s | цель %d FPS | рендерер %s ===" % [
			managers.size(), PRESET_FULL[quality_idx], int(target_fps), render_method])
	else:
		_set_state("Рельеф не запечён — перестройка недоступна.", Color(1.0, 0.45, 0.40))


func _collect_managers(root: Node) -> void:
	managers.clear()
	for n: Node in root.find_children("*", "Node3D", true, false):
		if n == self:
			continue
		var kind := ""
		var init_fn := ""
		if "kurum_rocks_per_variant" in n:
			kind = "rocks"
			init_fn = "_init_rocks_streaming"
		elif "trees_per_variant_in_cell" in n:
			kind = "larch"
			init_fn = "_init_larch_streaming"
		elif "blades_per_cell" in n:
			kind = "grass"
			init_fn = "_init_grass_streaming"
		elif "clumps_per_cell_per_variant" in n:
			kind = "flora"
			init_fn = "_init_streaming"
		elif "green_grass_per_cell" in n:
			kind = "meadow"
			init_fn = "_init_streaming"
		elif "bushes_per_variant_in_cell" in n:
			kind = "bush"
			var nm := String(n.name).to_lower()
			if "stlanik" in nm:
				init_fn = "_init_stlanik_streaming"
			elif "yernik" in nm:
				init_fn = "_init_yernik_streaming"
			elif "bagulnik" in nm:
				init_fn = "_init_bagulnik_streaming"
			elif "iva" in nm:
				init_fn = "_init_iva_streaming"
			elif "golubika" in nm:
				init_fn = "_init_golubika_streaming"
		elif "shell_layers" in n:
			kind = "moss"
			init_fn = "_build_shell_carpet"
		if kind == "":
			continue
		var orig: Dictionary = {}
		for p: String in _props_for(kind):
			if p in n:
				orig[p] = n.get(p)
		managers.append({"node": n, "kind": kind, "init": init_fn, "orig": orig})


func _props_for(kind: String) -> Array:
	match kind:
		"rocks":
			return ["ring_radius_cells", "river_rocks_per_variant", "kurum_rocks_per_variant",
				"mtn_rocks_per_variant", "ridge_ring_radius_cells", "ridge_rocks_per_variant"]
		"larch":
			return ["ring_radius_cells", "trees_per_variant_in_cell", "max_variants",
				"far_ring_radius_cells", "far_trees_per_cell"]
		"grass":
			return ["ring_radius_cells", "blades_per_cell"]
		"flora":
			return ["ring_radius_cells", "clumps_per_cell_per_variant"]
		"meadow":
			return ["ring_radius_cells", "green_grass_per_cell", "flower_clumps_per_cell"]
		"bush":
			return ["ring_radius_cells", "bushes_per_variant_in_cell",
				"far_ring_radius_cells", "far_bushes_per_cell"]
		"moss":
			return ["shell_layers", "patch_subdiv"]
	return []


func _scaled(orig: Dictionary, key: String, mult: float, min_v: int) -> int:
	return maxi(min_v, int(roundf(float(orig.get(key, min_v)) * mult * extra_density)))


func _targets_for(kind: String, orig: Dictionary, q: int) -> Dictionary:
	var out: Dictionary = {}
	if q >= 4:
		return orig.duplicate()
	var p: Array = PRESETS[q]
	var dens: float = float(p[0])
	var ring_cap: int = int(p[1])
	var far_cap: int = int(p[2])
	var far_dens: float = float(p[3])
	var larch_mult: float = float(p[4])
	var variants: int = int(p[5])
	match kind:
		"rocks":
			out["ring_radius_cells"] = mini(int(orig.get("ring_radius_cells", 4)), ring_cap)
			out["river_rocks_per_variant"] = _scaled(orig, "river_rocks_per_variant", dens, 3)
			out["kurum_rocks_per_variant"] = _scaled(orig, "kurum_rocks_per_variant", dens, 5)
			out["mtn_rocks_per_variant"] = _scaled(orig, "mtn_rocks_per_variant", dens, 5)
			out["ridge_ring_radius_cells"] = mini(int(orig.get("ridge_ring_radius_cells", 2)), maxi(1, ring_cap - 1))
			out["ridge_rocks_per_variant"] = _scaled(orig, "ridge_rocks_per_variant", dens, 5)
		"larch":
			out["ring_radius_cells"] = mini(int(orig.get("ring_radius_cells", 2)), ring_cap)
			out["trees_per_variant_in_cell"] = _scaled(orig, "trees_per_variant_in_cell", larch_mult, 2)
			out["max_variants"] = variants
			out["far_ring_radius_cells"] = mini(int(orig.get("far_ring_radius_cells", 3)), far_cap)
			out["far_trees_per_cell"] = _scaled(orig, "far_trees_per_cell", far_dens, 20)
		"grass":
			out["ring_radius_cells"] = mini(int(orig.get("ring_radius_cells", 2)), maxi(1, ring_cap - 1))
			out["blades_per_cell"] = _scaled(orig, "blades_per_cell", lerpf(0.55, 1.0, dens), 300)
		"flora":
			out["ring_radius_cells"] = mini(int(orig.get("ring_radius_cells", 2)), maxi(1, ring_cap - 1))
			out["clumps_per_cell_per_variant"] = _scaled(orig, "clumps_per_cell_per_variant", dens, 10)
		"meadow":
			out["ring_radius_cells"] = mini(int(orig.get("ring_radius_cells", 2)), maxi(1, ring_cap - 1))
			out["green_grass_per_cell"] = _scaled(orig, "green_grass_per_cell", dens, 30)
			out["flower_clumps_per_cell"] = _scaled(orig, "flower_clumps_per_cell", dens, 5)
		"bush":
			out["ring_radius_cells"] = mini(int(orig.get("ring_radius_cells", 4)), ring_cap)
			out["bushes_per_variant_in_cell"] = _scaled(orig, "bushes_per_variant_in_cell", dens, 2)
			out["far_ring_radius_cells"] = mini(int(orig.get("far_ring_radius_cells", 3)), far_cap)
			out["far_bushes_per_cell"] = _scaled(orig, "far_bushes_per_cell", far_dens, 12)
		"moss":
			out["shell_layers"] = maxi(2, 4 - q)
			out["patch_subdiv"] = [36, 44, 56, 72][q]
	for k: String in out.keys():
		if not orig.has(k):
			out.erase(k)
	return out


func _push_params() -> void:
	for m: Dictionary in managers:
		var n = m["node"]
		if not is_instance_valid(n):
			continue
		var t: Dictionary = _targets_for(str(m["kind"]), m["orig"], quality_idx)
		for k: String in t.keys():
			n.set(k, t[k])


func _apply_preset(q: int, do_rebuild: bool = true) -> void:
	quality_idx = clampi(q, 0, 4)
	var p: Array = PRESETS[quality_idx]
	max_scale = float(p[6])
	render_scale = max_scale
	shadow_dist = float(p[7])
	shadow_atlas = int(p[8])
	fog_on = bool(p[9]) and is_forward_plus
	glow_on = bool(p[10])
	degrade_level = 0
	if world_ready:
		RenderingServer.directional_shadow_atlas_set_size(shadow_atlas, true)
	_sync_controls()
	_save_cfg()
	if do_rebuild:
		_rebuild_all()
	else:
		_push_params()
		_refresh_info()


func _clear_pending(n: Node) -> void:
	for prop: String in PENDING_PROPS:
		if prop in n:
			var arr: Array = n.get(prop)
			if arr != null:
				arr.clear()


func _busy_count() -> int:
	var total: int = 0
	for m: Dictionary in managers:
		var n = m["node"]
		if not is_instance_valid(n):
			continue
		for prop: String in FLIGHT_PROPS:
			if prop in n:
				var d: Dictionary = n.get(prop)
				if d != null:
					total += d.size()
	return total


func _manager_ready(n: Node) -> bool:
	if not is_instance_valid(n):
		return false
	if "terrain_builder" in n:
		var tb = n.get("terrain_builder")
		if tb == null or not is_instance_valid(tb):
			return false
	return true


func _rebuild_all() -> void:
	if not world_ready or rebuilding:
		return
	rebuilding = true
	_set_state("Жду завершения потоков генерации...", Color(1.0, 0.80, 0.34))
	for b in preset_btns:
		b.disabled = true
	if rebuild_btn:
		rebuild_btn.disabled = true

	var frames: int = 0
	while frames < 300:
		for m: Dictionary in managers:
			var n = m["node"]
			if is_instance_valid(n):
				_clear_pending(n)
		if _busy_count() == 0:
			break
		await get_tree().process_frame
		frames += 1

	for m: Dictionary in managers:
		var n = m["node"]
		if not is_instance_valid(n):
			continue
		if "job_mutex" in n and "completed_jobs" in n:
			var mx: Mutex = n.get("job_mutex") as Mutex
			if mx:
				mx.lock()
				var jobs: Array = n.get("completed_jobs")
				if jobs != null:
					jobs.clear()
				mx.unlock()
	_push_params()
	for m: Dictionary in managers:
		var n = m["node"]
		if not _manager_ready(n):
			continue
		var fn := str(m["init"])
		if fn != "" and n.has_method(fn):
			n.call(fn)

	for b in preset_btns:
		b.disabled = false
	if rebuild_btn:
		rebuild_btn.disabled = false
	rebuilding = false
	_warmup = 1.5
	_set_state("Готово. Пресет: %s" % PRESET_FULL[quality_idx], Color(0.55, 0.95, 0.55))
	_refresh_info()


func _auto_step() -> void:
	var low: float = target_fps * 0.92
	var high: float = target_fps * 1.14
	if _measured_fps < low:
		if render_scale > SCALE_FLOOR + 0.001:
			render_scale = maxf(SCALE_FLOOR, render_scale - 0.05)
			_cooldown = 0.30
		elif degrade_level < 3:
			degrade_level += 1
			_apply_degrade()
			_cooldown = 1.2
	elif _measured_fps > high and render_scale < max_scale - 0.001:
		render_scale = minf(max_scale, render_scale + 0.02)
		_cooldown = 0.55


func _apply_degrade() -> void:
	if degrade_level >= 1:
		fog_on = false
		glow_on = false
	if degrade_level >= 2:
		shadow_dist = minf(shadow_dist, 60.0)
	if degrade_level >= 3:
		shadow_dist = minf(shadow_dist, 35.0)
	_sync_controls()


func _process(delta: float) -> void:
	var vp := get_viewport()
	if vp and not is_equal_approx(vp.scaling_3d_scale, render_scale):
		vp.scaling_3d_scale = render_scale
	if not world_env or not sun:
		var root := get_tree().current_scene
		if root:
			_find_env_and_sun(root)
	if sun and not is_equal_approx(sun.directional_shadow_max_distance, shadow_dist):
		sun.directional_shadow_max_distance = shadow_dist
	if world_env and world_env.environment:
		var env := world_env.environment
		# Объёмный туман существует только в Forward+. В других рендерерах он всегда выключен.
		var want_fog: bool = fog_on and is_forward_plus
		if env.volumetric_fog_enabled != want_fog:
			env.volumetric_fog_enabled = want_fog
		if env.glow_enabled != glow_on:
			env.glow_enabled = glow_on

	if _warmup > 0.0:
		_warmup -= delta
		_acc = 0.0
		_frames = 0
	else:
		_acc += delta
		_frames += 1
		if _cooldown > 0.0:
			_cooldown -= delta
		if _acc >= 0.5 and _frames > 0:
			_measured_fps = float(_frames) / maxf(0.0001, _acc)
			_acc = 0.0
			_frames = 0
			if auto_res and world_ready and not rebuilding and _cooldown <= 0.0:
				_auto_step()

	if panel_open:
		if Input.mouse_mode != Input.MOUSE_MODE_VISIBLE:
			Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
		if live_lbl:
			var mode: String = "АВТО" if auto_res else "РУЧНОЕ"
			live_lbl.text = "%s  |  %d / %d FPS  |  рендер %.0f%%  |  тени %d м  |  сброс %d" % [
				mode, int(_measured_fps), int(target_fps), render_scale * 100.0,
				int(shadow_dist), degrade_level]


func _toggle_panel() -> void:
	panel_open = not panel_open
	if panel:
		panel.visible = panel_open
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE if panel_open else Input.MOUSE_MODE_CAPTURED
	get_viewport().gui_release_focus()


func _input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo:
		var k := event as InputEventKey
		if k.keycode == KEY_F6:
			_toggle_panel()
			get_viewport().set_input_as_handled()


func _set_state(txt: String, col: Color) -> void:
	if state_lbl:
		state_lbl.text = txt
		state_lbl.add_theme_color_override("font_color", col)


func _save_cfg() -> void:
	var cfg := ConfigFile.new()
	cfg.set_value("perf", "quality", quality_idx)
	cfg.set_value("perf", "density", extra_density)
	cfg.set_value("perf", "auto", auto_res)
	cfg.set_value("perf", "target", target_fps)
	cfg.set_value("perf", "max_scale", max_scale)
	cfg.set_value("perf", "shadow", shadow_dist)
	cfg.set_value("perf", "fog", fog_on)
	cfg.set_value("perf", "glow", glow_on)
	cfg.save(CFG_PATH)


func _load_cfg() -> void:
	var cfg := ConfigFile.new()
	if cfg.load(CFG_PATH) != OK:
		return
	quality_idx = clampi(int(cfg.get_value("perf", "quality", 1)), 0, 4)
	extra_density = clampf(float(cfg.get_value("perf", "density", 1.0)), 0.3, 1.5)
	auto_res = bool(cfg.get_value("perf", "auto", true))
	target_fps = clampf(float(cfg.get_value("perf", "target", 45.0)), 25.0, 60.0)


func _mk_btn(parent: Node, txt: String, cb: Callable) -> Button:
	var b := Button.new()
	b.text = txt
	b.focus_mode = Control.FOCUS_NONE
	b.custom_minimum_size = Vector2(0, 27)
	b.add_theme_font_size_override("font_size", 11)
	b.pressed.connect(cb)
	parent.add_child(b)
	return b


func _mk_slider(parent: Node, lo: float, hi: float, st: float, val: float, cb: Callable) -> HSlider:
	var s := HSlider.new()
	s.min_value = lo
	s.max_value = hi
	s.step = st
	s.value = val
	s.focus_mode = Control.FOCUS_NONE
	s.custom_minimum_size = Vector2(0, 18)
	s.value_changed.connect(cb)
	parent.add_child(s)
	return s


func _mk_label(parent: Node, px: int) -> Label:
	var l := Label.new()
	l.add_theme_font_size_override("font_size", px)
	l.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	parent.add_child(l)
	return l


func _sync_controls() -> void:
	for i in range(preset_btns.size()):
		preset_btns[i].add_theme_color_override("font_color",
			Color(1.0, 0.78, 0.30) if i == quality_idx else Color(0.78, 0.84, 0.78))
	if target_lbl:
		target_lbl.text = "Цель FPS: %d" % int(target_fps)
	if scale_lbl:
		scale_lbl.text = "Максимум масштаба рендера: %.0f%%" % (max_scale * 100.0)
	if shadow_lbl:
		shadow_lbl.text = "Дальность теней: %d м" % int(shadow_dist)
	if dens_lbl:
		dens_lbl.text = "Плотность растительности: %.0f%%" % (extra_density * 100.0)
	if fog_btn:
		if is_forward_plus:
			fog_btn.text = "Туман: ВКЛ" if fog_on else "Туман: ВЫКЛ"
			fog_btn.disabled = false
		else:
			fog_btn.text = "Туман: недоступен"
			fog_btn.disabled = true
	if glow_btn:
		glow_btn.text = "Свечение: ВКЛ" if glow_on else "Свечение: ВЫКЛ"
	if auto_btn:
		auto_btn.text = "АВТО-КАЧЕСТВО: ВКЛ" if auto_res else "АВТО-КАЧЕСТВО: ВЫКЛ (ручное)"
		auto_btn.add_theme_color_override("font_color",
			Color(0.55, 0.95, 0.55) if auto_res else Color(0.85, 0.85, 0.85))


func _refresh_info() -> void:
	if not info_lbl:
		return
	var lines: Array[String] = []
	lines.append("Пресет: %s   |   систем: %d   |   %s" % [PRESET_FULL[quality_idx], managers.size(), render_method])
	for m: Dictionary in managers:
		var n = m["node"]
		if not is_instance_valid(n):
			continue
		var kind := str(m["kind"])
		if kind == "moss":
			lines.append("%s: слоёв %d" % [String(n.name), int(n.get("shell_layers"))])
			continue
		var ring: int = int(n.get("ring_radius_cells"))
		var cells: int = (ring * 2 + 1) * (ring * 2 + 1)
		var per: int = 0
		match kind:
			"rocks":
				per = int(n.get("river_rocks_per_variant")) + int(n.get("kurum_rocks_per_variant")) + int(n.get("mtn_rocks_per_variant"))
			"larch":
				per = int(n.get("trees_per_variant_in_cell"))
			"grass":
				per = int(n.get("blades_per_cell"))
			"flora":
				per = int(n.get("clumps_per_cell_per_variant"))
			"meadow":
				per = int(n.get("green_grass_per_cell"))
			"bush":
				per = int(n.get("bushes_per_variant_in_cell"))
		var extra := ""
		if "far_ring_radius_cells" in n:
			var fr: int = int(n.get("far_ring_radius_cells"))
			extra = "  + дальних %d" % ((fr * 2 + 1) * (fr * 2 + 1))
		lines.append("%s: %d ячеек × %d%s" % [String(n.name), cells, per, extra])
	info_lbl.text = "\n".join(lines)


func _build_hud() -> void:
	hud = CanvasLayer.new()
	hud.layer = 95
	add_child(hud)

	panel = PanelContainer.new()
	panel.visible = false
	panel.offset_left = 12.0
	panel.offset_top = 66.0
	panel.offset_right = 378.0
	panel.offset_bottom = 618.0
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.055, 0.085, 0.075, 0.95)
	sb.border_color = Color(0.42, 0.62, 0.36, 0.60)
	sb.set_border_width_all(1)
	sb.set_corner_radius_all(6)
	panel.add_theme_stylebox_override("panel", sb)
	hud.add_child(panel)

	var mg := MarginContainer.new()
	for s: String in ["margin_left", "margin_right", "margin_top", "margin_bottom"]:
		mg.add_theme_constant_override(s, 9)
	panel.add_child(mg)

	var vb := VBoxContainer.new()
	vb.add_theme_constant_override("separation", 4)
	mg.add_child(vb)

	var title := _mk_label(vb, 14)
	title.text = "КАЧЕСТВО ГРАФИКИ  [F6]"
	title.add_theme_color_override("font_color", Color(0.86, 0.94, 0.82))

	state_lbl = _mk_label(vb, 11)
	state_lbl.text = "Загрузка рельефа..."
	state_lbl.add_theme_color_override("font_color", Color(1.0, 0.80, 0.34))

	live_lbl = _mk_label(vb, 11)
	live_lbl.add_theme_color_override("font_color", Color(1.0, 0.80, 0.34))

	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 3)
	vb.add_child(row)
	preset_btns.clear()
	for i in range(5):
		var idx := i
		var b := _mk_btn(row, PRESET_NAMES[i], func() -> void: _apply_preset(idx))
		b.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		preset_btns.append(b)

	auto_btn = _mk_btn(vb, "АВТО-КАЧЕСТВО: ВКЛ", func() -> void:
		auto_res = not auto_res
		if not auto_res:
			render_scale = max_scale
			degrade_level = 0
		_sync_controls()
		_save_cfg())

	target_lbl = _mk_label(vb, 11)
	_mk_slider(vb, 25.0, 60.0, 1.0, target_fps, func(v: float) -> void:
		target_fps = v
		_sync_controls()
		_save_cfg())

	scale_lbl = _mk_label(vb, 11)
	_mk_slider(vb, 0.5, 1.0, 0.02, max_scale, func(v: float) -> void:
		max_scale = v
		render_scale = minf(render_scale, max_scale)
		if not auto_res:
			render_scale = max_scale
		_sync_controls()
		_save_cfg())

	shadow_lbl = _mk_label(vb, 11)
	_mk_slider(vb, 0.0, 200.0, 5.0, shadow_dist, func(v: float) -> void:
		shadow_dist = v
		_sync_controls()
		_save_cfg())

	dens_lbl = _mk_label(vb, 11)
	_mk_slider(vb, 0.3, 1.5, 0.05, extra_density, func(v: float) -> void:
		extra_density = v
		_sync_controls()
		_save_cfg())

	var fx_row := HBoxContainer.new()
	fx_row.add_theme_constant_override("separation", 4)
	vb.add_child(fx_row)
	fog_btn = _mk_btn(fx_row, "Туман: ВЫКЛ", func() -> void:
		if not is_forward_plus:
			return
		fog_on = not fog_on
		_sync_controls()
		_save_cfg())
	fog_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	glow_btn = _mk_btn(fx_row, "Свечение: ВЫКЛ", func() -> void:
		glow_on = not glow_on
		_sync_controls()
		_save_cfg())
	glow_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL

	rebuild_btn = _mk_btn(vb, "ПРИМЕНИТЬ ПЛОТНОСТЬ (перестроить)", func() -> void: _apply_preset(quality_idx))
	rebuild_btn.disabled = true

	var scroll := ScrollContainer.new()
	scroll.custom_minimum_size = Vector2(0, 78)
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	var st := Theme.new()
	var track := StyleBoxFlat.new()
	track.bg_color = Color(0.10, 0.15, 0.12)
	track.set_corner_radius_all(3)
	var grab := StyleBoxFlat.new()
	grab.bg_color = Color(0.48, 0.70, 0.40)
	grab.set_corner_radius_all(3)
	var grab_hi := StyleBoxFlat.new()
	grab_hi.bg_color = Color(0.66, 0.88, 0.50)
	grab_hi.set_corner_radius_all(3)
	st.set_stylebox("scroll", "VScrollBar", track)
	st.set_stylebox("grabber", "VScrollBar", grab)
	st.set_stylebox("grabber_highlight", "VScrollBar", grab_hi)
	st.set_stylebox("grabber_pressed", "VScrollBar", grab_hi)
	st.set_constant("minimum_grab_thickness", "VScrollBar", 8)
	scroll.theme = st
	vb.add_child(scroll)

	info_lbl = Label.new()
	info_lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	info_lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	info_lbl.add_theme_font_size_override("font_size", 11)
	info_lbl.add_theme_color_override("font_color", Color(0.80, 0.88, 0.80))
	scroll.add_child(info_lbl)

	_mk_btn(vb, "Закрыть (F6)", _toggle_panel)
	_refresh_info()
