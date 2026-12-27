extends Node3D

const PATHS_SAVE_PATH := "res://terrain_data/karamken_paths.json"
const GRAVEL_TEX_PATH := "res://terrain_data/ground_gravel.png"
const DUFF_TEX_PATH := "res://terrain_data/ground_duff.png"

var terrain_builder: Node3D
var terrain_mat: ShaderMaterial
var tracked_player: Node3D
var last_player_xz := Vector2(999999.0, 999999.0)
var saved_paths: Array = []

var highway_mat: ShaderMaterial
var forest_road_mat: ShaderMaterial
var river_water_mat: ShaderMaterial

var winter_ice_bodies: Array[StaticBody3D] = []
var cached_segments: Array[Dictionary] = []
var last_winter_state: int = -1

func _ready() -> void:
	var root := get_tree().current_scene
	if not root:
		return

	for _attempt in range(40):
		terrain_builder = _find_terrain_builder(root)
		if terrain_builder and "baked_heights" in terrain_builder and not terrain_builder.baked_heights.is_empty():
			break
		await get_tree().process_frame

	if not terrain_builder:
		return

	var terrain := terrain_builder.get_node_or_null("SeamlessTerrain") as MeshInstance3D
	if terrain and terrain.material_override is ShaderMaterial:
		terrain_mat = terrain.material_override as ShaderMaterial

	_create_materials()
	load_and_build_paths()
	_notify_vegetation_refresh(false)

func _find_terrain_builder(root: Node) -> Node3D:
	for n in root.find_children("*", "Node3D", true, false):
		if n.has_method("_sample_surface_y"):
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

func is_point_on_path(wx: float, wz: float, extra_margin: float = 2.0) -> bool:
	if cached_segments.is_empty():
		return false
	var p := Vector2(wx, wz)
	for seg: Dictionary in cached_segments:
		var rect: Rect2 = seg["aabb"]
		if not rect.has_point(p):
			continue
		var a: Vector2 = seg["a"]
		var b: Vector2 = seg["b"]
		var r: float = float(seg["half_w"]) + extra_margin
		var closest := Geometry2D.get_closest_point_to_segment(p, a, b)
		if p.distance_squared_to(closest) <= r * r:
			return true
	return false

func _notify_vegetation_refresh(force_rescan: bool = true) -> void:
	var root := get_tree().current_scene
	if not root:
		return

	for n in root.find_children("*", "Node3D", true, false):
		if n == self:
			continue
		if "paths_manager" in n:
			n.paths_manager = self
		if force_rescan:
			if "pending_cells" in n:
				n.pending_cells.clear()
			if "last_center_cell" in n:
				n.last_center_cell = Vector2i(999999, 999999)
			if "pending_grass_cells" in n:
				n.pending_grass_cells.clear()
			if "last_grass_cell" in n:
				n.last_grass_cell = Vector2i(999999, 999999)

func _process(_delta: float) -> void:
	if not terrain_builder:
		return
	var root := get_tree().current_scene
	if not tracked_player or not is_instance_valid(tracked_player):
		if root:
			tracked_player = _find_player(root)
	if tracked_player:
		var cur_xz := Vector2(tracked_player.global_position.x, tracked_player.global_position.z)
		if last_player_xz.x < 900000.0 and cur_xz.distance_to(last_player_xz) > 1800.0:
			last_player_xz = cur_xz
			_notify_vegetation_refresh(true)
		else:
			last_player_xz = cur_xz

	var winter_on := false
	if terrain_mat:
		var w_param = terrain_mat.get_shader_parameter("is_winter")
		winter_on = bool(w_param) if w_param != null else false

	var w_int := 1 if winter_on else 0
	if w_int != last_winter_state:
		last_winter_state = w_int
		if highway_mat:
			highway_mat.set_shader_parameter("is_winter", winter_on)
		if forest_road_mat:
			forest_road_mat.set_shader_parameter("is_winter", winter_on)
		if river_water_mat:
			river_water_mat.set_shader_parameter("is_winter", winter_on)
		for sb in winter_ice_bodies:
			if sb and is_instance_valid(sb):
				sb.process_mode = Node.PROCESS_MODE_INHERIT if winter_on else Node.PROCESS_MODE_DISABLED
				for ch in sb.get_children():
					if ch is CollisionShape3D:
						(ch as CollisionShape3D).disabled = not winter_on

func add_path_polyline(kind: String, pts_xz: PackedVector2Array, width_m: float = 11.0) -> void:
	if pts_xz.size() < 2:
		return
	var arr := []
	for p: Vector2 in pts_xz:
		arr.append([p.x, p.y])
	saved_paths.append({
		"kind": kind,
		"width": width_m,
		"points": arr
	})
	_save_paths_to_disk()
	load_and_build_paths()
	_notify_vegetation_refresh(true)

func clear_last_path() -> void:
	if saved_paths.is_empty():
		return
	saved_paths.pop_back()
	_save_paths_to_disk()
	load_and_build_paths()
	_notify_vegetation_refresh(true)

func _save_paths_to_disk() -> void:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path("res://terrain_data"))
	var f := FileAccess.open(PATHS_SAVE_PATH, FileAccess.WRITE)
	if f:
		f.store_string(JSON.stringify(saved_paths, "\t"))
		f.close()
func load_and_build_paths() -> void:
	for ch in get_children():
		remove_child(ch)
		ch.queue_free()
	winter_ice_bodies.clear()
	cached_segments.clear()
	last_winter_state = -1

	if FileAccess.file_exists(PATHS_SAVE_PATH):
		var f := FileAccess.open(PATHS_SAVE_PATH, FileAccess.READ)
		if f:
			var parsed = JSON.parse_string(f.get_as_text())
			f.close()
			if parsed is Array:
				saved_paths = parsed

	for idx in range(saved_paths.size()):
		var entry = saved_paths[idx]
		if not (entry is Dictionary) or not entry.has("points"):
			continue
		var raw_pts := PackedVector2Array()
		for pair in entry["points"]:
			if pair is Array and pair.size() >= 2:
				raw_pts.append(Vector2(float(pair[0]), float(pair[1])))
		if raw_pts.size() < 2:
			continue
		var kind: String = str(entry.get("kind", "kolyma_highway"))
		var width_m: float = float(entry.get("width", 11.0))
		var smooth_pts := _densify_catmull_rom(raw_pts, 6.0 if kind != "river" else 8.0)
		_build_single_path("Path_%d_%s" % [idx + 1, kind], kind, smooth_pts, width_m)

func _densify_catmull_rom(pts: PackedVector2Array, step_m: float) -> PackedVector2Array:
	var out := PackedVector2Array()
	if pts.size() < 2:
		return pts
	var n := pts.size()
	for i in range(n - 1):
		var p0 := pts[maxi(0, i - 1)]
		var p1 := pts[i]
		var p2 := pts[i + 1]
		var p3 := pts[mini(n - 1, i + 2)]
		var seg_len := p1.distance_to(p2)
		var steps := maxi(1, int(ceilf(seg_len / step_m)))
		for s in range(steps):
			var t := float(s) / float(steps)
			var t2 := t * t
			var t3 := t2 * t
			var q := 0.5 * (
				(2.0 * p1)
				+ (-p0 + p2) * t
				+ (2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3) * t2
				+ (-p0 + 3.0 * p1 - 3.0 * p2 + p3) * t3
			)
			out.append(q)
	out.append(pts[n - 1])
	return out
func _build_single_path(path_name: String, kind: String, pts_2d: PackedVector2Array, width_m: float) -> void:
	if pts_2d.size() < 2 or not terrain_builder:
		return

	var t_off: Vector3 = terrain_builder.get("terrain_offset") if "terrain_offset" in terrain_builder else Vector3.ZERO
	var half_w: float = width_m * 0.5
	var shoulder_w: float = half_w + (4.2 if kind == "kolyma_highway" else (1.8 if kind == "forest_road" else 3.0))

	var raw_y: Array[float] = []
	for p: Vector2 in pts_2d:
		var gy: float = float(terrain_builder.call("_sample_surface_y", p.x - t_off.x, p.y - t_off.z)) + t_off.y
		raw_y.append(gy)

	var smooth_y: Array[float] = []
	smooth_y.assign(raw_y)
	var smooth_passes := 3 if kind == "kolyma_highway" else 2
	for _pass in range(smooth_passes):
		var tmp: Array[float] = []
		tmp.assign(smooth_y)
		for i in range(1, smooth_y.size() - 1):
			tmp[i] = (smooth_y[i - 1] + smooth_y[i] * 2.0 + smooth_y[i + 1]) * 0.25
		smooth_y = tmp

	if kind == "river":
		for i in range(1, smooth_y.size()):
			if smooth_y[i] > smooth_y[i - 1]:
				smooth_y[i] = smooth_y[i - 1] - 0.01

	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	if kind == "kolyma_highway":
		st.set_material(highway_mat)
	elif kind == "forest_road":
		st.set_material(forest_road_mat)
	else:
		st.set_material(river_water_mat)

	var col_st := SurfaceTool.new()
	col_st.begin(Mesh.PRIMITIVE_TRIANGLES)

	var dist_along := 0.0
	var lift_y: float = 0.16 if kind == "kolyma_highway" else (0.10 if kind == "forest_road" else 0.14)

	for i in range(pts_2d.size() - 1):
		var p0 := pts_2d[i]
		var p1 := pts_2d[i + 1]
		var seg_d := p0.distance_to(p1)
		if seg_d < 0.05:
			continue

		var min_x := minf(p0.x, p1.x) - shoulder_w - 6.0
		var max_x := maxf(p0.x, p1.x) + shoulder_w + 6.0
		var min_z := minf(p0.y, p1.y) - shoulder_w - 6.0
		var max_z := maxf(p0.y, p1.y) + shoulder_w + 6.0
		cached_segments.append({
			"a": p0,
			"b": p1,
			"half_w": shoulder_w,
			"aabb": Rect2(min_x, min_z, max_x - min_x, max_z - min_z)
		})

		var dir0 := (pts_2d[mini(pts_2d.size() - 1, i + 1)] - pts_2d[maxi(0, i - 1)]).normalized()
		var dir1 := (pts_2d[mini(pts_2d.size() - 1, i + 2)] - pts_2d[i]).normalized()
		var side0 := Vector2(-dir0.y, dir0.x)
		var side1 := Vector2(-dir1.y, dir1.x)

		var y0: float = smooth_y[i] + lift_y
		var y1: float = smooth_y[i + 1] + lift_y
		var v0: float = dist_along * 0.12
		var v1: float = (dist_along + seg_d) * 0.12
		dist_along += seg_d

		var l_sh_p0 := p0 - side0 * shoulder_w
		var r_sh_p0 := p0 + side0 * shoulder_w
		var l_sh_p1 := p1 - side1 * shoulder_w
		var r_sh_p1 := p1 + side1 * shoulder_w

		var ly_sh0: float = float(terrain_builder.call("_sample_surface_y", l_sh_p0.x - t_off.x, l_sh_p0.y - t_off.z)) + t_off.y - 0.14
		var ry_sh0: float = float(terrain_builder.call("_sample_surface_y", r_sh_p0.x - t_off.x, r_sh_p0.y - t_off.z)) + t_off.y - 0.14
		var ly_sh1: float = float(terrain_builder.call("_sample_surface_y", l_sh_p1.x - t_off.x, l_sh_p1.y - t_off.z)) + t_off.y - 0.14
		var ry_sh1: float = float(terrain_builder.call("_sample_surface_y", r_sh_p1.x - t_off.x, r_sh_p1.y - t_off.z)) + t_off.y - 0.14

		var l_sh0 := Vector3(l_sh_p0.x, minf(ly_sh0, y0 - 0.12), l_sh_p0.y)
		var l_ed0 := Vector3(p0.x - side0.x * half_w, y0, p0.y - side0.y * half_w)
		var r_ed0 := Vector3(p0.x + side0.x * half_w, y0, p0.y + side0.y * half_w)
		var r_sh0 := Vector3(r_sh_p0.x, minf(ry_sh0, y0 - 0.12), r_sh_p0.y)

		var l_sh1 := Vector3(l_sh_p1.x, minf(ly_sh1, y1 - 0.12), l_sh_p1.y)
		var l_ed1 := Vector3(p1.x - side1.x * half_w, y1, p1.y - side1.y * half_w)
		var r_ed1 := Vector3(p1.x + side1.x * half_w, y1, p1.y + side1.y * half_w)
		var r_sh1 := Vector3(r_sh_p1.x, minf(ry_sh1, y1 - 0.12), r_sh_p1.y)

		_add_quad(st, l_sh0, l_ed0, l_ed1, l_sh1, 0.0, 0.22, v0, v1)
		_add_quad(st, l_ed0, r_ed0, r_ed1, l_ed1, 0.22, 0.78, v0, v1)
		_add_quad(st, r_ed0, r_sh0, r_sh1, r_ed1, 0.78, 1.0, v0, v1)

		var col_up := Vector3(0.0, 0.03, 0.0)
		_add_quad(col_st, l_sh0 + col_up, l_ed0 + col_up, l_ed1 + col_up, l_sh1 + col_up, 0.0, 0.22, v0, v1)
		_add_quad(col_st, l_ed0 + col_up, r_ed0 + col_up, r_ed1 + col_up, l_ed1 + col_up, 0.22, 0.78, v0, v1)
		_add_quad(col_st, r_ed0 + col_up, r_sh0 + col_up, r_sh1 + col_up, r_ed1 + col_up, 0.78, 1.0, v0, v1)

	st.generate_normals()
	var mi := MeshInstance3D.new()
	mi.name = path_name
	mi.mesh = st.commit()
	mi.top_level = true
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(mi)
	mi.global_position = Vector3.ZERO

	col_st.generate_normals()
	var col_mesh := col_st.commit()
	var sb := StaticBody3D.new()
	sb.name = path_name + "_Collider"
	sb.top_level = true
	var cs := CollisionShape3D.new()
	var trimesh := col_mesh.create_trimesh_shape()
	trimesh.backface_collision = true
	cs.shape = trimesh
	sb.add_child(cs)
	add_child(sb)
	sb.global_position = Vector3.ZERO

	if kind == "river":
		sb.process_mode = Node.PROCESS_MODE_DISABLED
		cs.disabled = true
		winter_ice_bodies.append(sb)
	print("=== KARAMKEN PATHS: Построен путь '%s' (%d точек) ===" % [path_name, pts_2d.size()])
func _add_quad(st: SurfaceTool, a: Vector3, b: Vector3, c: Vector3, d: Vector3, u0: float, u1: float, v0: float, v1: float) -> void:
	st.set_uv(Vector2(u0, v0)); st.add_vertex(a)
	st.set_uv(Vector2(u1, v0)); st.add_vertex(b)
	st.set_uv(Vector2(u1, v1)); st.add_vertex(c)
	st.set_uv(Vector2(u0, v0)); st.add_vertex(a)
	st.set_uv(Vector2(u1, v1)); st.add_vertex(c)
	st.set_uv(Vector2(u0, v1)); st.add_vertex(d)

func _create_materials() -> void:
	var gravel_tex: Texture2D = load(GRAVEL_TEX_PATH) if ResourceLoader.exists(GRAVEL_TEX_PATH) else null
	var duff_tex: Texture2D = load(DUFF_TEX_PATH) if ResourceLoader.exists(DUFF_TEX_PATH) else null

	var sh_hw := Shader.new()
	sh_hw.code = """
	shader_type spatial;
	render_mode blend_mix, depth_draw_opaque, cull_disabled, diffuse_burley, specular_schlick_ggx;
	uniform sampler2D tex_gravel : source_color, filter_linear_mipmap, repeat_enable;
	uniform sampler2D tex_duff : source_color, filter_linear_mipmap, repeat_enable;
	uniform bool has_tex = false;
	uniform bool is_winter = false;
	varying vec3 v_wp;

	float hash(vec2 p) { return fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453); }
	float noise(vec2 p) {
		vec2 i = floor(p); vec2 f = fract(p); vec2 u = f * f * (3.0 - 2.0 * f);
		return mix(mix(hash(i), hash(i + vec2(1.0, 0.0)), u.x), mix(hash(i + vec2(0.0, 1.0)), hash(i + vec2(1.0, 1.0)), u.x), u.y);
	}

	void vertex() {
		v_wp = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	}

	void fragment() {
		float edge_fade = smoothstep(0.0, 0.08, UV.x) * (1.0 - smoothstep(0.92, 1.0, UV.x));
		float shoulder_mask = 1.0 - smoothstep(0.18, 0.25, UV.x) * (1.0 - smoothstep(0.75, 0.82, UV.x));
		float curb_ditch = exp(-pow((UV.x - 0.21) * 28.0, 2.0)) + exp(-pow((UV.x - 0.79) * 28.0, 2.0));

		vec3 grav_t = has_tex ? texture(tex_gravel, v_wp.xz * 0.75).rgb : vec3(0.32, 0.30, 0.27);
		vec3 grav_fine = has_tex ? texture(tex_gravel, v_wp.xz * 2.4).rgb : vec3(0.28, 0.26, 0.24);
		vec3 sh_t = has_tex ? texture(tex_duff, v_wp.xz * 0.85).rgb * vec3(1.12, 1.02, 0.82) : vec3(0.38, 0.31, 0.21);

		float pebble = noise(v_wp.xz * 9.0) * 0.6 + noise(v_wp.xz * 26.0) * 0.4;
		float washboard = sin(UV.y * 24.0 + noise(v_wp.xz * 0.35) * 3.0) * 0.04;

		float track_l = exp(-pow((UV.x - 0.38) * 16.0, 2.0));
		float track_r = exp(-pow((UV.x - 0.62) * 16.0, 2.0));
		float wheel_tracks = clamp(track_l + track_r, 0.0, 1.0);

		vec3 road_body = mix(grav_t, grav_fine, 0.45) * (0.86 + 0.28 * pebble) + washboard;
		vec3 packed_track = road_body * 0.68;
		road_body = mix(road_body, packed_track, wheel_tracks * 0.72);

		vec3 shoulder_col = mix(sh_t, grav_t * 1.15, 0.42) * (0.85 + 0.3 * pebble);
		vec3 col = mix(road_body, shoulder_col, shoulder_mask);
		col *= (1.0 - clamp(curb_ditch, 0.0, 1.0) * 0.28);

		if (is_winter) {
			vec3 snow_road = mix(vec3(0.76, 0.81, 0.88), vec3(0.60, 0.66, 0.74), wheel_tracks * 0.68);
			col = mix(snow_road, vec3(0.86, 0.90, 0.96), shoulder_mask * 0.85);
		}
		ALBEDO = col;
		ALPHA = edge_fade;
		float h_bump = dot(col, vec3(0.3, 0.59, 0.11)) + pebble * 0.15;
		NORMAL_MAP = normalize(vec3(-dFdx(h_bump) * 3.2, -dFdy(h_bump) * 3.2, 1.0)) * 0.5 + 0.5;
		NORMAL_MAP_DEPTH = 0.65;
		ROUGHNESS = is_winter ? 0.72 : 0.94;
		SPECULAR = is_winter ? 0.24 : 0.06;
	}
	"""
	highway_mat = ShaderMaterial.new()
	highway_mat.shader = sh_hw
	highway_mat.set_shader_parameter("has_tex", gravel_tex != null and duff_tex != null)
	if gravel_tex: highway_mat.set_shader_parameter("tex_gravel", gravel_tex)
	if duff_tex: highway_mat.set_shader_parameter("tex_duff", duff_tex)
	var sh_fr := Shader.new()
	sh_fr.code = """
	shader_type spatial;
	render_mode blend_mix, depth_draw_opaque, cull_disabled, diffuse_burley, specular_schlick_ggx;
	uniform sampler2D tex_duff : source_color, filter_linear_mipmap, repeat_enable;
	uniform sampler2D tex_gravel : source_color, filter_linear_mipmap, repeat_enable;
	uniform bool has_tex = false;
	uniform bool is_winter = false;
	varying vec3 v_wp;

	float hash(vec2 p) { return fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453); }
	float noise(vec2 p) {
		vec2 i = floor(p); vec2 f = fract(p); vec2 u = f * f * (3.0 - 2.0 * f);
		return mix(mix(hash(i), hash(i + vec2(1.0, 0.0)), u.x), mix(hash(i + vec2(0.0, 1.0)), hash(i + vec2(1.0, 1.0)), u.x), u.y);
	}

	void vertex() {
		v_wp = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	}

	void fragment() {
		float edge_fade = smoothstep(0.0, 0.14, UV.x) * (1.0 - smoothstep(0.86, 1.0, UV.x));
		float dirt_n = noise(v_wp.xz * 5.0) * 0.65 + noise(v_wp.xz * 18.0) * 0.35;
		float rut_l = exp(-pow((UV.x - 0.34) * 12.0, 2.0));
		float rut_r = exp(-pow((UV.x - 0.66) * 12.0, 2.0));
		float ruts = clamp(rut_l + rut_r, 0.0, 1.0);

		vec3 duff_c = has_tex ? texture(tex_duff, v_wp.xz * 0.9).rgb : vec3(0.22, 0.20, 0.14);
		vec3 grav_c = has_tex ? texture(tex_gravel, v_wp.xz * 1.1).rgb : vec3(0.25, 0.23, 0.19);
		vec3 center_moss = mix(duff_c * vec3(0.82, 0.96, 0.68), grav_c, 0.35) * (0.85 + 0.3 * dirt_n);
		vec3 mud_rut = duff_c * vec3(0.45, 0.38, 0.28) * (0.8 + 0.4 * dirt_n);
		vec3 col = mix(center_moss, mud_rut, ruts * 0.88);

		if (is_winter) {
			col = mix(vec3(0.78, 0.83, 0.90), vec3(0.58, 0.65, 0.74), ruts * 0.70);
		}
		ALBEDO = col;
		ALPHA = edge_fade;
		float h_bump = dot(col, vec3(0.3, 0.59, 0.11)) + dirt_n * 0.14;
		NORMAL_MAP = normalize(vec3(-dFdx(h_bump) * 2.8, -dFdy(h_bump) * 2.8, 1.0)) * 0.5 + 0.5;
		NORMAL_MAP_DEPTH = 0.55;
		ROUGHNESS = is_winter ? 0.76 : 0.90;
		SPECULAR = 0.12;
	}
	"""
	forest_road_mat = ShaderMaterial.new()
	forest_road_mat.shader = sh_fr
	forest_road_mat.set_shader_parameter("has_tex", gravel_tex != null and duff_tex != null)
	if gravel_tex: forest_road_mat.set_shader_parameter("tex_gravel", gravel_tex)
	if duff_tex: forest_road_mat.set_shader_parameter("tex_duff", duff_tex)

	var sh_rv := Shader.new()
	sh_rv.code = """
	shader_type spatial;
	render_mode blend_mix, depth_draw_opaque, cull_disabled, diffuse_burley, specular_schlick_ggx;
	uniform sampler2D depth_tex : hint_depth_texture, filter_linear_mipmap;
	uniform sampler2D screen_tex : hint_screen_texture, filter_linear_mipmap;
	uniform bool is_winter = false;
	varying vec3 v_wp;

	float hash(vec2 p) { return fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453); }
	float noise(vec2 p) {
		vec2 i = floor(p); vec2 f = fract(p); vec2 u = f * f * (3.0 - 2.0 * f);
		return mix(mix(hash(i), hash(i + vec2(1.0, 0.0)), u.x), mix(hash(i + vec2(0.0, 1.0)), hash(i + vec2(1.0, 1.0)), u.x), u.y);
	}
	float fbm(vec2 p) {
		float v = 0.0; float a = 0.5;
		for (int i = 0; i < 4; i++) { v += a * noise(p); p *= 2.05; a *= 0.5; }
		return v;
	}

	void vertex() {
		v_wp = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
		if (!is_winter) {
			VERTEX.y += sin(UV.y * 8.0 - TIME * 3.2 + UV.x * 6.0) * 0.014;
		}
	}

	void fragment() {
		float shore_blend = smoothstep(0.0, 0.18, UV.x) * (1.0 - smoothstep(0.82, 1.0, UV.x));
		if (is_winter) {
			float ice_n = fbm(v_wp.xz * 0.12);
			float drift = smoothstep(0.45, 0.75, fbm(v_wp.xz * 0.04));
			vec3 ice_c = mix(vec3(0.36, 0.48, 0.62), vec3(0.72, 0.80, 0.90), ice_n * 0.7);
			ice_c = mix(ice_c, vec3(0.86, 0.90, 0.96), drift * 0.8);
			ALBEDO = ice_c;
			ALPHA = shore_blend;
			ROUGHNESS = mix(0.25, 0.85, drift);
			SPECULAR = 0.65;
		} else {
			vec2 flow_uv1 = vec2(UV.x * 3.5, UV.y * 1.4 - TIME * 0.42);
			vec2 flow_uv2 = vec2(UV.x * 6.0 + 1.7, UV.y * 2.5 - TIME * 0.68);
			float e = 0.05;
			float h0 = fbm(flow_uv1) * 0.6 + fbm(flow_uv2) * 0.4;
			float hx = fbm(flow_uv1 + vec2(e, 0.0)) * 0.6 + fbm(flow_uv2 + vec2(e, 0.0)) * 0.4;
			float hz = fbm(flow_uv1 + vec2(0.0, e)) * 0.6 + fbm(flow_uv2 + vec2(0.0, e)) * 0.4;
			vec3 ripple_n = normalize(vec3((h0 - hx) * 1.8, 1.0, (h0 - hz) * 1.8));

			vec2 ref_uv = clamp(SCREEN_UV + ripple_n.xz * 0.016, vec2(0.001), vec2(0.999));
			vec3 bed_col = texture(screen_tex, ref_uv).rgb;

			float riffle = smoothstep(0.62, 0.82, h0) * (0.4 + 0.6 * (1.0 - shore_blend));
			vec3 water_c = mix(bed_col * vec3(0.62, 0.82, 0.84), vec3(0.08, 0.24, 0.26), 0.58);
			water_c = mix(water_c, vec3(0.86, 0.91, 0.94), riffle * 0.55);

			float fresnel = pow(1.0 - clamp(dot(normalize(VIEW), ripple_n), 0.0, 1.0), 3.0);
			ALBEDO = mix(water_c, vec3(0.46, 0.60, 0.74), fresnel * 0.65);
			ALPHA = clamp(shore_blend * 0.94, 0.0, 1.0);
			NORMAL_MAP = ripple_n * 0.5 + 0.5;
			NORMAL_MAP_DEPTH = 0.60;
			ROUGHNESS = 0.08;
			SPECULAR = 0.85;
		}
	}
	"""
	river_water_mat = ShaderMaterial.new()
	river_water_mat.shader = sh_rv
