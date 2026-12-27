extends CanvasLayer

@export var sat_texture_path: String = "res://terrain_data/karamken_hd_sat.jpg"

const LAT_NORTH := 60.669
const LAT_SOUTH := 60.117
const LON_WEST := 150.735
const LON_EAST := 151.845

var terrain_builder: Node3D
var player_node: Node3D
var lakes_manager: Node3D
var paths_manager: Node3D

var backdrop: ColorRect
var map_frame: Panel
var map_clip: Control
var map_tex_rect: TextureRect
var grid_overlay: Control
var compass_widget: Control
var scale_widget: Control
var player_marker: Control
var coords_label: Label

var context_menu: PanelContainer
var context_title: Label
var teleport_btn: Button
var start_lake_btn: Button
var finish_lake_btn: Button
var undo_lake_btn: Button
var start_highway_btn: Button
var start_forest_road_btn: Button
var start_river_btn: Button
var finish_path_btn: Button
var undo_path_btn: Button
var pending_target_world := Vector3.ZERO

var is_drawing_lake := false
var draft_lake_world_pts := PackedVector2Array()

var is_drawing_path := false
var draft_path_kind := "kolyma_highway"
var draft_path_world_pts := PackedVector2Array()

var zoom_level: float = 2.0
var map_pan := Vector2.ZERO
var is_dragging := false
var last_mouse_pos := Vector2.ZERO
var current_heading_deg: float = 0.0

func _ready() -> void:
	layer = 50
	visible = false
	await get_tree().process_frame
	await get_tree().process_frame

	var root := get_tree().current_scene
	if not root:
		return

	terrain_builder = _find_terrain_builder(root)
	player_node = _find_player(root)
	lakes_manager = _find_lakes_manager(root)
	paths_manager = _find_paths_manager(root)
	_build_ui()
	get_viewport().size_changed.connect(_fit_frame_to_viewport)

func _find_terrain_builder(root: Node) -> Node3D:
	for n in root.find_children("*", "Node3D", true, false):
		if n.has_method("_sample_surface_y"):
			return n as Node3D
	return null

func _find_lakes_manager(root: Node) -> Node3D:
	for n in root.find_children("*", "Node3D", true, false):
		if n.has_method("add_lake_polygon"):
			return n as Node3D
	return null

func _find_paths_manager(root: Node) -> Node3D:
	for n in root.find_children("*", "Node3D", true, false):
		if n.has_method("add_path_polyline"):
			return n as Node3D
	return null

func _find_player(root: Node) -> Node3D:
	for ch in root.find_children("*", "CharacterBody3D", true, false):
		if ch is Node3D:
			return ch as Node3D
	for candidate in ["player", "Player"]:
		var n := root.get_node_or_null(candidate)
		if n and n is Node3D:
			return n as Node3D
	return null
func _input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo:
		var k := event as InputEventKey
		if k.keycode == KEY_M:
			_toggle_map()
			get_viewport().set_input_as_handled()
			return
		elif k.keycode == KEY_ESCAPE and visible:
			if is_drawing_lake:
				is_drawing_lake = false
				draft_lake_world_pts.clear()
				_update_map_view()
			elif is_drawing_path:
				is_drawing_path = false
				draft_path_world_pts.clear()
				_update_map_view()
			elif context_menu and context_menu.visible:
				context_menu.visible = false
			else:
				_toggle_map()
			get_viewport().set_input_as_handled()
			return
		elif (k.keycode == KEY_ENTER or k.keycode == KEY_KP_ENTER) and visible:
			if is_drawing_lake:
				_finish_drawing_lake()
				get_viewport().set_input_as_handled()
				return
			elif is_drawing_path:
				_finish_drawing_path()
				get_viewport().set_input_as_handled()
				return
		elif k.keycode == KEY_SPACE and visible:
			if context_menu:
				context_menu.visible = false
			_center_on_player()
			_update_map_view()
			get_viewport().set_input_as_handled()
			return

	if not visible:
		return

	if event is InputEventMouseButton:
		var mb := event as InputEventMouseButton
		if mb.button_index == MOUSE_BUTTON_WHEEL_UP and mb.pressed:
			if context_menu:
				context_menu.visible = false
			_zoom_at_cursor(1.28, mb.position)
			get_viewport().set_input_as_handled()
		elif mb.button_index == MOUSE_BUTTON_WHEEL_DOWN and mb.pressed:
			if context_menu:
				context_menu.visible = false
			_zoom_at_cursor(1.0 / 1.28, mb.position)
			get_viewport().set_input_as_handled()
		elif mb.button_index == MOUSE_BUTTON_RIGHT and mb.pressed:
			_open_teleport_menu(mb.position)
			get_viewport().set_input_as_handled()
		elif mb.button_index == MOUSE_BUTTON_LEFT:
			if context_menu and context_menu.visible:
				if context_menu.get_global_rect().has_point(mb.position):
					return
				elif mb.pressed:
					context_menu.visible = false
			if is_drawing_lake and mb.pressed and map_clip and map_clip.get_global_rect().has_point(mb.position):
				draft_lake_world_pts.append(_screen_to_world_xz(mb.position))
				_update_map_view()
				get_viewport().set_input_as_handled()
				return
			if is_drawing_path and mb.pressed and map_clip and map_clip.get_global_rect().has_point(mb.position):
				draft_path_world_pts.append(_screen_to_world_xz(mb.position))
				_update_map_view()
				get_viewport().set_input_as_handled()
				return
			is_dragging = mb.pressed
			last_mouse_pos = mb.position
			get_viewport().set_input_as_handled()

	elif event is InputEventMouseMotion:
		var mm := event as InputEventMouseMotion
		if is_dragging:
			map_pan += mm.position - last_mouse_pos
			last_mouse_pos = mm.position
		_update_map_view()
		if is_dragging:
			get_viewport().set_input_as_handled()

func _zoom_at_cursor(factor: float, screen_mouse_pos: Vector2) -> void:
	if not map_clip:
		return
	var old_zoom: float = zoom_level
	var new_zoom: float = clampf(old_zoom * factor, 1.0, 80.0)
	if is_equal_approx(old_zoom, new_zoom):
		return

	var local_mouse: Vector2 = screen_mouse_pos - map_clip.global_position
	var ratio: float = new_zoom / old_zoom
	map_pan = local_mouse - (local_mouse - map_pan) * ratio
	zoom_level = new_zoom
	_update_map_view()

func _toggle_map() -> void:
	visible = not visible
	if visible:
		if context_menu:
			context_menu.visible = false
		Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
		_fit_frame_to_viewport()
		_center_on_player()
		_update_map_view()
	else:
		is_dragging = false
		is_drawing_lake = false
		is_drawing_path = false
		draft_lake_world_pts.clear()
		draft_path_world_pts.clear()
		if context_menu:
			context_menu.visible = false
		Input.mouse_mode = Input.MOUSE_MODE_CAPTURED

func _process(_delta: float) -> void:
	if not visible:
		return
	_update_map_view()
func _build_ui() -> void:
	backdrop = ColorRect.new()
	backdrop.color = Color(0.03, 0.04, 0.05, 0.82)
	backdrop.mouse_filter = Control.MOUSE_FILTER_IGNORE
	backdrop.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(backdrop)

	map_frame = Panel.new()
	map_frame.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(map_frame)

	map_clip = Control.new()
	map_clip.clip_contents = true
	map_clip.mouse_filter = Control.MOUSE_FILTER_IGNORE
	map_clip.set_anchors_preset(Control.PRESET_FULL_RECT)
	map_clip.offset_left = 8.0
	map_clip.offset_top = 8.0
	map_clip.offset_right = -8.0
	map_clip.offset_bottom = -34.0
	map_frame.add_child(map_clip)

	var tex: Texture2D = null
	if terrain_builder and "cached_sat_tex" in terrain_builder and terrain_builder.cached_sat_tex:
		tex = terrain_builder.cached_sat_tex
	elif ResourceLoader.exists(sat_texture_path):
		tex = load(sat_texture_path)

	map_tex_rect = TextureRect.new()
	map_tex_rect.texture = tex
	map_tex_rect.mouse_filter = Control.MOUSE_FILTER_IGNORE
	map_tex_rect.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	map_tex_rect.stretch_mode = TextureRect.STRETCH_SCALE
	map_clip.add_child(map_tex_rect)

	grid_overlay = Control.new()
	grid_overlay.mouse_filter = Control.MOUSE_FILTER_IGNORE
	grid_overlay.set_anchors_preset(Control.PRESET_FULL_RECT)
	grid_overlay.draw.connect(_on_draw_grid)
	map_clip.add_child(grid_overlay)

	player_marker = Control.new()
	player_marker.mouse_filter = Control.MOUSE_FILTER_IGNORE
	player_marker.size = Vector2(24.0, 24.0)
	player_marker.pivot_offset = Vector2(12.0, 12.0)
	player_marker.draw.connect(_on_draw_marker)
	map_tex_rect.add_child(player_marker)

	compass_widget = Control.new()
	compass_widget.mouse_filter = Control.MOUSE_FILTER_IGNORE
	compass_widget.set_anchors_preset(Control.PRESET_TOP_RIGHT)
	compass_widget.offset_left = -104.0
	compass_widget.offset_top = 10.0
	compass_widget.offset_right = -10.0
	compass_widget.offset_bottom = 122.0
	compass_widget.draw.connect(_on_draw_compass)
	map_clip.add_child(compass_widget)

	scale_widget = Control.new()
	scale_widget.mouse_filter = Control.MOUSE_FILTER_IGNORE
	scale_widget.set_anchors_preset(Control.PRESET_BOTTOM_LEFT)
	scale_widget.offset_left = 10.0
	scale_widget.offset_top = -48.0
	scale_widget.offset_right = 235.0
	scale_widget.offset_bottom = -8.0
	scale_widget.draw.connect(_on_draw_scale_bar)
	map_clip.add_child(scale_widget)

	coords_label = Label.new()
	coords_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	coords_label.set_anchors_preset(Control.PRESET_BOTTOM_WIDE)
	coords_label.offset_left = 8.0
	coords_label.offset_top = -28.0
	coords_label.offset_right = -8.0
	coords_label.offset_bottom = -4.0
	coords_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	coords_label.add_theme_font_size_override("font_size", 12)
	map_frame.add_child(coords_label)

	context_menu = PanelContainer.new()
	context_menu.visible = false
	context_menu.z_index = 10
	add_child(context_menu)

	var vbox := VBoxContainer.new()
	vbox.add_theme_constant_override("separation", 4)
	context_menu.add_child(vbox)

	context_title = Label.new()
	context_title.add_theme_font_size_override("font_size", 12)
	context_title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	vbox.add_child(context_title)

	teleport_btn = Button.new()
	teleport_btn.text = "Переместиться сюда"
	teleport_btn.pressed.connect(_on_teleport_pressed)
	vbox.add_child(teleport_btn)

	start_highway_btn = Button.new()
	start_highway_btn.text = "Трасса «Колыма» (11 м)"
	start_highway_btn.pressed.connect(func() -> void: _start_drawing_path("kolyma_highway"))
	vbox.add_child(start_highway_btn)

	start_forest_road_btn = Button.new()
	start_forest_road_btn.text = "Лесная дорога (4.6 м)"
	start_forest_road_btn.pressed.connect(func() -> void: _start_drawing_path("forest_road"))
	vbox.add_child(start_forest_road_btn)

	start_river_btn = Button.new()
	start_river_btn.text = "Река / ручей (18 м)"
	start_river_btn.pressed.connect(func() -> void: _start_drawing_path("river"))
	vbox.add_child(start_river_btn)

	finish_path_btn = Button.new()
	finish_path_btn.text = "Готово: построить путь (Enter)"
	finish_path_btn.visible = false
	finish_path_btn.pressed.connect(_finish_drawing_path)
	vbox.add_child(finish_path_btn)

	undo_path_btn = Button.new()
	undo_path_btn.text = "Удалить последний путь"
	undo_path_btn.pressed.connect(_on_undo_last_path)
	vbox.add_child(undo_path_btn)

	start_lake_btn = Button.new()
	start_lake_btn.text = "Выделить озеро (точки ЛКМ)"
	start_lake_btn.pressed.connect(_start_drawing_lake)
	vbox.add_child(start_lake_btn)

	finish_lake_btn = Button.new()
	finish_lake_btn.text = "Готово: создать озеро (Enter)"
	finish_lake_btn.visible = false
	finish_lake_btn.pressed.connect(_finish_drawing_lake)
	vbox.add_child(finish_lake_btn)

	undo_lake_btn = Button.new()
	undo_lake_btn.text = "Удалить последнее озеро"
	undo_lake_btn.pressed.connect(_on_undo_last_lake)
	vbox.add_child(undo_lake_btn)

	_fit_frame_to_viewport()
func _screen_to_world_xz(screen_pos: Vector2) -> Vector2:
	var local_in_tex: Vector2 = screen_pos - map_tex_rect.global_position
	var uv := Vector2(
		clampf(local_in_tex.x / maxf(1.0, map_tex_rect.size.x), 0.0, 1.0),
		clampf(local_in_tex.y / maxf(1.0, map_tex_rect.size.y), 0.0, 1.0)
	)
	var t_off: Vector3 = terrain_builder.get("terrain_offset") if "terrain_offset" in terrain_builder else Vector3.ZERO
	var m_size: float = terrain_builder.get("map_size_meters") if "map_size_meters" in terrain_builder else 61440.0
	var half: float = m_size * 0.5
	return Vector2((uv.x * m_size - half) + t_off.x, (uv.y * m_size - half) + t_off.z)

func _world_xz_to_clip_pos(world_xz: Vector2) -> Vector2:
	var t_off: Vector3 = terrain_builder.get("terrain_offset") if "terrain_offset" in terrain_builder else Vector3.ZERO
	var m_size: float = terrain_builder.get("map_size_meters") if "map_size_meters" in terrain_builder else 61440.0
	var half: float = m_size * 0.5
	var u: float = ((world_xz.x - t_off.x) + half) / m_size
	var v: float = ((world_xz.y - t_off.z) + half) / m_size
	return map_pan + Vector2(u, v) * map_tex_rect.size

func _open_teleport_menu(screen_pos: Vector2) -> void:
	if not map_clip or not map_tex_rect or not terrain_builder:
		return
	if not map_clip.get_global_rect().has_point(screen_pos):
		return

	var w_xz := _screen_to_world_xz(screen_pos)
	var t_off: Vector3 = terrain_builder.get("terrain_offset") if "terrain_offset" in terrain_builder else Vector3.ZERO
	var surface_y: float = terrain_builder.call("_sample_surface_y", w_xz.x - t_off.x, w_xz.y - t_off.z) + t_off.y

	pending_target_world = Vector3(w_xz.x, surface_y + 1.8, w_xz.y)
	context_title.text = "X: %d м  Z: %d м  (Высота: %d м)" % [int(w_xz.x), int(w_xz.y), int(surface_y)]
	var busy := is_drawing_lake or is_drawing_path
	start_lake_btn.visible = not busy
	start_highway_btn.visible = not busy
	start_forest_road_btn.visible = not busy
	start_river_btn.visible = not busy
	finish_lake_btn.visible = is_drawing_lake and draft_lake_world_pts.size() >= 3
	finish_path_btn.visible = is_drawing_path and draft_path_world_pts.size() >= 2
	context_menu.visible = true

	var vp := get_viewport().get_visible_rect().size
	var menu_sz := context_menu.get_combined_minimum_size()
	context_menu.position = Vector2(
		clampf(screen_pos.x, 8.0, maxf(8.0, vp.x - menu_sz.x - 8.0)),
		clampf(screen_pos.y, 8.0, maxf(8.0, vp.y - menu_sz.y - 8.0))
	)

func _start_drawing_path(kind: String) -> void:
	is_drawing_lake = false
	is_drawing_path = true
	draft_path_kind = kind
	draft_path_world_pts = PackedVector2Array([Vector2(pending_target_world.x, pending_target_world.z)])
	if context_menu:
		context_menu.visible = false
	_update_map_view()

func _finish_drawing_path() -> void:
	if not paths_manager:
		var root := get_tree().current_scene
		if root:
			paths_manager = _find_paths_manager(root)
	if paths_manager and draft_path_world_pts.size() >= 2:
		var w := 11.0 if draft_path_kind == "kolyma_highway" else (4.6 if draft_path_kind == "forest_road" else 18.0)
		paths_manager.call("add_path_polyline", draft_path_kind, draft_path_world_pts, w)
	is_drawing_path = false
	draft_path_world_pts.clear()
	if context_menu:
		context_menu.visible = false
	_update_map_view()

func _on_undo_last_path() -> void:
	if not paths_manager:
		var root := get_tree().current_scene
		if root:
			paths_manager = _find_paths_manager(root)
	if paths_manager:
		paths_manager.call("clear_last_path")
	if context_menu:
		context_menu.visible = false
	_update_map_view()

func _start_drawing_lake() -> void:
	is_drawing_path = false
	is_drawing_lake = true
	draft_lake_world_pts = PackedVector2Array([Vector2(pending_target_world.x, pending_target_world.z)])
	if context_menu:
		context_menu.visible = false
	_update_map_view()

func _finish_drawing_lake() -> void:
	if not lakes_manager:
		var root := get_tree().current_scene
		if root:
			lakes_manager = _find_lakes_manager(root)
	if lakes_manager and draft_lake_world_pts.size() >= 3:
		lakes_manager.call("add_lake_polygon", draft_lake_world_pts, 0.9)
	is_drawing_lake = false
	draft_lake_world_pts.clear()
	if context_menu:
		context_menu.visible = false
	_update_map_view()

func _on_undo_last_lake() -> void:
	if not lakes_manager:
		var root := get_tree().current_scene
		if root:
			lakes_manager = _find_lakes_manager(root)
	if lakes_manager:
		lakes_manager.call("clear_last_lake")
	if context_menu:
		context_menu.visible = false
	_update_map_view()

func _on_teleport_pressed() -> void:
	var root := get_tree().current_scene
	if root:
		for ch in root.find_children("*", "CharacterBody3D", true, false):
			if ch is CharacterBody3D:
				var cb := ch as CharacterBody3D
				cb.global_position = pending_target_world
				cb.velocity = Vector3.ZERO
		for candidate in ["player", "Player"]:
			var p_root := root.get_node_or_null(candidate)
			if p_root and p_root is Node3D and not (p_root is CharacterBody3D):
				(p_root as Node3D).global_position = pending_target_world

	if context_menu:
		context_menu.visible = false
	if visible:
		_toggle_map()
func _fit_frame_to_viewport() -> void:
	if not map_frame:
		return
	var vp := get_viewport().get_visible_rect().size
	var side: float = maxf(320.0, minf(vp.x - 28.0, vp.y - 24.0))
	map_frame.size = Vector2(side, side)
	map_frame.position = (vp - map_frame.size) * 0.5

func _on_draw_marker() -> void:
	var pts := PackedVector2Array([Vector2(12.0, 2.0), Vector2(20.0, 21.0), Vector2(12.0, 16.5), Vector2(4.0, 21.0)])
	player_marker.draw_colored_polygon(pts, Color(0.95, 0.16, 0.14, 1.0))
	pts.append(pts[0])
	player_marker.draw_polyline(pts, Color(1.0, 1.0, 1.0, 0.95), 2.0, true)

func _on_draw_compass() -> void:
	var font := ThemeDB.fallback_font
	var center := Vector2(47.0, 45.0)
	compass_widget.draw_rect(Rect2(Vector2.ZERO, compass_widget.size), Color(0.04, 0.05, 0.07, 0.78), true)
	compass_widget.draw_rect(Rect2(Vector2.ZERO, compass_widget.size), Color(0.75, 0.80, 0.85, 0.35), false, 1.0)
	compass_widget.draw_arc(center, 34.0, 0.0, TAU, 36, Color(0.85, 0.88, 0.92, 0.55), 1.5, true)
	compass_widget.draw_colored_polygon(PackedVector2Array([center + Vector2(0, -22), center + Vector2(6, 0), center + Vector2(-6, 0)]), Color(0.92, 0.18, 0.15, 0.95))
	compass_widget.draw_colored_polygon(PackedVector2Array([center + Vector2(0, 22), center + Vector2(6, 0), center + Vector2(-6, 0)]), Color(0.85, 0.88, 0.92, 0.85))
	compass_widget.draw_circle(center, 3.0, Color(0.12, 0.14, 0.16, 1.0))
	compass_widget.draw_string(font, center + Vector2(-5, -24), "С", HORIZONTAL_ALIGNMENT_CENTER, -1, 12, Color(1.0, 0.35, 0.32, 1.0))
	compass_widget.draw_string(font, center + Vector2(-5, 34), "Ю", HORIZONTAL_ALIGNMENT_CENTER, -1, 11, Color(0.9, 0.92, 0.95, 0.9))
	compass_widget.draw_string(font, center + Vector2(-32, 4), "З", HORIZONTAL_ALIGNMENT_CENTER, -1, 11, Color(0.9, 0.92, 0.95, 0.9))
	compass_widget.draw_string(font, center + Vector2(23, 4), "В", HORIZONTAL_ALIGNMENT_CENTER, -1, 11, Color(0.9, 0.92, 0.95, 0.9))
	var az_str := "%03d° %s" % [int(roundf(current_heading_deg)) % 360, _heading_to_ru(current_heading_deg)]
	compass_widget.draw_string(font, Vector2(11.0, 102.0), az_str, HORIZONTAL_ALIGNMENT_CENTER, 72, 12, Color(0.95, 0.96, 0.98, 1.0))

func _heading_to_ru(deg: float) -> String:
	var d := fmod(deg + 360.0, 360.0)
	if d < 22.5 or d >= 337.5: return "С"
	if d < 67.5: return "СВ"
	if d < 112.5: return "В"
	if d < 157.5: return "ЮВ"
	if d < 202.5: return "Ю"
	if d < 247.5: return "ЮЗ"
	if d < 292.5: return "З"
	return "СЗ"

func _on_draw_grid() -> void:
	if not map_clip or not map_tex_rect:
		return
	var font := ThemeDB.fallback_font
	var m_size: float = terrain_builder.get("map_size_meters") if (terrain_builder and "map_size_meters" in terrain_builder) else 61440.0
	var px_per_m: float = map_tex_rect.size.x / m_size

	var step_m: float = 5000.0
	if zoom_level >= 32.0: step_m = 100.0
	elif zoom_level >= 16.0: step_m = 250.0
	elif zoom_level >= 8.0: step_m = 500.0
	elif zoom_level >= 4.0: step_m = 1000.0
	elif zoom_level >= 2.0: step_m = 2000.0

	var line_col := Color(0.92, 0.96, 1.0, 0.22)
	var text_col := Color(0.95, 0.98, 1.0, 0.72)

	var x_m: float = 0.0
	while x_m <= m_size + 1.0:
		var sx: float = map_pan.x + x_m * px_per_m
		if sx >= 0.0 and sx <= map_clip.size.x:
			grid_overlay.draw_line(Vector2(sx, 0.0), Vector2(sx, map_clip.size.y), line_col, 1.0)
			if x_m > 0.0 and x_m < m_size:
				grid_overlay.draw_string(font, Vector2(sx + 3.0, 14.0), "%.3f°" % lerpf(LON_WEST, LON_EAST, x_m / m_size), HORIZONTAL_ALIGNMENT_LEFT, -1, 10, text_col)
		x_m += step_m

	var z_m: float = 0.0
	while z_m <= m_size + 1.0:
		var sy: float = map_pan.y + z_m * px_per_m
		if sy >= 0.0 and sy <= map_clip.size.y:
			grid_overlay.draw_line(Vector2(0.0, sy), Vector2(map_clip.size.x, sy), line_col, 1.0)
			if z_m > 0.0 and z_m < m_size:
				grid_overlay.draw_string(font, Vector2(4.0, sy - 3.0), "%.3f°" % lerpf(LAT_NORTH, LAT_SOUTH, z_m / m_size), HORIZONTAL_ALIGNMENT_LEFT, -1, 10, text_col)
		z_m += step_m

	if lakes_manager and "saved_polygons" in lakes_manager:
		for entry in lakes_manager.saved_polygons:
			if entry is Dictionary and entry.has("points"):
				var scr_pts := PackedVector2Array()
				for pair in entry["points"]:
					scr_pts.append(_world_xz_to_clip_pos(Vector2(float(pair[0]), float(pair[1]))))
				if scr_pts.size() >= 3:
					grid_overlay.draw_colored_polygon(scr_pts, Color(0.15, 0.65, 0.95, 0.25))
					scr_pts.append(scr_pts[0])
					grid_overlay.draw_polyline(scr_pts, Color(0.35, 0.85, 1.0, 0.90), 2.0, true)

	if paths_manager and "saved_paths" in paths_manager:
		for entry in paths_manager.saved_paths:
			if entry is Dictionary and entry.has("points"):
				var p_kind: String = str(entry.get("kind", "kolyma_highway"))
				var p_col := Color(0.95, 0.58, 0.14, 0.92) if p_kind == "kolyma_highway" else (Color(0.76, 0.56, 0.34, 0.90) if p_kind == "forest_road" else Color(0.20, 0.78, 1.0, 0.92))
				var scr_pts := PackedVector2Array()
				for pair in entry["points"]:
					scr_pts.append(_world_xz_to_clip_pos(Vector2(float(pair[0]), float(pair[1]))))
				if scr_pts.size() >= 2:
					grid_overlay.draw_polyline(scr_pts, p_col, 3.0 if p_kind != "forest_road" else 2.0, true)

	if is_drawing_lake and draft_lake_world_pts.size() >= 1:
		var d_pts := PackedVector2Array()
		for wp: Vector2 in draft_lake_world_pts:
			var sp := _world_xz_to_clip_pos(wp)
			d_pts.append(sp)
			grid_overlay.draw_circle(sp, 4.0, Color(0.2, 0.95, 1.0, 1.0))
		if d_pts.size() >= 2:
			grid_overlay.draw_polyline(d_pts, Color(0.2, 0.95, 1.0, 0.95), 2.5, true)

	if is_drawing_path and draft_path_world_pts.size() >= 1:
		var d_col := Color(0.98, 0.62, 0.15, 1.0) if draft_path_kind == "kolyma_highway" else (Color(0.82, 0.62, 0.38, 1.0) if draft_path_kind == "forest_road" else Color(0.25, 0.85, 1.0, 1.0))
		var p_pts := PackedVector2Array()
		for wp: Vector2 in draft_path_world_pts:
			var sp := _world_xz_to_clip_pos(wp)
			p_pts.append(sp)
			grid_overlay.draw_circle(sp, 4.0, d_col)
		if p_pts.size() >= 2:
			grid_overlay.draw_polyline(p_pts, d_col, 3.0, true)
func _on_draw_scale_bar() -> void:
	if not map_tex_rect:
		return
	var font := ThemeDB.fallback_font
	var m_size: float = terrain_builder.get("map_size_meters") if (terrain_builder and "map_size_meters" in terrain_builder) else 61440.0
	var px_per_m: float = map_tex_rect.size.x / m_size
	var chosen_m: float = 2000.0
	for c_m: float in [10000.0, 5000.0, 2000.0, 1000.0, 500.0, 250.0, 100.0]:
		var w_px: float = c_m * px_per_m
		if w_px >= 65.0 and w_px <= 165.0:
			chosen_m = c_m
			break
	var bar_w: float = clampf(chosen_m * px_per_m, 40.0, 175.0)
	scale_widget.draw_rect(Rect2(Vector2.ZERO, Vector2(bar_w + 24.0, 38.0)), Color(0.04, 0.05, 0.07, 0.78), true)
	scale_widget.draw_rect(Rect2(Vector2.ZERO, Vector2(bar_w + 24.0, 38.0)), Color(0.75, 0.80, 0.85, 0.35), false, 1.0)
	var p0 := Vector2(12.0, 25.0)
	var half_w: float = bar_w * 0.5
	scale_widget.draw_rect(Rect2(p0, Vector2(half_w, 5.0)), Color(0.95, 0.96, 0.98, 0.95), true)
	scale_widget.draw_rect(Rect2(p0 + Vector2(half_w, 0.0), Vector2(half_w, 5.0)), Color(0.15, 0.17, 0.20, 0.95), true)
	scale_widget.draw_rect(Rect2(p0, Vector2(bar_w, 5.0)), Color(1.0, 1.0, 1.0, 0.9), false, 1.0)
	var label_str := ("%d км" % int(chosen_m / 1000.0)) if chosen_m >= 1000.0 else ("%d м" % int(chosen_m))
	var ratio_str := "1 : %d" % int(roundf(m_size / (map_tex_rect.size.x * 0.00026)))
	scale_widget.draw_string(font, Vector2(12.0, 16.0), "%s  (%s)" % [label_str, ratio_str], HORIZONTAL_ALIGNMENT_LEFT, -1, 11, Color(0.95, 0.96, 0.98, 1.0))

func _get_player_uv() -> Vector2:
	if not terrain_builder:
		return Vector2(0.5, 0.5)
	if not player_node or not is_instance_valid(player_node):
		var root := get_tree().current_scene
		if root:
			player_node = _find_player(root)
	if not player_node:
		return Vector2(0.5, 0.5)
	var t_off: Vector3 = terrain_builder.get("terrain_offset") if "terrain_offset" in terrain_builder else Vector3.ZERO
	var m_size: float = terrain_builder.get("map_size_meters") if "map_size_meters" in terrain_builder else 61440.0
	var half: float = m_size * 0.5
	return Vector2(clampf(((player_node.global_position.x - t_off.x) + half) / m_size, 0.0, 1.0), clampf(((player_node.global_position.z - t_off.z) + half) / m_size, 0.0, 1.0))

func _get_base_map_size() -> float:
	return maxf(map_clip.size.x, map_clip.size.y) if map_clip else 560.0

func _center_on_player() -> void:
	if not map_clip or not map_tex_rect:
		return
	var tex_sz := Vector2.ONE * (_get_base_map_size() * zoom_level)
	map_pan = (map_clip.size * 0.5) - (_get_player_uv() * tex_sz)

func _update_map_view() -> void:
	if not map_clip or not map_tex_rect or not player_marker:
		return
	var view_sz := map_clip.size
	var tex_sz := Vector2.ONE * (_get_base_map_size() * zoom_level)
	map_tex_rect.size = tex_sz
	map_pan.x = clampf(map_pan.x, minf(0.0, view_sz.x - tex_sz.x), 0.0)
	map_pan.y = clampf(map_pan.y, minf(0.0, view_sz.y - tex_sz.y), 0.0)
	map_tex_rect.position = map_pan

	var uv := _get_player_uv()
	player_marker.position = (uv * tex_sz) - Vector2(12.0, 12.0)

	if player_node and is_instance_valid(player_node):
		var fwd := -player_node.global_transform.basis.z
		var cam := get_viewport().get_camera_3d()
		if cam:
			fwd = -cam.global_transform.basis.z
		var rad := atan2(fwd.x, -fwd.z)
		player_marker.rotation = rad
		current_heading_deg = fmod(rad_to_deg(rad) + 360.0, 360.0)

		if coords_label:
			if is_drawing_lake:
				coords_label.text = "РЕЖИМ ОЗЕРА: кликайте ЛКМ по берегу (%d точек) -> Enter или ПКМ 'Готово' (Esc — отмена)" % draft_lake_world_pts.size()
			elif is_drawing_path:
				var k_name := "ТРАССА КОЛЫМА" if draft_path_kind == "kolyma_highway" else ("ЛЕСНАЯ ДОРОГА" if draft_path_kind == "forest_road" else "РЕКА / РУЧЕЙ")
				coords_label.text = "РЕЖИМ [%s]: кликайте ЛКМ по маршруту (%d точек) -> Enter чтобы построить (Esc — отмена)" % [k_name, draft_path_world_pts.size()]
			else:
				var p := player_node.global_position
				coords_label.text = "%.4f° с.ш.  %.4f° в.д.  |  X: %d м  Z: %d м  |  Высота: %d м  |  ПКМ — меню" % [lerpf(LAT_NORTH, LAT_SOUTH, uv.y), lerpf(LON_WEST, LON_EAST, uv.x), int(p.x), int(p.z), int(p.y)]

	if grid_overlay:
		grid_overlay.queue_redraw()
	if compass_widget:
		compass_widget.queue_redraw()
	if scale_widget:
		scale_widget.queue_redraw()
