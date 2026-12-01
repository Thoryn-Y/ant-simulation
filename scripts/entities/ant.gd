extends Node2D
class_name Ant

# 蚂蚁参数
@export var game_config: GameConfig
@export var obstacle_collision_mask: int = 2  # 与场景中的边界墙一致
@export var food_collision_mask: int = 4  # 与场景中的食物一致（碰撞层 4）

# 基于力的转向系统
var current_velocity: Vector2 = Vector2.ZERO
var current_forward_dir: Vector2 = Vector2.RIGHT
var body_radius: float = 4.0          # 碰撞体半径（用于贴墙偏移）
var antenna_forward_offset: float = 2.0   # 触角前向偏移（body_radius 的一半）
var space_state: PhysicsDirectSpaceState2D

# 双触角避障系统（带持续力）
enum Antenna { NONE, LEFT, RIGHT }
var last_hit_antenna: Antenna = Antenna.NONE
var avoid_force: Vector2 = Vector2.ZERO
var avoid_reset_time: float = 0.0

# 随机漫游力
var wander_force: Vector2 = Vector2.ZERO
var next_wander_time: float = 0.0
var wander_max_duration: float = 3.0

# 撞墙后的转向系统
var is_turning: bool = false
var turn_force: Vector2 = Vector2.ZERO
var turn_end_time: float = 0.0

# 转向参数。
# ⚠️ 下面几个 *_strength 的倍数**基准是信息素转向力 pheromone_steering_strength(50)，不是 ant_speed**；
#   而且 steer_force 归一化后才乘 ant_speed ⇒ 只有**力比**有意义 ⇒ 改 ant_speed 时不要动它们。
#   （历史命名遗留的 "2.5x speed" 字样易被读成"要随速度缩放"，耦合分析见 game_config.ant_speed。）
var avoid_strength: float = 125.0	# = 2.5 × pheromone_steering_strength(50)
var turn_strength: float = 75.0		# = 1.5 × pheromone_steering_strength(50)
var wander_strength: float = 8.0	# 降低周期性 wander 力度，作为微扰补充
var acceleration: float = 75.0		# 绝对加速度（**不**在力比体系内）；⚠️ 调大会崩坏路径选择，勿动
var antenna_range: float = 25.0		# 触角探测距离
var antenna_angle: float = 30.0		# 触角探测角度（度）
var erratic_angle_range: float = 0.1	# 每帧微扰角度范围（±0.1 弧度 ≈ ±5.7°）

# ===== 信息素系统：状态机 =====
enum AntTask { SEEKING_FOOD, RETURNING_HOME }
var current_task: AntTask = AntTask.SEEKING_FOOD

# ===== 信息素系统：信号强度 =====
# 蚂蚁从源头出发时携带最大信号储量，边走边衰减。
# 越靠近源头释放的信号越强，形成沿轨迹的梯度 —— 跟随者靠这个梯度判断哪边是源头。
# 【重要改动】衰减由「按时间」改为「按行进距离」：
#   旧版 32 储量按 0.6/秒 衰减，53 秒就归零；而 1878px 的直线距离单程就要 27 秒，
#   加上漫游绕行常超过 60 秒，于是蚂蚁还没走到食物信号就耗尽、之后一格信息素都不留，
#   大地图上永远铺不出完整轨迹。
#   按距离衰减后与速度/倍速都无关，储量可支撑 pheromone_initial_strength / per_px 的行程。
var ph_strength: float = 32.0               # 由 game_config 在 _ready 中赋值

# ===== 沉积方式二：本趟路径缓冲（Δτ = Q/L 模式，见 pheromone_leg_quota）=====
# 该模式下不再「边跑边落笔」，而是把本趟经过的网格坐标记在这里，
# 等这一趟走完（任务切换）再一次性摊下去：每点投 Q/点数。
# 于是「单位长度沉积 ∝ 1/L」，而 L 是**实测的**，不需要任何关于地图几何的先验。
var leg_points: Array = []
## 方案 C（pheromone_leg_continuous）用：本趟**已经连续投放掉的**总量。
## 它与「有限储备」无关 —— 预付速率是常数，走多远都照投，不存在耗尽；
## 它只是为了让趟末能把总量精确拉回 Q（追加量 = (Q − leg_prepaid) / 点数，可为负）。
var leg_prepaid: float = 0.0

# ===== 规则④：目标选择方式 =====
# 见 game_config.pheromone_selection_mode 的说明。
## 下面这些初值与 game_config 的默认值保持一致，仅作 game_config 缺失时的兜底；
## 正常运行时一律在 _ready 中由 game_config 覆盖（见 _ready 里的取值与夹取）。
var ph_selection_mode: int = 1
var ph_choice_candidates: int = 15          # 候选方向个数（mode=1）
var ph_choice_spread_rad: float = 1.5708    # 候选半张角（弧度，90°）
var ph_choice_look_ahead: float = 60.0      # 探针距离（px）
var ph_choice_probe_radius: float = 20.0    # 探针邻域半径（px）
var ph_heading_prior: float = 1.0           # 直行先验 κ（运动持续性）

# ===== 规则⑤：小概率「完全随机选一个方向走」=====
# 见 game_config.ant_reorient_prob_per_sec 的说明。旧实现里**不存在**任何主动偏离机制：
# 信息素力恒为 50、wander 只有 8（力比 6:1），而那个「每帧微扰角」写在
# current_forward_dir 上、每帧末尾被 current_velocity.normalized() 覆盖，
# 只轻微抖动感知扇区的朝向，根本到不了实际航向。
# 结果就是蚂蚁一旦踩上轨迹就被锁死，最早形成的那条弯路被永久固化。
var reorient_prob_per_sec: float = 0.02     # 偏离事件触发速率（次/游戏秒）
var reorient_min_sec: float = 0.4
var reorient_max_sec: float = 1.2
var reorient_until: float = -1.0            # 偏离态结束时刻（游戏秒）

# --- 返程路线记忆（路径积分，见 game_config.ant_route_memory_enabled）---
# 去程把来路记成一串路点；返程沿路点逆序回退。
# 作用见 game_config 的说明：把「一趟腿」从「整个乱走过程」压回「实际路线长度」。
var route_memory_on: bool = false
var route_points: Array = []                # 本趟路点（世界坐标，最早 → 最新）
var route_cursor: int = -1                  # 返程时的目标路点下标（从末尾往 0 退）
var route_last: Vector2 = Vector2.ZERO      # 上一个入队路点（控制采样间距）
var route_spacing: float = 60.0
var route_max_points: int = 600
var route_reach: float = 40.0
var route_strength: float = 200.0            # 与 game_config 默认值保持一致（仅兜底用）
var route_blend: float = 1.0

# --- 储备耗尽自动返巢（见 game_config.ant_retreat_on_depleted）---
# 去程墨水写光后不再继续外探，改为沿来路退回巢穴、补满后重新出发。
var retreat_on_depleted: bool = false
var retreat_distance: float = 0.0            # 放弃距离（px）= multiple × R；<=0 表示永不放弃
var retreat_strength: float = 200.0
var retreating: bool = false                 # 本趟是否已进入「空手返巢」态
var trip_distance: float = 0.0               # 本趟已走过的路程（px），用于放弃判定
## 本蚂蚁自己的游戏时钟。必须用它而不是 Time.get_ticks_msec()：
## 偏离时长是「游戏秒」语义，若用真实毫秒计时，4 倍速下同一段偏离会走出 4 倍距离，
## 不同倍速下的探索行为就不一致了。
var game_time: float = 0.0

# ===== 信息素系统：投放参数 =====
var ph_drop_timer: float = 0.0

# ===== 信息素系统：感知参数 =====
var ph_scan_radius: float = 15.0            # 当前扫描半径（从小开始逐渐扩大）
var ph_force_update_timer: float = 0.0      # 转向力更新间隔计时器
var _cached_ph_force: Vector2 = Vector2.ZERO # 缓存的转向力（在力更新间隔内保持稳定）
# 注意：_cached_ph_force 只在 ph_force_update_timer 触发时由 _calc_pheromone_force() 刷新。
# 在力合成阶段，若避障激活则局部变量 ph_force 被置零，但 _cached_ph_force 保持不变，
# 确保避障结束后信息素力立即恢复为上次感知的正确方向，无需等待下一次定时器触发。

# ===== 信息素系统：世界网格引用 =====
var world_grid: WorldGrid                   # 由 ant_manager.gd 在 spawn_ants() 中赋值

# ===== 巢穴位置（由 ant_manager.gd 在 spawn_ants() 中赋值） =====
## 【2026-09-28】原 `food_global_position`（= FoodPosition 节点，整堆圆心）已**删除**。
## 它是本项目最后一个「以食物堆为锚」的量，两处用途都已换成不以堆为参照的写法：
##   ① 食物吸引 → `_food_attraction_target()`（最近的那一粒，见该函数）；
##   ② 「走到食物所在地却发现是空的」判定 → `_food_memory`（个体记忆，见下）。
## 保留它只会让「堆心」在日后被无意间重新当作锚点使用（用户要加玩家手动投食，堆心无意义）。
var nest_global_position: Vector2           # 巢穴世界坐标
var nest_radius: float = 50.0              # 巢穴判定半径（与 game_config.nest_inner_radius 一致）

# ===== 性能优化用：地图边界与食物群范围（由 ant_manager.gd 赋值） =====
var map_bounds: Rect2 = Rect2()             # 地图可用区域（世界坐标）
var food_bounds: Rect2 = Rect2()            # 食物群包围盒（世界坐标）
## 食物管理器（由 ant_manager.gd 注入）。两个用途：
##   ① nearest_food_position() —— 「逐颗粒吸引」的目标点（见 _food_attraction_target）；
##   ② take_food() —— 搬走食物时同步它的占用位图（见 _check_task_switch）。
var food_manager: FoodManager
## 食物**颗粒**的感知半径（px），由 game_config.ant_food_sense_radius 注入。
## 【它现在是食物侧**唯一**的直接力来源】原代码在这里还有一个「整堆圆心」的兜底分支
## （蚂蚁在堆外时朝 food_global_position 飞），2026-09-27 已整条删除。理由两条：
##   ① 用户明确要求「不再给食物堆整体设置吸引力，而是给每个食物颗粒设置吸引力」；
##   ② 以后要加「玩家手动投放食物」，食物可以出现在任意位置，那时根本没有
##      「整堆圆心」这个量可言 —— 以它为锚的代码必须先删掉，否则是给未来挖坑。
## 【取值的换算依据】原行为是「距堆心 180px 开始直飞」；堆缘在 75.5px ⇒ 等价于「离堆缘
## 104.5px 就看得见食物」。改成由「离最近那一粒」触发后，要让触发点仍是堆心 ~175px，
## 就需要 sense_radius ≈ 100（详见 game_config.ant_food_sense_radius）。
## 【堆里为什么必有解】默认 2000 粒的堆是半径 75.5px 的圆盘、包围盒 151.6px 见方，
## 四个角到圆盘边缘 31.3px ⇒ 只要本半径 > 31.3，堆内任意点都能找到目标。
var food_sense_radius: float = 100.0
## 【个体食物记忆】这只蚂蚁**最近一次成功取食**时所在的位置（Vector2.INF = 尚无记忆）。
##
## 用途：出巢罗盘（`_nest_departure_velocity`）—— 回到巢穴后朝「**我自己上次取到食物的地方**」
## 出发，以及「走到那里却发现已经没食物了」的判定（`_check_task_switch`）。
##
## 【为什么不是「食物堆圆心」】圆心（原 `food_global_position` = FoodPosition 节点）是几何量，
## 任何蚂蚁在任何时刻都知道它，与个体经历无关 ⇒ 那是「上帝视角」而不是蚂蚁的行为。
##
## 【为什么也不是「全局最近的那一粒」】那是更彻底的上帝视角：巢(300,200) 与堆心(2000,1000)
## 相距 **1878px**，是食物感知半径（100px）的 19 倍；用「全局最近粒」等于让蚂蚁**坐在巢里
## 就知道 1800px 外哪里有食物**。单堆时看不出问题（全体都去同一堆），但一旦出现第二处食物
## （正是用户要加的「玩家手动投放食物」），全群会**同时改道**奔向「更近的那一堆」——
## 答案被直接喂给蚂蚁，而不是由它自己发现。
##
## 【为什么个体记忆不违背涌现】信息只来自这只蚂蚁自身的经历：
##   · 从 A 堆回来的朝 A 走、从 B 堆回来的朝 B 走 ⇒ 分工由个体经验自然分化，而非全群趋同；
##   · 从未取到过食物的蚂蚁没有记忆 ⇒ 出巢靠漫游 + 信息素探索（= 开局的探索态）；
##   · 玩家新投放的食物只能被「偶然碰到」才发现，不会瞬间被全群知晓。
##
## 【记忆点不是堆心】它是蚂蚁自己站过的位置（堆缘上某处），整个机制里不需要「堆」的概念 ——
## 与「逐颗粒吸引」是同一套语义，也是支持任意位置投食的前提。
var _food_memory: Vector2 = Vector2.INF
## 「碰到食物」判定用的查询形状（半径 = body_radius），在 _ready 里建一次、全程复用。
## 该查询每帧每只蚂蚁都要发，不能每帧 new 一个 Shape2D。
## 为什么用「身体」而不是「中心的一个点」见 _check_task_switch() 的说明。
var _food_pickup_shape: CircleShape2D
## 场景中所有障碍物的世界包围盒（由 ant_manager.gd 在 spawn 时注入）。
## 用途：射线剔除 —— 蚂蚁只在自己附近确实存在障碍物时才做物理射线查询。
## 取代了旧的「只在贴近地图边框时才做射线」逻辑（那个逻辑在内部有障碍的地图上完全失效），
## 详见 _near_obstacle()。
var obstacle_boxes: Array = []
var direct_detect_radius: float = 150.0          # 与 game_config 默认值保持一致（仅兜底用）
var direct_strength: float = 50.0

# ===== 归巢矢量（位移积分）=====
# home_vector = 出发点 − 当前位置。因为每帧位移是望远镜求和（Σ −Δp = p_start − p_now），
# 所以它在数值上是精确的，不是「会漂移的路径积分」—— 相当于蚂蚁自带的罗盘 + 里程计。
# 无论蚂蚁是觅食中还是返巢中，这个矢量始终有效（它的起点是巢穴）。
var home_vector: Vector2 = Vector2.ZERO
var homing_enabled: bool = false
var homing_strength: float = 30.0
var homing_blend: float = 0.35

func _ready():
	space_state = get_world_2d().direct_space_state
	# 初始化随机速度
	var initial_angle = randf() * TAU
	current_forward_dir = Vector2(cos(initial_angle), sin(initial_angle))
	if game_config:
		current_velocity = current_forward_dir * game_config.ant_speed
	else:
		current_velocity = current_forward_dir * 50.0

	# 信息素系统初始化
	if game_config:
		ph_strength = game_config.pheromone_initial_strength
		ph_scan_radius = game_config.pheromone_scan_radius_min
		ph_drop_timer = game_config.pheromone_drop_interval  # 立即触发首次沉积，避免出生后空窗期
		ph_force_update_timer = game_config.pheromone_direction_update_interval  # 立即触发首次感知
		wander_max_duration = game_config.ant_wander_max_duration
		direct_detect_radius = game_config.ant_direct_detect_radius
		food_sense_radius = maxf(game_config.ant_food_sense_radius, 1.0)
		direct_strength = game_config.ant_direct_strength
		homing_enabled = game_config.ant_homing_enabled
		homing_strength = game_config.ant_homing_strength
		homing_blend = game_config.ant_homing_blend
		ph_selection_mode = game_config.pheromone_selection_mode
		ph_choice_candidates = clampi(game_config.pheromone_choice_candidates, 2, 64)
		# 半张角夹到 5°~170°：0 会让候选集退化为单点、180 会让候选点落到正后方
		ph_choice_spread_rad = deg_to_rad(clampf(game_config.pheromone_choice_spread_deg, 5.0, 170.0))
		ph_choice_look_ahead = maxf(game_config.pheromone_choice_look_ahead, 5.0)
		ph_choice_probe_radius = maxf(game_config.pheromone_choice_probe_radius, 5.0)
		ph_heading_prior = maxf(game_config.pheromone_heading_prior, 0.0)
		reorient_prob_per_sec = maxf(game_config.ant_reorient_prob_per_sec, 0.0)
		reorient_min_sec = maxf(game_config.ant_reorient_min_sec, 0.05)
		reorient_max_sec = maxf(game_config.ant_reorient_max_sec, reorient_min_sec)
		# 【这里刻意不消耗任何随机数】历史教训：曾经这里为「个体性格差异」抽过一个系数，
		# 即使参数为 0 也会推进全局随机数序列，导致默认配置的每个固定种子结果整体漂移
		#（双洞走短路 98.9% → 97.5%，看起来像参数效应，其实只是随机数位移）。
		# 该功能已连同参数一起删除；今后在此处新增任何随机逻辑，都必须保证「不启用时不调用 randf()」。
		route_memory_on = game_config.ant_route_memory_enabled
		route_spacing = maxf(game_config.ant_route_memory_spacing, 5.0)
		route_max_points = maxi(game_config.ant_route_memory_max_points, 4)
		route_reach = maxf(game_config.ant_route_memory_reach, 5.0)
		route_strength = maxf(game_config.ant_route_memory_strength, 1.0)
		route_blend = clampf(game_config.ant_route_memory_blend, 0.0, 1.0)
		retreat_on_depleted = game_config.ant_retreat_on_depleted
		retreat_strength = maxf(game_config.ant_retreat_strength, 1.0)
		# 放弃距离由**储备长度 R = A/k** 换算，而不是再引入一个长度单位。
		# k <= 0 时 R 为无穷大（每步恒定沉积，没有「洒完」这回事）⇒ 永不放弃。
		var k_decay: float = game_config.pheromone_strength_decay_per_px
		var mult: float = game_config.ant_retreat_distance_multiple
		if k_decay > 0.0 and mult > 0.0:
			retreat_distance = mult * game_config.pheromone_initial_strength / k_decay
		else:
			retreat_distance = 0.0

	# 归巢矢量的起点是巢穴，而不是随机生成点（否则每只蚂蚁心里的「家」会偏 40px）
	_reset_home_vector()

	# 食物拾取判定用的查询形状：半径取身体半径（说明见 _check_task_switch）。
	_food_pickup_shape = CircleShape2D.new()
	_food_pickup_shape.radius = body_radius

## 把归巢矢量的原点重新锚定到巢穴中心。
## 不能用 Vector2.ZERO —— 蚂蚁回到巢时通常只是踏进半径 50 的圈内，若把原点设在
## 「踏进圈的那个位置」，多跑几轮后误差会累积（每轮最多 50px）。
func _reset_home_vector() -> void:
	home_vector = nest_global_position - global_position

func _physics_process(delta: float):
	if not game_config:
		return

	game_time += delta

	# 【已知缺陷，刻意保留原样】这一行写在 current_forward_dir 上，而它在函数末尾
	# 会被 current_velocity.normalized() 覆盖；steer() 的时间常数又只有约 13ms
	# （acceleration 75），所以 ±0.1 rad/帧 的扰动根本到不了实际航向 ——
	# 它只轻微抖动了「感知扇区的朝向」（±5.7°），不产生蜿蜒轨迹（与它原本的注释不符）。
	# 而且即使把它改写进 steer_force 也救不了：白噪声形式的小扰动会被帧率平均掉
	# （按 v·dt·θ ≈ 70×(1/60)×0.1 = 0.117px/帧 估算，1 游戏秒的等效横向扩散仅约 1px）。
	# ⇒ 真正的偏离能力不能靠它，必须靠「时间上相关」的力，即下面的规则⑤ + wander_force。
	var erratic_angle = (randf() * 2.0 - 1.0) * erratic_angle_range
	current_forward_dir = current_forward_dir.rotated(erratic_angle)

	# 随机漫游力（周期性设置 wander_force）
	handle_wander()

	# 触角避障力（avoid_force 有 0.5 秒持久性）
	handle_avoidance()

	# ==== 规则⑤：小概率「完全随机选一个方向走」====
	# 每帧以 (速率 × delta) 的概率触发一次偏离事件：随机换一个朝向，
	# 并在随后 reorient_min~max 游戏秒内完全忽略信息素（机制说明见 game_config）。
	# 必须把 _cached_ph_force 一起清零，否则偏离一开始就会被上一次缓存的旧方向拽回去
	#（_cached_ph_force 只在 0.2 游戏秒的感知周期上刷新，不清的话最长会残留 0.2 秒）。
	# 放在 handle_avoidance 之后：避障会覆写 wander_force，顺序反了会把新朝向冲掉。
	if reorient_prob_per_sec > 0.0 and game_time >= reorient_until:
		if randf() < reorient_prob_per_sec * delta:
			reorient_until = game_time + randf() * (reorient_max_sec - reorient_min_sec) + reorient_min_sec
			var ra: float = randf() * TAU
			current_forward_dir = Vector2(cos(ra), sin(ra))
			wander_force = current_forward_dir * wander_strength
			_cached_ph_force = Vector2.ZERO

	# ==== 信息素系统（感知部分） ====
	# 1. 信号储量衰减：按「行进距离」而非时间（与倍速、速度无关）
	#    旧版：while 计时器 → ph_strength -= 0.3/0.5s，53 秒归零（大地图上不够用）
	#    耗尽后即停止投放（ph_strength ≤ 0 ⇒ _drop_pheromone 直接返回）。
	#    注意：储量 R=4000px（= A/k = 32/0.008）小于「复杂地图上一趟腿长」时，尾段不会留下轨迹 ——
	#    这一点由 ant_route_memory_enabled 解决（它把一趟压回实际路线长度），
	#    而不是靠「亏空后仍投淡痕」的保底投放（该方案已实测破坏长度选择，被删除）。
	ph_strength = maxf(ph_strength
		- game_config.pheromone_strength_decay_per_px * current_velocity.length() * delta,
		0.0)

	# 2. 本趟已走距离（与储量用同一把「距离」尺子，因此两者可直接比较）
	trip_distance += current_velocity.length() * delta

	# ==== 储备耗尽自动返巢（见 game_config.ant_retreat_on_depleted）====
	# 觅食蚁走满放弃距离后进入「空手返巢」态：不再外探，沿来路回巢补满储备再出发。
	# 【为什么用「距离」而不是「ph_strength <= 0」】放弃距离 = 倍数 × R，
	# 倍数 > 1 时 ph_strength 早已被夹到 0，无法再区分「洒完」与「洒完后又走了多远」，
	# 因此需要一个独立的里程表。
	# 【为什么只对 SEEKING_FOOD 生效】返巢蚁（带着食物）本来就该回家，
	# 它洒的是 to_food，与「红色信息素断了」无关。
	# 【为什么保留 route_cursor 赋值】退回到哪个路点由它决定；此刻游标若还停在
	# 「起点」附近（去程尚未推进），退化成「原地不动」，因此必须显式指向末尾。
	if retreat_on_depleted and not retreating and retreat_distance > 0.0 \
			and current_task == AntTask.SEEKING_FOOD and trip_distance >= retreat_distance:
		retreating = true
		route_cursor = route_points.size() - 1
		_cached_ph_force = Vector2.ZERO
		is_turning = false

	# 3. 扫描半径逐渐扩大
	if ph_scan_radius < game_config.pheromone_scan_radius_min * game_config.pheromone_scan_radius_max_scale:
		ph_scan_radius += game_config.pheromone_scan_radius_increment * delta

	# 4. 计算信息素转向力（间歇性，不是每帧）
	ph_force_update_timer += delta
	if ph_force_update_timer >= game_config.pheromone_direction_update_interval:
		ph_force_update_timer -= game_config.pheromone_direction_update_interval
		_cached_ph_force = _calc_pheromone_force()
	var ph_force = _cached_ph_force

	# ==== 规则⑤偏离态：完全忽略信息素 ====
	# 必须放在归巢矢量之前、且只清 ph_force 这一项：
	#   - 不清的话，50 对 8 的力比会立刻把蚂蚁拽回原轨迹，「完全随机」四个字落不了地；
	#   - 但归巢罗盘与直觉力**不是信息素**，偏离的目的是「不再跟随群体路径」，
	#     不是「让自己回不了家」。若连它们一起清掉，返巢蚁会在偏离期间失去唯一的方向源
	#     （历史实测：这正是「找到食物却回不了家」的成因之一）。
	if game_time < reorient_until:
		ph_force = Vector2.ZERO

	# ==== 三个「非信息素方向源」：归巢矢量 / 返程路线记忆 / 储备耗尽返巢 ====
	# 细节与顺序约束见 _apply_navigation_hints()。
	ph_force = _apply_navigation_hints(ph_force)

	# 5. 直觉检测力：当蚂蚁距离食物/巢穴较近时，直接朝目标前进
	# 【食物侧：只有「逐颗粒吸引」，没有「整堆吸引力」（2026-09-27 第二次修正）】
	# 修改前的「直觉目标」是**整堆食物的中心**（= FoodPosition 节点，该量已于 2026-09-28 删除），
	# 而这堆食物实际是一个半径 75.5px 的圆盘（2000 粒 2×2px 方块、间距 3px，覆盖面积只有 44.6%）。
	# 只要「直觉目标」是那个圆心，蚂蚁的行为就必然是**从外围沿信息素轨迹冲进圆心、然后被困住**：
	#   ① 各方向来的蚂蚁被同一股力拉向**同一个点**，而不是各自扑向离自己最近的那一粒
	#      ⇒ 看上去「只有堆心才是食物」，周围的颗粒它们根本不去碰；
	#   ② 圆心那一片被搬空之后，直飞力**仍然指着它** ⇒ 蚂蚁被按住一个空心出不来（死锁）。
	# 第一次修正把**堆内**的目标换成了「最近的那一粒」，但「堆外仍朝堆心」的粗定位保留了下来；
	# 用户随后明确要求**连那一条也去掉** —— 食物堆整体不该有任何吸引力，吸引力属于**每一颗**。
	# 于是现在食物侧唯一的直接力来源 = `_food_attraction_target()`（= 感知半径内最近的那一粒）；
	# 半径内一粒都没有就**不施力**（信息素力照常生效，蚂蚁被带走，而不是被按在空处）。
	# 附带的好处：以后加「玩家手动投放食物」时，食物可能出现在任意位置，
	# 而这里已经没有任何以「整堆圆心」为锚的量需要改。
	var direct_force = Vector2.ZERO
	if current_task == AntTask.SEEKING_FOOD:
		# 门控只用来省掉「必然落空」的查找，判据是「食物群包围盒按感知半径外扩」——
		# 不再用「距堆心 < direct_detect_radius」：那是以堆心为锚的写法，玩家把食物投到别处就失效。
		if _may_sense_food():
			var food_target: Vector2 = _food_attraction_target()
			if food_target.is_finite():
				var to_food: Vector2 = food_target - global_position
				# 退化保护：已经压在目标那一粒上时不给方向（那种情况下该做的是用身体去碰它，
				# 拾取判定见 _check_task_switch）。
				if to_food.length_squared() > 0.01:
					direct_force = to_food.normalized() * direct_strength
	elif current_task == AntTask.RETURNING_HOME:
		var dist_to_nest = global_position.distance_to(nest_global_position)
		if dist_to_nest < direct_detect_radius:
			direct_force = (nest_global_position - global_position).normalized() * direct_strength

	# 组合力
	# 1. 直觉力优先于信息素力：能直接看到目标时，不需要跟随信息素轨迹
	# 2. 避障压制：避障时信息素力和直觉力都被置零，避免"为追目标而撞墙"
	# 3. 撞墙转向（is_turning）期间不置零——turn_force（~75）在量级上压制这些力
	if direct_force.length_squared() > 0.01:
		ph_force = Vector2.ZERO
	if avoid_force.length_squared() > 0.01:
		ph_force = Vector2.ZERO
		direct_force = Vector2.ZERO
	var steer_force = wander_force + avoid_force + ph_force + direct_force
	if is_turning:
		steer_force += turn_force * turn_strength
		# 【2026-09-24 修正】必须用 game_time（游戏秒），不能用 Time.get_ticks_msec()（真实秒）。
		# 用真实钟的后果：撞墙转向名义上 1.5 秒，实际持续时长 = 1.5 真实秒 × 倍速。
		#   1 倍速 = 1.5 游戏秒（正常）；4 倍速 = 6 游戏秒；无头 --fixed-fps 基准 ≈ 16 游戏秒。
		# 即「同一个转向机制，在不同运行速度下相差一个数量级」，且随机器负载逐次抖动
		# ⇒ 既让游戏手感受倍速影响，又让固定种子实验**不可复现**（实测同一配置同一种子
		#   连跑三次，双洞选路结果 95.7% / 10.1% / 4.4%，方向都翻转）。
		# 1 倍速下本改动**零影响**（真实秒 = 游戏秒）；4 倍速下转向时长按真实时间缩短为 1/4。
		var current_time = game_time
		if current_time > turn_end_time:
			is_turning = false

	# 转向
	var desired_velocity = steer_force.normalized() * game_config.ant_speed
	steer(desired_velocity, acceleration, delta)

	# 移动（手动设置位置）
	move(delta)

	# 任务切换检测（在 move 之后、forward_dir 更新之前）
	_check_task_switch()

	# 去程路点记录（见 game_config.ant_route_memory_enabled）。
	# 放在 _check_task_switch() 之后：切到返程的那一帧 current_task 已是 RETURNING_HOME，
	# 因此不再记录，记忆正好冻结在「找到食物」的位置。
	_update_route_memory()

	# 更新前进方向和朝向
	if current_velocity.length_squared() > 0.0001:
		current_forward_dir = current_velocity.normalized()
		rotation = current_velocity.angle() + PI / 2

	# 信息素沉积（在所有移动和方向更新之后）
	if world_grid:
		ph_drop_timer += delta
		if ph_drop_timer >= game_config.pheromone_drop_interval:
			ph_drop_timer -= game_config.pheromone_drop_interval
			_drop_pheromone()

# ===== 非信息素方向源：按固定优先级作用于信息素力 =====
# 三者依次生效，**顺序不可调换**：后一个会覆盖前一个给出的方向。
# 它们都不是信息素，所以规则⑤的偏离态（上面只清 ph_force）不会连它们一起清掉 ——
# 这是刻意的：偏离的目的是「不再跟随群体路径」，不是「让自己回不了家」。
func _apply_navigation_hints(ph_force: Vector2) -> Vector2:
	# ---- ① 归巢矢量兜底（见 game_config.ant_homing_enabled）----
	# 信息素方向是涌现出来的，会在两种情况下退化成噪声：局部场是均匀平原（无梯度 →
	# 质心感知返回 null），或残留背景把质心拉向侧后方。此时返巢蚁只能随机游走，
	# 而它没有「放弃」机制，于是「找到食物却回不了家」。
	# 归巢矢量给这条链兜底：它精确记录「出发点相对当前位置的方向」。
	if homing_enabled and current_task == AntTask.RETURNING_HOME:
		if home_vector.length_squared() > 4.0:
			ph_force = _merge_nav_hint(ph_force, home_vector.normalized(), homing_strength, homing_blend)

	# ---- ② 返程路线记忆兜底（见 game_config.ant_route_memory_enabled）----
	# 与 ① 同构，但追随的是「自己来路的路点串」而不是「到巢穴的直线」。
	# 直线在复杂地图上会被墙挡死（实测 homing 在硬绕行上反而有害），路点串天然绕开墙。
	# 放在 ① 之后：两者同时开时，路线记忆覆盖掉 homing 给的方向。
	if route_memory_on and current_task == AntTask.RETURNING_HOME:
		var rd: Vector2 = _route_dir()
		if rd != Vector2.ZERO:
			ph_force = _merge_nav_hint(ph_force, rd, route_strength, route_blend)

	# ---- ③ 储备耗尽自动返巢（见 game_config.ant_retreat_on_depleted）----
	# 与 ①② 同构，但做的是**替换**而不是叠加：空手蚁此刻既没有食物、
	# 也没有可用的 to_food 方向，唯一的正确动作就是沿来路回家补货。
	# 换成 to_home 信息素反而不对 —— 它此刻要的是「朝向巢穴」，而 to_home 场里的
	# 高浓度区是「出巢蚁刚走过的那一段」，两者的终点恰好相同但取向完全不同；
	# 在复杂地图上，跟着 to_home 走会把蚂蚁带向别人的（可能是不通的）出巢路线。
	if retreating:
		ph_force = Vector2.ZERO
		var rd2: Vector2 = _route_dir()
		if rd2 != Vector2.ZERO:
			ph_force = rd2 * retreat_strength
		# 兜底：没有路线记忆（未开启 / 路点已被吃光）时退回「朝巢穴的直线」。
		# 与 ant_homing_enabled 同一条路径 —— 复杂地图上它会被墙顶住，
		# 因此本机制**建议与 ant_route_memory_enabled 同时开启**。
		elif home_vector.length_squared() > 4.0:
			ph_force = home_vector.normalized() * retreat_strength

	return ph_force

## ①② 共用的融合规则：信息素没给出方向时由提示**完全接管**，否则只按 blend 轻度修正。
## 判据 length_squared() < 1.0（力长 < 1px）与原写法逐位等价 —— 抽出来只为消除两处
## 逐字重复，不改变任何浮点运算的数量与顺序（因此不消耗额外的随机数）。
func _merge_nav_hint(ph_force: Vector2, direction: Vector2, strength: float, blend: float) -> Vector2:
	var hint: Vector2 = direction * strength
	if ph_force.length_squared() < 1.0:
		return hint
	return ph_force + hint * blend

# 核心转向函数
func steer(desired_velocity: Vector2, max_accel: float, delta: float):
	var steering_force = desired_velocity - current_velocity
	var acceleration_vec = steering_force.normalized() * min(steering_force.length() * max_accel, max_accel)
	current_velocity += acceleration_vec * delta
	current_velocity = current_velocity.limit_length(game_config.ant_speed)

# 随机漫游系统
func handle_wander():
	# 【2026-09-24 修正】原为 Time.get_ticks_msec()/1000.0（真实秒）。wander 的换向周期
	# 语义是 ant_wander_max_duration **游戏秒**；用真实秒计时会让 4 倍速下每单位**游戏时间**内的
	# 换向次数变成 4 倍 ⇒ 随机游走更接近布朗运动、对走廊的偏离更快更大。改用本蚂蚁的游戏时钟。
	# 偏离态（规则⑤）期间不换向：那一整段必须是「刚抽中的那个方向」，
	# 否则 wander 一插手就把「完全随机选一个方向走」降级成「在随机方向附近小幅抖动」。
	if game_time < reorient_until:
		return
	var current_time = game_time

	if current_time > next_wander_time:
		next_wander_time = current_time + (randf() * (wander_max_duration - wander_max_duration / 3.0) + wander_max_duration / 3.0)
		wander_force = MathUtils.get_random_direction_near_reference(current_forward_dir) * wander_strength

## 附近是否存在「本帧可能撞到」的障碍物。
##
## 【设计说明 —— 这里取代了旧的 _near_boundary】
## 旧实现在这里比较蚂蚁与 map_bounds（由边界墙推导出的活动区），只在贴近地图四周时
## 才允许做射线，隐含假设是「障碍只存在于地图边框」。后果：地图内部一旦有墙，
## 射线避障（触角、前向检测、移动路径检测）在内部墙面上**整体失效** ——
## 不是漏检一处，而是蚂蚁站在墙前面也不会做任何检测，表现为被钉在墙上反复顶。
## 实测跑含内部墙的场景必须记得手动关掉那个剔除开关（基准脚本里的 wall=1），
## 否则数据是错的。
##
## 现在改为**按实际障碍物剔除**：obstacle_boxes 由 AntManager 在启动时扫描场景得到
## （所有 collision_layer 命中 obstacle_collision_mask 的碰撞形状的世界包围盒）。
## 与障碍物放在哪里无关，也不需要任何开关：
##   - 只有边框墙的地图：蚂蚁几乎总在所有盒子之外 ⇒ 跳过射线，性能与旧版持平；
##   - 内部有障碍的地图：靠近障碍即自动开始检测，直接可用。
##
## 兜底：若障碍表为空（未注入 / 场景里没有可量化的形状），返回 true = 总是做射线。
## 宁可慢一点，也不能让避障静默失效。
func _near_obstacle(dist: float) -> bool:
	if obstacle_boxes.is_empty():
		return true
	var p: Vector2 = global_position
	for box in obstacle_boxes:
		if (box as Rect2).grow(dist).has_point(p):
			return true
	return false

# 双触角避障系统（带持续时间）
func handle_avoidance():
	if not space_state:
		space_state = get_world_2d().direct_space_state

	# 【2026-09-24 修正】同 _physics_process 里的说明：真实钟会让 0.5 秒的避障力
	# 随倍速放大（4 倍速 = 2 游戏秒、无头基准 ≈ 5.5 游戏秒），并破坏实验可复现性。
	var current_time = game_time

	# 定时器过期才清零
	if current_time > avoid_reset_time:
		avoid_force = Vector2.ZERO
		last_hit_antenna = Antenna.NONE

	# 【性能】只有身边确实存在障碍物时才需要做射线查询。100 只蚂蚁每天数以千计的
	# 射线查询中，绝大多数在这道剔除后完全省掉；且剔除是按**实际障碍盒**做的，
	# 与障碍物放在地图的哪个位置无关（见 _near_obstacle）。
	if not _near_obstacle(antenna_range + body_radius):
		return

	# 双触角射线检测
	var antenna_angle_rad = deg_to_rad(antenna_angle)
	var left_dir = current_forward_dir.rotated(-antenna_angle_rad)
	var right_dir = current_forward_dir.rotated(antenna_angle_rad)

	var hit_left = false
	var hit_left_distance = INF
	var hit_right = false
	var hit_right_distance = INF

	# 触角前向偏移（约等于蚂蚁半个身长）
	var antenna_origin = position + current_forward_dir * antenna_forward_offset

	# 检测左触角
	var from = antenna_origin
	var to = from + left_dir * antenna_range
	var query = PhysicsRayQueryParameters2D.create(from, to)
	query.collision_mask = obstacle_collision_mask
	var result = space_state.intersect_ray(query)
	if result:
		hit_left = true
		hit_left_distance = (from - result.position).length()

	# 检测右触角
	to = from + right_dir * antenna_range
	query = PhysicsRayQueryParameters2D.create(from, to)
	query.collision_mask = obstacle_collision_mask
	result = space_state.intersect_ray(query)
	if result:
		hit_right = true
		hit_right_distance = (from - result.position).length()

	# 检测到碰撞时设置避障力并重置定时器
	if hit_left or hit_right:
		if hit_left and last_hit_antenna != Antenna.RIGHT and (not hit_right or hit_left_distance < hit_right_distance):
			# 左触角命中 → 向右转（Y-down 中右垂直 = Vector2(-y, x)）
			var perp_dir = Vector2(-current_forward_dir.y, current_forward_dir.x)
			avoid_force = perp_dir * avoid_strength
			last_hit_antenna = Antenna.LEFT
		if hit_right and last_hit_antenna != Antenna.LEFT and (not hit_left or hit_right_distance < hit_left_distance):
			# 右触角命中 → 向左转（Y-down 中左垂直 = Vector2(y, -x)）
			var perp_dir = Vector2(current_forward_dir.y, -current_forward_dir.x)
			avoid_force = perp_dir * avoid_strength
			last_hit_antenna = Antenna.RIGHT

		# 力持续 0.5 秒
		avoid_reset_time = current_time + 0.5
		# 同步覆盖随机力
		wander_force = avoid_force.normalized() * wander_strength

# 移动与碰撞处理（手动设置位置）
func move(delta: float):
	var forward_dir = current_velocity.normalized()
	var move_dst = current_velocity.length() * delta
	var desired_pos = position + current_velocity * delta

	if _near_obstacle(move_dst + body_radius * 0.5 + 2.0):
		# 前向检测射线：发现墙壁 → 触发掉头
		var detect_dist = move_dst + body_radius * 0.5
		var detect_query = PhysicsRayQueryParameters2D.create(position, position + forward_dir * detect_dist)
		detect_query.collision_mask = obstacle_collision_mask
		var detect_result = space_state.intersect_ray(detect_query)

		if detect_result:
			if not is_turning:
				start_turn(MathUtils.reflect_vector(forward_dir, detect_result.normal), 2.0)

		# 移动路径射线：只检查本帧实际移动是否会穿墙
		if move_dst > 0.001:
			var move_query = PhysicsRayQueryParameters2D.create(position, desired_pos)
			move_query.collision_mask = obstacle_collision_mask
			var move_result = space_state.intersect_ray(move_query)

			if move_result:
				# 更小的偏移量
				desired_pos = move_result.position + move_result.normal * 1.0
				# 衰减朝向墙壁的速度分量（15%），减少斜向撞墙时的抖动
				var wall_normal = move_result.normal
				var vel_into_wall = current_velocity.dot(wall_normal)
				if vel_into_wall < 0:
					current_velocity -= wall_normal * (vel_into_wall * 0.15)

	# ===== 硬边界兜底（重要）=====
	# 蚂蚁是直接改 position 的、身上没有碰撞体，全靠上面的射线检测把自己挡在墙内。
	# 而射线检测存在漏检的边界情形（射线起点已贴在墙面上、单帧位移偏大等），
	# 一旦漏检一次，蚂蚁就会飞到墙外，而墙外的射线再也打不到墙 → 永远回不来。
	# 这里加一道纯数学的兜底：越界就夹回来并反转法向速度，与射线逻辑互相独立。
	if map_bounds.size.x > 0.0 and map_bounds.size.y > 0.0:
		var lo: Vector2 = map_bounds.position
		var hi: Vector2 = map_bounds.end
		if desired_pos.x < lo.x:
			desired_pos.x = lo.x
			if current_velocity.x < 0.0:
				current_velocity.x = -current_velocity.x * 0.5
		elif desired_pos.x > hi.x:
			desired_pos.x = hi.x
			if current_velocity.x > 0.0:
				current_velocity.x = -current_velocity.x * 0.5
		if desired_pos.y < lo.y:
			desired_pos.y = lo.y
			if current_velocity.y < 0.0:
				current_velocity.y = -current_velocity.y * 0.5
		elif desired_pos.y > hi.y:
			desired_pos.y = hi.y
			if current_velocity.y > 0.0:
				current_velocity.y = -current_velocity.y * 0.5

	# 归巢矢量积分：减去本帧位移（累计后即为「出发点 − 当前位置」）。
	# 必须在赋 position 之前算，且要用夹取之后的 desired_pos —— 这样撞墙被拦下的
	# 位移也如实计入，蚂蚁不会因为撞墙而误判自己离家多远。
	home_vector -= desired_pos - position

	position = desired_pos  # 手动设置位置，不用 move_and_collide

# 撞墙转向系统
func start_turn(return_dir: Vector2, random_strength: float = 0.2):
	is_turning = true
	# 【2026-09-24 修正】改用游戏时钟，见 _physics_process 中的说明。
	turn_end_time = game_time + 1.5
	var perp_axis = Vector2(-return_dir.y, return_dir.x)
	turn_force = return_dir + perp_axis * (randf() - 0.5) * 2.0 * random_strength

# ===== 返程路线记忆（路径积分，见 game_config.ant_route_memory_enabled）=====
## 去程记录：每走 route_spacing px 把当前位置压入路点串（上限 route_max_points）。
## 只在觅食中记录 —— 返程蚁记的是回家的路，把它记进来会让记忆里混入一段「回家的路」。
## 「储备耗尽返巢」态同样不记录：它走的也是回家的路，记进去会把来路串的尾部污染成
## 一段「回巢段」，下次沿它回退时会先把蚂蚁往巢穴方向带偏。
func _update_route_memory() -> void:
	if not route_memory_on:
		return
	if current_task != AntTask.SEEKING_FOOD or retreating:
		return
	if route_points.is_empty():
		route_last = global_position
		route_points.append(global_position)
		return
	if route_points.size() >= route_max_points:
		return
	if global_position.distance_to(route_last) >= route_spacing:
		route_last = global_position
		route_points.append(global_position)

## 返程目标方向：朝当前路点，抵达则游标后退。返回单位向量；无可用记忆时返回 ZERO。
## 必须用 while 一次退完所有「已在 reach 内」的路点，否则蚂蚁会在两个相邻路点间拉锯
## （抵达 A → 退到 B → B 也在 reach 内但要等下一帧才退 ⇒ 在 A、B 之间来回摆）。
func _route_dir() -> Vector2:
	if not route_memory_on:
		return Vector2.ZERO
	# 「储备耗尽返巢」态也吃同一套路点串 —— 它就是要沿来路退回巢穴。
	if current_task != AntTask.RETURNING_HOME and not retreating:
		return Vector2.ZERO
	if route_cursor < 0 or route_cursor >= route_points.size():
		return Vector2.ZERO
	var pos: Vector2 = global_position
	while route_cursor >= 0 and pos.distance_to(route_points[route_cursor]) < route_reach:
		route_cursor -= 1
	if route_cursor < 0:
		return Vector2.ZERO
	var d: Vector2 = route_points[route_cursor] - pos
	if d.length_squared() < 1.0:
		return Vector2.ZERO
	return d.normalized()

# ===== 信息素沉积 =====
# 交叉型沉积：蚂蚁沉积"反向"信息素——释放的是别人需要的信息，不是自己需要的。
#   SEEKING_FOOD → 沉积 to_home（帮返巢蚁找到回家的路）
#   RETURNING_HOME → 沉积 to_food（帮觅食蚁找到去食物的路）
func _drop_pheromone() -> void:
	if not world_grid:
		return
	# 【储备耗尽返巢】空手蚁走的是「回家的路」，一律不投放（理由见 game_config 该参数）。
	if retreating:
		return
	# Δτ = Q/L 模式（pheromone_leg_quota > 0）：只记账，落笔推迟到趟末由
	# _flush_leg_quota() 统一结算。注意这里刻意不检查 ph_strength —— 该模式的
	# 长度选择来自「总量摊薄」，与储量无关；于是也不会出现方式一那种
	# 「储量耗尽 ⇒ 永久干涸」的病态（迷宫地图上实测 85%~97% 干涸）。
	#
	# 【方案 C】pheromone_leg_continuous = true 时改为「预付 + 修正」：
	# 先照常连续沉积一笔（保证轨迹边走边连续长出来），同时把这一笔计入 leg_prepaid；
	# 趟末 _flush_leg_quota() 再把总量补/削到 Q。预付速率是常数，不会耗尽。
	if game_config.pheromone_leg_quota > 0.0:
		if game_config.pheromone_leg_continuous and ph_strength > 0.0:
			_deposit_now(ph_strength)
			leg_prepaid += ph_strength
		if leg_points.size() < game_config.pheromone_leg_buffer_max:
			leg_points.append(world_grid.world_to_grid(global_position))
		return
	if ph_strength <= 0.0:
		return
	_deposit_now(ph_strength)

## 按当前任务决定沉积通道，再投一笔。抽出来是为了让「连续沉积」与「趟末结算」
## 共用同一套通道选择逻辑（交叉沉积：觅食蚁投 to_home、返巢蚁投 to_food）。
func _deposit_now(amount: float) -> void:
	var gpos: Vector2i = world_grid.world_to_grid(global_position)
	if current_task == AntTask.SEEKING_FOOD:
		world_grid.add_pheromone(WorldGrid.Channel.TO_HOME, gpos.x, gpos.y, amount)
	else:
		world_grid.add_pheromone(WorldGrid.Channel.TO_FOOD, gpos.x, gpos.y, amount)

# ===== 沉积方式二：一趟走完，把路径摊成 Q/L =====
# 这就是经典 ACO 的 Δτ = Q/L：每点投「配额 / 点数」⇒ 单位长度沉积 ∝ 1/L，
# 而 L 是蚂蚁自己走过的实测路程（不是地图的几何量，也不是任何先验）。
# 【调用时机】必须在 current_task 被改写**之前**调用 —— 沉积通道取决于本趟的任务
# （SEEKING_FOOD 沉积 to_home、RETURNING_HOME 沉积 to_food），改完就取错通道了。
func _flush_leg_quota() -> void:
	if game_config.pheromone_leg_quota <= 0.0 or not world_grid:
		leg_points.clear()
		leg_prepaid = 0.0
		return
	var n: int = leg_points.size()
	if n == 0:
		leg_prepaid = 0.0
		return
	var q: float = game_config.pheromone_leg_quota
	var channel: int = WorldGrid.Channel.TO_FOOD
	if current_task == AntTask.SEEKING_FOOD:
		channel = WorldGrid.Channel.TO_HOME
	if game_config.pheromone_leg_continuous:
		# 【方案 C】总量里已经有 leg_prepaid 是行进中连续投掉的，这里只补差额：
		#   per = (Q − 已投) / 点数，**可为负**（这趟走得太远 ⇒ 把已经铺浓的削薄）。
		# 最终本趟总量恒为 Q ⇒ 单位长度沉积 ∝ 1/L ⇒ 与经典 ACO 的 Δτ = Q/L 完全等价，
		# 而轨迹仍然是边走边连续长出来的。
		var per_c: float = (q - leg_prepaid) / float(n)
		for i3 in n:
			var pc: Vector2i = leg_points[i3]
			world_grid.add_pheromone(channel, pc.x, pc.y, per_c)
		leg_points.clear()
		leg_prepaid = 0.0
		return
	if game_config.pheromone_leg_profile == 1:
		# 线性递减形状：权重 w_i = 1 - i/n，归一化后总面积仍恒等于 Q
		# ⇒ 只改变沿路径的分布，不携带长度信息，不干扰长度选择。
		var wsum: float = 0.0
		for i in n:
			wsum += 1.0 - float(i) / float(n)
		if wsum <= 0.0:
			leg_points.clear()
			return
		for i in n:
			var pt: Vector2i = leg_points[i]
			world_grid.add_pheromone(channel, pt.x, pt.y, q * (1.0 - float(i) / float(n)) / wsum)
	else:
		var per: float = q / float(n)
		for i in n:
			var pt2: Vector2i = leg_points[i]
			world_grid.add_pheromone(channel, pt2.x, pt2.y, per)
	leg_points.clear()

# ===== 信息素感知（计算转向力） =====
# 交叉型感知：蚂蚁查询"目标方向"的信息素场（而非自己沉积的那种）
#   SEEKING_FOOD → 查询 to_food（"去食物的路在哪？"）
#   RETURNING_HOME → 查询 to_home（"回家的路在哪？"）
func _calc_pheromone_force() -> Vector2:
	if not world_grid:
		return Vector2.ZERO
	# 觅食蚁查 to_food、返巢蚁查 to_home（交叉沉积/交叉感知闭环）。
	var ch: int = WorldGrid.Channel.TO_FOOD
	if current_task != AntTask.SEEKING_FOOD:
		ch = WorldGrid.Channel.TO_HOME
	var target = null  # Vector2 或 null
	if ph_selection_mode == 1:
		# 规则④：在**当前航向两侧 ±spread** 内取 candidates 个候选方向，
		# 每个方向在 look_ahead 处探测邻域 Σv²，乘直行先验后**按权重抽一个**。
		# 结构性保证：航向偏差不超过 ±spread（默认 90°），不存在抽到反方向的可能。
		target = world_grid.pick_heading_target(
			ch, global_position, current_forward_dir,
			ph_choice_candidates, ph_choice_spread_rad,
			ph_choice_look_ahead, ph_choice_probe_radius, ph_heading_prior)
	else:
		# 旧行为（2026-09-21 版）：加权质心，确定性。
		target = world_grid.get_weighted_midpoint(
			ch, global_position, ph_scan_radius, current_forward_dir)

	if target == null:
		return Vector2.ZERO  # 附近无信号（或信号场无梯度），不施加力

	var offset: Vector2 = target - global_position
	# 退化保护：质心离自身太近时方向不可靠（噪声），此时不施力。
	# 旧版会对这种退化质心施加满强度(50)的随机方向力，是「原地绕小圈」的来源之一。
	if offset.length_squared() < 4.0:
		return Vector2.ZERO
	return offset.normalized() * game_config.pheromone_steering_strength

# ===== 任务切换检测 =====
# 食物检测：物理形状查询（intersect_shape）判断蚂蚁**身体**（半径 = body_radius 的圆）
#   有没有压到某个食物方块。
#   ⚠️ 原来是「蚂蚁中心的一个点」（intersect_point）。食物是 2×2px 的方块、间距 3px，
#   整堆覆盖率只有 44.6% ⇒ 蚂蚁中心撞进方块之间的缝隙时判定会连续多帧打空；而当时
#   直飞力又一直把它往堆心推，于是它「穿过缝隙一路滑到堆心」才停下。视觉上更直观：
#   蚂蚁贴图约 28×34px，明明压在颗粒上却什么也没发生，看起来就像「周围的小块它根本看不见」。
# 【性能】先做一次包围盒过滤：食物群只占地图很小一块，蚂蚁绝大多数时间都远在包围盒外，
# 直接用矩形比较就能跳过每秒数万次的物理查询。
# 巢穴检测：距离到巢穴中心 + 圆半径（nest_radius）。
# 【食物搬运】命中食物后是否把那一粒**真的删掉**由 game_config.food_carry_enabled 决定
# （默认关闭，见该参数说明；隐藏调试菜单里可按 H 打开）。
func _check_task_switch() -> void:
	# 【储备耗尽自动返巢】空手返巢中的蚂蚁踩到巢穴 → 补满储备、重新出发。
	# 必须放在最前面：下面的觅食分支在「蚂蚁不在食物包围盒内」时会直接 return，
	# 而返巢中的蚂蚁几乎总是远离食物群 ⇒ 那个 return 会把这里的复位吞掉，
	# 于是这只蚂蚁会永远卡在 retreating 态（回家的路上再不投任何信息素），
	# 也就永远等不到「储备从巢穴重新起笔」这个本机制的全部收益。
	if retreating and global_position.distance_to(nest_global_position) < nest_radius:
		retreating = false
		current_task = AntTask.SEEKING_FOOD
		_ph_reset_after_switch()
		_reset_home_vector()
		is_turning = false
		current_velocity = _nest_departure_velocity()
		return

	# 【食物已被搬空 ⇒ 「到了食物所在地却发现是空的」这只蚂蚁空手返巢】
	# 现象（用户实测）：把整堆食物搬空后，蚂蚁会一直留在原来那个圆形区域里打转，
	# 两种信息素都散尽了也出不来。
	# 成因有两条，缺一不可：
#   ① 堆外 180px 环带里的「食物直飞」仍指着**空堆的圆心**，把想离开的蚂蚁往回拽；
#      ⇒ 已修掉：现在食物侧唯一的力源是「最近的那一粒」，而 _food_attraction_target()
#        在一粒不剩时会由 FoodManager.nearest_food_position() 直接返回 INF（`_remaining <= 0`），
#        等价于当初那条 `remaining_food() == 0` 的早退（详见 _food_attraction_target 的说明）。
	#   ② 堆内没有任何力源（信息素也早已散尽），蚂蚁只能在原地漫游，走不掉。
	#      ⇒ 由下面这一段处理：把「已经走到食物所在地、却发现是空的」交给既有的
	#        **空手返巢**机制（retreating = true）。
	# 【为什么复用 retreating，而不是为它新写一套状态】
	#   它已经具备全部所需语义：沿来路记忆回家（_apply_navigation_hints ③）、
	#   到家补满储备再出发（_check_task_switch 开头那一段）。而且——关键——「空手蚁一律不投放
	#   信息素」（_drop_pheromone）正好避免一个新病态：在一条**通往空地**的路上持续强化
#   to_food 轨迹。轨迹不再被无意义地续命 ⇒ 它会自然衰减 ⇒ 后来的蚂蚁失去指引、
#   回到「没有信息素可跟」的探索态 —— 这正是「恢复为开局的寻找食物状态」。
#   配套的最后一环在 _nest_departure_velocity()：记忆点失效后出巢**不再给任何方向**
#   （径向向外、随后交给漫游与信息素），否则罗盘仍指着那个空方位，蚁群会沿固定航线往返通勤。
	# 【为什么门槛写成 remaining_food()==0】只有整堆搬空才算「没有食物」；
	#   堆里被挖出小洞时蚂蚁仍然应该继续在堆里找（否则会误判成空手返巢）。
	#   ⚠️ 因此搬运关闭（默认）时本段永不进入 ⇒ 行为与历史逐位一致。
	# 【2026-09-28：判据由「距堆心」改为「距**个体记忆点**」】
	# 原写法是 `distance_to(food_global_position) < direct_detect_radius`，有两个问题：
	#   ① 它又是以「整堆圆心」为锚 —— 而堆心这个量本身已随「玩家手动投食」的需求被删除；
	#   ② 更本质：它**不区分蚂蚁** —— 任何一只走到旧堆附近的蚂蚁都会触发空手返巢，
	#      哪怕它从没去过那里（连"看见"都不需要），同属上帝视角。
	# 改成记忆点后，只有**真的去过那里**的蚂蚁会触发，语义也更自然：
	# 「我上次在这里取到过食物，现在这里空了 ⇒ 空手回家」。
	# 触发时顺手**遗忘**这个记忆点：下次出巢就没有指引了 ⇒ 回到开局的探索态。
	# ⚠️ 顺序：`remaining_food()` 是 O(1) 整数比较，放在距离判定之前 ——
	#    搬运关闭（默认）时它恒为假，本段零开销，行为与历史逐位一致。
	if current_task == AntTask.SEEKING_FOOD and not retreating \
			and food_manager != null and food_manager.remaining_food() <= 0 \
			and _food_memory.is_finite() \
			and global_position.distance_squared_to(_food_memory) \
					< direct_detect_radius * direct_detect_radius:
		retreating = true
		_food_memory = Vector2.INF      # 遗忘：那个地方已经没有食物了
		route_cursor = route_points.size() - 1
		_cached_ph_force = Vector2.ZERO
		is_turning = false
		return

	# 觅食蚂蚁碰到食物方块 → 切换为返巢
	if current_task == AntTask.SEEKING_FOOD and space_state:
		if food_bounds.size.x > 0.0 and food_bounds.size.y > 0.0 \
				and not _inside_food_bounds():
			return
		var food_query := PhysicsShapeQueryParameters2D.new()
		food_query.shape = _food_pickup_shape
		food_query.transform = Transform2D(0.0, global_position)
		food_query.collision_mask = food_collision_mask
		food_query.collide_with_bodies = true
		food_query.collide_with_areas = false
		# ⚠️ max_results 是 intersect_shape() 的**第二个实参**，不是查询对象的属性
		#（写成 food_query.max_results 会在运行时每帧报 Invalid assignment）。
		# 半径 4px 的圆最多同时压到 5~6 粒（方块 2×2px、间距 3px）⇒ 取 8 个足够。
		var food_result = space_state.intersect_shape(food_query, 8)
		if food_result.size() > 0:
			# 【食物搬运】开启时把这一粒食物**真的从场景里删掉**（见 game_config.food_carry_enabled）：
			# queue_free() 会把 Food 节点连同它的 CollisionShape2D 与 ColorRect 一并移除，
			# 于是它既不再被渲染、也不再被任何食物查询命中 —— 不是纯渲染层隐藏，
			# 看上去就像被这只蚂蚁搬走了（FoodManager 子节点数与左上角「食物数量」同步下降）。
			# ⚠️ 必须走 FoodManager.take_food()，不能自己 queue_free —— 它还要清掉
			# 「食物占用位图」里那一格，否则后来的蚂蚁会朝一个已被搬空的格子跑（幽灵格）。
			# 关闭时不删任何东西（只切换任务）⇒ 食物总数恒定不变。
			# 【注意】这段删除判断写在任何 randf() 之外，不消耗随机数。
			if game_config.food_carry_enabled:
				var hit_food: Node2D = _nearest_food(food_result)
				if hit_food != null:
					if food_manager != null:
						food_manager.take_food(hit_food)
					else:
						hit_food.queue_free()
			# 【个体食物记忆】记下「我自己是在哪里取到这粒食物的」，供下次出巢导航
			# （见 _nest_departure_velocity）。与「是否真的把食物搬走」（food_carry_enabled）
			# 无关 ⇒ 刻意写在那段 if **之外**，搬运关闭时这条记忆照常产生，
			# 从而保证 carry=0（默认）与 carry=1 两条路径的记忆语义一致。
			# 取蚂蚁自身坐标而不是粒的坐标：这就是它实际站到的位置（堆缘），语义上即
			# 「我在这里找到了食物」；同时 carry=0 时不必额外去取 hit_food（那条路径不变）。
			_food_memory = global_position
			_flush_leg_quota()   # 本趟（去程）走完：把路径摊成 Q/L 后再切任务
			current_task = AntTask.RETURNING_HOME
			_ph_reset_after_switch()
			# 调头：反转速度，让蚂蚁沿原路返回，从而把 to_food 信号强化在原路上
			is_turning = false
			if current_velocity.length_squared() > 0.0001:
				current_velocity *= -1
			else:
				current_velocity = -current_forward_dir * game_config.ant_speed
			return

	# 返巢蚂蚁踩到巢穴 → 切换为觅食
	var dist_to_nest = global_position.distance_to(nest_global_position)
	if dist_to_nest < nest_radius and current_task == AntTask.RETURNING_HOME:
		_flush_leg_quota()   # 本趟（回程）走完：把路径摊成 Q/L 后再切任务
		current_task = AntTask.SEEKING_FOOD
		_ph_reset_after_switch()
		_reset_home_vector()
		is_turning = false
		current_velocity = _nest_departure_velocity()

## 蚂蚁是否落在「那一堆食物」占的那块区域（食物群包围盒）之内。
## 用途只剩一个：**拾取查询前的快速过滤**（不在包围盒里就不可能碰到食物）。
## ⚠️ 2026-09-27 之前它还有一个用途 ——「决定食物吸引取最近一粒还是整堆圆心」；
##    随着「整堆吸引力」被删除（见 _food_attraction_target），这个用途已不存在。
## 注意 food_bounds 未初始化时是空矩形，has_point 恒为 false（= 视作「不在堆内」），
## 那时拾取查询前的过滤会直接 return，所以「包围盒没就绪」的后果是「碰不到食物」而不是算错。
func _inside_food_bounds() -> bool:
	return food_bounds.has_point(global_position)

## 觅食蚁**是否可能**感知到某粒食物 —— 纯门控（用来省掉必然落空的查找），不是吸引逻辑本身。
## 判据 = 「食物群的包围盒按感知半径外扩」之后是否包含自己。
## 【为什么不用「距 food_global_position < direct_detect_radius」】那是以**堆心**为锚的写法；
## 一旦玩家把食物投到别处（或将来出现第二堆），堆心就不再是食物所在之处，门控会静默失效。
## 外扩包围盒的写法与「堆在哪」无关，只要 food_bounds 被正确维护即可。
## 【空矩形退化】food_bounds 未就绪时返回 false ⇒ 不施食物直飞力（而不是误判成"在范围内"）。
func _may_sense_food() -> bool:
	if food_manager == null:
		return false
	if food_bounds.size.x <= 0.0 or food_bounds.size.y <= 0.0:
		return false
	return food_bounds.grow(food_sense_radius).has_point(global_position)

## 觅食蚁的「食物吸引」目标点 —— **只有一个来源：离自己最近的那一粒食物**。
## 返回 Vector2.INF 表示「此刻不给方向」。
##
## 【2026-09-27 第三次修正：整条「整堆圆心」分支被删除】
##   此前这里是两级的：堆内 → 最近的一粒；堆外 → food_global_position（整堆圆心粗定位）。
##   这一版把粗定位整条删掉，理由见 game_config.ant_food_sense_radius：
##     ① 用户的要求是「不再给食物堆整体设置吸引力，而是给每个食物颗粒设置吸引力」——
##        只要还留着「朝堆心」这条分支，食物堆就仍然拥有一个**整体**引力源；
##     ② 以后要加「玩家手动投放食物」，食物可以在任意位置 ⇒ 「整堆圆心」这个量本身会失去意义。
## 【找不到食物时为什么不退回堆心】不施力时信息素力照常生效、蚂蚁会被带走；一旦退回「朝堆心」，
## 它就又被按住那个（可能已被搬空的）圆心 —— 那正是本次要消掉的现象（用户实测的"困在圆里"）。
## 【食物一颗不剩时】nearest_food_position 内部会因 `_remaining <= 0` 直接返回 INF
##   ⇒ 与 2026-09-27 第三次修正前的那条 `remaining_food() <= 0` 早退**完全等价**，
##   因此「搬空后不再有任何食物方向」这条行为被原样保留（不必再单独写一遍）。
## 【代价】nearest_food_position 是纯整数位图查找；站在堆里通常几次比较就命中，
## 「附近确实没有食物」这条最坏路径由 FoodManager 的粗层位图 + 剪枝压下来
## （见 FoodManager.nearest_food_position 的说明）。
func _food_attraction_target() -> Vector2:
	if food_manager == null:
		# 数据源缺失 ⇒ 不施力。**绝不**退回 food_global_position：
		# 那会让「食物堆整体吸引力」在缺数据时悄悄复活，正好是本次要删掉的东西。
		return Vector2.INF
	return food_manager.nearest_food_position(global_position, food_sense_radius)

## 从 intersect_shape 的结果里挑出**离自己最近**的那一粒食物。
## 【为什么不能直接取 food_result[0]】查询返回的是一个 4px 半径的圆压到的**所有**方块，
## 顺序不保证按距离；如果取第 0 个，视觉上就会出现「消失的是旁边那一颗，而不是蚂蚁身下这一颗」。
## 【为什么跳过已排队删除的】同一帧内多只蚂蚁会各自查到同一粒方块（queue_free 要到帧末才真正
## 移除）⇒ 不跳过的话，后面那只蚂蚁会去「搬」一粒其实已经被别人搬走的食物。
func _nearest_food(hits: Array) -> Node2D:
	var best: Node2D = null
	var best_d: float = INF
	for h in hits:
		var n: Node2D = h.get("collider") as Node2D
		if n == null or not is_instance_valid(n) or n.is_queued_for_deletion():
			continue
		var d: float = global_position.distance_squared_to(n.global_position)
		if d < best_d:
			best_d = d
			best = n
	return best

## 「回到巢穴、切回觅食」那一刻的初速度。
## `ant_depart_toward_food = true`（默认）→ 朝**个体记忆中的取食点**出发；
## 否则沿用旧行为「原路掉头」。两处调用点（储备耗尽返巢到达 / 正常返巢到达）共用本函数，
## 保证两者行为一致。根因论证与实测数据见 `game_config.ant_depart_toward_food`。
##
## 【2026-09-28：罗盘来源由「全局最近的那一粒」改为「**这只蚂蚁自己的记忆点**」】
## 前两版的锚点依次是「食物堆圆心」→「全局最近的那一粒」，两者都仍是**全局查询**：
##   · 堆心是几何量，任何蚂蚁在任何时刻都知道它；
##   · 「全局最近的那一粒」更彻底 —— 巢(300,200) 与堆心(2000,1000) 相距 **1878px**，
##     是食物感知半径(100px)的 19 倍，等于让蚂蚁**坐在巢里就知道 1800px 外有食物**。
## 单堆时看不出问题（全体都去同一堆），但用户要加「玩家手动投放食物」⇒ 一旦出现第二处食物，
## 全群会**同时改道**奔向更近的那一堆 —— 那是把答案直接喂给蚂蚁，而不是让它自己发现。
## 现在改为读 `_food_memory`（个体记忆，见该变量说明）：信息**只来自这只蚂蚁自身的经历**。
##
## 【记忆点失效时怎么办】出巢前验证一次「那个地方**现在**还有食物吗」（每趟最多一次查询）：
## 记忆点所在的那一堆可能已被搬空、或玩家把食物移走。验证不通过就**遗忘**并转入下面的
## 「无指引」分支 —— 这正是用户要的「到地方发现没有食物 ⇒ 回巢 ⇒ 出巢随机漫游」。
##
## 【无记忆 / 记忆刚失效时的出巢方向】朝**离开巢心的方向**（径向向外）：
##   · 不消耗 `randf()` —— 本分支的随机性全部由 wander 与信息素提供。否则「有没有记忆」
##     本身就会改变随机数流，凭空多出一个混沌源，让固定种子对照失去可比性；
##   · 方向无偏置：蚂蚁在巢内的落点是均匀分布的，径向向外天然覆盖 360°；
##   · 与信息素场不冲突：本函数只设**初速度**，之后每帧的转向力照常由
##     wander + ph_force + direct_force 合成 ⇒ 巢附近若已有 to_food 轨迹，蚂蚁会自己跟上去。
##
## ⚠️ 两条门控（搬运关闭即 `remaining_food() > 0`、以及「有无记忆」）都**不消耗随机数**
##    ⇒ 默认设置下本函数的 `randf()` 消耗次数与历史**同为 0 次**。
func _nest_departure_velocity() -> Vector2:
	if game_config.ant_depart_toward_food and food_manager != null:
		if _food_memory.is_finite():
			# 出巢前验证记忆点：走逐颗粒查找（不是堆心）⇒ 与「逐颗粒吸引」同一套口径。
			# 半径复用 direct_detect_radius —— 与空手返巢判定用同一个半径，语义一致：
			# 「那个地方还能"看见"食物 ⇒ 记忆有效」。
			var still_there: bool = food_manager.remaining_food() > 0 \
					and food_manager.nearest_food_position(_food_memory, direct_detect_radius).is_finite()
			if still_there:
				var to_food: Vector2 = _food_memory - global_position
				# 退化保护：巢与记忆点几乎重合时方向不可靠，退回下面的「无指引」分支。
				if to_food.length_squared() > 1.0:
					return to_food.normalized() * game_config.ant_speed
			_food_memory = Vector2.INF      # 遗忘：那里已经没有食物了
		# 无个体记忆（从未取到过食物 / 记忆刚被遗忘）⇒ 没有任何指引：径向向外。
		# 【为什么不在这里抽随机方向】见上面「不消耗 randf()」那条 —— 随机性由 wander 提供。
		var out_dir: Vector2 = global_position - nest_global_position
		if out_dir.length_squared() > 1.0:
			return out_dir.normalized() * game_config.ant_speed
		# 极端退化（蚂蚁恰好落在巢心）：交给转向力，由 wander 决定方向。
		# ⚠️ 初速度为 0 是安全的：_physics_process 末尾写 current_forward_dir 之前有
		#    `current_velocity.length_squared() > 0.0001` 守卫，不会把单位向量写成 (0,0)。
		return Vector2.ZERO
	# ---- 旧行为（ant_depart_toward_food = false）：原路掉头 ----
	if current_velocity.length_squared() > 0.0001:
		return -current_velocity
	return -current_forward_dir * game_config.ant_speed

# 任务切换后重置信息素状态
func _ph_reset_after_switch() -> void:
	ph_strength = game_config.pheromone_initial_strength
	ph_scan_radius = game_config.pheromone_scan_radius_min
	ph_drop_timer = game_config.pheromone_drop_interval       # 立即触发下一次沉积
	ph_force_update_timer = game_config.pheromone_direction_update_interval
	_cached_ph_force = Vector2.ZERO
	# 已经抵达端点（食物/巢穴）了，偏离态就此结束，立刻恢复跟随行为；
	# 否则会出现「刚碰到食物就带着偏离状态往回走」的空窗。
	reorient_until = -1.0
	# 新的一趟开始：账本清空（上一趟已在 _flush_leg_quota() 里摊掉并清空，
	# 这里再清一次是为了兜住「偏离中被强制切换」等未走 _flush 的路径）。
	leg_points.clear()
	leg_prepaid = 0.0
	# 储备耗尽返巢：新的一趟开始（可能来自「回到巢穴补满」或「返巢途中意外捡到食物」），
	# 里程表与返巢态一并复位。
	retreating = false
	trip_distance = 0.0
	# 路线记忆：切到返程 → 冻结去程记忆、游标指向末尾（从那里开始往回退）；
	# 切回觅食（已到家）→ 清空，开始记录新的一趟。
	# 注意本函数在赋 new task 之后被调用，所以这里读到的已是新任务。
	if route_memory_on:
		if current_task == AntTask.RETURNING_HOME:
			route_cursor = route_points.size() - 1
		else:
			route_points.clear()
			route_cursor = -1
			route_last = global_position
