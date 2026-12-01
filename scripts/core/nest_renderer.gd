extends Node2D

# 巢穴渲染
# 绘制巢穴的内圆和外环

@export var game_config: GameConfig  # 游戏配置引用

func _draw():
	if not game_config:
		return
	
	# 绘制外环（先画外环，这样内圆会在上面）
	draw_arc(Vector2.ZERO, game_config.nest_outer_radius, 0.0, TAU, 32, game_config.nest_color, game_config.nest_ring_thickness)
	
	# 绘制内圆（填充）
	draw_circle(Vector2.ZERO, game_config.nest_inner_radius, game_config.nest_color)

# 获取内圆半径（给蚂蚁生成用）
func get_inner_radius() -> float:
	return game_config.nest_inner_radius if game_config else 50.0
