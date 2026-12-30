@tool
extends Node3D

@export var build_terrain_now: bool = false:
	set(val):
		build_terrain_now = false
		if val:
			_build_seamless_karamken()

@export var map_size_meters: float = 61440.0
@export var realistic_height_meters: float = 1980.0
@export var mesh_resolution: int = 768
@export_range(0, 6, 1) var slope_smoothing_passes: int = 1
@export_range(0.0, 15.0, 0.5) var peak_crag_height: float = 0.0
@export var terrain_chunks_per_side: int = 16
@export var ridge_relief_m: float = 46.0
@export var couloir_depth_m: float = 30.0
@export_range(1024, 8192, 512) var sat_display_res: int = 4096
@export_range(200.0, 4000.0, 100.0) var rock_detail_far_m: float = 1500.0
@export_range(0.0, 2.0, 0.05) var rock_detail_strength: float = 1.0
@export_range(2.0, 40.0, 1.0) var rock_slope_start_deg: float = 8.0
@export_range(10.0, 60.0, 1.0) var rock_slope_full_deg: float = 26.0
@export_range(0.0, 1.0, 0.05) var rock_detail_floor: float = 0.45

# ===== РУСЛО, ГАЛЬКА, ДОРОГИ, СЕРЫЕ ПЯТАЧКИ. ГОРЫ НЕ ТРОГАЕМ =====
@export_range(0.30, 0.85, 0.01) var bare_luma_min: float = 0.52
@export_range(0.05, 0.45, 0.01) var bare_sat_max: float = 0.22
@export_range(0.60, 0.95, 0.01) var bare_white_luma: float = 0.74
@export_range(0.10, 0.95, 0.05) var bare_reject: float = 0.45
@export_range(200.0, 3000.0, 100.0) var pebble_far_m: float = 1200.0
@export_range(0.0, 1.5, 0.05) var pebble_strength: float = 1.0

@export var far_forest_enabled: bool = true
@export_range(0.5, 8.0, 0.1) var far_forest_km: float = 5.0
@export_range(0.2, 3.0, 0.05) var far_wall_multiplier: float = 0.6
@export var far_attempts: int = 900000
@export_range(0.0, 1.0, 0.02) var far_base_density: float = 0.06
@export_range(0.02, 0.60, 0.02) var far_veg_min: float = 0.18
@export_range(4.0, 20.0, 0.5) var far_tree_height: float = 12.0
@export_range(1.0, 6.0, 0.1) var far_stlanik_height: float = 3.0
@export_range(0.5, 2.0, 0.05) var far_width_scale: float = 1.0
@export_range(0.8, 3.0, 0.05) var far_spacing_near: float = 1.25
@export_range(0.8, 4.0, 0.05) var far_spacing_mid: float = 1.60
@export_range(0.8, 5.0, 0.05) var far_spacing_far: float = 2.20

const HEIGHTMAP_PATH := "res://Heightmap/60_332_151_244_11_2048_2048_16bit.png"
const FAST_SAT_PATH := "res://terrain_data/karamken_hd_sat.jpg"
const FALLBACK_SAT_PATH := "res://terrain_data/karamken_4k_sat.jpg"
const DUFF_TEX_PATH := "res://terrain_data/ground_duff.png"
const GRAVEL_TEX_PATH := "res://terrain_data/ground_gravel.png"
const OCHRE_TEX_PATH := "res://terrain_data/rock_ochre.png"
const RUST_TEX_PATH := "res://terrain_data/rock_rust.png"
const SHARDS_TEX_PATH := "res://terrain_data/rock_shards.png"
const SLATE_TEX_PATH := "res://terrain_data/rock_slate.png"
const VIOLET_TEX_PATH := "res://terrain_data/rock_violet.png"
const LARCH_IMP_A := "res://larch_tree.png"
const LARCH_IMP_B := "res://larch_tree1.png"

const TRAIL_PX := 256
const TRAIL_M := 128.0
const MACRO_TILE_M := 112.0
const MICRO_TILE_M := 9.0

const INFO_HALF := 3072.0
const INFO_STEP := 48.0
const INFO_DIM := 128
const INFO_TOTAL := 16384
const INFO_FLOATS := 98304
const BAKE_BUDGET_US := 4000

const ROAD_HALF := 6144.0
const ROAD_STEP := 24.0
const ROAD_DIM := 512
const ROAD_TOTAL := 262144

const FADE_SEC := 0.5
const LEAD_METERS := 92.0
const WALK_CONC := 2
const BURST_CONC := 6
const BURST_LEN := 2.5
const TELEPORT_DIST := 55.0
const FAR_REBUILD_DIST := 900.0

const IMP_ASPECT_TREE := 0.44
const IMP_ASPECT_BUSH := 1.5
const IMP_SCAN_SIDE := 256
const IMP_ALPHA_CUT := 0.35
const IMP_WHITE_CUT := 0.88

var baked_heights := PackedFloat32Array()
var baked_grid_w: int = 0
var cached_sat_tex: Texture2D
var cached_sat_img: Image
var sat_bytes := PackedByteArray()
var sat_w: int = 0
var sat_h: int = 0
var snow_patch: MeshInstance3D
var snow_patch_mat: ShaderMaterial
var tracked_player: Node3D
var paths_manager: Node3D
var lakes_manager: Node3D
var terrain_offset := Vector3.ZERO
var macro_tex: ImageTexture
var micro_tex: ImageTexture
var sun_ref: DirectionalLight3D
var terrain_mat_ref: ShaderMaterial
var bare_probe_done: int = 0

var info_cache := PackedFloat32Array()
var info_road := PackedByteArray()
var info_ready: bool = false
var info_building: bool = false
var info_built_seg: int = -1

var veg_bytes := PackedByteArray()
var veg_w: int = 0
var veg_h: int = 0
var road_mask := PackedByteArray()

var trail_img: Image
var trail_tex: ImageTexture
var trail_origin := Vector2.ZERO
var _last_trail_pos := Vector3(99999.0, 99999.0, 99999.0)

var stream_managers: Array[Dictionary] = []
var stream_fades: Array[Dictionary] = []
var stream_prev := Vector3.ZERO
var stream_vel := Vector2.ZERO
var stream_now: float = 0.0
var stream_burst_until: float = 0.0
var stream_scan_cd: float = 0.0
var stream_on: bool = false

var far_trees_mmi: MultiMeshInstance3D
var far_stlanik_mmi: MultiMeshInstance3D
var far_trees_mat: ShaderMaterial
var far_stlanik_mat: ShaderMaterial
var far_center := Vector3(99999.0, 0.0, 99999.0)
var far_building: bool = false
var far_mutex := Mutex.new()
var far_done: Array[Dictionary] = []
var far_ready: bool = false
var far_bounds: float = 9000.0
var far_tree_cap: int = 0
var far_stlanik_cap: int = 0
var imp_info_a: Dictionary = {}
var imp_info_b: Dictionary = {}
var imp_aspect_avg: float = IMP_ASPECT_TREE

func _ready() -> void:
	if Engine.is_editor_hint():
		return
	var root := get_tree().current_scene
	if not root:
		return
	position = Vector3.ZERO
	map_size_meters = 61440.0
	realistic_height_meters = 1980.0
	mesh_resolution = 768
	for cam: Camera3D in root.find_children("*", "Camera3D", true, false):
		cam.far = 45000.0
	sun_ref = root.find_child("DirectionalLight3D", true, false) as DirectionalLight3D
	for old_name in ["MeshInstance3D", "Terrain3D"]:
		var old_n := root.get_node_or_null(old_name)
		if old_n and old_n is Node3D:
			old_n.visible = false
	var old_field := root.find_child("GrassField", true, false)
	if old_field:
		if old_field is MultiMeshInstance3D:
			old_field.multimesh = null
		old_field.set_process(false)
		if old_field is Node3D:
			(old_field as Node3D).visible = false
	_build_seamless_karamken()
	_align_valley_under_zero(root)
	_build_highres_snow_patch()
	for n in root.find_children("*", "Node3D", true, false):
		if n.has_method("is_point_on_path"):
			paths_manager = n as Node3D
			break
	for n in root.find_children("*", "Node3D", true, false):
		if n.has_method("is_point_in_lake"):
			lakes_manager = n as Node3D
			break
	_build_far_forest_nodes()
	_watch_and_bake()
	print("=== МИР КАРАМКЕНА: русло и дороги без растительности, горы не тронуты ===")

func _exit_tree() -> void:
	far_building = false

func _find_player_node(root: Node) -> Node3D:
	for candidate: String in ["player", "Player"]:
		var n := root.get_node_or_null(candidate)
		if n and n is Node3D:
			return n as Node3D
	for ch in root.find_children("*", "CharacterBody3D", true, false):
		if ch is Node3D:
			return ch as Node3D
	return null

func _seg_count() -> int:
	if paths_manager and is_instance_valid(paths_manager) and "cached_segments" in paths_manager:
		var segs: Array = paths_manager.get("cached_segments")
		if segs != null:
			return segs.size()
	return 0

func _watch_and_bake() -> void:
	var stable: int = 0
	var last_sc: int = -1
	for _i in range(900):
		await get_tree().process_frame
		if not paths_manager or not is_instance_valid(paths_manager):
			var root := get_tree().current_scene
			if root:
				for n in root.find_children("*", "Node3D", true, false):
					if n.has_method("is_point_on_path"):
						paths_manager = n as Node3D
						break
		var sc := _seg_count()
		if sc == last_sc:
			stable += 1
		else:
			stable = 0
			last_sc = sc
		if stable >= 20 and not info_building and sc != info_built_seg:
			await _bake_info_cache(sc)
			_bake_roads()
			_bake_veg_sat()
			stable = 0
			if not stream_on:
				_stream_start()
			if far_forest_enabled and not far_ready:
				_far_rebuild()

func _bake_info_cache(seg_snapshot: int) -> void:
	if info_building:
		return
	info_building = true
	info_ready = false
	var tmp := PackedFloat32Array()
	tmp.resize(INFO_FLOATS)
	var road := PackedByteArray()
	road.resize(INFO_TOTAL)

	if paths_manager and is_instance_valid(paths_manager) and "cached_segments" in paths_manager:
		var segs: Array = paths_manager.get("cached_segments")
		if segs != null:
			for seg_v in segs:
				if not (seg_v is Dictionary):
					continue
				var seg: Dictionary = seg_v
				var a: Vector2 = seg.get("a", Vector2.ZERO)
				var b: Vector2 = seg.get("b", Vector2.ZERO)
				var hw: float = float(seg.get("half_w", 6.0)) + 3.5
				var seg_len: float = a.distance_to(b)
				var steps: int = maxi(1, int(ceilf(seg_len / (INFO_STEP * 0.5))))
				var pad: int = int(ceilf(hw / INFO_STEP)) + 1
				for s in range(steps + 1):
					var p: Vector2 = a.lerp(b, float(s) / float(steps))
					var cx: int = int((p.x + INFO_HALF) / INFO_STEP)
					var cz: int = int((p.y + INFO_HALF) / INFO_STEP)
					for dz in range(-pad, pad + 1):
						for dx in range(-pad, pad + 1):
							var gxi: int = cx + dx
							var gzi: int = cz + dz
							if gxi < 0 or gxi >= INFO_DIM or gzi < 0 or gzi >= INFO_DIM:
								continue
							var ccx: float = -INFO_HALF + (float(gxi) + 0.5) * INFO_STEP
							var ccz: float = -INFO_HALF + (float(gzi) + 0.5) * INFO_STEP
							var closest: Vector2 = Geometry2D.get_closest_point_to_segment(Vector2(ccx, ccz), a, b)
							if Vector2(ccx, ccz).distance_to(closest) <= hw + INFO_STEP * 0.72:
								road[gzi * INFO_DIM + gxi] = 1

	var t0: int = Time.get_ticks_usec()
	var half: float = map_size_meters * 0.5
	for gz in range(INFO_DIM):
		var wz: float = -INFO_HALF + (float(gz) + 0.5) * INFO_STEP
		var lz: float = wz - terrain_offset.z
		for gx in range(INFO_DIM):
			var wx: float = -INFO_HALF + (float(gx) + 0.5) * INFO_STEP
			var lx: float = wx - terrain_offset.x
			var cell: int = gz * INFO_DIM + gx
			var base: int = cell * 6
			if maxf(absf(lx), absf(lz)) > half * 0.93:
				tmp[base + 0] = 1.0
				tmp[base + 1] = 0.0
				tmp[base + 2] = 1.0
				tmp[base + 3] = 0.0
				tmp[base + 4] = 1.0
				tmp[base + 5] = 0.0
				continue
			var h0: float = _sample_surface_y(lx, lz)
			var hx: float = _sample_surface_y(lx + 4.0, lz)
			var hz: float = _sample_surface_y(lx, lz + 4.0)
			var nrm: Vector3 = Vector3(h0 - hx, 4.0, h0 - hz).normalized()
			var slope: float = 1.0 - clampf(nrm.y, 0.0, 1.0)
			var h_n: float = _sample_surface_y(lx, lz - 240.0)
			var h_s: float = _sample_surface_y(lx, lz + 240.0)
			var h_w: float = _sample_surface_y(lx - 240.0, lz)
			var h_e: float = _sample_surface_y(lx + 240.0, lz)
			var depression: float = (h_n + h_s + h_w + h_e) * 0.25 - h0
			var valley: float = clampf((1.0 - smoothstep(0.04, 0.15, slope)) * smoothstep(-0.5, 14.0, depression), 0.0, 1.0)
			var rock: float = smoothstep(0.20, 0.44, slope)
			if sat_w > 0 and sat_h > 0:
				var u: float = clampf((lx + half) / map_size_meters, 0.0, 0.999)
				var v: float = clampf((lz + half) / map_size_meters, 0.0, 0.999)
				var bi: int = (int(v * float(sat_h)) * sat_w + int(u * float(sat_w))) * 4
				if bi >= 0 and bi + 2 < sat_bytes.size():
					var cr: float = float(sat_bytes[bi]) / 255.0
					var cg: float = float(sat_bytes[bi + 1]) / 255.0
					var cb: float = float(sat_bytes[bi + 2]) / 255.0
					if minf(cr, minf(cg, cb)) < 0.78:
						var luma: float = cr * 0.299 + cg * 0.587 + cb * 0.114
						rock = clampf(maxf(rock, smoothstep(0.62, 0.78, luma)), 0.0, 1.0)
			tmp[base + 0] = slope
			tmp[base + 1] = valley
			tmp[base + 2] = rock
			tmp[base + 3] = nrm.x
			tmp[base + 4] = nrm.y
			tmp[base + 5] = nrm.z
			if (cell & 255) == 0 and Time.get_ticks_usec() - t0 > BAKE_BUDGET_US:
				await get_tree().process_frame
				t0 = Time.get_ticks_usec()

	info_cache = tmp
	info_road = road
	info_built_seg = seg_snapshot
	info_ready = true
	info_building = false
	print("=== КЭШ РАСТИТЕЛЬНОСТИ: %d ячеек готов ===" % INFO_TOTAL)

func invalidate_vegetation_cache() -> void:
	info_built_seg = -1
	far_ready = false

# ===== ГОЛАЯ ПОВЕРХНОСТЬ ПО СНИМКУ: РУСЛО, ГАЛЬКА, ДОРОГА, СЕРЫЙ ПЯТАЧОК =====
# СВЕТЛО И МАЛО ЦВЕТА. РАБОТАЕТ НА ВСЮ КАРТУ, НЕ ТОЛЬКО ±3072 М.
func _bare_weight(r: float, g: float, b: float) -> float:
	var mx: float = maxf(r, maxf(g, b))
	var mn: float = minf(r, minf(g, b))
	var luma: float = r * 0.299 + g * 0.587 + b * 0.114
	var sat: float = (mx - mn) / maxf(mx, 0.001)
	var ge: float = (g - r) / maxf(g, 0.001)
	if ge > 0.14 and sat > 0.20:
		return 0.0
	var w1: float = smoothstep(bare_luma_min, bare_luma_min + 0.16, luma) * (1.0 - smoothstep(bare_sat_max, bare_sat_max + 0.14, sat))
	var w2: float = smoothstep(bare_white_luma, bare_white_luma + 0.10, luma)
	return clampf(maxf(w1, w2), 0.0, 1.0)

func _bare_at(lx: float, lz: float) -> float:
	if sat_w < 2 or sat_h < 2 or sat_bytes.is_empty():
		return 0.0
	var half: float = map_size_meters * 0.5
	var fx: float = clampf((lx + half) / map_size_meters, 0.0, 1.0) * float(sat_w - 1)
	var fy: float = clampf((lz + half) / map_size_meters, 0.0, 1.0) * float(sat_h - 1)
	var x0: int = int(fx)
	var y0: int = int(fy)
	var x1: int = mini(x0 + 1, sat_w - 1)
	var y1: int = mini(y0 + 1, sat_h - 1)
	var tx: float = fx - float(x0)
	var ty: float = fy - float(y0)
	var i00: int = (y0 * sat_w + x0) * 4
	var i10: int = (y0 * sat_w + x1) * 4
	var i01: int = (y1 * sat_w + x0) * 4
	var i11: int = (y1 * sat_w + x1) * 4
	if i00 < 0 or i11 + 2 >= sat_bytes.size():
		return 0.0
	var r: float = lerpf(lerpf(float(sat_bytes[i00]), float(sat_bytes[i10]), tx), lerpf(float(sat_bytes[i01]), float(sat_bytes[i11]), tx), ty) / 255.0
	var g: float = lerpf(lerpf(float(sat_bytes[i00 + 1]), float(sat_bytes[i10 + 1]), tx), lerpf(float(sat_bytes[i01 + 1]), float(sat_bytes[i11 + 1]), tx), ty) / 255.0
	var b: float = lerpf(lerpf(float(sat_bytes[i00 + 2]), float(sat_bytes[i10 + 2]), tx), lerpf(float(sat_bytes[i01 + 2]), float(sat_bytes[i11 + 2]), tx), ty) / 255.0
	return _bare_weight(r, g, b)

func is_bare_ground(world_x: float, world_z: float) -> bool:
	return _bare_at(world_x - terrain_offset.x, world_z - terrain_offset.z) >= bare_reject

# ================= ЗАМЕР УКЛОНОВ =================
func _measure_terrain_stats(heights: PackedFloat32Array, gw: int, step_m: float) -> void:
	var sum: float = 0.0
	var cnt: int = 0
	var mx: float = 0.0
	var hmin: float = 1e9
	var hmax: float = -1e9
	var over8: int = 0
	var stride: int = 3
	for z in range(1, gw - 1, stride):
		for x in range(1, gw - 1, stride):
			var i: int = z * gw + x
			var hv: float = heights[i]
			hmin = minf(hmin, hv)
			hmax = maxf(hmax, hv)
			var dx: float = (heights[i + 1] - heights[i - 1]) / (2.0 * step_m)
			var dz: float = (heights[i + gw] - heights[i - gw]) / (2.0 * step_m)
			var ang: float = rad_to_deg(atan(sqrt(dx * dx + dz * dz)))
			sum += ang
			cnt += 1
			mx = maxf(mx, ang)
			if ang >= 8.0:
				over8 += 1
	print("=== УКЛОНЫ: средний %.1f град | макс %.1f град | круче 8 град: %.0f%% ===" % [
		sum / float(maxi(1, cnt)), mx, 100.0 * float(over8) / float(maxi(1, cnt))])
	print("=== ВЫСОТЫ РЕЛЬЕФА: от %.0f до %.0f м ===" % [hmin, hmax])

# ================= ДАЛЬНИЙ ЛЕС: наша настройка =================

func _make_unit_billboard() -> ArrayMesh:
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	st.set_uv(Vector2(0.0, 1.0)); st.add_vertex(Vector3(-0.5, 0.0, 0.0))
	st.set_uv(Vector2(1.0, 1.0)); st.add_vertex(Vector3(0.5, 0.0, 0.0))
	st.set_uv(Vector2(1.0, 0.0)); st.add_vertex(Vector3(0.5, 1.0, 0.0))
	st.set_uv(Vector2(0.0, 1.0)); st.add_vertex(Vector3(-0.5, 0.0, 0.0))
	st.set_uv(Vector2(1.0, 0.0)); st.add_vertex(Vector3(0.5, 1.0, 0.0))
	st.set_uv(Vector2(0.0, 0.0)); st.add_vertex(Vector3(-0.5, 1.0, 0.0))
	st.generate_normals()
	var m := st.commit()
	m.custom_aabb = AABB(Vector3(-40.0, -40.0, -40.0), Vector3(80.0, 80.0, 80.0))
	return m

func _measure_imp(tex: Texture2D) -> Dictionary:
	var out := {"rect": Vector4(0, 0, 1, 1), "aspect": 0.0}
	if tex == null:
		return out
	var img := tex.get_image()
	if img == null:
		return out
	if img.is_compressed():
		img.decompress()
	img.resize(IMP_SCAN_SIDE, IMP_SCAN_SIDE, Image.INTERPOLATE_BILINEAR)
	var ha := img.detect_alpha() != Image.ALPHA_NONE
	var mnx := IMP_SCAN_SIDE
	var mny := IMP_SCAN_SIDE
	var mxx := -1
	var mxy := -1
	for y in range(IMP_SCAN_SIDE):
		for x in range(IMP_SCAN_SIDE):
			var c := img.get_pixel(x, y)
			var solid: bool = c.a > IMP_ALPHA_CUT if ha else minf(c.r, minf(c.g, c.b)) < IMP_WHITE_CUT
			if solid:
				mnx = mini(mnx, x); mxx = maxi(mxx, x)
				mny = mini(mny, y); mxy = maxi(mxy, y)
	if mxx < 0:
		return out
	var pad := 2.0 / float(IMP_SCAN_SIDE)
	var u0 := clampf(float(mnx) / IMP_SCAN_SIDE - pad, 0.0, 1.0)
	var v0 := clampf(float(mny) / IMP_SCAN_SIDE - pad, 0.0, 1.0)
	var u1 := clampf(float(mxx + 1) / IMP_SCAN_SIDE + pad, 0.0, 1.0)
	var v1 := clampf(float(mxy + 1) / IMP_SCAN_SIDE + pad, 0.0, 1.0)
	var w := maxf(0.02, u1 - u0)
	var h := maxf(0.02, v1 - v0)
	out["rect"] = Vector4(u0, v0, w, h)
	out["aspect"] = clampf((w / h) * (float(tex.get_width()) / float(maxi(1, tex.get_height()))), 0.10, 3.0)
	return out

func _imp_corr(info: Dictionary, base: float) -> float:
	if info.is_empty():
		return 1.0
	var a: float = float(info.get("aspect", 0.0))
	if a <= 0.001:
		return 1.0
	return clampf(a / base * far_width_scale, 0.15, 8.0)

func _classify(r: float, g: float, b: float) -> float:
	var mx := maxf(r, maxf(g, b))
	var mn := minf(r, minf(g, b))
	var l := r * 0.299 + g * 0.587 + b * 0.114
	var s := (mx - mn) / maxf(mx, 0.001)
	var ge := (g - r) / maxf(g, 0.001)
	if b > g * 1.12 and ge < 0.10: return 0.0
	if l > 0.70 and s < 0.20: return 0.0
	if s < 0.13: return 0.0
	if l > 0.52 and s < 0.26: return 0.0
	if ge < 0.06: return 0.0
	if b > g * 1.20: return 0.0
	return clampf(ge * 3.2, 0.0, 1.0) * (1.0 - smoothstep(0.16, 0.48, l))

func _veg_at(lx: float, lz: float) -> float:
	if veg_w < 2 or veg_bytes.is_empty():
		return 0.0
	var half := map_size_meters * 0.5
	var fx := clampf((lx + half) / map_size_meters, 0.0, 1.0) * float(veg_w - 1)
	var fy := clampf((lz + half) / map_size_meters, 0.0, 1.0) * float(veg_h - 1)
	var x0 := int(fx)
	var y0 := int(fy)
	var x1 := mini(x0 + 1, veg_w - 1)
	var y1 := mini(y0 + 1, veg_h - 1)
	var tx := fx - float(x0)
	var ty := fy - float(y0)
	var i00 := (y0 * veg_w + x0) * 4
	var i10 := (y0 * veg_w + x1) * 4
	var i01 := (y1 * veg_w + x0) * 4
	var i11 := (y1 * veg_w + x1) * 4
	if i11 + 2 >= veg_bytes.size():
		return 0.0
	var r := lerpf(lerpf(float(veg_bytes[i00]), float(veg_bytes[i10]), tx), lerpf(float(veg_bytes[i01]), float(veg_bytes[i11]), tx), ty) / 255.0
	var g := lerpf(lerpf(float(veg_bytes[i00 + 1]), float(veg_bytes[i10 + 1]), tx), lerpf(float(veg_bytes[i01 + 1]), float(veg_bytes[i11 + 1]), tx), ty) / 255.0
	var b := lerpf(lerpf(float(veg_bytes[i00 + 2]), float(veg_bytes[i10 + 2]), tx), lerpf(float(veg_bytes[i01 + 2]), float(veg_bytes[i11 + 2]), tx), ty) / 255.0
	return _classify(r, g, b)

func _bake_veg_sat() -> void:
	var path: String = FAST_SAT_PATH if ResourceLoader.exists(FAST_SAT_PATH) else FALLBACK_SAT_PATH
	if not ResourceLoader.exists(path):
		return
	var t: Texture2D = load(path)
	if t == null:
		return
	var img := t.get_image()
	if img.is_compressed():
		img.decompress()
	var target: int = mini(3072, maxi(img.get_width(), img.get_height()))
	img.resize(target, target, Image.INTERPOLATE_LANCZOS)
	img.convert(Image.FORMAT_RGBA8)
	veg_bytes = img.get_data()
	veg_w = img.get_width()
	veg_h = img.get_height()
	print("=== ДАЛЬНИЙ ЛЕС: снимок посадки %d x %d ===" % [veg_w, veg_h])

func _bake_roads() -> void:
	var m := PackedByteArray()
	m.resize(ROAD_TOTAL)
	var cnt: int = 0
	if paths_manager and is_instance_valid(paths_manager) and "cached_segments" in paths_manager:
		var segs: Array = paths_manager.get("cached_segments")
		if segs != null:
			for sv in segs:
				if not (sv is Dictionary):
					continue
				var s: Dictionary = sv
				var a: Vector2 = s.get("a", Vector2.ZERO)
				var b: Vector2 = s.get("b", Vector2.ZERO)
				var hw: float = float(s.get("half_w", 6.0)) + 9.0
				var steps: int = maxi(1, int(ceilf(a.distance_to(b) / (ROAD_STEP * 0.5))))
				var pad: int = int(ceilf(hw / ROAD_STEP)) + 1
				cnt += 1
				for k in range(steps + 1):
					var p: Vector2 = a.lerp(b, float(k) / float(steps))
					var cx: int = int((p.x + ROAD_HALF) / ROAD_STEP)
					var cz: int = int((p.y + ROAD_HALF) / ROAD_STEP)
					for dz in range(-pad, pad + 1):
						for dx in range(-pad, pad + 1):
							var gx: int = cx + dx
							var gz: int = cz + dz
							if gx < 0 or gx >= ROAD_DIM or gz < 0 or gz >= ROAD_DIM:
								continue
							var cc := Vector2(-ROAD_HALF + (float(gx) + 0.5) * ROAD_STEP, -ROAD_HALF + (float(gz) + 0.5) * ROAD_STEP)
							if cc.distance_to(Geometry2D.get_closest_point_to_segment(cc, a, b)) <= hw + ROAD_STEP * 0.72:
								m[gz * ROAD_DIM + gx] = 1
	road_mask = m
	print("=== ДАЛЬНИЙ ЛЕС: маска дорог | отрезков %d ===" % cnt)

func _far_shader(ta: Texture2D, tb: Texture2D, fia: float, fib: float, fo: float, base: float) -> ShaderMaterial:
	var sh := Shader.new()
	sh.code = """
shader_type spatial;
render_mode skip_vertex_transform, cull_disabled, diffuse_lambert, specular_disabled, depth_draw_opaque;
uniform sampler2D imp_a : source_color, filter_linear_mipmap, repeat_disable;
uniform sampler2D imp_b : source_color, filter_linear_mipmap, repeat_disable;
uniform bool has_tex = false;
uniform float fade_in_a = 150.0;
uniform float fade_in_b = 260.0;
uniform float fade_out = 5000.0;
uniform bool is_winter = false;
uniform vec3 haze_col : source_color = vec3(0.55, 0.61, 0.68);
uniform vec4 rect_a = vec4(0.0, 0.0, 1.0, 1.0);
uniform vec4 rect_b = vec4(0.0, 0.0, 1.0, 1.0);
uniform float corr_a = 1.0;
uniform float corr_b = 1.0;
varying float v_vis;
varying float v_seed;
varying float v_haze;
varying float v_pick;
varying vec2 v_uv;
varying float v_px;
void vertex() {
	vec3 wp = (MODEL_MATRIX * vec4(0.0, 0.0, 0.0, 1.0)).xyz;
	float sx = length(MODEL_MATRIX[0].xyz);
	float sy = length(MODEL_MATRIX[1].xyz);
	float d = length(wp.xz - CAMERA_POSITION_WORLD.xz);
	v_vis = smoothstep(fade_in_a, fade_in_b, d) * (1.0 - smoothstep(fade_out * 0.86, fade_out, d));
	v_haze = smoothstep(fade_in_b, fade_out, d);
	v_seed = fract(sin(dot(wp.xz, vec2(12.9898, 78.233))) * 43758.5453);
	v_pick = step(v_seed, 0.5);
	vec4 r = mix(rect_b, rect_a, v_pick);
	sx *= mix(corr_b, corr_a, v_pick);
	v_uv = r.xy + UV * r.zw;
	v_px = d * 0.0016;
	vec3 cr = normalize(INV_VIEW_MATRIX[0].xyz);
	vec3 cu = normalize(INV_VIEW_MATRIX[1].xyz);
	vec3 w = wp + cr * (VERTEX.x * sx * v_vis) + cu * (VERTEX.y * sy * v_vis);
	VERTEX = (VIEW_MATRIX * vec4(w, 1.0)).xyz;
	NORMAL = normalize((VIEW_MATRIX * vec4(normalize(CAMERA_POSITION_WORLD - wp), 0.0)).xyz);
}
void fragment() {
	if (v_vis <= 0.02 || !has_tex) discard;
	vec4 s = (v_pick > 0.5) ? texture(imp_a, v_uv) : texture(imp_b, v_uv);
	float wc = 1.0 - smoothstep(0.74, 0.90, min(s.r, min(s.g, s.b)));
	float a = clamp(s.a * wc * 1.5, 0.0, 1.0);
	vec3 col = s.rgb * mix(0.72, 1.02, fract(v_seed * 7.3));
	if (is_winter) {
		float h = clamp(1.0 - UV.y, 0.0, 1.0);
		col = mix(vec3(0.26, 0.24, 0.22), vec3(0.78, 0.84, 0.92), clamp(h * 0.62, 0.0, 0.78));
	}
	col = mix(col, haze_col, v_haze * 0.46);
	ALBEDO = col;
	ALPHA = a * v_vis;
	ALPHA_SCISSOR_THRESHOLD = clamp(0.30 + v_px * 0.055, 0.30, 0.62);
	ROUGHNESS = 0.95;
	SPECULAR = 0.0;
}
"""
	var m := ShaderMaterial.new()
	m.shader = sh
	m.set_shader_parameter("fade_in_a", fia)
	m.set_shader_parameter("fade_in_b", fib)
	m.set_shader_parameter("fade_out", fo)
	m.set_shader_parameter("has_tex", ta != null)
	m.set_shader_parameter("rect_a", imp_info_a.get("rect", Vector4(0, 0, 1, 1)))
	m.set_shader_parameter("rect_b", imp_info_b.get("rect", Vector4(0, 0, 1, 1)))
	m.set_shader_parameter("corr_a", _imp_corr(imp_info_a, base))
	m.set_shader_parameter("corr_b", _imp_corr(imp_info_b, base))
	if ta: m.set_shader_parameter("imp_a", ta)
	if tb: m.set_shader_parameter("imp_b", tb)
	return m

func _far_no_cull(m: MultiMeshInstance3D) -> void:
	m.ignore_occlusion_culling = true
	m.extra_cull_margin = 16384.0
	m.visibility_range_end = 0.0
	m.visibility_range_begin = 0.0
	m.custom_aabb = AABB(Vector3(-far_bounds, -2000, -far_bounds), Vector3(far_bounds * 2, 4500, far_bounds * 2))
	if "custom_aabb" in m.multimesh:
		m.multimesh.set("custom_aabb", m.custom_aabb)

func _far_radius() -> float:
	return minf(far_forest_km * 1000.0, map_size_meters * 0.46)

func _build_far_forest_nodes() -> void:
	var ta: Texture2D = load(LARCH_IMP_A) if ResourceLoader.exists(LARCH_IMP_A) else null
	var tb: Texture2D = load(LARCH_IMP_B) if ResourceLoader.exists(LARCH_IMP_B) else null
	if ta == null and tb: ta = tb
	if tb == null and ta: tb = ta
	imp_info_a = _measure_imp(ta)
	imp_info_b = _measure_imp(tb)
	var aa: float = float(imp_info_a.get("aspect", 0.0))
	var ab: float = float(imp_info_b.get("aspect", 0.0))
	imp_aspect_avg = (aa + ab) * 0.5 if (aa > 0.001 and ab > 0.001) else maxf(maxf(aa, ab), IMP_ASPECT_TREE)
	print("=== ИМПОСТОРЫ: A %.2f | B %.2f ===" % [aa, ab])
	var radius := _far_radius()
	far_bounds = radius * 2.2 + 2000.0
	var ascale := clampf((radius * radius) / 25000000.0, 0.05, 4.0)
	far_tree_cap = int(330000 * far_wall_multiplier * ascale)
	far_stlanik_cap = int(190000 * far_wall_multiplier * ascale)

	var mmt := MultiMesh.new()
	mmt.transform_format = MultiMesh.TRANSFORM_3D
	mmt.mesh = _make_unit_billboard()
	mmt.instance_count = 1
	far_trees_mmi = MultiMeshInstance3D.new()
	far_trees_mmi.name = "FarForestLarch"
	far_trees_mmi.multimesh = mmt
	far_trees_mat = _far_shader(ta, tb, 150.0, 260.0, radius, IMP_ASPECT_TREE)
	mmt.mesh.surface_set_material(0, far_trees_mat)
	far_trees_mmi.material_override = far_trees_mat
	far_trees_mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	far_trees_mmi.visible = false
	add_child(far_trees_mmi)
	_far_no_cull(far_trees_mmi)

	var mms := MultiMesh.new()
	mms.transform_format = MultiMesh.TRANSFORM_3D
	mms.mesh = _make_unit_billboard()
	mms.instance_count = 1
	far_stlanik_mmi = MultiMeshInstance3D.new()
	far_stlanik_mmi.name = "FarForestStlanik"
	far_stlanik_mmi.multimesh = mms
	far_stlanik_mat = _far_shader(ta, tb, 120.0, 220.0, radius * 0.85, IMP_ASPECT_BUSH)
	mms.mesh.surface_set_material(0, far_stlanik_mat)
	far_stlanik_mmi.material_override = far_stlanik_mat
	far_stlanik_mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	far_stlanik_mmi.visible = false
	add_child(far_stlanik_mmi)
	_far_no_cull(far_stlanik_mmi)

func _far_rebuild() -> void:
	if far_building or not far_forest_enabled or not info_ready or veg_bytes.is_empty():
		return
	if not tracked_player or not is_instance_valid(tracked_player):
		return
	far_building = true
	far_center = tracked_player.global_position
	far_done.clear()
	var radius := _far_radius()
	var c := Vector2(far_center.x, far_center.z)
	var att := maxi(100000, far_attempts)
	WorkerThreadPool.add_task(func() -> void: _far_sample(c, radius, att, true))
	WorkerThreadPool.add_task(func() -> void: _far_sample(c, radius * 0.85, int(att * 0.75), false))

func _quotas(cap: int, bi: float, b0: float, b1: float, b2: float, tw: float) -> Array[int]:
	var a0 := PI * maxf(1.0, b0 * b0 - bi * bi)
	var a1 := PI * maxf(1.0, b1 * b1 - b0 * b0)
	var a2 := PI * maxf(1.0, b2 * b2 - b1 * b1)
	var s0 := maxf(1.0, tw * far_spacing_near)
	var s1 := maxf(1.0, tw * far_spacing_mid)
	var s2 := maxf(1.0, tw * far_spacing_far)
	var n0 := a0 / (s0 * s0)
	var n1 := a1 / (s1 * s1)
	var n2 := a2 / (s2 * s2)
	var ns := maxf(1.0, n0 + n1 + n2)
	var q0 := int(float(cap) * n0 / ns)
	var q1 := int(float(cap) * n1 / ns)
	return [q0, q1, maxi(0, cap - q0 - q1)]

func _far_sample(center: Vector2, radius: float, attempts: int, trees: bool) -> void:
	var cap: int = far_tree_cap if trees else far_stlanik_cap
	var sr := radius / 5000.0
	var bi := (200.0 if trees else 140.0) * clampf(sr, 0.25, 1.0)
	var b0 := 1200.0 * sr
	var b1 := 3000.0 * sr
	var bh: float = far_tree_height if trees else far_stlanik_height
	var asp: float = IMP_ASPECT_TREE if trees else IMP_ASPECT_BUSH
	var tw := bh * imp_aspect_avg * far_width_scale
	var quota := _quotas(cap, bi, b0, b1, radius, tw)
	var placed: Array[int] = [0, 0, 0]
	var lo: Array[float] = [bi, b0, b1]
	var hi: Array[float] = [b0, b1, radius]
	var buf := PackedFloat32Array()
	buf.resize(cap * 12)
	var rng := RandomNumberGenerator.new()
	rng.seed = 880301 if trees else 449017
	var acc := 0
	var half := map_size_meters * 0.5
	var safe := half * 0.90
	var ox := terrain_offset.x
	var oz := terrain_offset.z
	var oy := terrain_offset.y
	var cache := info_cache
	var road := info_road
	var rm := road_mask
	var cok := cache.size() == INFO_FLOATS and road.size() == INFO_TOTAL
	var rok := rm.size() == ROAD_TOTAL
	var malt := 860.0 if trees else 1100.0
	var mslp: float = 0.34 if trees else 0.46
	var rej_photo := 0
	var rej_road := 0
	var rej_water := 0
	var rej_bare := 0
	for _i in range(attempts):
		if acc >= cap:
			break
		var band := rng.randi() % 3
		if band == 0 and placed[0] >= quota[0]: band = 1
		if band == 1 and placed[1] >= quota[1]: band = 2
		if placed[band] >= quota[band]:
			continue
		var rr := sqrt(lerpf(lo[band] * lo[band], hi[band] * hi[band], rng.randf()))
		var an := rng.randf_range(0.0, TAU)
		var wx := center.x + cos(an) * rr
		var wz := center.y + sin(an) * rr
		var lx := wx - ox
		var lz := wz - oz
		if maxf(absf(lx), absf(lz)) > safe:
			continue
		# РУСЛО, ГАЛЬКА, ДОРОГА, СЕРЫЙ ПЯТАЧОК — ДЕРЕВЕВ НЕТ
		if _bare_at(lx, lz) >= bare_reject:
			rej_bare += 1
			continue
		var veg := _veg_at(lx, lz)
		if veg < far_veg_min:
			rej_photo += 1
			continue
		if rok:
			var rgx := int((wx + ROAD_HALF) / ROAD_STEP)
			var rgz := int((wz + ROAD_HALF) / ROAD_STEP)
			if rgx >= 0 and rgx < ROAD_DIM and rgz >= 0 and rgz < ROAD_DIM:
				if rm[rgz * ROAD_DIM + rgx] != 0:
					rej_road += 1
					continue
		var gy := _sample_surface_y(lx, lz) + oy
		if gy <= -400.0 or gy > malt:
			continue
		var sl := 0.0
		if cok and absf(wx) < INFO_HALF and absf(wz) < INFO_HALF:
			var gx := clampi(int((wx + INFO_HALF) / INFO_STEP), 0, INFO_DIM - 1)
			var gz := clampi(int((wz + INFO_HALF) / INFO_STEP), 0, INFO_DIM - 1)
			var cl := gz * INFO_DIM + gx
			if road[cl] != 0:
				rej_road += 1
				continue
			sl = cache[cl * 6]
		else:
			var hx := _sample_surface_y(lx + 5.0, lz) + oy
			var hz := _sample_surface_y(lx, lz + 5.0) + oy
			sl = 1.0 - clampf(Vector3(gy - hx, 5.0, gy - hz).normalized().y, 0.0, 1.0)
		if sl > mslp:
			continue
		if lakes_manager and is_instance_valid(lakes_manager):
			if bool(lakes_manager.call("is_point_in_lake", wx, wz, 10.0)):
				rej_water += 1
				continue
		var fade := 1.0 - smoothstep(malt * 0.80, malt, gy)
		if rng.randf() > clampf(far_base_density + (1.0 - far_base_density) * veg, 0.0, 1.0) * fade:
			continue
		var h := bh * rng.randf_range(0.80, 1.30)
		var o := acc * 12
		buf[o] = h * asp; buf[o + 1] = 0; buf[o + 2] = 0; buf[o + 3] = wx
		buf[o + 4] = 0; buf[o + 5] = h; buf[o + 6] = 0; buf[o + 7] = gy - 0.35
		buf[o + 8] = 0; buf[o + 9] = 0; buf[o + 10] = 1; buf[o + 11] = wz
		acc += 1
		placed[band] += 1
	far_mutex.lock()
	far_done.append({"trees": trees, "buf": buf, "count": acc,
		"photo": rej_photo, "road": rej_road, "water": rej_water, "bare": rej_bare})
	far_mutex.unlock()

func _far_flush() -> void:
	if far_done.is_empty():
		return
	far_mutex.lock()
	var jobs := far_done.duplicate()
	far_done.clear()
	far_mutex.unlock()
	for j: Dictionary in jobs:
		var trees: bool = j["trees"]
		var cnt: int = j["count"]
		var m: MultiMeshInstance3D = far_trees_mmi if trees else far_stlanik_mmi
		if not is_instance_valid(m):
			continue
		if cnt <= 0:
			m.visible = false
			continue
		var src: PackedFloat32Array = j["buf"]
		var tr := PackedFloat32Array()
		tr.resize(cnt * 12)
		for k in range(cnt * 12):
			tr[k] = src[k]
		m.multimesh.instance_count = cnt
		m.multimesh.buffer = tr
		_far_no_cull(m)
		m.visible = true
		print("=== ДАЛЬНИЙ ЛЕС: %s %d шт ===" % ["лиственница" if trees else "стланик", cnt])
		print("=== ОТСЕВ: снимок %d | дорога %d | вода %d | русло и галька %d ===" % [
			int(j.get("photo", 0)), int(j.get("road", 0)), int(j.get("water", 0)), int(j.get("bare", 0))])
	far_ready = true
	far_building = false

# ================= остальное — твоё =================

func _stream_start() -> void:
	var root := get_tree().current_scene
	if not root:
		return
	_stream_scan(root)
	for m: Dictionary in stream_managers:
		var n = m["node"]
		if not is_instance_valid(n):
			continue
		if not ("far_ring_radius_cells" in n):
			continue
		var fn := ""
		if "trees_per_variant_in_cell" in n:
			n.set("far_ring_radius_cells", 1)
			if "far_trees_per_cell" in n:
				n.set("far_trees_per_cell", 0)
			fn = "_init_larch_streaming"
		elif "far_bushes_per_cell" in n:
			n.set("far_ring_radius_cells", 1)
			n.set("far_bushes_per_cell", 0)
			fn = "_init_stlanik_streaming"
		if fn != "" and n.has_method(fn):
			n.call(fn)
	if not tracked_player or not is_instance_valid(tracked_player):
		tracked_player = _find_player_node(root)
	if tracked_player:
		stream_prev = tracked_player.global_position
	stream_on = true
	stream_burst_until = stream_now + BURST_LEN
	print("=== ПОДГРУЗКА: систем %d | дальний пояс на одном MultiMesh ===" % stream_managers.size())

func _stream_scan(root: Node) -> void:
	stream_managers.clear()
	stream_fades.clear()
	for n: Node in root.find_children("*", "Node3D", true, false):
		if n == self or not ("cell_size" in n):
			continue
		var d: Dictionary = {}
		if "active_grass_cells" in n:
			d = {"active": "active_grass_cells", "flight": "in_flight_grass",
				"pending": "pending_grass_cells", "center": "last_grass_cell",
				"dispatch": "_dispatch_grass_cell"}
		elif "in_flight_near" in n and "kurum_rocks_per_variant" not in n:
			d = {"active": "active_cells", "flight": "in_flight_near",
				"pending": "pending_cells", "center": "last_center_cell",
				"dispatch": "_dispatch_near_cell"}
		elif "in_flight_cells" in n:
			d = {"active": "active_cells", "flight": "in_flight_cells",
				"pending": "pending_cells", "center": "last_center_cell",
				"dispatch": "_dispatch_cell"}
		if d.is_empty():
			continue
		var ok := true
		for k: String in ["active", "flight", "pending", "center"]:
			if not (d[k] in n):
				ok = false
				break
		if not ok or not n.has_method(d["dispatch"]):
			continue
		stream_managers.append({"node": n, "map": d, "ids": [], "cc": -1, "dirty": true})

func _stream_nodes(m: Dictionary) -> void:
	var n = m["node"]
	if not is_instance_valid(n):
		return
	var cc: int = n.get_child_count()
	if cc == int(m["cc"]) and not bool(m["dirty"]):
		return
	m["cc"] = cc
	m["dirty"] = false
	var new_ids: Array[int] = []
	for ch in n.get_children():
		if ch is MultiMeshInstance3D:
			new_ids.append((ch as MultiMeshInstance3D).get_instance_id())
	m["ids"] = new_ids

func _stream_dict(m: Dictionary, key: String) -> Dictionary:
	var n = m["node"]
	if not is_instance_valid(n):
		return {}
	var v = n.get(m["map"][key])
	return v if v is Dictionary else {}

func _stream_cell(m: Dictionary, w: Vector3) -> Vector2i:
	var cs: float = float(m["node"].get("cell_size"))
	return Vector2i(int(floorf(w.x / cs)), int(floorf(w.z / cs)))

func _stream_dispatch(m: Dictionary, cell: Vector2i) -> void:
	var n = m["node"]
	if not is_instance_valid(n):
		return
	if "shutting_down" in n and bool(n.get("shutting_down")):
		return
	if "terrain_builder" in n:
		var tb = n.get("terrain_builder")
		if tb == null or not is_instance_valid(tb):
			return
	if _stream_dict(m, "active").has(cell) or _stream_dict(m, "flight").has(cell):
		return
	n.call(m["map"]["dispatch"], cell)

func _stream_teleport() -> void:
	stream_burst_until = stream_now + BURST_LEN
	for m: Dictionary in stream_managers:
		var n = m["node"]
		if not is_instance_valid(n):
			continue
		var arr: Array = n.get(m["map"]["pending"])
		if arr != null:
			arr.clear()
		n.set(m["map"]["center"], Vector2i(99999, 99999))
		m["dirty"] = true

func _stream_tick(delta: float) -> void:
	stream_now += delta
	if not stream_on:
		return
	if not tracked_player or not is_instance_valid(tracked_player):
		var root := get_tree().current_scene
		if root:
			tracked_player = _find_player_node(root)
		return
	stream_scan_cd -= delta
	if stream_scan_cd <= 0.0:
		stream_scan_cd = 4.0
		var root2 := get_tree().current_scene
		if root2:
			var known: Dictionary = {}
			for m: Dictionary in stream_managers:
				if is_instance_valid(m["node"]):
					known[m["node"]] = true
			for n: Node in root2.find_children("*", "Node3D", true, false):
				if n != self and ("cell_size" in n) and not known.has(n) and ("in_flight_cells" in n or "in_flight_near" in n or "active_grass_cells" in n):
					_stream_scan(root2)
					break
	var p: Vector3 = tracked_player.global_position
	var step: float = Vector2(p.x - stream_prev.x, p.z - stream_prev.z).length()
	if step > TELEPORT_DIST:
		_stream_teleport()
		stream_vel = Vector2.ZERO
	elif delta > 0.0001:
		var inst := Vector2(p.x - stream_prev.x, p.z - stream_prev.z) / delta
		stream_vel = stream_vel.lerp(inst, clampf(delta * 6.0, 0.0, 1.0))
	stream_prev = p
	var found_dead := false
	for m: Dictionary in stream_managers:
		_stream_nodes(m)
		var ids: Array = m["ids"]
		for id_v in ids:
			var o = instance_from_id(int(id_v))
			if o == null:
				found_dead = true
				continue
			var mm = o as MultiMeshInstance3D
			if mm == null:
				continue
			var was: bool = bool(mm.get_meta("_sw", false))
			if mm.visible and not was:
				mm.set_meta("_sw", true)
				mm.transparency = 1.0
				stream_fades.append({"id": int(id_v), "t": 0.0})
			elif not mm.visible and was:
				mm.set_meta("_sw", false)
				mm.transparency = 0.0
	if found_dead:
		for m: Dictionary in stream_managers:
			m["dirty"] = true
	var i: int = stream_fades.size() - 1
	while i >= 0:
		var f: Dictionary = stream_fades[i]
		var o2 = instance_from_id(int(f["id"]))
		if o2 == null:
			stream_fades.remove_at(i)
			i -= 1
			continue
		var mm2 = o2 as MultiMeshInstance3D
		if mm2 == null or not mm2.visible:
			stream_fades.remove_at(i)
			i -= 1
			continue
		var t: float = float(f["t"]) + delta / FADE_SEC
		if t >= 1.0:
			mm2.transparency = 0.0
			stream_fades.remove_at(i)
		else:
			f["t"] = t
			mm2.transparency = clampf(1.0 - t * t * (3.0 - 2.0 * t), 0.0, 1.0)
		i -= 1
	var burst: bool = stream_now < stream_burst_until
	var ahead: Vector3 = p
	if stream_vel.length() > 0.15:
		var dir: Vector2 = stream_vel.normalized()
		ahead = p + Vector3(dir.x * LEAD_METERS, 0.0, dir.y * LEAD_METERS)
	var conc: int = BURST_CONC if burst else WALK_CONC
	var span: int = 2 if burst else 1
	for m: Dictionary in stream_managers:
		var n = m["node"]
		if not is_instance_valid(n):
			continue
		if _stream_dict(m, "flight").size() >= conc:
			continue
		var ring: int = int(n.get("ring_radius_cells")) if "ring_radius_cells" in n else 2
		var center: Vector2i = _stream_cell(m, p)
		var target: Vector2i = _stream_cell(m, ahead)
		var queue: Array[Vector2i] = []
		for dx in range(-span, span + 1):
			for dz in range(-span, span + 1):
				var c := Vector2i(target.x + dx, target.y + dz)
				if absi(c.x - center.x) > ring or absi(c.y - center.y) > ring:
					continue
				queue.append(c)
		queue.sort_custom(func(a: Vector2i, b: Vector2i) -> bool:
			return a.distance_squared_to(center) < b.distance_squared_to(center))
		for c: Vector2i in queue:
			if _stream_dict(m, "flight").size() >= conc:
				break
			_stream_dispatch(m, c)

func _process(delta: float) -> void:
	if Engine.is_editor_hint():
		return
	if not tracked_player or not is_instance_valid(tracked_player):
		var root := get_tree().current_scene
		if root:
			tracked_player = _find_player_node(root)
	var terrain := get_node_or_null("SeamlessTerrain") as MeshInstance3D
	var winter_on := false
	if terrain and terrain.material_override is ShaderMaterial:
		var t_mat := terrain.material_override as ShaderMaterial
		terrain_mat_ref = t_mat
		var w_param = t_mat.get_shader_parameter("is_winter")
		winter_on = bool(w_param) if w_param != null else false
		t_mat.set_shader_parameter("det_far", rock_detail_far_m)
		t_mat.set_shader_parameter("det_power", rock_detail_strength)
		t_mat.set_shader_parameter("det_floor", rock_detail_floor)
		t_mat.set_shader_parameter("slope_lo", 1.0 - cos(deg_to_rad(rock_slope_start_deg)))
		t_mat.set_shader_parameter("slope_hi", 1.0 - cos(deg_to_rad(rock_slope_full_deg)))
		t_mat.set_shader_parameter("bare_luma", bare_luma_min)
		t_mat.set_shader_parameter("bare_sat", bare_sat_max)
		t_mat.set_shader_parameter("bare_white", bare_white_luma)
		t_mat.set_shader_parameter("pebble_far", pebble_far_m)
		t_mat.set_shader_parameter("pebble_power", pebble_strength)
		if sun_ref and is_instance_valid(sun_ref):
			t_mat.set_shader_parameter("sun_dir", -sun_ref.global_transform.basis.z.normalized())
			t_mat.set_shader_parameter("sun_power", clampf(sun_ref.light_energy, 0.0, 1.25))
			t_mat.set_shader_parameter("sun_tint", sun_ref.light_color)
		if tracked_player and bare_probe_done < 3:
			bare_probe_done += 1
			var pp: Vector3 = tracked_player.global_position
			var bw: float = _bare_at(pp.x - terrain_offset.x, pp.z - terrain_offset.z)
			print("=== ПОД ИГРОКОМ: голая поверхность %.2f (порог %.2f) | %s ===" % [
				bw, bare_reject, "ГАЛЬКА, РАСТИТЕЛЬНОСТИ НЕТ" if bw >= bare_reject else "ЗЕМЛЯ, РАСТЕНИЯ МОГУТ РАСТИ"])
		if winter_on and snow_patch_mat and trail_img:
			var tr_param = t_mat.get_shader_parameter("trail")
			if tr_param != null and tracked_player:
				if tracked_player.global_position.distance_to(_last_trail_pos) >= 0.28:
					_last_trail_pos = tracked_player.global_position
					var tr_arr: PackedVector3Array = tr_param
					_rebuild_trail_texture(tr_arr, tracked_player.global_position)
	if snow_patch and snow_patch_mat:
		snow_patch.visible = winter_on
		if winter_on and tracked_player:
			var snap: float = 0.25
			var sx: float = roundf(tracked_player.global_position.x / snap) * snap
			var sz: float = roundf(tracked_player.global_position.z / snap) * snap
			snow_patch.global_position = Vector3(sx, 0.0, sz)
			snow_patch_mat.set_shader_parameter("player_pos", tracked_player.global_position)
	if far_trees_mat:
		far_trees_mat.set_shader_parameter("is_winter", winter_on)
		far_trees_mat.set_shader_parameter("fade_out", _far_radius())
		far_trees_mat.set_shader_parameter("corr_a", _imp_corr(imp_info_a, IMP_ASPECT_TREE))
		far_trees_mat.set_shader_parameter("corr_b", _imp_corr(imp_info_b, IMP_ASPECT_TREE))
	if far_stlanik_mat:
		far_stlanik_mat.set_shader_parameter("is_winter", winter_on)
		far_stlanik_mat.set_shader_parameter("fade_out", _far_radius() * 0.85)
		far_stlanik_mat.set_shader_parameter("corr_a", _imp_corr(imp_info_a, IMP_ASPECT_BUSH))
		far_stlanik_mat.set_shader_parameter("corr_b", _imp_corr(imp_info_b, IMP_ASPECT_BUSH))
	_far_flush()
	if far_forest_enabled and far_ready and not far_building and tracked_player:
		var moved: float = Vector2(tracked_player.global_position.x - far_center.x, tracked_player.global_position.z - far_center.z).length()
		if moved > FAR_REBUILD_DIST:
			_far_rebuild()
	_stream_tick(delta)

func _rebuild_trail_texture(trail: PackedVector3Array, center: Vector3) -> void:
	if not trail_img or not trail_tex or not snow_patch_mat:
		return
	trail_origin = Vector2(roundf(center.x), roundf(center.z))
	trail_img.fill(Color(0, 0, 0, 1))
	var half: float = TRAIL_M * 0.5
	var ppm: float = float(TRAIL_PX) / TRAIL_M
	for p in trail:
		if p.x > 9000.0:
			continue
		var ix: int = int(((p.x - trail_origin.x) + half) * ppm)
		var iz: int = int(((p.z - trail_origin.y) + half) * ppm)
		if ix >= 0 and ix < TRAIL_PX and iz >= 0 and iz < TRAIL_PX:
			trail_img.set_pixel(ix, iz, Color(1, 0, 0, 1))
	trail_tex.update(trail_img)
	snow_patch_mat.set_shader_parameter("trail_origin", trail_origin)

func _sample_surface_y(wx: float, wz: float) -> float:
	if baked_heights.is_empty() or baked_grid_w < 2:
		return 0.0
	var half: float = map_size_meters * 0.5
	var u: float = clampf((wx + half) / map_size_meters, 0.0, 1.0)
	var v: float = clampf((wz + half) / map_size_meters, 0.0, 1.0)
	var res: float = float(baked_grid_w - 1)
	var fx: float = u * res
	var fz: float = v * res
	var x0: int = clampi(int(fx), 0, baked_grid_w - 2)
	var z0: int = clampi(int(fz), 0, baked_grid_w - 2)
	var tx: float = fx - float(x0)
	var tz: float = fz - float(z0)
	var h00: float = baked_heights[z0 * baked_grid_w + x0]
	var h10: float = baked_heights[z0 * baked_grid_w + x0 + 1]
	var h01: float = baked_heights[(z0 + 1) * baked_grid_w + x0]
	var h11: float = baked_heights[(z0 + 1) * baked_grid_w + x0 + 1]
	if tx + tz <= 1.0:
		return h00 + tx * (h10 - h00) + tz * (h01 - h00)
	return h11 + (1.0 - tx) * (h01 - h11) + (1.0 - tz) * (h10 - h11)

func get_terrain_sample_info(world_x: float, world_z: float) -> Dictionary:
	var lx: float = world_x - terrain_offset.x
	var lz: float = world_z - terrain_offset.z
	var half: float = map_size_meters * 0.5
	if maxf(absf(lx), absf(lz)) > half * 0.93:
		return {"y": -999.0, "slope": 1.0, "valley": 0.0, "rock": 1.0, "normal": Vector3.UP, "is_road": false}
	# РУСЛО, ГАЛЬКА, ДОРОГА, СЕРЫЙ ПЯТАЧОК — ОТКАЗ НА ВСЮ КАРТУ.
	# РАСТИТЕЛЬНОСТЬ УВАЖАЕТ ЭТОТ ОТКАЗ КАК ДЛЯ ДОРОГ.
	if _bare_at(lx, lz) >= bare_reject:
		return {"y": -999.0, "slope": 1.0, "valley": 0.0, "rock": 1.0, "normal": Vector3.UP, "is_road": true}
	var h0: float = _sample_surface_y(lx, lz) + terrain_offset.y
	if info_ready and absf(world_x) < INFO_HALF and absf(world_z) < INFO_HALF:
		var cache: PackedFloat32Array = info_cache
		var road: PackedByteArray = info_road
		if cache.size() == INFO_FLOATS and road.size() == INFO_TOTAL:
			var gx: int = clampi(int((world_x + INFO_HALF) / INFO_STEP), 0, INFO_DIM - 1)
			var gz: int = clampi(int((world_z + INFO_HALF) / INFO_STEP), 0, INFO_DIM - 1)
			var cell: int = gz * INFO_DIM + gx
			var base: int = cell * 6
			if base >= 0 and base + 5 < cache.size() and cell < road.size():
				if road[cell] != 0:
					return {"y": -999.0, "slope": 1.0, "valley": 0.0, "rock": 1.0, "normal": Vector3.UP, "is_road": true}
				if h0 <= -500.0:
					return {"y": -999.0, "slope": 1.0, "valley": 0.0, "rock": 1.0, "normal": Vector3.UP, "is_road": false}
				return {
					"y": h0,
					"slope": cache[base + 0],
					"valley": cache[base + 1],
					"rock": cache[base + 2],
					"normal": Vector3(cache[base + 3], cache[base + 4], cache[base + 5]),
					"is_road": false
				}
	if h0 <= -500.0:
		return {"y": -999.0, "slope": 1.0, "valley": 0.0, "rock": 1.0, "normal": Vector3.UP, "is_road": false}
	var hx: float = _sample_surface_y(lx + 4.0, lz) + terrain_offset.y
	var hz: float = _sample_surface_y(lx, lz + 5.0) + terrain_offset.y
	var nrm: Vector3 = Vector3(h0 - hx, 4.0, h0 - hz).normalized()
	var slope: float = 1.0 - clampf(nrm.y, 0.0, 1.0)
	return {"y": h0, "slope": slope, "valley": 0.0, "rock": smoothstep(0.20, 0.44, slope), "normal": nrm, "is_road": false}

func _align_valley_under_zero(root: Node) -> void:
	var mi := get_node_or_null("SeamlessTerrain") as Node3D
	if not mi:
		return
	var valley_floor_xz := Vector2.ZERO
	var min_h: float = 99999.0
	for gx in range(-9000, 9100, 400):
		for gz in range(-9000, 9100, 400):
			var h: float = _sample_surface_y(float(gx), float(gz))
			if h < min_h:
				min_h = h
				valley_floor_xz = Vector2(float(gx), float(gz))
	var spawn_xz := valley_floor_xz
	var best_score := -99999.0
	var half: float = map_size_meters * 0.5
	for dx in range(-1800, 1850, 150):
		for dz in range(-1800, 1850, 150):
			var cx: float = valley_floor_xz.x + float(dx)
			var cz: float = valley_floor_xz.y + float(dz)
			var h0: float = _sample_surface_y(cx, cz)
			var rel_h: float = h0 - min_h
			if rel_h < 2.0 or rel_h > 22.0:
				continue
			var hx: float = _sample_surface_y(cx + 6.0, cz)
			var hz: float = _sample_surface_y(cx, cz + 6.0)
			var slp: float = 1.0 - Vector3(h0 - hx, 6.0, h0 - hz).normalized().y
			if slp > 0.09:
				continue
			var green_bonus := 0.0
			if sat_w > 0 and sat_h > 0:
				var u: float = clampf((cx + half) / map_size_meters, 0.0, 0.999)
				var v: float = clampf((cz + half) / map_size_meters, 0.0, 0.999)
				var bi: int = (int(v * float(sat_h)) * sat_w + int(u * float(sat_w))) * 4
				if bi >= 0 and bi + 2 < sat_bytes.size():
					var cr: float = float(sat_bytes[bi]) / 255.0
					var cg: float = float(sat_bytes[bi + 1]) / 255.0
					var cb: float = float(sat_bytes[bi + 2]) / 255.0
					green_bonus = (cg - maxf(cr, cb)) * 120.0 - cr * 25.0
			var score := green_bonus - slp * 80.0 - absf(rel_h - 6.0) * 0.8
			if score > best_score:
				best_score = score
				spawn_xz = Vector2(cx, cz)
	terrain_offset = Vector3(-spawn_xz.x, -min_h, -spawn_xz.y)
	mi.position = terrain_offset
	var exact_y: float = _sample_surface_y(spawn_xz.x, spawn_xz.y) + terrain_offset.y
	tracked_player = _find_player_node(root)
	if tracked_player:
		tracked_player.global_position = Vector3(0.0, exact_y + 1.5, 0.0)
		if tracked_player is CharacterBody3D:
			var cb2 := tracked_player as CharacterBody3D
			cb2.velocity = Vector3.ZERO
			cb2.floor_max_angle = deg_to_rad(95.0)

func _bake_tileable_field(size: int, terms: Array, seed_off: int) -> PackedFloat32Array:
	var out := PackedFloat32Array()
	out.resize(size * size)
	var rng := RandomNumberGenerator.new()
	rng.seed = 90210 + seed_off
	var harm: Array = []
	var amp_sum: float = 0.0
	for t in terms:
		var amp: float = float(t[2])
		harm.append([float(t[0]), float(t[1]), rng.randf_range(0.0, TAU), amp])
		amp_sum += amp
	var inv: float = TAU / float(size)
	for z in range(size):
		var fz: float = float(z)
		for x in range(size):
			var fx: float = float(x)
			var v: float = 0.0
			for h in harm:
				v += sin((float(h[0]) * fx + float(h[1]) * fz) * inv + float(h[2])) * float(h[3])
			out[z * size + x] = clampf(v / amp_sum * 0.5 + 0.5, 0.0, 1.0)
	return out

func _bake_detail_textures() -> void:
	var macro_terms := [[1, 0, 1.0], [0, 1, 1.0], [2, 1, 0.72], [1, 2, 0.72], [3, 2, 0.46], [2, 3, 0.46], [5, 3, 0.24], [3, 5, 0.24]]
	var micro_terms := [[3, 1, 1.0], [1, 4, 1.0], [5, 2, 0.70], [2, 6, 0.70], [8, 3, 0.44], [3, 9, 0.44], [11, 7, 0.22], [7, 12, 0.22]]
	var ms: int = 128
	var m0 := _bake_tileable_field(ms, macro_terms, 1)
	var m1 := _bake_tileable_field(ms, macro_terms, 2)
	var m2 := _bake_tileable_field(ms, macro_terms, 3)
	var m3 := _bake_tileable_field(ms, macro_terms, 4)
	var mimg := Image.create(ms, ms, true, Image.FORMAT_RGBA8)
	for z in range(ms):
		for x in range(ms):
			var i: int = z * ms + x
			mimg.set_pixel(x, z, Color(m0[i], m1[i], m2[i], m3[i]))
	mimg.generate_mipmaps()
	macro_tex = ImageTexture.create_from_image(mimg)
	var us: int = 192
	var u0 := _bake_tileable_field(us, micro_terms, 11)
	var u1 := _bake_tileable_field(us, micro_terms, 12)
	var u2 := _bake_tileable_field(us, micro_terms, 13)
	var u3 := _bake_tileable_field(us, micro_terms, 14)
	var uimg := Image.create(us, us, true, Image.FORMAT_RGBA8)
	for z in range(us):
		for x in range(us):
			var i2: int = z * us + x
			uimg.set_pixel(x, z, Color(u0[i2], u1[i2], u2[i2], u3[i2]))
	uimg.generate_mipmaps()
	micro_tex = ImageTexture.create_from_image(uimg)
	print("=== РЕЛЬЕФ: детализация запечена ===")

func _build_seamless_karamken() -> void:
	map_size_meters = 61440.0
	realistic_height_meters = 1480.0
	var res: int = 768
	mesh_resolution = res
	notify_property_list_changed()
	var h_tex: Texture2D = load(HEIGHTMAP_PATH)
	if not h_tex:
		push_error("Не найден файл высот: " + HEIGHTMAP_PATH)
		return
	var h_img: Image = h_tex.get_image()
	if h_img.is_compressed():
		h_img.decompress()
	var grid_w: int = res + 1
	baked_grid_w = grid_w
	h_img.resize(grid_w, grid_w, Image.INTERPOLATE_CUBIC)
	var raw_h := PackedFloat32Array()
	raw_h.resize(grid_w * grid_w)
	for z in range(grid_w):
		for x in range(grid_w):
			raw_h[z * grid_w + x] = h_img.get_pixel(x, z).r * realistic_height_meters
	var step: float = map_size_meters / float(res)
	var half: float = map_size_meters * 0.5
	var passes: int = clampi(slope_smoothing_passes, 1, 2)
	for _pass in range(passes):
		var smooth_h := raw_h.duplicate()
		for z in range(1, grid_w - 1):
			for x in range(1, grid_w - 1):
				var idx := z * grid_w + x
				smooth_h[idx] = (
					raw_h[idx] * 4.0
					+ (raw_h[idx - 1] + raw_h[idx + 1] + raw_h[idx - grid_w] + raw_h[idx + grid_w]) * 2.0
					+ (raw_h[idx - grid_w - 1] + raw_h[idx - grid_w + 1] + raw_h[idx + grid_w - 1] + raw_h[idx + grid_w + 1])
				) / 16.0
		raw_h = smooth_h

	var ridge_n := FastNoiseLite.new()
	ridge_n.seed = 771203
	ridge_n.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	ridge_n.fractal_type = FastNoiseLite.FRACTAL_RIDGED
	ridge_n.fractal_octaves = 5
	ridge_n.fractal_gain = 0.52
	ridge_n.fractal_lacunarity = 2.15
	ridge_n.frequency = 1.0 / 920.0

	var crag_n := FastNoiseLite.new()
	crag_n.seed = 449017
	crag_n.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	crag_n.fractal_type = FastNoiseLite.FRACTAL_RIDGED
	crag_n.fractal_octaves = 4
	crag_n.fractal_gain = 0.55
	crag_n.frequency = 1.0 / 235.0

	var gully_n := FastNoiseLite.new()
	gully_n.seed = 205811
	gully_n.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	gully_n.fractal_type = FastNoiseLite.FRACTAL_FBM
	gully_n.fractal_octaves = 3
	gully_n.frequency = 1.0 / 610.0

	var mass_n := FastNoiseLite.new()
	mass_n.seed = 880301
	mass_n.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	mass_n.frequency = 1.0 / 2400.0

	for z in range(grid_w):
		for x in range(grid_w):
			var wx: float = -half + x * step
			var wz: float = -half + z * step
			var idx2: int = z * grid_w + x
			var hv: float = raw_h[idx2]
			var alt_t: float = smoothstep(105.0, 430.0, hv)
			if alt_t > 0.001:
				var mass: float = 0.62 + 0.62 * mass_n.get_noise_2d(wx, wz)
				var ridge: float = ridge_n.get_noise_2d(wx, wz)
				var crag: float = crag_n.get_noise_2d(wx, wz)
				hv += ridge * ridge_relief_m * alt_t * mass
				hv += crag * (ridge_relief_m * 0.24) * alt_t
				var gv: float = gully_n.get_noise_2d(wx, wz)
				var channel: float = pow(maxf(0.0, 1.0 - absf(gv) * 3.1), 5.0)
				hv -= channel * couloir_depth_m * alt_t
			var edge_dist: float = maxf(absf(wx), absf(wz)) / half
			hv -= smoothstep(0.94, 1.0, edge_dist) * 950.0
			raw_h[idx2] = hv
	baked_heights = raw_h.duplicate()
	_measure_terrain_stats(baked_heights, grid_w, step)

	var sat_path: String = FAST_SAT_PATH if ResourceLoader.exists(FAST_SAT_PATH) else FALLBACK_SAT_PATH
	var sat_tex: Texture2D = load(sat_path)
	if sat_tex:
		cached_sat_img = sat_tex.get_image()
		if cached_sat_img.is_compressed():
			cached_sat_img.decompress()
		var nat_w: int = cached_sat_img.get_width()
		var nat_h: int = cached_sat_img.get_height()
		var small := cached_sat_img.duplicate()
		small.resize(2048, 2048, Image.INTERPOLATE_LANCZOS)
		small.convert(Image.FORMAT_RGBA8)
		sat_bytes = small.get_data()
		sat_w = small.get_width()
		sat_h = small.get_height()
		var disp: int = mini(clampi(sat_display_res, 1024, 8192), maxi(nat_w, nat_h))
		if disp != maxi(nat_w, nat_h):
			cached_sat_img.resize(disp, disp, Image.INTERPOLATE_LANCZOS)
		cached_sat_img.convert(Image.FORMAT_RGBA8)
		cached_sat_img.generate_mipmaps()
		cached_sat_tex = ImageTexture.create_from_image(cached_sat_img)
		sat_tex = cached_sat_tex
		print("=== СНИМОК: файл %dx%d → на горы %dx%d | %.1f м на пиксель ===" % [
			nat_w, nat_h, cached_sat_img.get_width(), cached_sat_img.get_height(),
			map_size_meters / float(maxi(1, cached_sat_img.get_width()))])
	for old in get_children():
		if old.name == "SeamlessTerrain":
			remove_child(old)
			old.queue_free()

	var normals := PackedVector3Array()
	normals.resize(grid_w * grid_w)
	for z in range(grid_w):
		var zm: int = maxi(0, z - 1)
		var zp: int = mini(grid_w - 1, z + 1)
		for x in range(grid_w):
			var xm: int = maxi(0, x - 1)
			var xp: int = mini(grid_w - 1, x + 1)
			normals[z * grid_w + x] = Vector3(
				raw_h[z * grid_w + xm] - raw_h[z * grid_w + xp],
				2.0 * step,
				raw_h[zm * grid_w + x] - raw_h[zp * grid_w + x]).normalized()

	if not macro_tex or not micro_tex:
		_bake_detail_textures()

	var sh := Shader.new()
	sh.code = """
shader_type spatial;
render_mode unshaded, blend_mix, depth_draw_opaque, cull_back, fog_disabled;
uniform sampler2D sat_tex : source_color, filter_linear_mipmap_anisotropic, repeat_disable;
uniform sampler2D macro_tex : filter_linear_mipmap, repeat_enable;
uniform sampler2D micro_tex : filter_linear_mipmap, repeat_enable;
uniform sampler2D tex_duff : source_color, filter_linear_mipmap, repeat_enable;
uniform sampler2D tex_gravel : source_color, filter_linear_mipmap, repeat_enable;
uniform sampler2D tex_ochre : source_color, filter_linear_mipmap, repeat_enable;
uniform sampler2D tex_rust : source_color, filter_linear_mipmap, repeat_enable;
uniform sampler2D tex_shards : source_color, filter_linear_mipmap, repeat_enable;
uniform sampler2D tex_slate : source_color, filter_linear_mipmap, repeat_enable;
uniform sampler2D tex_violet : source_color, filter_linear_mipmap, repeat_enable;
uniform bool has_geo_tex = false;
uniform bool is_winter = false;
uniform float macro_tile = 112.0;
uniform float micro_tile = 9.0;
uniform float det_far = 1500.0;
uniform float det_power = 1.0;
uniform float det_floor = 0.45;
uniform float slope_lo = 0.0097;
uniform float slope_hi = 0.1012;
uniform float bare_luma = 0.52;
uniform float bare_sat = 0.22;
uniform float bare_white = 0.74;
uniform float pebble_far = 1200.0;
uniform float pebble_power = 1.0;
uniform vec3 sun_dir = vec3(0.55, 0.42, 0.72);
uniform float sun_power = 1.0;
uniform vec3 sun_tint : source_color = vec3(1.0, 1.0, 1.0);
uniform vec3 trail[250];
varying vec3 v_world;
varying vec3 v_normal_w;
varying float v_local_h;
void vertex() {
v_local_h = VERTEX.y;
v_world = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
v_normal_w = normalize((MODEL_MATRIX * vec4(NORMAL, 0.0)).xyz);
}
void fragment() {
vec3 photo = texture(sat_tex, UV).rgb;
vec4 mac = texture(macro_tex, v_world.xz / macro_tile);
vec4 mic = texture(micro_tex, v_world.xz / micro_tile);
float cam_dist = length(v_world - CAMERA_POSITION_WORLD);
float geo_fade = 1.0 - smoothstep(60.0, 280.0, cam_dist);
float det_w = (1.0 - smoothstep(det_far * 0.22, det_far, cam_dist)) * det_power;
float slope = 1.0 - clamp(v_normal_w.y, 0.0, 1.0);
float edge_warp = (mac.r - 0.5) * 0.10 + (mic.g - 0.5) * 0.03;
float steep = smoothstep(slope_lo, slope_hi, slope + edge_warp * 0.3);
float high_peak = smoothstep(160.0, 620.0, v_local_h + edge_warp * 200.0);
float rock_mask = clamp(max(steep, high_peak * 0.75), 0.0, 1.0);

vec3 ground_col = photo;
vec3 rock_col = photo;
if (has_geo_tex && geo_fade > 0.01) {
	vec2 wp = v_world.xz + (mac.ba - 0.5) * 16.0;
	float tussock = mic.r;
	if (rock_mask < 0.97) {
		vec3 duff = texture(tex_duff, wp * 1.15).rgb;
		vec3 gravel = texture(tex_gravel, wp * 0.65).rgb;
		vec3 shards_g = texture(tex_shards, wp * 0.48).rgb;
		vec3 forest = mix(duff * vec3(0.58, 0.54, 0.44), duff * vec3(0.94, 0.86, 0.66), mac.a);
		forest = mix(forest, vec3(0.15, 0.23, 0.11) * (0.75 + 0.5 * tussock), mac.g * 0.68);
		forest = mix(forest, vec3(0.42, 0.45, 0.36) * (0.80 + 0.4 * tussock), mic.a * 0.62);
		vec3 stony = mix(gravel, shards_g, mac.b);
		float grav_w = clamp(mic.b * 0.78 + smoothstep(0.12, 0.32, slope + edge_warp * 0.55) * 0.55, 0.0, 0.88);
		ground_col = mix(forest, stony * 0.88, grav_w) * (0.82 + 0.24 * tussock);
	}
	if (rock_mask > 0.03) {
		vec3 slate = texture(tex_slate, wp * 0.85).rgb;
		vec3 shards_r = texture(tex_shards, wp * 0.95).rgb;
		vec3 ochre_t = texture(tex_ochre, wp * 0.90).rgb;
		vec3 rust_t = texture(tex_rust, wp * 0.90).rgb;
		vec3 violet = texture(tex_violet, wp * 0.85).rgb;
		vec3 base = mix(slate, shards_r, mac.b);
		vec3 warm = mix(ochre_t, rust_t, mic.a);
		vec3 geo_rock = mix(base, warm, 0.50 + 0.30 * mac.g);
		geo_rock = mix(geo_rock, violet, smoothstep(0.62, 0.92, mac.a) * 0.22);
		geo_rock *= 0.86 * (0.84 + 0.30 * mac.r);
		rock_col = mix(photo, geo_rock, 0.88);
	}
}
vec3 near_col = mix(ground_col, rock_col, rock_mask);

if (is_winter) {
	float h_snow = clamp(mac.b * 0.45 + mac.r * 0.35 + mic.r * 0.20, 0.0, 1.0);
	vec3 snow_col = mix(vec3(0.40, 0.52, 0.70), vec3(0.70, 0.79, 0.90), smoothstep(0.22, 0.54, h_snow));
	snow_col = mix(snow_col, vec3(0.86, 0.90, 0.96), smoothstep(0.54, 0.82, h_snow));
	float bush_mask = smoothstep(0.05, 0.16, photo.g - max(photo.r, photo.b) * 0.96)
		* smoothstep(25.0, 260.0, v_local_h) * (1.0 - high_peak);
	vec3 bush_snow = mix(snow_col, vec3(0.14, 0.21, 0.19), bush_mask * clamp(mic.g * 1.4, 0.0, 0.78));
	float wind_scour = clamp(max(smoothstep(0.16, 0.40, slope), high_peak * 0.94), 0.0, 1.0);
	float bare_w = clamp(wind_scour * (0.56 + 0.62 * mac.a), 0.0, 0.96);
	near_col = mix(bush_snow, rock_col * 0.76, bare_w);
}

float pw = clamp(sun_power, 0.0, 1.25);
float day = 0.38 + 0.62 * clamp(pw, 0.0, 1.0);
float lam0 = clamp(dot(normalize(v_normal_w), normalize(sun_dir)), 0.0, 1.0);
float amb = 0.34 + 0.30 * clamp(pw, 0.0, 1.0);
vec3 lit_near = near_col * (sun_tint * pw * lam0 * 0.75 + vec3(amb));
vec3 col = photo * day * mix(vec3(1.0), sun_tint, 0.35);

if (has_geo_tex && det_w > 0.01) {
	float amt = clamp(det_w * max(rock_mask, det_floor), 0.0, 1.0);
	float warm_bias = clamp((photo.r - photo.b) * 3.0 + 0.40, 0.0, 1.0);
	vec2 ruv = mix(v_world.xz / 16.0,
		vec2(v_world.x * 0.7 + v_world.z * 0.7, v_local_h) / 16.0, steep);
	vec3 cool = mix(texture(tex_slate, ruv).rgb, texture(tex_shards, ruv * 1.7).rgb, 0.45);
	vec3 hot = mix(texture(tex_ochre, ruv).rgb, texture(tex_rust, ruv * 0.8).rgb, 0.5);
	vec3 rt = mix(cool, hot, warm_bias);
	float rl = dot(rt, vec3(0.299, 0.587, 0.114));
	float grain = clamp(rl / 0.34, 0.42, 1.85);
	col *= mix(1.0, grain, amt * 0.95);
	vec2 buv = ruv * 0.29;
	vec3 big = mix(texture(tex_slate, buv).rgb, texture(tex_ochre, buv).rgb, warm_bias);
	float bl = dot(big, vec3(0.299, 0.587, 0.114));
	float bgrain = clamp(bl / 0.34, 0.55, 1.60);
	col *= mix(1.0, bgrain, amt * 0.80);
	vec2 suv = vec2(v_world.x * 0.5 + v_world.z * 0.5, v_local_h * 0.20) / 9.0;
	float scree = texture(tex_shards, suv).g;
	float scree_w = smoothstep(slope_lo, slope_hi, slope) * (1.0 - smoothstep(0.42, 0.70, slope));
	col *= mix(1.0, 0.74 + 0.54 * scree, amt * scree_w * 0.90);
	float e = 0.40;
	float h0 = mic.r;
	float hxx = texture(micro_tex, (v_world.xz + vec2(e, 0.0)) / micro_tile).r;
	float hzz = texture(micro_tex, (v_world.xz + vec2(0.0, e)) / micro_tile).r;
	vec3 nn = normalize(normalize(v_normal_w)
		+ vec3(-(hxx - h0) / e, 0.0, -(hzz - h0) / e) * 0.55 * amt);
	float lam = clamp(dot(nn, normalize(sun_dir)), 0.0, 1.0);
	float form = 0.58 + 0.58 * lam;
	col *= mix(1.0, form, amt * 0.90);
}
vec3 out_col = mix(col, lit_near, geo_fade);
// ===== ГАЛЬКА ТОЛЬКО НА РУСЛЕ/ДОРОГЕ (СВЕТЛО+МАЛО ЦВЕТА, ПОЛОГО). ГОРЫ НЕ ТРОНУТЫ =====
if (has_geo_tex) {
	float bmx = max(photo.r, max(photo.g, photo.b));
	float bmn = min(photo.r, min(photo.g, photo.b));
	float bsat = (bmx - bmn) / max(bmx, 0.001);
	float blum = dot(photo, vec3(0.299, 0.587, 0.114));
	float bge = (photo.g - photo.r) / max(photo.g, 0.001);
	float bare = 0.0;
	if (!(bge > 0.14 && bsat > 0.20)) {
		float w1 = smoothstep(bare_luma, bare_luma + 0.16, blum) * (1.0 - smoothstep(bare_sat, bare_sat + 0.14, bsat));
		float w2 = smoothstep(bare_white, bare_white + 0.10, blum);
		bare = clamp(max(w1, w2), 0.0, 1.0);
	}
	bare *= 1.0 - smoothstep(0.30, 0.55, slope);
	if (bare > 0.02) {
		float pbw = bare * pebble_power * (1.0 - smoothstep(pebble_far * 0.25, pebble_far, cam_dist));
		vec2 puv = (v_world.xz + (mac.ba - 0.5) * 10.0) * 0.85;
		vec3 peb = mix(texture(tex_gravel, puv).rgb, texture(tex_shards, puv * 0.55).rgb, 0.42) * 1.12;
		peb *= 0.82 + 0.36 * texture(macro_tex, v_world.xz / 46.0).g;
		peb *= 0.90 + 0.22 * mic.r;
		out_col = mix(out_col, peb * day, clamp(pbw, 0.0, 1.0));
	}
}
ALBEDO = out_col;
}
"""
	var mat := ShaderMaterial.new()
	mat.shader = sh
	if sat_tex:
		mat.set_shader_parameter("sat_tex", sat_tex)
	mat.set_shader_parameter("macro_tex", macro_tex)
	mat.set_shader_parameter("micro_tex", micro_tex)
	mat.set_shader_parameter("macro_tile", MACRO_TILE_M)
	mat.set_shader_parameter("micro_tile", MICRO_TILE_M)
	mat.set_shader_parameter("det_far", rock_detail_far_m)
	mat.set_shader_parameter("det_power", rock_detail_strength)
	mat.set_shader_parameter("det_floor", rock_detail_floor)
	mat.set_shader_parameter("slope_lo", 1.0 - cos(deg_to_rad(rock_slope_start_deg)))
	mat.set_shader_parameter("slope_hi", 1.0 - cos(deg_to_rad(rock_slope_full_deg)))
	mat.set_shader_parameter("bare_luma", bare_luma_min)
	mat.set_shader_parameter("bare_sat", bare_sat_max)
	mat.set_shader_parameter("bare_white", bare_white_luma)
	mat.set_shader_parameter("pebble_far", pebble_far_m)
	mat.set_shader_parameter("pebble_power", pebble_strength)
	var geo_pairs := [
		["tex_duff", DUFF_TEX_PATH], ["tex_gravel", GRAVEL_TEX_PATH],
		["tex_ochre", OCHRE_TEX_PATH], ["tex_rust", RUST_TEX_PATH],
		["tex_shards", SHARDS_TEX_PATH], ["tex_slate", SLATE_TEX_PATH],
		["tex_violet", VIOLET_TEX_PATH],
	]
	var loaded_geo: int = 0
	for pair in geo_pairs:
		if ResourceLoader.exists(pair[1]):
			var gt: Texture2D = load(pair[1])
			if gt:
				mat.set_shader_parameter(pair[0], gt)
				loaded_geo += 1
	mat.set_shader_parameter("has_geo_tex", loaded_geo == geo_pairs.size())
	print("=== ТЕКСТУР КАМНЯ ЗАГРУЖЕНО: %d из %d ===" % [loaded_geo, geo_pairs.size()])
	var empty_trail := PackedVector3Array()
	for i in range(250):
		empty_trail.append(Vector3(9999.0, 0.0, 9999.0))
	mat.set_shader_parameter("trail", empty_trail)
	terrain_mat_ref = mat

	var mi := MeshInstance3D.new()
	mi.name = "SeamlessTerrain"
	mi.material_override = mat
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	add_child(mi)

	var cps: int = maxi(1, terrain_chunks_per_side)
	while res % cps != 0 and cps > 1:
		cps -= 1
	var qpc: int = int(float(res) / float(cps))
	var vpc: int = qpc + 1
	for cz in range(cps):
		for cx in range(cps):
			var gx0: int = cx * qpc
			var gz0: int = cz * qpc
			var verts := PackedVector3Array()
			var nrs := PackedVector3Array()
			var uvs := PackedVector2Array()
			var indices := PackedInt32Array()
			verts.resize(vpc * vpc)
			nrs.resize(vpc * vpc)
			uvs.resize(vpc * vpc)
			for lz in range(vpc):
				for lx in range(vpc):
					var gxi: int = gx0 + lx
					var gzi: int = gz0 + lz
					var src: int = gzi * grid_w + gxi
					var dst: int = lz * vpc + lx
					verts[dst] = Vector3(float(lx) * step, raw_h[src], float(lz) * step)
					nrs[dst] = normals[src]
					uvs[dst] = Vector2(float(gxi) / float(res), float(gzi) / float(res))
			for lz in range(qpc):
				for lx in range(qpc):
					var i0: int = lz * vpc + lx
					var i1: int = i0 + 1
					var i2: int = i0 + vpc
					var i3: int = i2 + 1
					indices.append(i0); indices.append(i1); indices.append(i2)
					indices.append(i1); indices.append(i3); indices.append(i2)
			var arrays := []
			arrays.resize(Mesh.ARRAY_MAX)
			arrays[Mesh.ARRAY_VERTEX] = verts
			arrays[Mesh.ARRAY_NORMAL] = nrs
			arrays[Mesh.ARRAY_TEX_UV] = uvs
			arrays[Mesh.ARRAY_INDEX] = indices
			var am := ArrayMesh.new()
			am.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
			var cmi := MeshInstance3D.new()
			cmi.name = "Chunk_%d_%d" % [cx, cz]
			cmi.mesh = am
			cmi.material_override = mat
			cmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			cmi.position = Vector3(-half + float(gx0) * step, 0.0, -half + float(gz0) * step)
			mi.add_child(cmi)

	var sb := StaticBody3D.new()
	var cs := CollisionShape3D.new()
	var hshape := HeightMapShape3D.new()
	hshape.map_width = grid_w
	hshape.map_depth = grid_w
	hshape.map_data = raw_h
	cs.shape = hshape
	cs.scale = Vector3(step, 1.0, step)
	cs.position = Vector3.ZERO
	sb.add_child(cs)
	mi.add_child(sb)
	if get_tree() and get_tree().edited_scene_root:
		mi.owner = get_tree().edited_scene_root
		sb.owner = get_tree().edited_scene_root
		cs.owner = get_tree().edited_scene_root
	print("=== РЕЛЬЕФ: кусков %d | фактура до %.0f м, порог %.0f град, минимум %.2f ===" % [
		cps * cps, rock_detail_far_m, rock_slope_start_deg, rock_detail_floor])

func _build_highres_snow_patch() -> void:
	if snow_patch:
		snow_patch.queue_free()
	if baked_heights.is_empty() or baked_grid_w < 2:
		return
	var h_img := Image.create_from_data(baked_grid_w, baked_grid_w, false, Image.FORMAT_RF, baked_heights.to_byte_array())
	var h_tex := ImageTexture.create_from_image(h_img)
	var pm := PlaneMesh.new()
	pm.size = Vector2(56.0, 56.0)
	pm.subdivide_width = 80
	pm.subdivide_depth = 80
	var sh := Shader.new()
	sh.code = """
shader_type spatial;
render_mode blend_mix, depth_draw_opaque, cull_back, diffuse_burley, specular_schlick_ggx;
uniform sampler2D height_tex : filter_nearest, repeat_disable;
uniform sampler2D trail_tex : filter_linear, repeat_disable;
uniform sampler2D micro_tex : filter_linear_mipmap, repeat_enable;
uniform vec2 trail_origin = vec2(0.0);
uniform float trail_size = 128.0;
uniform float micro_tile = 9.0;
uniform vec3 terrain_offset;
uniform float map_size = 61440.0;
uniform float grid_res = 768.0;
uniform vec3 player_pos = vec3(0.0);
varying float v_d;
varying float v_h;
varying float v_edge_fade;
varying vec2 v_wp_xz;
float get_exact_triangle_y(vec2 world_xz) {
vec2 local_xz = world_xz - terrain_offset.xz;
vec2 uv = clamp((local_xz + vec2(map_size * 0.5)) / map_size, vec2(0.0), vec2(1.0));
vec2 gp = uv * grid_res;
vec2 cell = floor(gp);
vec2 f = fract(gp);
float dim = grid_res + 1.0;
float h00 = texture(height_tex, (cell + vec2(0.5, 0.5)) / dim).r;
float h10 = texture(height_tex, (cell + vec2(1.5, 0.5)) / dim).r;
float h01 = texture(height_tex, (cell + vec2(0.5, 1.5)) / dim).r;
float h11 = texture(height_tex, (cell + vec2(1.5, 1.5)) / dim).r;
float h;
if (f.x + f.y <= 1.0) {
h = h00 + f.x * (h10 - h00) + f.y * (h01 - h00);
} else {
h = h11 + (1.0 - f.x) * (h01 - h11) + (1.0 - f.y) * (h10 - h11);
}
return h + terrain_offset.y;
}
float get_snow_h(vec2 xz, out float ind, out float dr) {
dr = texture(micro_tex, xz / micro_tile).r;
float h = dr * 0.15 + texture(micro_tex, xz / (micro_tile * 0.31)).g * 0.025;
vec2 tuv = (xz - trail_origin) / trail_size + vec2(0.5);
ind = 0.0;
if (tuv.x > 0.0 && tuv.x < 1.0 && tuv.y > 0.0 && tuv.y < 1.0) {
ind = texture(trail_tex, tuv).r;
}
ind = max(ind, smoothstep(0.42, 0.10, distance(xz, player_pos.xz)));
return max(0.005, h - ind * 0.13);
}
void vertex() {
vec3 wp = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
v_edge_fade = 1.0 - smoothstep(0.55, 0.96, length(VERTEX.xz) / 28.0);
v_wp_xz = wp.xz;
float ind;
float dr;
float sh = get_snow_h(wp.xz, ind, dr);
float base_y = get_exact_triangle_y(wp.xz);
VERTEX.y = base_y + sh * v_edge_fade + 0.015;
v_d = ind * v_edge_fade;
v_h = dr;
float e = 0.16;
float d1; float d2;
float hx = get_exact_triangle_y(wp.xz + vec2(e, 0.0)) + get_snow_h(wp.xz + vec2(e, 0.0), d1, d2) * v_edge_fade;
float hz = get_exact_triangle_y(wp.xz + vec2(0.0, e)) + get_snow_h(wp.xz + vec2(0.0, e), d1, d2) * v_edge_fade;
float h0 = base_y + sh * v_edge_fade;
NORMAL = normalize(vec3(h0 - hx, e, h0 - hz));
}
void fragment() {
if (v_edge_fade < 0.01) discard;
vec4 mic = texture(micro_tex, v_wp_xz / (micro_tile * 0.22));
float sparkle = smoothstep(0.88, 0.99, mic.a);
vec3 col = mix(vec3(0.42, 0.54, 0.72), vec3(0.76, 0.83, 0.93), smoothstep(0.18, 0.48, v_h));
col = mix(col, vec3(0.92, 0.95, 0.99), smoothstep(0.48, 0.75, v_h));
col = mix(col, vec3(0.28, 0.38, 0.56), v_d * 0.88);
col -= (1.0 - mic.r) * 0.04;
col += vec3(0.16, 0.18, 0.22) * sparkle;
ALBEDO = col;
ALPHA = v_edge_fade;
NORMAL_MAP = normalize(vec3(-dFdx(mic.r) * 1.4, -dFdy(mic.r) * 1.4, 1.0)) * 0.5 + 0.5;
NORMAL_MAP_DEPTH = 0.35;
ROUGHNESS = 0.84;
SPECULAR = 0.18;
}
"""
	snow_patch_mat = ShaderMaterial.new()
	snow_patch_mat.shader = sh
	snow_patch_mat.set_shader_parameter("height_tex", h_tex)
	snow_patch_mat.set_shader_parameter("micro_tex", micro_tex)
	snow_patch_mat.set_shader_parameter("micro_tile", MICRO_TILE_M)
	snow_patch_mat.set_shader_parameter("terrain_offset", terrain_offset)
	snow_patch_mat.set_shader_parameter("map_size", map_size_meters)
	snow_patch_mat.set_shader_parameter("grid_res", float(baked_grid_w - 1))
	trail_img = Image.create(TRAIL_PX, TRAIL_PX, false, Image.FORMAT_R8)
	trail_img.fill(Color(0, 0, 0, 1))
	trail_tex = ImageTexture.create_from_image(trail_img)
	snow_patch_mat.set_shader_parameter("trail_tex", trail_tex)
	snow_patch_mat.set_shader_parameter("trail_size", TRAIL_M)
	snow_patch_mat.set_shader_parameter("trail_origin", trail_origin)
	snow_patch = MeshInstance3D.new()
	snow_patch.name = "SnowDetailPatch"
	snow_patch.mesh = pm
	snow_patch.material_override = snow_patch_mat
	snow_patch.custom_aabb = AABB(Vector3(-200.0, -1000.0, -200.0), Vector3(400.0, 2000.0, 400.0))
	snow_patch.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	snow_patch.visible = false
	add_child(snow_patch)
