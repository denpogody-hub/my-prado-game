extends Node3D

@export var larch_pack_path: String = "res://models/karamken_larch_pack.glb"
@export var impostor_texture_a_path: String = "res://larch_tree.png"
@export var impostor_texture_b_path: String = "res://larch_tree1.png"
@export var cell_size: float = 64.0
@export var ring_radius_cells: int = 2
@export var trees_per_variant_in_cell: int = 8
@export var max_variants: int = 3
@export_range(0.1, 1.0, 0.05) var density_multiplier: float = 0.94
@export var far_cell_size: float = 192.0
@export var far_ring_radius_cells: int = 3
@export var far_trees_per_cell: int = 110

const STATE_PATH := "user://karamken_forest_state.json"

var terrain_builder: Node3D
var terrain_mat: ShaderMaterial
var player_node: Node3D
var lakes_manager: Node3D
var larch_materials: Array[ShaderMaterial] = []
var variant_meshes: Array[Mesh] = []
var variant_trunk_radii: Array[float] = []
var variant_trunk_heights: Array[float] = []
var pool_nodes: Array[MultiMeshInstance3D] = []
var active_cells: Dictionary = {}
var pending_cells: Array[Vector2i] = []
var in_flight_near: Dictionary = {}
var last_center_cell := Vector2i(99999, 99999)
var far_mesh: Mesh
var far_mat: ShaderMaterial
var far_pool: Array[MultiMeshInstance3D] = []
var far_active_cells: Dictionary = {}
var far_pending_cells: Array[Vector2i] = []
var in_flight_far: Dictionary = {}
var last_far_cell := Vector2i(99999, 99999)
var trunk_colliders_by_cell: Dictionary = {}
var trunk_collider_pool: Array[CollisionShape3D] = []
var trunk_collider_body: StaticBody3D
var last_col_cell := Vector2i(99999, 99999)
var job_mutex := Mutex.new()
var completed_jobs: Array[Dictionary] = []
var shutting_down: bool = false
var last_player_pos := Vector3(99999.0, 99999.0, 99999.0)
var last_winter_state: int = -1
var forest_valley_noise: FastNoiseLite
var grove_noise: FastNoiseLite
var modified_trees: Dictionary = {}
var live_tree_nodes: Dictionary = {}
var stump_nodes: Dictionary = {}
var fallen_logs_list: Array[Node3D] = []
var pickup_items_list: Array[Node3D] = []
var bark_mat_shared: ShaderMaterial
var foliage_mat_shared: ShaderMaterial
var brushwood_count: int = 0
var logs_count: int = 0
var hud_inv_label: Label
var ctx_panel: PanelContainer
var ctx_vbox: VBoxContainer
var ctx_anchor_pos: Vector3 = Vector3.ZERO


func _ready() -> void:
	await get_tree().process_frame
	await get_tree().process_frame
	var root := get_tree().current_scene
	if not root:
		return
	terrain_builder = _find_terrain_builder(root)
	player_node = _find_player(root)
	lakes_manager = _find_lakes_manager(root)
	if not terrain_builder:
		return
	var terrain := terrain_builder.get_node_or_null("SeamlessTerrain") as MeshInstance3D
	if terrain and terrain.material_override is ShaderMaterial:
		terrain_mat = terrain.material_override as ShaderMaterial
	_load_state()
	_build_interaction_hud()
	_init_larch_streaming()
	_restore_felled_trees()


func _exit_tree() -> void:
	shutting_down = true
	_save_state()


# ---------- Сохранение ----------

func _load_state() -> void:
	if not FileAccess.file_exists(STATE_PATH):
		return
	var f := FileAccess.open(STATE_PATH, FileAccess.READ)
	if not f:
		return
	var parsed = JSON.parse_string(f.get_as_text())
	f.close()
	if not (parsed is Dictionary):
		return
	var trees = parsed.get("trees", {})
	if trees is Dictionary:
		modified_trees = trees
	var inv = parsed.get("inv", {})
	if inv is Dictionary:
		brushwood_count = int(inv.get("brushwood", 0))
		logs_count = int(inv.get("logs", 0))
	print("=== ЛЕС: загружено изменённых деревьев %d ===" % modified_trees.size())


func _save_state() -> void:
	var data := {
		"trees": modified_trees,
		"inv": {"brushwood": brushwood_count, "logs": logs_count}
	}
	var f := FileAccess.open(STATE_PATH, FileAccess.WRITE)
	if f:
		f.store_string(JSON.stringify(data))
		f.close()


func _basis_to_arr(b: Basis) -> Array:
	return [b.x.x, b.x.y, b.x.z, b.y.x, b.y.y, b.y.z, b.z.x, b.z.y, b.z.z]


func _arr_to_basis(a: Array) -> Basis:
	if a.size() < 9:
		return Basis()
	return Basis(
		Vector3(float(a[0]), float(a[1]), float(a[2])),
		Vector3(float(a[3]), float(a[4]), float(a[5])),
		Vector3(float(a[6]), float(a[7]), float(a[8])))


func _vec_to_arr(v: Vector3) -> Array:
	return [v.x, v.y, v.z]


func _arr_to_vec(a: Array) -> Vector3:
	if a.size() < 3:
		return Vector3.ZERO
	return Vector3(float(a[0]), float(a[1]), float(a[2]))


func _remember(uid: String, item: Dictionary, extra: Dictionary) -> void:
	var st: Dictionary = modified_trees.get(uid, {})
	st["pos"] = _vec_to_arr(item["pos"])
	st["rot"] = _basis_to_arr(item["rot"])
	st["scale"] = _vec_to_arr(item["scale"])
	st["r"] = float(item["r"])
	st["h"] = float(item["h"])
	st["v"] = int(item["v"])
	for k: String in extra.keys():
		st[k] = extra[k]
	modified_trees[uid] = st
	_save_state()


# Восстанавливаем пень и упавшее дерево ТОЧНО как при рубке:
# тот же меш, тот же срез, тот же наклон и позиция покоя.
func _restore_felled_trees() -> void:
	if variant_meshes.is_empty():
		return
	var restored: int = 0
	for uid in modified_trees.keys():
		var st: Dictionary = modified_trees[uid]
		if not bool(st.get("felled", false)):
			continue
		var v_idx: int = clampi(int(st.get("v", 0)), 0, variant_meshes.size() - 1)
		var src_mesh: Mesh = variant_meshes[v_idx]
		if bool(st.get("branches_broken", false)):
			src_mesh = _build_mesh_without_surface(src_mesh, 1)
		var cut_y: float = float(st.get("cut_y", 0.6))
		var parts := _split_tree_mesh_at_y(src_mesh, cut_y)
		var rot_b: Basis = _arr_to_basis(st.get("rot", []))
		var scale_v: Vector3 = _arr_to_vec(st.get("scale", [1, 1, 1]))
		var t_pos: Vector3 = _arr_to_vec(st.get("pos", []))
		var bark_mat: Material = variant_meshes[v_idx].surface_get_material(0)
		if not bark_mat:
			bark_mat = bark_mat_shared

		var stump_mi := MeshInstance3D.new()
		stump_mi.name = "Stump_" + str(uid)
		stump_mi.mesh = parts["stump"]
		stump_mi.transform = Transform3D(rot_b.scaled(scale_v), t_pos)
		stump_mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
		add_child(stump_mi)
		stump_nodes[uid] = stump_mi

		if not bool(st.get("log_removed", false)):
			var f_dir: Vector3 = _arr_to_vec(st.get("fall_dir", [0, 0, 1]))
			var end_basis: Basis = _arr_to_basis(st.get("end_basis", []))
			var end_pos: Vector3 = _arr_to_vec(st.get("end_pos", []))
			var log_pivot := Node3D.new()
			log_pivot.name = "FallenLarch_" + str(uid)
			log_pivot.set_meta("uid", str(uid))
			log_pivot.set_meta("hits", int(st.get("log_hits", 0)))
			log_pivot.set_meta("bark_mat", bark_mat)
			log_pivot.set_meta("fall_dir", f_dir)
			log_pivot.set_meta("r", float(st.get("r", 0.2)))
			log_pivot.set_meta("h", float(st.get("h", 6.0)))
			add_child(log_pivot)
			log_pivot.global_position = end_pos
			log_pivot.basis = end_basis
			var top_mi := MeshInstance3D.new()
			top_mi.mesh = parts["top"]
			top_mi.transform = Transform3D(rot_b.scaled(scale_v), Vector3.ZERO)
			top_mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
			log_pivot.add_child(top_mi)
			fallen_logs_list.append(log_pivot)
		restored += 1
	if restored > 0:
		print("=== ЛЕС: восстановлено срубленных деревьев %d ===" % restored)


func _build_interaction_hud() -> void:
	var layer := CanvasLayer.new()
	layer.name = "ForestInteractionHUD"
	add_child(layer)
	hud_inv_label = Label.new()
	hud_inv_label.anchor_left = 1.0
	hud_inv_label.anchor_right = 1.0
	hud_inv_label.offset_left = -260.0
	hud_inv_label.offset_right = -24.0
	hud_inv_label.offset_top = 24.0
	hud_inv_label.offset_bottom = 84.0
	hud_inv_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	hud_inv_label.add_theme_font_size_override("font_size", 17)
	hud_inv_label.add_theme_color_override("font_color", Color(0.92, 0.90, 0.82))
	hud_inv_label.add_theme_color_override("font_outline_color", Color(0.05, 0.06, 0.05, 0.85))
	hud_inv_label.add_theme_constant_override("outline_size", 3)
	layer.add_child(hud_inv_label)
	_refresh_inv_hud()
	ctx_panel = PanelContainer.new()
	ctx_panel.visible = false
	ctx_panel.anchor_left = 0.5
	ctx_panel.anchor_right = 0.5
	ctx_panel.anchor_top = 0.5
	ctx_panel.anchor_bottom = 0.5
	ctx_panel.offset_left = -150.0
	ctx_panel.offset_right = 150.0
	ctx_panel.offset_top = -70.0
	ctx_panel.offset_bottom = 70.0
	layer.add_child(ctx_panel)
	var margin := MarginContainer.new()
	for s: String in ["margin_left", "margin_right", "margin_top", "margin_bottom"]:
		margin.add_theme_constant_override(s, 10)
	ctx_panel.add_child(margin)
	ctx_vbox = VBoxContainer.new()
	ctx_vbox.add_theme_constant_override("separation", 6)
	margin.add_child(ctx_vbox)


func _refresh_inv_hud() -> void:
	if hud_inv_label:
		hud_inv_label.text = "Хворост (ветки): %d\nБрёвна лиственницы: %d" % [brushwood_count, logs_count]


func is_context_menu_open() -> bool:
	return ctx_panel != null and ctx_panel.visible


func close_context_menu() -> void:
	if ctx_panel and ctx_panel.visible:
		ctx_panel.visible = false
		Input.mouse_mode = Input.MOUSE_MODE_CAPTURED


func toggle_context_menu_at(p_pos: Vector3) -> void:
	if is_context_menu_open():
		close_context_menu()
		return
	for ch in ctx_vbox.get_children():
		ctx_vbox.remove_child(ch)
		ch.queue_free()
	var title_lbl := Label.new()
	title_lbl.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	var has_actions := false
	var near_pick := _find_nearest_pickup(p_pos, 2.5)
	if near_pick:
		var p_kind: String = near_pick.get_meta("kind", "brushwood")
		title_lbl.text = "Хворост на земле" if p_kind == "brushwood" else "Бревно лиственницы"
		ctx_vbox.add_child(title_lbl)
		var btn_p := Button.new()
		btn_p.text = "Подобрать хворост [E]" if p_kind == "brushwood" else "Подобрать бревно [E]"
		btn_p.pressed.connect(func() -> void:
			close_context_menu()
			if player_node and player_node.has_method("perform_forest_interact_action"):
				player_node.call("perform_forest_interact_action")
			else:
				try_interact_forest(p_pos))
		ctx_vbox.add_child(btn_p)
		has_actions = true
	var near_log := _find_nearest_fallen_log(p_pos, 3.2)
	if not has_actions and near_log:
		var l_hits: int = near_log.get_meta("hits", 0)
		title_lbl.text = "Поваленная лиственница"
		ctx_vbox.add_child(title_lbl)
		var btn_l := Button.new()
		btn_l.text = "Разрубить на брёвна (%d / 3) [G]" % l_hits
		btn_l.pressed.connect(func() -> void:
			close_context_menu()
			if player_node and player_node.has_method("perform_forest_chop_action"):
				player_node.call("perform_forest_chop_action")
			else:
				try_chop_forest(p_pos, Vector3.FORWARD))
		ctx_vbox.add_child(btn_l)
		has_actions = true
	var tree := _find_nearest_standing_tree(p_pos, 2.8)
	if not has_actions and not tree.is_empty():
		var hits: int = int(tree.get("hits", 0))
		title_lbl.text = "Лиственница"
		ctx_vbox.add_child(title_lbl)
		if not bool(tree.get("branches_broken", false)):
			var btn_b := Button.new()
			btn_b.text = "Сломать ветки на хворост [E]"
			btn_b.pressed.connect(func() -> void:
				close_context_menu()
				if player_node and player_node.has_method("perform_forest_interact_action"):
					player_node.call("perform_forest_interact_action")
				else:
					try_interact_forest(p_pos))
			ctx_vbox.add_child(btn_b)
		var btn_c := Button.new()
		btn_c.text = "Рубить дерево (%d / 4) [G]" % hits
		btn_c.pressed.connect(func() -> void:
			close_context_menu()
			if player_node and player_node.has_method("perform_forest_chop_action"):
				player_node.call("perform_forest_chop_action")
			else:
				try_chop_forest(p_pos, Vector3.FORWARD))
		ctx_vbox.add_child(btn_c)
		has_actions = true
	if not has_actions:
		return
	var btn_close := Button.new()
	btn_close.text = "Закрыть [ПКМ / Esc]"
	btn_close.pressed.connect(close_context_menu)
	ctx_vbox.add_child(btn_close)
	ctx_anchor_pos = p_pos
	ctx_panel.visible = true
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE


func _find_terrain_builder(root: Node) -> Node3D:
	for n in root.find_children("*", "Node3D", true, false):
		if n.has_method("get_terrain_sample_info"):
			return n as Node3D
	return null


func _find_lakes_manager(root: Node) -> Node3D:
	for n in root.find_children("*", "Node3D", true, false):
		if n.has_method("is_point_in_lake"):
			return n as Node3D
	return null


func _find_player(root: Node) -> Node3D:
	for candidate: String in ["player", "Player"]:
		var n := root.get_node_or_null(candidate)
		if n and n is Node3D:
			return n as Node3D
	for ch in root.find_children("*", "CharacterBody3D", true, false):
		if ch is Node3D:
			return ch as Node3D
	return null


func _process(_delta: float) -> void:
	if not terrain_builder or variant_meshes.is_empty():
		return
	if not player_node or not is_instance_valid(player_node):
		var root := get_tree().current_scene
		if root:
			player_node = _find_player(root)
	if not lakes_manager or not is_instance_valid(lakes_manager):
		var root2 := get_tree().current_scene
		if root2:
			lakes_manager = _find_lakes_manager(root2)
	_flush_completed_jobs(2)
	var p_pos := player_node.global_position if player_node else Vector3.ZERO
	if is_context_menu_open() and p_pos.distance_squared_to(ctx_anchor_pos) > 12.25:
		close_context_menu()
	var winter_on := false
	if terrain_mat:
		var w_param = terrain_mat.get_shader_parameter("is_winter")
		winter_on = bool(w_param) if w_param != null else false
	var w_int := 1 if winter_on else 0
	var moved := p_pos.distance_squared_to(last_player_pos) > 0.0009
	if moved or w_int != last_winter_state:
		last_player_pos = p_pos
		for smat in larch_materials:
			if smat:
				if moved:
					smat.set_shader_parameter("player_pos", p_pos)
				if w_int != last_winter_state:
					smat.set_shader_parameter("is_winter", winter_on)
		if far_mat:
			if moved:
				far_mat.set_shader_parameter("player_pos", p_pos)
			if w_int != last_winter_state:
				far_mat.set_shader_parameter("is_winter", winter_on)
		last_winter_state = w_int
	var c_cell := Vector2i(int(floorf(p_pos.x / cell_size)), int(floorf(p_pos.z / cell_size)))
	if c_cell != last_center_cell:
		last_center_cell = c_cell
		_schedule_ring_update(c_cell)
		_update_near_shadows(c_cell)
	if c_cell != last_col_cell:
		last_col_cell = c_cell
		_update_nearby_trunk_colliders(c_cell)
	if not pending_cells.is_empty() and in_flight_near.size() < 2:
		_dispatch_near_cell(pending_cells.pop_front())
	var f_cell := Vector2i(int(floorf(p_pos.x / far_cell_size)), int(floorf(p_pos.z / far_cell_size)))
	if f_cell != last_far_cell:
		last_far_cell = f_cell
		_schedule_far_ring_update(f_cell)
	if not far_pending_cells.is_empty() and in_flight_far.size() < 2:
		_dispatch_far_cell(far_pending_cells.pop_front())


func _wrap_larch_material(orig_mat: Material, max_d: float) -> ShaderMaterial:
	var alb_tex: Texture2D = null
	var is_foliage := false
	if orig_mat is BaseMaterial3D:
		var bm := orig_mat as BaseMaterial3D
		alb_tex = bm.albedo_texture
		is_foliage = (bm.transparency != BaseMaterial3D.TRANSPARENCY_DISABLED)
	var sh := Shader.new()
	sh.code = """
shader_type spatial;
render_mode cull_disabled, diffuse_lambert, specular_disabled;
uniform sampler2D alb_tex : source_color, filter_nearest_mipmap, repeat_disable;
uniform vec3 player_pos = vec3(0.0);
uniform float max_dist = 160.0;
uniform bool is_winter = false;
uniform bool is_foliage = true;
varying vec3 v_world_n;
varying float v_fade;
varying float v_cam_d;
void vertex() {
	vec3 wp = MODEL_MATRIX[3].xyz;
	v_world_n = normalize((MODEL_MATRIX * vec4(NORMAL, 0.0)).xyz);
	float cam_d = length(wp.xz - player_pos.xz);
	v_cam_d = cam_d;
	v_fade = 1.0 - smoothstep(max_dist * 0.80, max_dist, cam_d);
	VERTEX *= v_fade;
	if (is_foliage && cam_d < 36.0) {
		float h_mask = clamp((VERTEX.y - 1.2) * 0.22, 0.0, 1.4);
		float sway = sin(TIME * 1.05 + wp.x * 0.25 + wp.z * 0.25) * 0.055;
		VERTEX.x += sway * h_mask;
		VERTEX.z += sway * 0.55 * h_mask;
	}
}
void fragment() {
	if (v_fade <= 0.02) discard;
	vec4 col = texture(alb_tex, UV);
	vec3 final_col = col.rgb * 0.88;
	if (is_winter) {
		if (is_foliage) {
			float is_needle = smoothstep(0.03, 0.11, max(col.g, col.r) - col.b);
			vec3 bare_branch = vec3(0.27, 0.24, 0.21);
			float snow_top = smoothstep(0.24, 0.72, v_world_n.y);
			final_col = mix(final_col, bare_branch, is_needle * 0.82);
			final_col = mix(final_col, vec3(0.84, 0.89, 0.96), snow_top * 0.84);
		} else {
			float snow_top = smoothstep(0.45, 0.85, v_world_n.y);
			final_col = mix(final_col * 0.92, vec3(0.84, 0.89, 0.96), snow_top * 0.75);
		}
	}
	float far_t = smoothstep(28.0, 95.0, v_cam_d);
	vec3 far_col = min(final_col, vec3(0.36)) * 0.72;
	ALBEDO = mix(final_col, far_col, far_t);
	if (is_foliage) {
		ALPHA = clamp(col.a * mix(1.0, 1.85, far_t), 0.0, 1.0);
		ALPHA_SCISSOR_THRESHOLD = mix(0.45, 0.20, far_t);
	}
	ROUGHNESS = 0.95;
	SPECULAR = 0.0;
}
"""
	var smat := ShaderMaterial.new()
	smat.shader = sh
	smat.set_shader_parameter("max_dist", max_d)
	smat.set_shader_parameter("is_foliage", is_foliage)
	if alb_tex:
		smat.set_shader_parameter("alb_tex", alb_tex)
	larch_materials.append(smat)
	if is_foliage and not foliage_mat_shared:
		foliage_mat_shared = smat
	elif not is_foliage and not bark_mat_shared:
		bark_mat_shared = smat
	return smat


func _build_far_impostor_assets(near_max_d: float, far_max_d: float) -> void:
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	var half_w: float = 4.4
	var tree_h: float = 11.2
	for ang_deg: float in [0.0, 90.0]:
		var ang: float = deg_to_rad(ang_deg)
		var dir := Vector3(cos(ang), 0.0, sin(ang))
		var bl_v := -dir * half_w
		var br_v := dir * half_w
		var tl_v := -dir * half_w + Vector3(0.0, tree_h, 0.0)
		var tr_v := dir * half_w + Vector3(0.0, tree_h, 0.0)
		st.set_uv(Vector2(0.0, 1.0)); st.add_vertex(bl_v)
		st.set_uv(Vector2(1.0, 1.0)); st.add_vertex(br_v)
		st.set_uv(Vector2(1.0, 0.0)); st.add_vertex(tr_v)
		st.set_uv(Vector2(0.0, 1.0)); st.add_vertex(bl_v)
		st.set_uv(Vector2(1.0, 0.0)); st.add_vertex(tr_v)
		st.set_uv(Vector2(0.0, 0.0)); st.add_vertex(tl_v)
	st.generate_normals()
	st.index()
	far_mesh = st.commit()
	var tex_a: Texture2D = load(impostor_texture_a_path) if ResourceLoader.exists(impostor_texture_a_path) else null
	var tex_b: Texture2D = load(impostor_texture_b_path) if ResourceLoader.exists(impostor_texture_b_path) else null
	if not tex_a and tex_b:
		tex_a = tex_b
	if not tex_b and tex_a:
		tex_b = tex_a
	var sh := Shader.new()
	sh.code = """
shader_type spatial;
render_mode cull_disabled, diffuse_lambert, specular_disabled;
uniform sampler2D imp_tex_a : source_color, filter_nearest_mipmap, repeat_disable;
uniform sampler2D imp_tex_b : source_color, filter_nearest_mipmap, repeat_disable;
uniform bool has_tex = false;
uniform vec3 player_pos = vec3(0.0);
uniform float near_fade_start = 120.0;
uniform float near_fade_end = 154.0;
uniform float far_fade_start = 414.0;
uniform float far_fade_end = 538.0;
uniform bool is_winter = false;
varying float v_vis;
varying float v_haze;
varying float v_seed;
void vertex() {
	vec3 wp = MODEL_MATRIX[3].xyz;
	float d = length(wp.xz - player_pos.xz);
	float fade_in = smoothstep(near_fade_start, near_fade_end, d);
	float fade_out = 1.0 - smoothstep(far_fade_start, far_fade_end, d);
	v_vis = fade_in * fade_out;
	v_haze = smoothstep(near_fade_start, far_fade_end, d);
	v_seed = fract(sin(dot(wp.xz, vec2(12.9898, 78.233))) * 43758.5453);
	VERTEX *= v_vis;
}
void fragment() {
	if (v_vis <= 0.02 || !has_tex) discard;
	vec4 s = (v_seed < 0.5) ? texture(imp_tex_a, UV) : texture(imp_tex_b, UV);
	float min_c = min(s.r, min(s.g, s.b));
	float white_cut = 1.0 - smoothstep(0.76, 0.90, min_c);
	float alpha_v = clamp(s.a * white_cut * 1.45, 0.0, 1.0);
	vec3 tree_col = s.rgb * mix(0.84, 0.96, fract(v_seed * 7.3));
	if (is_winter) {
		float h = clamp(1.0 - UV.y, 0.0, 1.0);
		tree_col = mix(vec3(0.28, 0.25, 0.22), vec3(0.76, 0.82, 0.90), clamp(h * 0.55, 0.0, 0.72));
	}
	vec3 haze_col = is_winter ? vec3(0.56, 0.63, 0.72) : vec3(0.34, 0.39, 0.37);
	ALBEDO = mix(tree_col, haze_col, v_haze * 0.48);
	ALPHA = alpha_v * v_vis;
	ALPHA_SCISSOR_THRESHOLD = 0.30;
	ROUGHNESS = 0.96;
	SPECULAR = 0.0;
}
"""
	far_mat = ShaderMaterial.new()
	far_mat.shader = sh
	far_mat.set_shader_parameter("near_fade_start", near_max_d * 0.74)
	far_mat.set_shader_parameter("near_fade_end", near_max_d * 0.96)
	far_mat.set_shader_parameter("far_fade_start", far_max_d * 0.77)
	far_mat.set_shader_parameter("far_fade_end", far_max_d)
	far_mat.set_shader_parameter("has_tex", tex_a != null)
	if tex_a:
		far_mat.set_shader_parameter("imp_tex_a", tex_a)
	if tex_b:
		far_mat.set_shader_parameter("imp_tex_b", tex_b)
	far_mesh.surface_set_material(0, far_mat)


func _init_larch_streaming() -> void:
	for ch in get_children():
		if ch.name == "ForestInteractionHUD":
			continue
		remove_child(ch)
		ch.queue_free()
	larch_materials.clear()
	bark_mat_shared = null
	foliage_mat_shared = null
	variant_meshes.clear()
	variant_trunk_radii.clear()
	variant_trunk_heights.clear()
	pool_nodes.clear()
	active_cells.clear()
	pending_cells.clear()
	in_flight_near.clear()
	last_center_cell = Vector2i(99999, 99999)
	far_pool.clear()
	far_active_cells.clear()
	far_pending_cells.clear()
	in_flight_far.clear()
	last_far_cell = Vector2i(99999, 99999)
	trunk_colliders_by_cell.clear()
	trunk_collider_pool.clear()
	live_tree_nodes.clear()
	stump_nodes.clear()
	fallen_logs_list.clear()
	pickup_items_list.clear()
	last_col_cell = Vector2i(99999, 99999)
	job_mutex.lock()
	completed_jobs.clear()
	job_mutex.unlock()

	if not ResourceLoader.exists(larch_pack_path):
		return
	var packed: PackedScene = load(larch_pack_path)
	if not packed:
		return
	var max_vis_d: float = float(ring_radius_cells) * cell_size + cell_size * 0.45
	var temp_root := packed.instantiate()

	var all_mi: Array[MeshInstance3D] = []
	for node in temp_root.find_children("*", "MeshInstance3D", true, false):
		var mi_all := node as MeshInstance3D
		if mi_all and mi_all.mesh:
			all_mi.append(mi_all)
	all_mi.sort_custom(func(a: MeshInstance3D, b: MeshInstance3D) -> bool:
		return String(a.name) < String(b.name))
	var picked: Array[MeshInstance3D] = []
	var cap: int = maxi(1, max_variants)
	if all_mi.size() <= cap:
		picked = all_mi
	elif cap == 1:
		picked.append(all_mi[0])
	else:
		for i in range(cap):
			var pick_idx: int = int(roundf(float(i) * float(all_mi.size() - 1) / float(cap - 1)))
			picked.append(all_mi[clampi(pick_idx, 0, all_mi.size() - 1)])

	var mat_cache := {}
	for mi in picked:
		var m_copy := mi.mesh.duplicate() as Mesh
		for s in range(m_copy.get_surface_count()):
			var orig_mat := m_copy.surface_get_material(s)
			if orig_mat:
				var key := orig_mat.get_rid().get_id()
				if not mat_cache.has(key):
					mat_cache[key] = _wrap_larch_material(orig_mat, max_vis_d)
				m_copy.surface_set_material(s, mat_cache[key])
		var aabb := m_copy.get_aabb()
		variant_meshes.append(m_copy)
		variant_trunk_heights.append(clampf(aabb.size.y * 0.72, 3.0, 9.5))
		variant_trunk_radii.append(clampf(minf(aabb.size.x, aabb.size.z) * 0.055, 0.14, 0.28))
	temp_root.queue_free()
	if variant_meshes.is_empty():
		return

	forest_valley_noise = FastNoiseLite.new()
	forest_valley_noise.seed = 23179
	forest_valley_noise.frequency = 0.00075
	grove_noise = FastNoiseLite.new()
	grove_noise.seed = 17491
	grove_noise.frequency = 0.0055

	var v_count: int = variant_meshes.size()
	var grid_dim: int = ring_radius_cells * 2 + 1
	var total_cells: int = grid_dim * grid_dim
	for idx in range(total_cells * v_count):
		var v_idx: int = idx % v_count
		var mm := MultiMesh.new()
		mm.transform_format = MultiMesh.TRANSFORM_3D
		mm.mesh = variant_meshes[v_idx]
		mm.instance_count = trees_per_variant_in_cell
		var mmi := MultiMeshInstance3D.new()
		mmi.name = "LarchFast_%d" % idx
		mmi.multimesh = mm
		mmi.visibility_range_end = max_vis_d
		mmi.visibility_range_end_margin = 22.0
		mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		mmi.visible = false
		add_child(mmi)
		pool_nodes.append(mmi)

	trunk_collider_body = StaticBody3D.new()
	trunk_collider_body.name = "NearbyLarchColliders"
	add_child(trunk_collider_body)
	for _p in range(140):
		var cs := CollisionShape3D.new()
		var cap_shape := CapsuleShape3D.new()
		cap_shape.radius = 0.22
		cap_shape.height = 4.5
		cs.shape = cap_shape
		cs.disabled = true
		trunk_collider_body.add_child(cs)
		trunk_collider_pool.append(cs)

	var far_max_d: float = float(far_ring_radius_cells) * far_cell_size + far_cell_size * 0.45
	_build_far_impostor_assets(max_vis_d, far_max_d)
	var far_dim: int = far_ring_radius_cells * 2 + 1
	for fidx in range(far_dim * far_dim):
		var fmm := MultiMesh.new()
		fmm.transform_format = MultiMesh.TRANSFORM_3D
		fmm.mesh = far_mesh
		fmm.instance_count = far_trees_per_cell
		var fmmi := MultiMeshInstance3D.new()
		fmmi.name = "LarchImpostor_%d" % fidx
		fmmi.multimesh = fmm
		fmmi.visibility_range_end = far_max_d
		fmmi.visibility_range_end_margin = 30.0
		fmmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		fmmi.visible = false
		add_child(fmmi)
		far_pool.append(fmmi)

	print("=== ЛЕС: вариантов %d | ближних ячеек %d | дальних %d ===" % [v_count, total_cells, far_dim * far_dim])

	var start_pos := player_node.global_position if player_node else Vector3.ZERO
	last_center_cell = Vector2i(int(floorf(start_pos.x / cell_size)), int(floorf(start_pos.z / cell_size)))
	last_col_cell = last_center_cell
	_schedule_ring_update(last_center_cell)
	for _init_step in range(9):
		if pending_cells.is_empty():
			break
		_dispatch_near_cell(pending_cells.pop_front())
	last_far_cell = Vector2i(int(floorf(start_pos.x / far_cell_size)), int(floorf(start_pos.z / far_cell_size)))
	_schedule_far_ring_update(last_far_cell)
	for _finit in range(9):
		if far_pending_cells.is_empty():
			break
		_dispatch_far_cell(far_pending_cells.pop_front())


func _tree_uid(wx: float, wz: float) -> String:
	return "%d_%d" % [int(roundf(wx * 10.0)), int(roundf(wz * 10.0))]


func _free_cell_nodes(cell_key: Vector2i) -> void:
	for uid in live_tree_nodes.keys():
		var n = live_tree_nodes[uid]
		if not is_instance_valid(n):
			live_tree_nodes.erase(uid)
			continue
		if n.get_meta("cell", Vector2i(99999, 99999)) == cell_key:
			live_tree_nodes.erase(uid)
			n.queue_free()


func _update_near_shadows(center_cell: Vector2i) -> void:
	for mmi in pool_nodes:
		if mmi.visible:
			var c_key: Vector2i = mmi.get_meta("cell_key", Vector2i(99999, 99999))
			var near: bool = c_key.distance_squared_to(center_cell) <= 1
			mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON if near else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF


func _schedule_ring_update(center_cell: Vector2i) -> void:
	if variant_meshes.is_empty():
		return
	var needed: Dictionary = {}
	for dx in range(-ring_radius_cells, ring_radius_cells + 1):
		for dz in range(-ring_radius_cells, ring_radius_cells + 1):
			needed[Vector2i(center_cell.x + dx, center_cell.y + dz)] = true
	for mmi in pool_nodes:
		if mmi.visible:
			var cell_key: Vector2i = mmi.get_meta("cell_key", Vector2i(99999, 99999))
			if not needed.has(cell_key):
				mmi.visible = false
				mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
				active_cells.erase(cell_key)
				trunk_colliders_by_cell.erase(cell_key)
				_free_cell_nodes(cell_key)
	var new_list: Array[Vector2i] = []
	for cell_key: Vector2i in needed.keys():
		if not active_cells.has(cell_key) and not in_flight_near.has(cell_key):
			new_list.append(cell_key)
	new_list.sort_custom(func(a: Vector2i, b: Vector2i) -> bool:
		return a.distance_squared_to(center_cell) < b.distance_squared_to(center_cell))
	pending_cells = new_list


func _schedule_far_ring_update(center_cell: Vector2i) -> void:
	var needed: Dictionary = {}
	for dx in range(-far_ring_radius_cells, far_ring_radius_cells + 1):
		for dz in range(-far_ring_radius_cells, far_ring_radius_cells + 1):
			needed[Vector2i(center_cell.x + dx, center_cell.y + dz)] = true
	for fmmi in far_pool:
		if fmmi.visible:
			var cell_key: Vector2i = fmmi.get_meta("cell_key", Vector2i(99999, 99999))
			if not needed.has(cell_key):
				fmmi.visible = false
				far_active_cells.erase(cell_key)
	var new_list: Array[Vector2i] = []
	for cell_key: Vector2i in needed.keys():
		if not far_active_cells.has(cell_key) and not in_flight_far.has(cell_key):
			new_list.append(cell_key)
	new_list.sort_custom(func(a: Vector2i, b: Vector2i) -> bool:
		return a.distance_squared_to(center_cell) < b.distance_squared_to(center_cell))
	far_pending_cells = new_list


func _dispatch_near_cell(cell_key: Vector2i) -> void:
	if active_cells.has(cell_key) or in_flight_near.has(cell_key):
		return
	in_flight_near[cell_key] = true
	var v_count: int = variant_meshes.size()
	WorkerThreadPool.add_task(func() -> void:
		_worker_build_near_cell(cell_key, v_count))


func _dispatch_far_cell(cell_key: Vector2i) -> void:
	if far_active_cells.has(cell_key) or in_flight_far.has(cell_key):
		return
	in_flight_far[cell_key] = true
	WorkerThreadPool.add_task(func() -> void:
		_worker_build_far_cell(cell_key))


func _worker_build_near_cell(cell_key: Vector2i, v_count: int) -> void:
	if shutting_down:
		return
	var x0: float = float(cell_key.x) * cell_size
	var z0: float = float(cell_key.y) * cell_size
	var bufs: Array[PackedFloat32Array] = []
	var counts: Array[int] = []
	var cell_trunks: Array[Dictionary] = []
	var min_y: float = 99999.0
	var max_y: float = -99999.0
	for v_idx in range(v_count):
		var count: int = trees_per_variant_in_cell
		var buf := PackedFloat32Array()
		buf.resize(count * 12)
		var rng := RandomNumberGenerator.new()
		rng.seed = (int(cell_key.x) * 48271) ^ (int(cell_key.y) * 91813) ^ (v_idx * 37159)
		var placed: int = 0
		var base_r: float = variant_trunk_radii[v_idx]
		var base_h: float = variant_trunk_heights[v_idx]
		for j in range(count):
			var off: int = j * 12
			var wx: float = x0 + rng.randf_range(0.0, cell_size)
			var wz: float = z0 + rng.randf_range(0.0, cell_size)
			var valid: bool = not bool(lakes_manager and lakes_manager.call("is_point_in_lake", wx, wz, 4.5))
			var h0: float = 0.0
			var slope_vec := Vector3.UP
			if valid:
				var info: Dictionary = terrain_builder.call("get_terrain_sample_info", wx, wz)
				h0 = info["y"]
				var slope: float = info["slope"]
				var valley: float = info["valley"]
				var rock_f: float = info["rock"]
				slope_vec = info["normal"]
				if h0 <= -500.0 or h0 > 245.0 or slope > 0.34 or rock_f >= 0.80:
					valid = false
				else:
					var reg_forest: float = smoothstep(-0.32, 0.16, forest_valley_noise.get_noise_2d(wx, wz))
					var grove: float = smoothstep(-0.28, 0.30, grove_noise.get_noise_2d(wx, wz))
					var dense_core: float = lerpf(0.45, 1.0, reg_forest) * lerpf(0.55, 1.0, grove)
					var valley_boost: float = 0.78 + valley * 0.28
					var soil_fit: float = 1.0 - smoothstep(0.42, 0.80, rock_f)
					var prob: float = clampf(dense_core * valley_boost * soil_fit * density_multiplier, 0.0, 0.98)
					if rng.randf() > prob:
						valid = false
			if not valid:
				for k in range(11):
					buf[off + k] = 0.0
				buf[off + 7] = -5000.0
				continue
			var sc: float = rng.randf_range(0.86, 1.44)
			var sy: float = sc * rng.randf_range(0.90, 1.18)
			var rot_b := Basis().rotated(Vector3.UP, rng.randf_range(0.0, TAU))
			rot_b = rot_b.slerp(Basis(Quaternion(Vector3.UP, slope_vec)) * rot_b, 0.14)
			var b := rot_b.scaled(Vector3(sc, sy, sc))
			var wy: float = h0 - 0.12
			var uid: String = _tree_uid(wx, wz)
			var mod_state: Dictionary = modified_trees.get(uid, {})
			var is_felled: bool = bool(mod_state.get("felled", false))
			var is_broken: bool = bool(mod_state.get("branches_broken", false))
			if is_felled:
				for k in range(11):
					buf[off + k] = 0.0
				buf[off + 7] = -5000.0
				continue
			if is_broken:
				for k in range(11):
					buf[off + k] = 0.0
				buf[off + 7] = -5000.0
			else:
				min_y = minf(min_y, wy - 0.5)
				max_y = maxf(max_y, wy + 16.0)
				buf[off + 0] = b.x.x; buf[off + 1] = b.y.x; buf[off + 2] = b.z.x; buf[off + 3] = wx - x0
				buf[off + 4] = b.x.y; buf[off + 5] = b.y.y; buf[off + 6] = b.z.y; buf[off + 7] = wy
				buf[off + 8] = b.x.z; buf[off + 9] = b.y.z; buf[off + 10] = b.z.z; buf[off + 11] = wz - z0
				placed += 1
			cell_trunks.append({
				"uid": uid, "cell": cell_key, "slot": j,
				"pos": Vector3(wx, wy, wz), "rot": rot_b, "scale": Vector3(sc, sy, sc),
				"r": base_r * sc, "h": base_h * sy, "v": v_idx,
				"branches_broken": is_broken, "felled": false,
				"hits": int(mod_state.get("hits", 0))
			})
		bufs.append(buf)
		counts.append(placed)
	job_mutex.lock()
	completed_jobs.append({"kind": "near", "cell": cell_key, "origin": Vector3(x0, 0.0, z0),
		"bufs": bufs, "counts": counts, "trunks": cell_trunks,
		"aabb": AABB(Vector3(-4.0, min_y, -4.0), Vector3(cell_size + 8.0, maxf(12.0, max_y - min_y), cell_size + 8.0))})
	job_mutex.unlock()


func _worker_build_far_cell(cell_key: Vector2i) -> void:
	if shutting_down:
		return
	var x0: float = float(cell_key.x) * far_cell_size
	var z0: float = float(cell_key.y) * far_cell_size
	var count: int = far_trees_per_cell
	var buf := PackedFloat32Array()
	buf.resize(count * 12)
	var rng := RandomNumberGenerator.new()
	rng.seed = (int(cell_key.x) * 83492791) ^ (int(cell_key.y) * 297121507)
	var placed: int = 0
	var min_y: float = 99999.0
	var max_y: float = -99999.0
	for j in range(count):
		var off: int = j * 12
		var wx: float = x0 + rng.randf_range(0.0, far_cell_size)
		var wz: float = z0 + rng.randf_range(0.0, far_cell_size)
		var valid: bool = not bool(lakes_manager and lakes_manager.call("is_point_in_lake", wx, wz, 5.0))
		var h0: float = 0.0
		if valid:
			var info: Dictionary = terrain_builder.call("get_terrain_sample_info", wx, wz)
			h0 = info["y"]
			var slope: float = info["slope"]
			var valley: float = info["valley"]
			var rock_f: float = info["rock"]
			if h0 <= -500.0 or h0 > 245.0 or slope > 0.34 or rock_f >= 0.80:
				valid = false
			else:
				var reg_forest: float = smoothstep(-0.32, 0.16, forest_valley_noise.get_noise_2d(wx, wz))
				var grove: float = smoothstep(-0.28, 0.30, grove_noise.get_noise_2d(wx, wz))
				var dense_core: float = lerpf(0.45, 1.0, reg_forest) * lerpf(0.55, 1.0, grove)
				var valley_boost: float = 0.78 + valley * 0.28
				var soil_fit: float = 1.0 - smoothstep(0.42, 0.80, rock_f)
				var prob: float = clampf(dense_core * valley_boost * soil_fit * density_multiplier, 0.0, 0.96)
				if rng.randf() > prob:
					valid = false
		if not valid:
			for k in range(11):
				buf[off + k] = 0.0
			buf[off + 7] = -5000.0
			continue
		var sc: float = rng.randf_range(0.86, 1.44)
		var sy: float = sc * rng.randf_range(0.90, 1.18)
		var b := Basis().rotated(Vector3.UP, rng.randf_range(0.0, TAU)).scaled(Vector3(sc, sy, sc))
		var wy: float = h0 - 0.15
		min_y = minf(min_y, wy - 0.5)
		max_y = maxf(max_y, wy + 15.0)
		buf[off + 0] = b.x.x; buf[off + 1] = b.y.x; buf[off + 2] = b.z.x; buf[off + 3] = wx - x0
		buf[off + 4] = b.x.y; buf[off + 5] = b.y.y; buf[off + 6] = b.z.y; buf[off + 7] = wy
		buf[off + 8] = b.x.z; buf[off + 9] = b.y.z; buf[off + 10] = b.z.z; buf[off + 11] = wz - z0
		placed += 1
	job_mutex.lock()
	completed_jobs.append({"kind": "far", "cell": cell_key, "origin": Vector3(x0, 0.0, z0),
		"buf": buf, "placed": placed,
		"aabb": AABB(Vector3(-8.0, min_y, -8.0), Vector3(far_cell_size + 16.0, maxf(14.0, max_y - min_y), far_cell_size + 16.0))})
	job_mutex.unlock()


func _flush_completed_jobs(max_per_frame: int) -> void:
	for _i in range(max_per_frame):
		job_mutex.lock()
		if completed_jobs.is_empty():
			job_mutex.unlock()
			return
		var job: Dictionary = completed_jobs.pop_front()
		job_mutex.unlock()
		var cell_key: Vector2i = job["cell"]
		var origin: Vector3 = job["origin"]
		if str(job["kind"]) == "near":
			in_flight_near.erase(cell_key)
			if absi(cell_key.x - last_center_cell.x) > ring_radius_cells or absi(cell_key.y - last_center_cell.y) > ring_radius_cells or active_cells.has(cell_key):
				continue
			var v_count: int = variant_meshes.size()
			var bufs: Array = job["bufs"]
			if v_count <= 0 or bufs.size() != v_count:
				continue
			var slots: Array[int] = []
			for v_idx in range(v_count):
				var found: int = -1
				for idx in range(v_idx, pool_nodes.size(), v_count):
					if not pool_nodes[idx].visible:
						found = idx
						break
				if found == -1:
					slots.clear()
					break
				slots.append(found)
			if slots.is_empty():
				continue
			var mismatch := false
			for v_idx in range(slots.size()):
				var pfa: PackedFloat32Array = bufs[v_idx]
				if pfa.size() != pool_nodes[slots[v_idx]].multimesh.instance_count * 12:
					mismatch = true
					break
			if mismatch:
				continue
			var is_near: bool = cell_key.distance_squared_to(last_center_cell) <= 1
			var counts: Array = job["counts"]
			for v_idx in range(slots.size()):
				var mmi := pool_nodes[slots[v_idx]]
				mmi.position = origin
				mmi.multimesh.buffer = bufs[v_idx]
				mmi.set_meta("cell_key", cell_key)
				if int(counts[v_idx]) > 0:
					mmi.custom_aabb = job["aabb"]
					mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON if is_near else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
					mmi.visible = true
				else:
					mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
					mmi.visible = false
			var trunks: Array = job["trunks"]
			trunk_colliders_by_cell[cell_key] = trunks
			active_cells[cell_key] = true
			for item: Dictionary in trunks:
				if bool(item.get("branches_broken", false)):
					_ensure_live_tree(item)
			if absi(cell_key.x - last_col_cell.x) <= 1 and absi(cell_key.y - last_col_cell.y) <= 1:
				_update_nearby_trunk_colliders(last_col_cell)
		else:
			in_flight_far.erase(cell_key)
			if absi(cell_key.x - last_far_cell.x) > far_ring_radius_cells or absi(cell_key.y - last_far_cell.y) > far_ring_radius_cells or far_active_cells.has(cell_key):
				continue
			var slot: int = -1
			for i in range(far_pool.size()):
				if not far_pool[i].visible:
					slot = i
					break
			if slot == -1:
				continue
			var fmmi := far_pool[slot]
			var fbuf: PackedFloat32Array = job["buf"]
			if fbuf.size() != fmmi.multimesh.instance_count * 12:
				continue
			fmmi.position = origin
			fmmi.multimesh.buffer = fbuf
			fmmi.set_meta("cell_key", cell_key)
			if int(job["placed"]) > 0:
				fmmi.custom_aabb = job["aabb"]
				fmmi.visible = true
			else:
				fmmi.visible = false
			far_active_cells[cell_key] = true


func _update_nearby_trunk_colliders(center_cell: Vector2i) -> void:
	if trunk_collider_pool.is_empty():
		return
	var pool_idx: int = 0
	var max_pool: int = trunk_collider_pool.size()
	for dx in range(-1, 2):
		for dz in range(-1, 2):
			var bucket: Array = trunk_colliders_by_cell.get(Vector2i(center_cell.x + dx, center_cell.y + dz), [])
			for item: Dictionary in bucket:
				if bool(item.get("felled", false)):
					continue
				if pool_idx >= max_pool:
					break
				var cs := trunk_collider_pool[pool_idx]
				var rot_b: Basis = item["rot"]
				var h_val: float = item["h"]
				var r_val: float = item["r"]
				var tp: Vector3 = item["pos"]
				cs.transform = Transform3D(rot_b, tp + rot_b.y * (h_val * 0.5))
				var cap := cs.shape as CapsuleShape3D
				cap.radius = r_val
				cap.height = maxf(1.2, h_val)
				cs.disabled = false
				pool_idx += 1
			if pool_idx >= max_pool:
				break
	while pool_idx < max_pool:
		trunk_collider_pool[pool_idx].disabled = true
		pool_idx += 1


func _find_nearest_standing_tree(p_pos: Vector3, max_dist: float) -> Dictionary:
	var c_cell := Vector2i(int(floorf(p_pos.x / cell_size)), int(floorf(p_pos.z / cell_size)))
	var best_item: Dictionary = {}
	var best_d2: float = max_dist * max_dist
	for dx in range(-1, 2):
		for dz in range(-1, 2):
			var bucket: Array = trunk_colliders_by_cell.get(Vector2i(c_cell.x + dx, c_cell.y + dz), [])
			for item: Dictionary in bucket:
				if bool(item.get("felled", false)):
					continue
				var t_pos: Vector3 = item["pos"]
				var d2: float = Vector2(p_pos.x - t_pos.x, p_pos.z - t_pos.z).length_squared()
				if d2 < best_d2:
					best_d2 = d2
					best_item = item
	return best_item


func _find_nearest_fallen_log(p_pos: Vector3, max_dist: float) -> Node3D:
	var best_n: Node3D = null
	var best_d2: float = max_dist * max_dist
	for i in range(fallen_logs_list.size() - 1, -1, -1):
		var n := fallen_logs_list[i]
		if not is_instance_valid(n):
			fallen_logs_list.remove_at(i)
			continue
		var d2: float = Vector2(p_pos.x - n.global_position.x, p_pos.z - n.global_position.z).length_squared()
		if d2 < best_d2:
			best_d2 = d2
			best_n = n
	return best_n


func _find_nearest_pickup(p_pos: Vector3, max_dist: float) -> Node3D:
	var best_n: Node3D = null
	var best_d2: float = max_dist * max_dist
	for i in range(pickup_items_list.size() - 1, -1, -1):
		var n := pickup_items_list[i]
		if not is_instance_valid(n):
			pickup_items_list.remove_at(i)
			continue
		var d2: float = p_pos.distance_squared_to(n.global_position)
		if d2 < best_d2:
			best_d2 = d2
			best_n = n
	return best_n


func _hide_tree_in_multimesh(item: Dictionary) -> void:
	var cell_key: Vector2i = item["cell"]
	var v_idx: int = int(item["v"])
	var slot: int = int(item["slot"])
	for mmi in pool_nodes:
		if mmi.visible and mmi.get_meta("cell_key", Vector2i(99999, 99999)) == cell_key:
			if mmi.multimesh.mesh == variant_meshes[v_idx]:
				var t := mmi.multimesh.get_instance_transform(slot)
				t.origin.y = -5000.0
				t.basis = Basis().scaled(Vector3.ZERO)
				mmi.multimesh.set_instance_transform(slot, t)
				break


func _build_mesh_without_surface(src_mesh: Mesh, skip_surf: int) -> ArrayMesh:
	var out := ArrayMesh.new()
	for s in range(src_mesh.get_surface_count()):
		if s == skip_surf:
			continue
		var arr := src_mesh.surface_get_arrays(s)
		var mat := src_mesh.surface_get_material(s)
		out.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
		if mat:
			out.surface_set_material(out.get_surface_count() - 1, mat)
	return out


func _ensure_live_tree(item: Dictionary) -> MeshInstance3D:
	var uid: String = item["uid"]
	if live_tree_nodes.has(uid) and is_instance_valid(live_tree_nodes[uid]):
		return live_tree_nodes[uid]
	_hide_tree_in_multimesh(item)
	var v_idx: int = int(item["v"])
	var mi := MeshInstance3D.new()
	mi.name = "LiveLarch_" + uid
	mi.mesh = _build_mesh_without_surface(variant_meshes[v_idx], 1) if bool(item.get("branches_broken", false)) else variant_meshes[v_idx]
	var rb: Basis = item["rot"]
	var sv: Vector3 = item["scale"]
	var tp: Vector3 = item["pos"]
	mi.transform = Transform3D(rb.scaled(sv), tp)
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
	mi.set_meta("cell", item["cell"])
	add_child(mi)
	live_tree_nodes[uid] = mi
	return mi


func _sample_ground_y(wx: float, wz: float, fallback_y: float) -> float:
	if terrain_builder and terrain_builder.has_method("get_terrain_sample_info"):
		var info: Dictionary = terrain_builder.call("get_terrain_sample_info", wx, wz)
		var gy: float = float(info.get("y", fallback_y))
		if gy > -400.0:
			return gy
	return fallback_y


func try_interact_forest(p_pos: Vector3) -> bool:
	var near_pick := _find_nearest_pickup(p_pos, 2.5)
	if near_pick:
		var p_kind: String = near_pick.get_meta("kind", "brushwood")
		if p_kind == "brushwood":
			brushwood_count += 1
		else:
			logs_count += 1
		_refresh_inv_hud()
		near_pick.queue_free()
		_save_state()
		return true
	var tree := _find_nearest_standing_tree(p_pos, 2.8)
	if not tree.is_empty() and not bool(tree.get("branches_broken", false)):
		tree["branches_broken"] = true
		var uid: String = tree["uid"]
		_remember(uid, tree, {"branches_broken": true})
		var mi := _ensure_live_tree(tree)
		var tree_bark_mat := variant_meshes[int(tree["v"])].surface_get_material(0)
		mi.mesh = _build_mesh_without_surface(variant_meshes[int(tree["v"])], 1)
		var tp: Vector3 = tree["pos"]
		_spawn_brushwood_drops(tp, p_pos, tree_bark_mat)
		return true
	return false


func _spawn_brushwood_drops(tree_pos: Vector3, p_pos: Vector3, tree_bark_mat: Material) -> void:
	var out_dir := (p_pos - tree_pos)
	out_dir.y = 0.0
	if out_dir.length_squared() < 0.01:
		out_dir = Vector3.FORWARD
	out_dir = out_dir.normalized()
	var mat_use: Material = tree_bark_mat if tree_bark_mat else bark_mat_shared
	for i in range(2):
		var drop_node := Node3D.new()
		drop_node.set_meta("kind", "brushwood")
		var mi := MeshInstance3D.new()
		mi.mesh = _build_atlas_bark_cylinder(0.024, 0.032, 0.85, mat_use, false)
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
		drop_node.add_child(mi)
		add_child(drop_node)
		var side := out_dir.cross(Vector3.UP) * (-0.42 if i == 0 else 0.42)
		var start_p := tree_pos + Vector3(0.0, 1.15, 0.0) + out_dir * 0.35 + side * 0.4
		var end_xz := tree_pos + out_dir * 0.95 + side
		var gy := _sample_ground_y(end_xz.x, end_xz.z, tree_pos.y)
		var end_p := Vector3(end_xz.x, gy + 0.04, end_xz.z)
		drop_node.global_position = start_p
		drop_node.rotation = Vector3(deg_to_rad(25.0), randf_range(0.0, TAU), 0.0)
		var tw := create_tween()
		tw.set_parallel(true)
		tw.tween_property(drop_node, "global_position", end_p, 0.42).set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_IN)
		tw.tween_property(drop_node, "rotation:x", deg_to_rad(90.0), 0.42)
		pickup_items_list.append(drop_node)


func try_chop_forest(p_pos: Vector3, player_forward: Vector3) -> bool:
	var near_log := _find_nearest_fallen_log(p_pos, 3.2)
	if near_log:
		var l_hits: int = near_log.get_meta("hits", 0) + 1
		near_log.set_meta("hits", l_hits)
		var log_uid: String = str(near_log.get_meta("uid", ""))
		if log_uid != "" and modified_trees.has(log_uid):
			var lst: Dictionary = modified_trees[log_uid]
			lst["log_hits"] = l_hits
			modified_trees[log_uid] = lst
		var tw := create_tween()
		var base_y := near_log.global_position.y
		tw.tween_property(near_log, "global_position:y", base_y + 0.05, 0.06)
		tw.tween_property(near_log, "global_position:y", base_y, 0.10)
		if l_hits >= 3:
			var log_pos := near_log.global_position
			var log_dir: Vector3 = near_log.get_meta("fall_dir", Vector3.RIGHT)
			var log_mat: Material = near_log.get_meta("bark_mat", bark_mat_shared)
			near_log.queue_free()
			if log_uid != "" and modified_trees.has(log_uid):
				var lst2: Dictionary = modified_trees[log_uid]
				lst2["log_removed"] = true
				modified_trees[log_uid] = lst2
			_spawn_cut_logs(log_pos, log_dir, log_mat)
		_save_state()
		return true
	var tree := _find_nearest_standing_tree(p_pos, 2.8)
	if tree.is_empty():
		return false
	var uid: String = tree["uid"]
	var hits: int = int(tree.get("hits", 0)) + 1
	tree["hits"] = hits
	_remember(uid, tree, {"hits": hits})
	var mi := _ensure_live_tree(tree)
	if hits < 4:
		var tw2 := create_tween()
		var base_rot := mi.rotation
		tw2.tween_property(mi, "rotation", base_rot + Vector3(0.035, 0.0, -0.035), 0.08)
		tw2.tween_property(mi, "rotation", base_rot, 0.16)
	else:
		_fell_standing_tree(tree, mi, player_forward)
	return true


func _append_clipped_tri(st_low: SurfaceTool, st_hi: SurfaceTool, v: Array, n: Array, uv: Array, cut_y: float, is_bark: bool, ring_pts: Array[Vector3]) -> void:
	var below: Array[int] = []
	var above: Array[int] = []
	for i in range(3):
		if (v[i] as Vector3).y <= cut_y:
			below.append(i)
		else:
			above.append(i)
	if below.size() == 3:
		for i in range(3):
			st_low.set_normal(n[i]); st_low.set_uv(uv[i]); st_low.add_vertex(v[i])
		return
	if above.size() == 3:
		for i in range(3):
			st_hi.set_normal(n[i]); st_hi.set_uv(uv[i]); st_hi.add_vertex((v[i] as Vector3) - Vector3(0.0, cut_y, 0.0))
		return
	var lone: int = below[0] if below.size() == 1 else above[0]
	var o1: int = (lone + 1) % 3
	var o2: int = (lone + 2) % 3
	var vl: Vector3 = v[lone]
	var v1: Vector3 = v[o1]
	var v2: Vector3 = v[o2]
	var t1: float = clampf((cut_y - vl.y) / (v1.y - vl.y), 0.0, 1.0)
	var t2: float = clampf((cut_y - vl.y) / (v2.y - vl.y), 0.0, 1.0)
	var p1: Vector3 = vl.lerp(v1, t1)
	var p2: Vector3 = vl.lerp(v2, t2)
	var n1: Vector3 = (n[lone] as Vector3).lerp(n[o1], t1).normalized()
	var n2: Vector3 = (n[lone] as Vector3).lerp(n[o2], t2).normalized()
	var uv1: Vector2 = (uv[lone] as Vector2).lerp(uv[o1], t1)
	var uv2: Vector2 = (uv[lone] as Vector2).lerp(uv[o2], t2)
	if is_bark:
		ring_pts.append(p1)
		ring_pts.append(p2)
	var off := Vector3(0.0, cut_y, 0.0)
	if below.size() == 1:
		st_low.set_normal(n[lone]); st_low.set_uv(uv[lone]); st_low.add_vertex(vl)
		st_low.set_normal(n1); st_low.set_uv(uv1); st_low.add_vertex(p1)
		st_low.set_normal(n2); st_low.set_uv(uv2); st_low.add_vertex(p2)
		st_hi.set_normal(n1); st_hi.set_uv(uv1); st_hi.add_vertex(p1 - off)
		st_hi.set_normal(n[o1]); st_hi.set_uv(uv[o1]); st_hi.add_vertex(v1 - off)
		st_hi.set_normal(n[o2]); st_hi.set_uv(uv[o2]); st_hi.add_vertex(v2 - off)
		st_hi.set_normal(n1); st_hi.set_uv(uv1); st_hi.add_vertex(p1 - off)
		st_hi.set_normal(n[o2]); st_hi.set_uv(uv[o2]); st_hi.add_vertex(v2 - off)
		st_hi.set_normal(n2); st_hi.set_uv(uv2); st_hi.add_vertex(p2 - off)
	else:
		st_hi.set_normal(n[lone]); st_hi.set_uv(uv[lone]); st_hi.add_vertex(vl - off)
		st_hi.set_normal(n1); st_hi.set_uv(uv1); st_hi.add_vertex(p1 - off)
		st_hi.set_normal(n2); st_hi.set_uv(uv2); st_hi.add_vertex(p2 - off)
		st_low.set_normal(n1); st_low.set_uv(uv1); st_low.add_vertex(p1)
		st_low.set_normal(n[o1]); st_low.set_uv(uv[o1]); st_low.add_vertex(v1)
		st_low.set_normal(n[o2]); st_low.set_uv(uv[o2]); st_low.add_vertex(v2)
		st_low.set_normal(n1); st_low.set_uv(uv1); st_low.add_vertex(p1)
		st_low.set_normal(n[o2]); st_low.set_uv(uv[o2]); st_low.add_vertex(v2)
		st_low.set_normal(n2); st_low.set_uv(uv2); st_low.add_vertex(p2)


func _split_tree_mesh_at_y(src_mesh: Mesh, cut_y: float) -> Dictionary:
	var stump_mesh := ArrayMesh.new()
	var top_mesh := ArrayMesh.new()
	var cut_ring_pts: Array[Vector3] = []
	var bark_mat: Material = src_mesh.surface_get_material(0)
	for s in range(src_mesh.get_surface_count()):
		var arr := src_mesh.surface_get_arrays(s)
		if arr.is_empty():
			continue
		var verts: PackedVector3Array = arr[Mesh.ARRAY_VERTEX]
		var norms: PackedVector3Array = arr[Mesh.ARRAY_NORMAL]
		var uvs: PackedVector2Array = arr[Mesh.ARRAY_TEX_UV]
		var idxs: PackedInt32Array = arr[Mesh.ARRAY_INDEX]
		var mat := src_mesh.surface_get_material(s)
		var st_low := SurfaceTool.new()
		st_low.begin(Mesh.PRIMITIVE_TRIANGLES)
		var st_hi := SurfaceTool.new()
		st_hi.begin(Mesh.PRIMITIVE_TRIANGLES)
		var tri_count: int = idxs.size() / 3 if idxs.size() > 0 else verts.size() / 3
		for t in range(tri_count):
			var i0: int = idxs[t * 3 + 0] if idxs.size() > 0 else t * 3 + 0
			var i1: int = idxs[t * 3 + 1] if idxs.size() > 0 else t * 3 + 1
			var i2: int = idxs[t * 3 + 2] if idxs.size() > 0 else t * 3 + 2
			var v := [verts[i0], verts[i1], verts[i2]]
			var n := [
				norms[i0] if norms.size() > i0 else Vector3.UP,
				norms[i1] if norms.size() > i1 else Vector3.UP,
				norms[i2] if norms.size() > i2 else Vector3.UP]
			var u := [
				uvs[i0] if uvs.size() > i0 else Vector2.ZERO,
				uvs[i1] if uvs.size() > i1 else Vector2.ZERO,
				uvs[i2] if uvs.size() > i2 else Vector2.ZERO]
			_append_clipped_tri(st_low, st_hi, v, n, u, cut_y, s == 0, cut_ring_pts)
		var m_l := st_low.commit()
		if m_l.get_surface_count() > 0 and m_l.surface_get_arrays(0)[Mesh.ARRAY_VERTEX].size() > 0:
			stump_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, m_l.surface_get_arrays(0))
			if mat:
				stump_mesh.surface_set_material(stump_mesh.get_surface_count() - 1, mat)
		var m_h := st_hi.commit()
		if m_h.get_surface_count() > 0 and m_h.surface_get_arrays(0)[Mesh.ARRAY_VERTEX].size() > 0:
			top_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, m_h.surface_get_arrays(0))
			if mat:
				top_mesh.surface_set_material(top_mesh.get_surface_count() - 1, mat)
	if cut_ring_pts.size() >= 3:
		var sx := 0.0
		var sz := 0.0
		for p in cut_ring_pts:
			sx += p.x
			sz += p.z
		var center_xz := Vector3(sx / float(cut_ring_pts.size()), cut_y, sz / float(cut_ring_pts.size()))
		var max_r := 0.01
		for p in cut_ring_pts:
			max_r = maxf(max_r, Vector2(p.x - center_xz.x, p.z - center_xz.z).length())
		cut_ring_pts.sort_custom(func(a: Vector3, b: Vector3) -> bool:
			return atan2(a.z - center_xz.z, a.x - center_xz.x) < atan2(b.z - center_xz.z, b.x - center_xz.x))
		var cu: float = 0.75
		var cv: float = 0.25
		var cr: float = 0.185
		var st_cap_stump := SurfaceTool.new()
		st_cap_stump.begin(Mesh.PRIMITIVE_TRIANGLES)
		var st_cap_top := SurfaceTool.new()
		st_cap_top.begin(Mesh.PRIMITIVE_TRIANGLES)
		for idx_p in range(cut_ring_pts.size()):
			var p0 := cut_ring_pts[idx_p]
			var p1 := cut_ring_pts[(idx_p + 1) % cut_ring_pts.size()]
			if p0.distance_squared_to(p1) < 0.000004:
				continue
			var d0 := Vector2(p0.x - center_xz.x, p0.z - center_xz.z) / max_r
			var d1 := Vector2(p1.x - center_xz.x, p1.z - center_xz.z) / max_r
			var uv0 := Vector2(cu + d0.x * cr, cv + d0.y * cr)
			var uv1 := Vector2(cu + d1.x * cr, cv + d1.y * cr)
			st_cap_stump.set_normal(Vector3.UP); st_cap_stump.set_uv(Vector2(cu, cv)); st_cap_stump.add_vertex(center_xz)
			st_cap_stump.set_normal(Vector3.UP); st_cap_stump.set_uv(uv0); st_cap_stump.add_vertex(p0)
			st_cap_stump.set_normal(Vector3.UP); st_cap_stump.set_uv(uv1); st_cap_stump.add_vertex(p1)
			var q0 := Vector3(p0.x, 0.0, p0.z)
			var q1 := Vector3(p1.x, 0.0, p1.z)
			var qc := Vector3(center_xz.x, 0.0, center_xz.z)
			st_cap_top.set_normal(Vector3.DOWN); st_cap_top.set_uv(Vector2(cu, cv)); st_cap_top.add_vertex(qc)
			st_cap_top.set_normal(Vector3.DOWN); st_cap_top.set_uv(uv1); st_cap_top.add_vertex(q1)
			st_cap_top.set_normal(Vector3.DOWN); st_cap_top.set_uv(uv0); st_cap_top.add_vertex(q0)
		var mc_s := st_cap_stump.commit()
		if mc_s.get_surface_count() > 0:
			stump_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, mc_s.surface_get_arrays(0))
			if bark_mat:
				stump_mesh.surface_set_material(stump_mesh.get_surface_count() - 1, bark_mat)
		var mc_t := st_cap_top.commit()
		if mc_t.get_surface_count() > 0:
			top_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, mc_t.surface_get_arrays(0))
			if bark_mat:
				top_mesh.surface_set_material(top_mesh.get_surface_count() - 1, bark_mat)
	return {"stump": stump_mesh, "top": top_mesh}


func _build_atlas_bark_cylinder(r_top: float, r_bot: float, h_len: float, bark_mat: Material, cap_rings: bool) -> ArrayMesh:
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	var sides: int = 10
	var half_h: float = h_len * 0.5
	for s in range(sides):
		var a0: float = (float(s) / float(sides)) * TAU
		var a1: float = (float(s + 1) / float(sides)) * TAU
		var ut0: float = lerpf(0.03, 0.47, float(s) / float(sides))
		var ut1: float = lerpf(0.03, 0.47, float(s + 1) / float(sides))
		var p00 := Vector3(cos(a0) * r_bot, -half_h, sin(a0) * r_bot)
		var p10 := Vector3(cos(a1) * r_bot, -half_h, sin(a1) * r_bot)
		var p11 := Vector3(cos(a1) * r_top, half_h, sin(a1) * r_top)
		var p01 := Vector3(cos(a0) * r_top, half_h, sin(a0) * r_top)
		st.set_uv(Vector2(ut0, 0.97)); st.add_vertex(p00)
		st.set_uv(Vector2(ut1, 0.97)); st.add_vertex(p10)
		st.set_uv(Vector2(ut1, 0.53)); st.add_vertex(p11)
		st.set_uv(Vector2(ut0, 0.97)); st.add_vertex(p00)
		st.set_uv(Vector2(ut1, 0.53)); st.add_vertex(p11)
		st.set_uv(Vector2(ut0, 0.53)); st.add_vertex(p01)
	if cap_rings:
		var cu: float = 0.75
		var cv: float = 0.25
		var cr: float = 0.195
		for s in range(sides):
			var a0: float = (float(s) / float(sides)) * TAU
			var a1: float = (float(s + 1) / float(sides)) * TAU
			var uv0 := Vector2(cu + cos(a0) * cr, cv + sin(a0) * cr)
			var uv1 := Vector2(cu + cos(a1) * cr, cv + sin(a1) * cr)
			st.set_uv(Vector2(cu, cv)); st.add_vertex(Vector3(0.0, half_h, 0.0))
			st.set_uv(uv0); st.add_vertex(Vector3(cos(a0) * r_top, half_h, sin(a0) * r_top))
			st.set_uv(uv1); st.add_vertex(Vector3(cos(a1) * r_top, half_h, sin(a1) * r_top))
			st.set_uv(Vector2(cu, cv)); st.add_vertex(Vector3(0.0, -half_h, 0.0))
			st.set_uv(uv1); st.add_vertex(Vector3(cos(a1) * r_bot, -half_h, sin(a1) * r_bot))
			st.set_uv(uv0); st.add_vertex(Vector3(cos(a0) * r_bot, -half_h, sin(a0) * r_bot))
	st.generate_normals()
	var m := st.commit()
	if bark_mat:
		m.surface_set_material(0, bark_mat)
	return m


func _fell_standing_tree(tree: Dictionary, live_mi: MeshInstance3D, fall_dir_in: Vector3) -> void:
	var uid: String = tree["uid"]
	tree["felled"] = true
	_update_nearby_trunk_colliders(last_col_cell)
	var t_pos: Vector3 = tree["pos"]
	var r_val: float = float(tree["r"])
	var h_val: float = float(tree["h"])
	var scale_v: Vector3 = tree["scale"]
	var rot_b: Basis = tree["rot"]
	var tree_bark_mat: Material = variant_meshes[int(tree["v"])].surface_get_material(0)
	if not tree_bark_mat:
		tree_bark_mat = bark_mat_shared
	var stump_world_h: float = 0.78
	var local_cut_y: float = stump_world_h / maxf(0.5, scale_v.y)
	var parts := _split_tree_mesh_at_y(live_mi.mesh, local_cut_y)
	var stump_mi := MeshInstance3D.new()
	stump_mi.name = "Stump_" + uid
	stump_mi.mesh = parts["stump"]
	stump_mi.transform = Transform3D(rot_b.scaled(scale_v), t_pos)
	stump_mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
	add_child(stump_mi)
	stump_nodes[uid] = stump_mi
	var f_dir := fall_dir_in
	f_dir.y = 0.0
	if f_dir.length_squared() < 0.01:
		f_dir = Vector3.FORWARD
	f_dir = f_dir.normalized()
	var log_pivot := Node3D.new()
	log_pivot.name = "FallenLarch_" + uid
	log_pivot.set_meta("uid", uid)
	log_pivot.set_meta("hits", 0)
	log_pivot.set_meta("bark_mat", tree_bark_mat)
	log_pivot.set_meta("fall_dir", f_dir)
	log_pivot.set_meta("r", r_val)
	log_pivot.set_meta("h", h_val)
	add_child(log_pivot)
	var cut_world_pos: Vector3 = t_pos + (rot_b.scaled(scale_v)) * Vector3(0.0, local_cut_y, 0.0)
	log_pivot.global_position = cut_world_pos
	live_mi.reparent(log_pivot, false)
	live_mi.mesh = parts["top"]
	live_mi.transform = Transform3D(rot_b.scaled(scale_v), Vector3.ZERO)
	var sample_dist: float = clampf(h_val * 0.65, 3.0, 7.0)
	var tip_xz := cut_world_pos + f_dir * sample_dist
	var tip_gy := _sample_ground_y(tip_xz.x, tip_xz.z, t_pos.y)
	var base_gy := _sample_ground_y(cut_world_pos.x, cut_world_pos.z, t_pos.y)
	var drop_h: float = (base_gy + r_val * 0.9) - tip_gy
	var slope_angle: float = atan2(drop_h, sample_dist)
	var target_tilt: float = clampf(PI * 0.5 + slope_angle, deg_to_rad(55.0), deg_to_rad(122.0))
	var tilt_axis := Vector3.UP.cross(f_dir).normalized()
	var end_basis := Basis(tilt_axis, target_tilt)
	var end_pos := Vector3(cut_world_pos.x + f_dir.x * 0.35, base_gy + r_val * 0.95, cut_world_pos.z + f_dir.z * 0.35)
	var tw := create_tween()
	tw.set_parallel(true)
	tw.tween_property(log_pivot, "basis", end_basis, 1.35).set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_IN)
	tw.tween_property(log_pivot, "global_position", end_pos, 1.35).set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_IN)
	fallen_logs_list.append(log_pivot)
	live_tree_nodes.erase(uid)
	_remember(uid, tree, {
		"felled": true,
		"cut_y": local_cut_y,
		"fall_dir": _vec_to_arr(f_dir),
		"end_basis": _basis_to_arr(end_basis),
		"end_pos": _vec_to_arr(end_pos),
		"log_hits": 0,
		"log_removed": false
	})


func _spawn_cut_logs(origin: Vector3, axis_dir: Vector3, log_bark_mat: Material) -> void:
	var dir := axis_dir
	dir.y = 0.0
	if dir.length_squared() < 0.01:
		dir = Vector3.RIGHT
	dir = dir.normalized()
	var mat_use: Material = log_bark_mat if log_bark_mat else bark_mat_shared
	for i in range(3):
		var log_n := Node3D.new()
		log_n.set_meta("kind", "log")
		var mi := MeshInstance3D.new()
		mi.mesh = _build_atlas_bark_cylinder(0.14, 0.15, 1.15, mat_use, true)
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_ON
		log_n.add_child(mi)
		add_child(log_n)
		var px: float = origin.x + dir.x * (float(i) * 1.25)
		var pz: float = origin.z + dir.z * (float(i) * 1.25)
		var gy: float = _sample_ground_y(px, pz, origin.y)
		log_n.global_position = Vector3(px, gy + 0.15, pz)
		log_n.rotation = Vector3(0.0, atan2(dir.x, dir.z) + randf_range(-0.25, 0.25), deg_to_rad(90.0))
		pickup_items_list.append(log_n)
