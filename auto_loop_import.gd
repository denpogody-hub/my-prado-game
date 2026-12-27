@tool
extends EditorScenePostImport

const LOOP_ANIMS := [
	"Idle", "Walk", "Run", "Sprint",
	"Crouch_Idle", "Crouch_Walk", "Fall_Idle",
	"Walk_Back", "Strafe_Left", "Strafe_Right",
	"Driving", "Sit_Ground", "Flashlight_Idle", "Flashlight_Walk",
	"Pull_Heavy", "Push_Heavy", "Carry_Walk"
]

# Анимации, в которых нужно заблокировать уход кости Hips вперёд/вбок (принудительный In Place)
const IN_PLACE_ANIMS := [
	"Walk", "Run", "Sprint", "Crouch_Walk",
	"Walk_Back", "Strafe_Left", "Strafe_Right",
	"Flashlight_Walk", "Pull_Heavy", "Push_Heavy", "Carry_Walk", "Jump"
]

func _post_import(scene: Node) -> Object:
	var anim_players := scene.find_children("*", "AnimationPlayer", true, false)
	for ap: AnimationPlayer in anim_players:
		for anim_name in LOOP_ANIMS:
			if ap.has_animation(anim_name):
				ap.get_animation(anim_name).loop_mode = Animation.LOOP_LINEAR
		
		# Убираем рывки вперёд-назад (Root Motion по X/Z) у кости Hips
		for ip_name in IN_PLACE_ANIMS:
			if ap.has_animation(ip_name):
				var anim := ap.get_animation(ip_name)
				for t in range(anim.get_track_count()):
					var path := String(anim.track_get_path(t))
					if anim.track_get_type(t) == Animation.TYPE_POSITION_3D and ("Hips" in path or "Pelvis" in path):
						var key_count := anim.track_get_key_count(t)
						if key_count > 0:
							var base_pos: Vector3 = anim.track_get_key_value(t, 0)
							for k in range(key_count):
								var p: Vector3 = anim.track_get_key_value(t, k)
								anim.track_set_key_value(t, k, Vector3(base_pos.x, p.y, base_pos.z))

	if ResourceLoader.exists("res://player_Image_0.png"):
		var tex: Texture2D = load("res://player_Image_0.png")
		var meshes := scene.find_children("*", "MeshInstance3D", true, false)
		for mi: MeshInstance3D in meshes:
			if mi.mesh:
				for surf in range(mi.mesh.get_surface_count()):
					var mat := mi.mesh.surface_get_material(surf)
					if mat is StandardMaterial3D:
						mat.albedo_texture = tex
	return scene
