extends Node3D

const LAKES_SAVE_PATH := "res://terrain_data/karamken_lakes.json"
const GRID_STEP := 32.0
const GRID_PAD := 40.0

var terrain_builder: Node3D
var terrain_mat: ShaderMaterial
var saved_polygons: Array = []
var lake_water_mat: ShaderMaterial
var shore_silt_mat: ShaderMaterial
var winter_ice_bodies: Array[StaticBody3D] = []
var cached_lake_polys: Array[Dictionary] = []
var last_winter_state: int = -1

# Пространственный указатель: ключ ячейки -> индексы озёр рядом.
# Собирается в главном потоке и только читается из рабочих потоков.
var lake_grid: Dictionary = {}


func _ready() -> void:
	var root := get_tree().current_scene
	if not root:
		return
	for _attempt in range(60):
		terrain_builder = _find_terrain_builder(root)
		if terrain_builder and "baked_heights" in terrain_builder and not terrain_builder.baked_heights.is_empty():
			break
		await get_tree().process_frame
	if not terrain_builder:
		return
	var terrain := terrain_builder.get_node_or_null("SeamlessTerrain") as MeshInstance3D
	if terrain and terrain.material_override is ShaderMaterial:
		terrain_mat = terrain.material_override as ShaderMaterial
	_create_lake_materials()
	load_and_build_lakes()


func _find_terrain_builder(root: Node) -> Node3D:
	for n in root.find_children("*", "Node3D", true, false):
		if n.has_method("_sample_surface_y"):
			return n as Node3D
	return null


func _rebuild_grid() -> void:
	var g: Dictionary = {}
	for i in range(cached_lake_polys.size()):
		var entry: Dictionary = cached_lake_polys[i]
		var rect: Rect2 = entry["aabb"]
		var x0: int = int(floorf((rect.position.x - GRID_PAD) / GRID_STEP))
		var x1: int = int(floorf((rect.position.x + rect.size.x + GRID_PAD) / GRID_STEP))
		var z0: int = int(floorf((rect.position.y - GRID_PAD) / GRID_STEP))
		var z1: int = int(floorf((rect.position.y + rect.size.y + GRID_PAD) / GRID_STEP))
		for gz in range(z0, z1 + 1):
			for gx in range(x0, x1 + 1):
				var key := Vector2i(gx, gz)
				if g.has(key):
					g[key].append(i)
				else:
					g[key] = [i]
	lake_grid = g


# Горячий путь: сначала сетка, точная проверка только по озёрам рядом.
func is_point_in_lake(wx: float, wz: float, extra_margin: float = 0.0) -> bool:
	if cached_lake_polys.is_empty():
		return false
	var p := Vector2(wx, wz)
	var candidates: Array = []
	if extra_margin <= GRID_PAD and not lake_grid.is_empty():
		var key := Vector2i(int(floorf(wx / GRID_STEP)), int(floorf(wz / GRID_STEP)))
		var bucket = lake_grid.get(key)
		if bucket == null:
			return false
		candidates = bucket
	else:
		for i in range(cached_lake_polys.size()):
			candidates.append(i)
	for li: int in candidates:
		var entry: Dictionary = cached_lake_polys[li]
		var rect: Rect2 = entry["aabb"]
		if extra_margin > 0.0:
			if not rect.grow(extra_margin).has_point(p):
				continue
		elif not rect.has_point(p):
			continue
		var poly: PackedVector2Array = entry["poly"]
		if Geometry2D.is_point_in_polygon(p, poly):
			return true
		if extra_margin > 0.0:
			var ea: PackedVector2Array = entry["edge_a"]
			var eb: PackedVector2Array = entry["edge_b"]
			var m2: float = extra_margin * extra_margin
			for e in range(ea.size()):
				if p.distance_squared_to(Geometry2D.get_closest_point_to_segment(p, ea[e], eb[e])) <= m2:
					return true
	return false


func _process(_delta: float) -> void:
	if not terrain_builder:
		return
	var winter_on := false
	if terrain_mat:
		var w_param = terrain_mat.get_shader_parameter("is_winter")
		winter_on = bool(w_param) if w_param != null else false
	var w_int := 1 if winter_on else 0
	if w_int != last_winter_state:
		last_winter_state = w_int
		if lake_water_mat:
			lake_water_mat.set_shader_parameter("is_winter", winter_on)
		if shore_silt_mat:
			shore_silt_mat.set_shader_parameter("is_winter", winter_on)
		for sb in winter_ice_bodies:
			if sb and is_instance_valid(sb):
				sb.process_mode = Node.PROCESS_MODE_INHERIT if winter_on else Node.PROCESS_MODE_DISABLED
				for ch in sb.get_children():
					if ch is CollisionShape3D:
						(ch as CollisionShape3D).disabled = not winter_on


func add_lake_polygon(pts_xz: PackedVector2Array, depth_m: float = 0.9) -> void:
	if pts_xz.size() < 3:
		return
	var arr := []
	for p: Vector2 in pts_xz:
		arr.append([p.x, p.y])
	saved_polygons.append({"depth": depth_m, "points": arr})
	_save_lakes_to_disk()
	load_and_build_lakes()


func clear_last_lake() -> void:
	if saved_polygons.is_empty():
		return
	saved_polygons.pop_back()
	_save_lakes_to_disk()
	load_and_build_lakes()


func _save_lakes_to_disk() -> void:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path("res://terrain_data"))
	var f := FileAccess.open(LAKES_SAVE_PATH, FileAccess.WRITE)
	if f:
		f.store_string(JSON.stringify(saved_polygons, "\t"))
		f.close()


func load_and_build_lakes() -> void:
	for ch in get_children():
		remove_child(ch)
		ch.queue_free()
	winter_ice_bodies.clear()
	cached_lake_polys.clear()
	lake_grid = {}
	last_winter_state = -1
	if FileAccess.file_exists(LAKES_SAVE_PATH):
		var f := FileAccess.open(LAKES_SAVE_PATH, FileAccess.READ)
		if f:
			var parsed = JSON.parse_string(f.get_as_text())
			f.close()
			if parsed is Array:
				saved_polygons = parsed
	for idx in range(saved_polygons.size()):
		var entry = saved_polygons[idx]
		if not (entry is Dictionary) or not entry.has("points"):
			continue
		var poly := PackedVector2Array()
		for pair in entry["points"]:
			if pair is Array and pair.size() >= 2:
				poly.append(Vector2(float(pair[0]), float(pair[1])))
		if poly.size() < 3:
			continue
		var depth_m: float = float(entry.get("depth", 0.9))
		_build_polygon_lake("CustomLake_%d" % (idx + 1), poly, depth_m)
	_rebuild_grid()
	print("=== ОЗЁРА: %d шт | ячеек указателя %d ===" % [cached_lake_polys.size(), lake_grid.size()])


func _build_polygon_lake(lake_name: String, poly_2d: PackedVector2Array, _depth_m: float) -> void:
	if poly_2d.size() < 3 or not terrain_builder:
		return
	var min_x := INF
	var max_x := -INF
	var min_z := INF
	var max_z := -INF
	for p: Vector2 in poly_2d:
		min_x = minf(min_x, p.x)
		max_x = maxf(max_x, p.x)
		min_z = minf(min_z, p.y)
		max_z = maxf(max_z, p.y)
	var ea := PackedVector2Array()
	var eb := PackedVector2Array()
	for i in range(poly_2d.size()):
		ea.append(poly_2d[i])
		eb.append(poly_2d[(i + 1) % poly_2d.size()])
	cached_lake_polys.append({
		"poly": poly_2d,
		"edge_a": ea,
		"edge_b": eb,
		"aabb": Rect2(min_x, min_z, max_x - min_x, max_z - min_z)
	})
	var t_off: Vector3 = terrain_builder.get("terrain_offset") if "terrain_offset" in terrain_builder else Vector3.ZERO
	var water_y := -INF
	for p: Vector2 in poly_2d:
		var gy: float = float(terrain_builder.call("_sample_surface_y", p.x - t_off.x, p.y - t_off.z)) + t_off.y
		water_y = maxf(water_y, gy)
	water_y += 0.16
	var step := clampf(maxf(max_x - min_x, max_z - min_z) / 56.0, 2.0, 12.0)
	var nx := maxi(2, int(ceilf((max_x - min_x) / step)) + 1)
	var nz := maxi(2, int(ceilf((max_z - min_z) / step)) + 1)
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	st.set_material(lake_water_mat)
	var col_st := SurfaceTool.new()
	col_st.begin(Mesh.PRIMITIVE_TRIANGLES)
	for gz in range(nz - 1):
		for gx in range(nx - 1):
			var p00 := Vector2(min_x + float(gx) * step, min_z + float(gz) * step)
			var p10 := Vector2(p00.x + step, p00.y)
			var p01 := Vector2(p00.x, p00.y + step)
			var p11 := Vector2(p00.x + step, p00.y + step)
			var center := (p00 + p11) * 0.5
			if not Geometry2D.is_point_in_polygon(center, poly_2d):
				continue
			var v00 := Vector3(p00.x, water_y, p00.y)
			var v10 := Vector3(p10.x, water_y, p10.y)
			var v01 := Vector3(p01.x, water_y, p01.y)
			var v11 := Vector3(p11.x, water_y, p11.y)
			var uv00 := Vector2((p00.x - min_x) / maxf(1.0, max_x - min_x), (p00.y - min_z) / maxf(1.0, max_z - min_z))
			var uv10 := Vector2((p10.x - min_x) / maxf(1.0, max_x - min_x), (p00.y - min_z) / maxf(1.0, max_z - min_z))
			var uv01 := Vector2((p00.x - min_x) / maxf(1.0, max_x - min_x), (p01.y - min_z) / maxf(1.0, max_z - min_z))
			var uv11 := Vector2((p10.x - min_x) / maxf(1.0, max_x - min_x), (p11.y - min_z) / maxf(1.0, max_z - min_z))
			st.set_uv(uv00); st.add_vertex(v00)
			st.set_uv(uv10); st.add_vertex(v10)
			st.set_uv(uv11); st.add_vertex(v11)
			st.set_uv(uv00); st.add_vertex(v00)
			st.set_uv(uv11); st.add_vertex(v11)
			st.set_uv(uv01); st.add_vertex(v01)
			col_st.add_vertex(v00); col_st.add_vertex(v10); col_st.add_vertex(v11)
			col_st.add_vertex(v00); col_st.add_vertex(v11); col_st.add_vertex(v01)
	st.generate_normals()
	var mi := MeshInstance3D.new()
	mi.name = lake_name
	mi.mesh = st.commit()
	mi.top_level = true
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(mi)
	mi.global_position = Vector3.ZERO
	col_st.generate_normals()
	var col_mesh := col_st.commit()
	var sb := StaticBody3D.new()
	sb.name = lake_name + "_IceCollider"
	sb.top_level = true
	var cs := CollisionShape3D.new()
	var trimesh := col_mesh.create_trimesh_shape()
	trimesh.backface_collision = true
	cs.shape = trimesh
	sb.add_child(cs)
	add_child(sb)
	sb.global_position = Vector3.ZERO
	sb.process_mode = Node.PROCESS_MODE_DISABLED
	cs.disabled = true
	winter_ice_bodies.append(sb)


func _create_lake_materials() -> void:
	var sh_w := Shader.new()
	sh_w.code = """
shader_type spatial;
render_mode blend_mix, depth_draw_opaque, cull_disabled, diffuse_burley, specular_schlick_ggx;
uniform sampler2D screen_tex : hint_screen_texture, filter_linear_mipmap;
uniform bool is_winter = false;
varying vec3 v_wp;
float hash(vec2 p) { return fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453); }
float noise(vec2 p) {
	vec2 i = floor(p); vec2 f = fract(p); vec2 u = f * f * (3.0 - 2.0 * f);
	return mix(mix(hash(i), hash(i + vec2(1.0, 0.0)), u.x), mix(hash(i + vec2(0.0, 1.0)), hash(i + vec2(1.0, 1.0)), u.x), u.y);
}
float fbm2(vec2 p) {
	return noise(p) * 0.62 + noise(p * 2.07 + vec2(3.7, 1.4)) * 0.38;
}
void vertex() {
	v_wp = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	if (!is_winter) {
		VERTEX.y += sin(v_wp.x * 0.45 + TIME * 1.4) * 0.015 + cos(v_wp.z * 0.42 + TIME * 1.15) * 0.015;
	}
}
void fragment() {
	float edge_fade = smoothstep(0.0, 0.06, UV.x) * (1.0 - smoothstep(0.94, 1.0, UV.x))
		* smoothstep(0.0, 0.06, UV.y) * (1.0 - smoothstep(0.94, 1.0, UV.y));
	if (is_winter) {
		float ice_n = fbm2(v_wp.xz * 0.14);
		float drift = smoothstep(0.42, 0.72, fbm2(v_wp.xz * 0.045));
		vec3 ice_c = mix(vec3(0.32, 0.44, 0.58), vec3(0.70, 0.78, 0.88), ice_n * 0.7);
		ice_c = mix(ice_c, vec3(0.86, 0.90, 0.96), drift * 0.82);
		ALBEDO = ice_c;
		ALPHA = edge_fade;
		ROUGHNESS = mix(0.22, 0.86, drift);
		SPECULAR = 0.68;
	} else {
		vec2 p1 = v_wp.xz * 0.55 + vec2(TIME * 0.05, -TIME * 0.035);
		float e = 0.09;
		float h0 = fbm2(p1);
		float hx = fbm2(p1 + vec2(e, 0.0));
		float hz = fbm2(p1 + vec2(0.0, e));
		vec3 ripple_n = normalize(vec3((h0 - hx) * 1.7, 1.0, (h0 - hz) * 1.7));
		vec2 ref_uv = clamp(SCREEN_UV + ripple_n.xz * 0.015, vec2(0.001), vec2(0.999));
		vec3 bed_col = texture(screen_tex, ref_uv).rgb;
		vec3 water_c = mix(bed_col * vec3(0.55, 0.78, 0.80), vec3(0.05, 0.17, 0.21), 0.66);
		float fresnel = pow(1.0 - clamp(dot(normalize(VIEW), ripple_n), 0.0, 1.0), 3.2);
		ALBEDO = mix(water_c, vec3(0.46, 0.60, 0.74), fresnel * 0.70);
		ALPHA = clamp(edge_fade * 0.94, 0.0, 1.0);
		NORMAL_MAP = ripple_n * 0.5 + 0.5;
		NORMAL_MAP_DEPTH = 0.55;
		ROUGHNESS = 0.07;
		SPECULAR = 0.88;
	}
}
"""
	lake_water_mat = ShaderMaterial.new()
	lake_water_mat.shader = sh_w
	var sh_silt := Shader.new()
	sh_silt.code = """
shader_type spatial;
render_mode blend_mix, depth_draw_opaque, cull_disabled, diffuse_burley, specular_schlick_ggx;
uniform bool is_winter = false;
void fragment() {
	ALBEDO = is_winter ? vec3(0.82, 0.86, 0.92) : vec3(0.18, 0.16, 0.13);
	ROUGHNESS = 0.90;
}
"""
	shore_silt_mat = ShaderMaterial.new()
	shore_silt_mat.shader = sh_silt
