extends CanvasLayer

const SPIKE_MS := 60.0
const SETTLE_SEC := 0.6
const MEASURE_SEC := 2.0

var panel: PanelContainer
var big_lbl: Label
var info_lbl: Label
var spike_lbl: Label
var bench_lbl: Label
var bench_btn: Button

var result_panel: PanelContainer
var result_list: VBoxContainer
var result_title: Label

var terrain_mat: ShaderMaterial
var world_env: WorldEnvironment
var sun: DirectionalLight3D
var perf_node: Node
var managers: Array[Dictionary] = []

var sum_ms: float = 0.0
var sum_script: float = 0.0
var frames: int = 0
var accum: float = 0.0
var worst_ms: float = 0.0
var warmup: int = 60
var search_timer: float = 0.0
var spikes: Array[Dictionary] = []

var bench_running: bool = false
var bench_cancel: bool = false
var bench_steps: Array[Dictionary] = []
var bench_results: Array[Dictionary] = []
var bench_baseline: float = 0.0
var bench_index: int = 0


func _ready() -> void:
	layer = 100
	await get_tree().process_frame
	await get_tree().process_frame
	_build_ui()
	_build_result_ui()
	_scan_scene()


func _scan_scene() -> void:
	var root := get_tree().current_scene
	if not root:
		return
	for n: Node in root.find_children("*", "WorldEnvironment", true, false):
		world_env = n as WorldEnvironment
		break
	for n: Node in root.find_children("*", "DirectionalLight3D", true, false):
		sun = n as DirectionalLight3D
		break
	managers.clear()
	for n: Node in root.find_children("*", "Node3D", true, false):
		if n == self:
			continue
		if "auto_res" in n and "render_scale" in n:
			perf_node = n
		if n.has_method("_sample_surface_y") and not terrain_mat:
			var mi: MeshInstance3D = n.get_node_or_null("SeamlessTerrain") as MeshInstance3D
			if mi and mi.material_override is ShaderMaterial:
				terrain_mat = mi.material_override as ShaderMaterial
			else:
				for c: Node in n.find_children("*", "MeshInstance3D", true, false):
					var cm := c as MeshInstance3D
					if cm and cm.material_override is ShaderMaterial:
						var sm := cm.material_override as ShaderMaterial
						if sm.get_shader_parameter("is_winter") != null:
							terrain_mat = sm
							break
		var is_veg := false
		for probe: String in ["blades_per_cell", "trees_per_variant_in_cell", "bushes_per_variant_in_cell",
			"clumps_per_cell_per_variant", "green_grass_per_cell", "kurum_rocks_per_variant", "shell_layers"]:
			if probe in n:
				is_veg = true
				break
		if is_veg:
			managers.append({"node": n, "name": String(n.name)})


func _fmt(v: int) -> String:
	var s: String = str(v)
	var out: String = ""
	var c: int = 0
	for i in range(s.length() - 1, -1, -1):
		out = s[i] + out
		c += 1
		if c % 3 == 0 and i > 0:
			out = " " + out
	return out


func _input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo:
		var k := event as InputEventKey
		if k.keycode == KEY_F3:
			visible = not visible
			get_viewport().set_input_as_handled()
		elif k.keycode == KEY_F4:
			worst_ms = 0.0
			spikes.clear()
			_reset_window()
		elif k.keycode == KEY_F7:
			if bench_running:
				bench_cancel = true
			else:
				_run_benchmark()
			get_viewport().set_input_as_handled()


func _reset_window() -> void:
	sum_ms = 0.0
	sum_script = 0.0
	frames = 0
	accum = 0.0


func _process(delta: float) -> void:
	if warmup > 0:
		warmup -= 1
		return
	var ms: float = delta * 1000.0
	var script_ms: float = Performance.get_monitor(Performance.TIME_PROCESS) * 1000.0
	var phys_ms: float = Performance.get_monitor(Performance.TIME_PHYSICS_PROCESS) * 1000.0
	sum_ms += ms
	sum_script += script_ms
	frames += 1
	worst_ms = maxf(worst_ms, ms)
	accum += delta

	if ms > SPIKE_MS:
		spikes.append({"ms": ms, "script": script_ms, "phys": phys_ms,
			"draws": int(Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME)),
			"tris": int(Performance.get_monitor(Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME))})
		while spikes.size() > 6:
			spikes.pop_front()

	if accum < 0.25 or frames <= 0:
		return
	accum = 0.0
	var avg_ms: float = sum_ms / float(frames)
	var avg_script: float = sum_script / float(frames)
	var avg_fps: float = 1000.0 / maxf(0.0001, avg_ms)
	var worst_fps: float = 1000.0 / maxf(0.0001, worst_ms)

	var col := Color(0.45, 1.0, 0.50)
	if avg_fps < 30.0:
		col = Color(1.0, 0.35, 0.30)
	elif avg_fps < 55.0:
		col = Color(1.0, 0.85, 0.35)
	big_lbl.add_theme_color_override("font_color", col)
	big_lbl.text = "%d FPS" % int(roundf(avg_fps))

	var draws: int = int(Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME))
	var prims: int = int(Performance.get_monitor(Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME))
	var objs: int = int(Performance.get_monitor(Performance.RENDER_TOTAL_OBJECTS_IN_FRAME))
	var nodes: int = int(Performance.get_monitor(Performance.OBJECT_NODE_COUNT))
	var vram: float = Performance.get_monitor(Performance.RENDER_VIDEO_MEM_USED) / 1048576.0

	var season: String = "—"
	if terrain_mat and is_instance_valid(terrain_mat):
		var w = terrain_mat.get_shader_parameter("is_winter")
		if w != null:
			season = "ЗИМА" if bool(w) else "ЛЕТО"
	else:
		search_timer += 0.25
		if search_timer >= 2.0:
			search_timer = 0.0
			_scan_scene()

	var scale_txt := "100%"
	var vp := get_viewport()
	if vp:
		scale_txt = "%.0f%%" % (vp.scaling_3d_scale * 100.0)

	var verdict := "GPU"
	if avg_script > avg_ms * 0.45:
		verdict = "СКРИПТЫ"

	info_lbl.text = "худший кадр: %d FPS\nкадр %.1f мс | СКРИПТЫ %.1f мс | физ %.1f мс\nузкое место: %s\nрендер: %s\nвызовы: %s\nтреугольники: %s\nобъекты: %s\nузлы: %s\nвидео: %d МБ | сезон: %s" % [
		int(roundf(worst_fps)), avg_ms, avg_script, phys_ms, verdict, scale_txt,
		_fmt(draws), _fmt(prims), _fmt(objs), _fmt(nodes), int(vram), season]

	if spikes.is_empty():
		spike_lbl.text = "рывков >60 мс нет\nF3 скрыть · F4 сброс · F7 автотест"
	else:
		var lines: Array[String] = ["РЫВКИ (кадр / скрипты / вызовы):"]
		for s: Dictionary in spikes:
			lines.append("%.0f / %.0f мс / %d" % [float(s["ms"]), float(s["script"]), int(s["draws"])])
		lines.append("F4 сброс · F7 автотест")
		spike_lbl.text = "\n".join(lines)

	_reset_window()


func _measure_fps(seconds: float) -> float:
	await get_tree().create_timer(SETTLE_SEC).timeout
	var t0: float = Time.get_ticks_msec() / 1000.0
	var n: int = 0
	while true:
		await get_tree().process_frame
		n += 1
		if Time.get_ticks_msec() / 1000.0 - t0 >= seconds:
			break
	var elapsed: float = Time.get_ticks_msec() / 1000.0 - t0
	return float(n) / maxf(0.001, elapsed)


func _run_benchmark() -> void:
	if bench_running:
		return
	var root := get_tree().current_scene
	if not root:
		return
	_scan_scene()
	bench_running = true
	bench_cancel = false
	bench_results.clear()
	bench_steps.clear()
	bench_baseline = 0.0
	bench_btn.disabled = true
	result_panel.visible = false

	bench_steps.append({"label": "БАЗА — всё включено", "kind": "base", "node": null})
	for m: Dictionary in managers:
		bench_steps.append({"label": "без " + str(m["name"]), "kind": "hide", "node": m["node"]})
	bench_steps.append({"label": "без теней", "kind": "shadow", "node": null})
	bench_steps.append({"label": "без тумана и свечения", "kind": "fx", "node": null})
	bench_steps.append({"label": "рендер 50%", "kind": "scale", "node": null})

	var saved_auto := false
	var saved_scale: float = 1.0
	if perf_node and is_instance_valid(perf_node):
		saved_auto = bool(perf_node.get("auto_res"))
		saved_scale = float(perf_node.get("render_scale"))
		perf_node.set("auto_res", false)
		perf_node.set("render_scale", saved_scale)

	var saved_shadow: float = 160.0
	if sun:
		saved_shadow = sun.directional_shadow_max_distance
	var saved_fog := false
	var saved_glow := false
	if world_env and world_env.environment:
		saved_fog = world_env.environment.volumetric_fog_enabled
		saved_glow = world_env.environment.glow_enabled

	for i in range(bench_steps.size()):
		if bench_cancel:
			break
		bench_index = i
		var step: Dictionary = bench_steps[i]
		bench_lbl.text = "ТЕСТ %d / %d\n%s" % [i + 1, bench_steps.size(), str(step["label"])]
		var undo: Dictionary = {}
		var kind := str(step["kind"])
		if kind == "hide":
			var n: Node3D = step["node"] as Node3D
			if n and is_instance_valid(n):
				undo["vis"] = n.visible
				undo["proc"] = n.is_processing()
				n.visible = false
				n.set_process(false)
		elif kind == "shadow":
			if sun:
				undo["shadow"] = sun.directional_shadow_max_distance
				sun.directional_shadow_max_distance = 0.0
		elif kind == "fx":
			if world_env and world_env.environment:
				undo["fog"] = world_env.environment.volumetric_fog_enabled
				undo["glow"] = world_env.environment.glow_enabled
				world_env.environment.volumetric_fog_enabled = false
				world_env.environment.glow_enabled = false
		elif kind == "scale":
			var vp := get_viewport()
			undo["scale"] = vp.scaling_3d_scale
			vp.scaling_3d_scale = 0.5
			if perf_node and is_instance_valid(perf_node):
				perf_node.set("render_scale", 0.5)

		var fps: float = await _measure_fps(MEASURE_SEC)

		if kind == "hide":
			var n2: Node3D = step["node"] as Node3D
			if n2 and is_instance_valid(n2):
				n2.visible = bool(undo.get("vis", true))
				n2.set_process(bool(undo.get("proc", true)))
		elif kind == "shadow":
			if sun:
				sun.directional_shadow_max_distance = float(undo.get("shadow", saved_shadow))
		elif kind == "fx":
			if world_env and world_env.environment:
				world_env.environment.volumetric_fog_enabled = bool(undo.get("fog", saved_fog))
				world_env.environment.glow_enabled = bool(undo.get("glow", saved_glow))
		elif kind == "scale":
			get_viewport().scaling_3d_scale = float(undo.get("scale", saved_scale))
			if perf_node and is_instance_valid(perf_node):
				perf_node.set("render_scale", saved_scale)

		if kind == "base":
			bench_baseline = fps
			bench_results.append({"label": str(step["label"]), "fps": fps, "gain": 0.0})
		else:
			bench_results.append({"label": str(step["label"]), "fps": fps, "gain": fps - bench_baseline})
		await get_tree().process_frame

	if perf_node and is_instance_valid(perf_node):
		perf_node.set("render_scale", saved_scale)
		perf_node.set("auto_res", saved_auto)
	if sun:
		sun.directional_shadow_max_distance = saved_shadow
	if world_env and world_env.environment:
		world_env.environment.volumetric_fog_enabled = saved_fog
		world_env.environment.glow_enabled = saved_glow

	bench_running = false
	bench_btn.disabled = false
	bench_lbl.text = "автотест завершён" if not bench_cancel else "автотест прерван"
	_show_results()


func _show_results() -> void:
	for ch in result_list.get_children():
		result_list.remove_child(ch)
		ch.queue_free()
	bench_results.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		return float(a["gain"]) > float(b["gain"]))
	result_title.text = "РЕЙТИНГ НАГРУЗКИ · база %d FPS" % int(roundf(bench_baseline))

	var report: Array[String] = []
	report.append("БАЗА: %.1f FPS" % bench_baseline)
	for r: Dictionary in bench_results:
		var gain: float = float(r["gain"])
		var row := Label.new()
		row.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		row.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		row.add_theme_font_size_override("font_size", 12)
		if str(r["label"]).begins_with("БАЗА"):
			row.text = "%s — %.0f FPS" % [str(r["label"]), float(r["fps"])]
			row.add_theme_color_override("font_color", Color(0.85, 0.90, 0.85))
		else:
			row.text = "%s → %.0f FPS  (%+.0f)" % [str(r["label"]), float(r["fps"]), gain]
			var c := Color(0.55, 0.95, 0.55)
			if gain < 3.0:
				c = Color(0.72, 0.78, 0.74)
			elif gain < 8.0:
				c = Color(1.0, 0.85, 0.35)
			row.add_theme_color_override("font_color", c)
			report.append("%s: %.1f FPS (%+.1f)" % [str(r["label"]), float(r["fps"]), gain])
		result_list.add_child(row)

	var f := FileAccess.open("user://karamken_bench.txt", FileAccess.WRITE)
	if f:
		f.store_string("\n".join(report))
		f.close()
	var note := Label.new()
	note.text = "Отчёт сохранён: user://karamken_bench.txt"
	note.add_theme_font_size_override("font_size", 11)
	note.add_theme_color_override("font_color", Color(0.70, 0.80, 0.72))
	result_list.add_child(note)
	result_panel.visible = true
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE


func _build_ui() -> void:
	panel = PanelContainer.new()
	panel.mouse_filter = Control.MOUSE_FILTER_IGNORE
	panel.anchor_left = 1.0
	panel.anchor_right = 1.0
	panel.offset_left = -276.0
	panel.offset_top = 92.0
	panel.offset_right = -10.0
	panel.offset_bottom = 470.0
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.05, 0.08, 0.07, 0.93)
	sb.border_color = Color(0.42, 0.62, 0.36, 0.55)
	sb.set_border_width_all(1)
	sb.set_corner_radius_all(6)
	panel.add_theme_stylebox_override("panel", sb)
	add_child(panel)

	var mg := MarginContainer.new()
	mg.mouse_filter = Control.MOUSE_FILTER_IGNORE
	for s: String in ["margin_left", "margin_right", "margin_top", "margin_bottom"]:
		mg.add_theme_constant_override(s, 10)
	panel.add_child(mg)
	var vb := VBoxContainer.new()
	vb.mouse_filter = Control.MOUSE_FILTER_IGNORE
	vb.add_theme_constant_override("separation", 6)
	mg.add_child(vb)

	big_lbl = Label.new()
	big_lbl.mouse_filter = Control.MOUSE_FILTER_IGNORE
	big_lbl.text = "-- FPS"
	big_lbl.add_theme_font_size_override("font_size", 30)
	vb.add_child(big_lbl)

	info_lbl = Label.new()
	info_lbl.mouse_filter = Control.MOUSE_FILTER_IGNORE
	info_lbl.text = "прогрев..."
	info_lbl.add_theme_font_size_override("font_size", 11)
	vb.add_child(info_lbl)

	spike_lbl = Label.new()
	spike_lbl.mouse_filter = Control.MOUSE_FILTER_IGNORE
	spike_lbl.add_theme_font_size_override("font_size", 11)
	spike_lbl.add_theme_color_override("font_color", Color(1.0, 0.72, 0.40))
	vb.add_child(spike_lbl)

	bench_lbl = Label.new()
	bench_lbl.mouse_filter = Control.MOUSE_FILTER_IGNORE
	bench_lbl.text = "автотест не запускался"
	bench_lbl.add_theme_font_size_override("font_size", 11)
	bench_lbl.add_theme_color_override("font_color", Color(0.75, 0.88, 0.78))
	vb.add_child(bench_lbl)

	bench_btn = Button.new()
	bench_btn.text = "АВТОТЕСТ НАГРУЗКИ (F7)"
	bench_btn.focus_mode = Control.FOCUS_NONE
	bench_btn.custom_minimum_size = Vector2(0, 28)
	bench_btn.pressed.connect(_run_benchmark)
	vb.add_child(bench_btn)


func _build_result_ui() -> void:
	result_panel = PanelContainer.new()
	result_panel.visible = false
	result_panel.anchor_left = 0.5
	result_panel.anchor_right = 0.5
	result_panel.offset_left = -230.0
	result_panel.offset_top = 70.0
	result_panel.offset_right = 230.0
	result_panel.offset_bottom = 560.0
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.05, 0.09, 0.08, 0.97)
	sb.border_color = Color(0.55, 0.78, 0.45, 0.75)
	sb.set_border_width_all(1)
	sb.set_corner_radius_all(8)
	result_panel.add_theme_stylebox_override("panel", sb)
	add_child(result_panel)

	var mg := MarginContainer.new()
	for s: String in ["margin_left", "margin_right", "margin_top", "margin_bottom"]:
		mg.add_theme_constant_override(s, 12)
	result_panel.add_child(mg)
	var vb := VBoxContainer.new()
	vb.add_theme_constant_override("separation", 8)
	mg.add_child(vb)

	result_title = Label.new()
	result_title.text = "РЕЙТИНГ НАГРУЗКИ"
	result_title.add_theme_font_size_override("font_size", 14)
	result_title.add_theme_color_override("font_color", Color(0.90, 0.96, 0.86))
	vb.add_child(result_title)

	var scroll := ScrollContainer.new()
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	var st := Theme.new()
	var track := StyleBoxFlat.new()
	track.bg_color = Color(0.10, 0.16, 0.13)
	track.set_corner_radius_all(4)
	var grab := StyleBoxFlat.new()
	grab.bg_color = Color(0.48, 0.72, 0.40)
	grab.set_corner_radius_all(4)
	var grab_hi := StyleBoxFlat.new()
	grab_hi.bg_color = Color(0.68, 0.92, 0.52)
	grab_hi.set_corner_radius_all(4)
	st.set_stylebox("scroll", "VScrollBar", track)
	st.set_stylebox("grabber", "VScrollBar", grab)
	st.set_stylebox("grabber_highlight", "VScrollBar", grab_hi)
	st.set_stylebox("grabber_pressed", "VScrollBar", grab_hi)
	st.set_constant("minimum_grab_thickness", "VScrollBar", 9)
	scroll.theme = st
	vb.add_child(scroll)

	result_list = VBoxContainer.new()
	result_list.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	result_list.add_theme_constant_override("separation", 5)
	scroll.add_child(result_list)

	var close := Button.new()
	close.text = "Закрыть"
	close.focus_mode = Control.FOCUS_NONE
	close.custom_minimum_size = Vector2(0, 30)
	close.pressed.connect(func() -> void:
		result_panel.visible = false
		Input.mouse_mode = Input.MOUSE_MODE_CAPTURED)
	vb.add_child(close)
