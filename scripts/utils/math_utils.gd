extends Node
class_name MathUtils

# 通用数学工具函数

# 角度归一化到 [-PI, PI]
static func normalize_angle(angle: float) -> float:
	var normalized = fmod(angle + PI, 2 * PI) - PI
	return normalized

# 角度归一化到 [0, 2PI]
static func normalize_angle_2pi(angle: float) -> float:
	var normalized = fmod(angle, 2 * PI)
	if normalized < 0:
		normalized += 2 * PI
	return normalized

# 平滑转向：从当前角度转向目标角度
static func smooth_turn_angle(current_angle: float, target_angle: float, max_turn_speed: float, delta: float) -> float:
	var angle_diff = normalize_angle(target_angle - current_angle)
	var max_turn = max_turn_speed * delta * PI / 180.0
	
	if abs(angle_diff) > max_turn:
		return current_angle + sign(angle_diff) * max_turn
	else:
		return target_angle

# 检查位置是否在边界内
static func is_position_in_bounds(pos: Vector2, viewport_rect: Rect2, margin: float = 10.0) -> bool:
	return pos.x >= margin and pos.y >= margin and pos.x <= viewport_rect.size.x - margin and pos.y <= viewport_rect.size.y - margin

# 获取远离边界的方向（朝向中心，带随机扰动）
static func get_boundary_escape_dir(pos: Vector2, viewport_rect: Rect2, random_offset_range: float = PI / 4) -> float:
	var center = viewport_rect.size / 2
	var direction_to_center = (center - pos).normalized()
	var angle_to_center = direction_to_center.angle()
	
	var random_offset = (randf() - 0.5) * random_offset_range
	var final_angle = angle_to_center + random_offset
	
	return normalize_angle_2pi(final_angle)

# 计算法向量反射
static func reflect_vector(incoming: Vector2, normal: Vector2) -> Vector2:
	return incoming - 2 * incoming.dot(normal) * normal

# 在参考方向附近生成随机方向（采样多次，取最接近的）
static func get_bounded_random_direction(reference_dir: float, angle_range: float, sample_count: int = 5) -> float:
	var best_dir = reference_dir
	var best_dot = -1.0
	
	for i in range(sample_count):
		var random_offset = (randf() - 0.5) * angle_range * 2.0
		var test_dir = normalize_angle_2pi(reference_dir + random_offset)
		var dir_vec = Vector2(cos(test_dir), sin(test_dir))
		var ref_vec = Vector2(cos(reference_dir), sin(reference_dir))
		var dot = dir_vec.dot(ref_vec)
		
		if dot > best_dot:
			best_dot = dot
			best_dir = test_dir
	
	return best_dir

# 在参考方向附近生成随机方向向量（采样多次，取最接近的）
static func get_random_direction_near_reference(reference_dir: Vector2, iterations: int = 5) -> Vector2:
	var best_dir = Vector2.ZERO
	var best_dot = -1.0
	for i in range(iterations):
		var r_dir = Vector2(randf() * 2.0 - 1.0, randf() * 2.0 - 1.0).normalized()
		var dot = reference_dir.dot(r_dir)
		if dot > best_dot:
			best_dot = dot
			best_dir = r_dir
	return best_dir
