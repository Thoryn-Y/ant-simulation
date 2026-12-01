extends Node2D
class_name WorldGrid

# =============================================================================
# WorldGrid —— 双通道信息素场 + 可视化
#
# 【为什么重写】
# 实测（100 只蚂蚁 / 2560×1600 地图 / 4 倍速）：信息素感知占单核心 CPU 的 84%。
# 旧实现的两个致命开销：
#   1. 场数据用 Dictionary + "x,y" 字符串键。每一次采样都要
#      `"%d,%d" % [x,y]` 现造一个 String，再做哈希查找；
#      半径 100px 时一次扫描要 41×41 = 1681 次字符串分配。
#   2. 网格数据无索引，衰减/清理/绘制都要遍历整个字典并 `key.split(",")` 解析坐标。
#
# 【本版做法】
#   1. 场 = 扁平数组（索引 = gy * _gw + gx），整数索引，零字符串分配。
#   2. 维护「活跃格子索引表」：衰减 / 绘制 / 清理只遍历有值的格子。
#   3. 沉积改为「软核」（半径若干格、三角衰减），轨迹是连续宽带而不是孤立点阵。
#      —— 这是长路径能被蚂蚁「看见」的前提（旧版每 21px 只写 1 个 5px 格子，
#         点阵之间是 16px 的空洞，质心感知会在这堆孤立点之间跳变）。
#   4. 感知用「预计算盘形偏移表」（按半径分桶缓存），热循环里只做整数加法和数组读取，
#      不再逐格算世界坐标 / 距离 / normalized / 点积。
#   5. 衰减改为乘法衰减（指数）：稳态浓度 ∝ 当地沉积通量，
#      于是「常走的路径」与「偶尔路过的空地」之间自然形成数量级对比度。
#      旧版是加法衰减 + “已有格子只加 25%”的规则，任何被走过若干次的格子都会顶到
#      硬上限 500，全场饱和 → 没有梯度；而饱和区域的加权质心会退化到蚂蚁自己身上，
#      方向变成噪声（这是「蚂蚁绕小圈」的直接来源之一）。
#   6. 感知加了「质心退化保护」：质心离蚂蚁太近时视为无信号，不施力。
# =============================================================================

## 两个信息素通道
## TO_HOME: SEEKING_FOOD 蚂蚁投放，RETURNING_HOME 蚂蚁跟随（巢穴附近最强）
## TO_FOOD: RETURNING_HOME 蚂蚁投放，SEEKING_FOOD 蚂蚁跟随（食物附近最强）
enum Channel { TO_HOME = 0, TO_FOOD = 1 }

# ============================== 常量 ==============================
const GRID_CELL_SIZE: int = 5          # 网格边长（像素）。与感知/沉积的空间分辨率一致
const GRID_LINE_SPACING: int = 20      # 辅助网格线的绘制间距（与 GRID_CELL_SIZE 解耦）
const HALF_CELL: float = 2.5           # = GRID_CELL_SIZE / 2.0
const GRID_MARGIN_CELLS: int = 8       # 网格比视口外扩的格子数（防止坐标越界）
const DISC_RADIUS_STEP: float = 5.0    # 盘形采样表的半径量化步长（px），使表可被分桶缓存
## 衰减周期（游戏秒）。乘法衰减是「指数解」的形式 v *= (1-λ·dt)，
## 因此把 dt 拉长与逐步衰减在数学上等价（λ=0.03、dt=0.5 时每步误差 ~1e-4，累积 <1%），
## 但调用次数成比例下降，而每次调用的成本正比于活跃格子数 —— 是纯粹的省时。
## 0.5 的额外好处：活跃格子表在两次衰减之间更稳定，遍历时缓存命中更好。
## 注意不要为了省 CPU 把它改成「按真实秒」计时，否则不同倍速下信息素寿命会不一致。
const DECAY_INTERVAL: float = 0.5      # 衰减周期（游戏秒）
## 可视化刷新周期（真实毫秒，不随倍速变化）。该值决定「信息素覆盖层的刷新频率」，
## 而每次刷新的成本正比于被绘制的格子数（每格一次 draw_rect），是调试期的大项开销。
## 250ms = 4 次/秒已足够平滑（人眼对这类背景场的刷新率不敏感）；调到 500 会变成
## 2 次/秒、可能看出跳动；若仍觉得卡，可把 pheromone_display_stride 调成 3
## （方块数降到约 1/2.25，代价是覆盖层更粗糙）。
const REDRAW_INTERVAL_MS: int = 250    # 可视化刷新周期（真实毫秒，不随倍速变化）
const CONE_HALF_ANGLE: float = 2.0943951  # 前方扇形半角 120°（等价于旧版 dot > -0.5）

@export var game_config: GameConfig

# ============================== 场数据 ==============================
# 扁平数组：索引 idx = gy * _gw + gx。用普通 Array（引用语义，
# 直接用 _f_home[idx] 赋值，避免 PackedFloat32Array 的写时复制陷阱）。
var _f_home: Array = []
var _f_food: Array = []

# 活跃格子索引表：只包含当前值 > 0 的格子。不变量：值归零的同时从表中移除。
var _a_home: Array = []
var _a_food: Array = []

var _gw: int = 0            # 网格宽（格）
var _gh: int = 0            # 网格高（格）
var _n_cells: int = 0

## 场覆盖的世界区域。由外部（main_ui.gd）用「边界墙推导出的地图内部区域」设置；
## 未设置时退回视口尺寸。注意：视口尺寸随窗口/拉伸设置变化，headless 下甚至可能
## 与实际墙体不符，所以优先用外部传入的地图区域。
var world_bounds: Rect2 = Rect2()

# ============================== 采样偏移表（按半径分桶缓存） ==============================
var _disc_dx_cache: Array = []   # bucket -> PackedInt32Array
var _disc_dy_cache: Array = []
var _disc_ang_cache: Array = []  # bucket -> PackedFloat32Array（偏移方向的弧度）
## bucket -> PackedInt32Array：预乘网格宽度的**扁平偏移**（flat[k] = dy[k]*gw + dx[k]）。
## 只在 pick_heading_target 的探针内层循环里用；见 _disc_flat_for()。
var _disc_flat_cache: Array = []
var _disc_flat_gw: int = -1      # 表是按哪个网格宽度预乘的（网格尺寸变了必须重建）

# ============================== 沉积核 ==============================
var _ker_dx: PackedInt32Array = PackedInt32Array()
var _ker_dy: PackedInt32Array = PackedInt32Array()
var _ker_w: PackedFloat32Array = PackedFloat32Array()
var _ker_count: int = 0
var _ker_radius: int = -1

# ============================== 运行参数（由 game_config 读入） ==============================
var vmax: float = 4000.0               # 单格浓度上限（远高于稳态，避免饱和抹平梯度）
var decay_per_sec: float = 0.012       # 乘法衰减系数 λ（每秒保留 (1-λ)，λ 越大衰减越快）
var clean_threshold: float = 0.5       # 低于此值视为零（清零并回收索引）
var sample_stride: int = 2             # 感知抽样步长（格），2 = 每 2 格取 1 点
var peak_weight: bool = true           # 权重用 v²（强调峰值）还是 v
var kernel_radius: int = 2             # 沉积核半径（格）
var display_enabled: bool = true
var display_stride: int = 2            # 可视化抽样步长（格）
var deposit_amount_scale: float = 1.0  # 沉积强度总缩放

# 候选航向法（pheromone_selection_mode == 1）的临时权重表。复用成员避免每次决策都分配数组。
var _cand_w: PackedFloat32Array = PackedFloat32Array()
var _cand_dir: Array = []        # Vector2：候选方向的单位向量

# ============================== 关于「冷启动信标」（2026-09-26 已全部删除） ==============================
# `init_seed_signals` / `refresh_seed_signals` / `_seed_blob` 与配套的「食物气味区屏蔽」
# 都已移除，成员（food_world_position / food_signal_radius / _odor_* / _seed_timer）一并删除。
# ⚠️ 下方推导里的 150 是**改动前的直飞半径**（判断"信标为何无效"所依据的当时状态）；
#    现行值为 180 —— 正是把直飞区扩到 180 之后，信标才被删除。
#
# 【巢穴信标（r=50，投 TO_HOME）】方向信息贡献**恒为 0**。
#   它完全落在直飞区内（50 < 150），而直飞一旦生效 ant.gd 就把 ph_force 强制清零；
#   反过来算，探针能够到它的最近距离 = 150 − (look_ahead 60 + probe_radius 20) = 70 > 50
#   ⇒ 它其实**根本够不到**。唯一可观测的副作用是「把某格由 0 抬成正数 ⇒ pick_heading_target
#   的 total 由零变正 ⇒ 多消耗一次 randf()」——那是随机数扰动，不是信息。
#
# 【食物信标（r=100，投 TO_FOOD）】确有价值，但它**完全落在直飞区之内**（100 < 150），
#   唯一可被读到的区间是探针前探撑出来的 (150, 180] 薄环带
#   （探针点 = 蚂蚁位 + dir·look_ahead(60)，再在 probe_radius(20) 内采样）。
#   ⇒ 把直飞区按同一尺度扩到 180px（ant_direct_detect_radius）即可覆盖它，信标本身不再需要。
#   实测（5 场景 × 8 种子 × 600 游戏秒，共 40 用例）：
#     · 只删信标、不扩直飞 ⇒ 硬绕行场景吞吐**崩塌**（932 → 473，低于 ref 的 8 种子下界 791）；
#     · 删信标 + 直飞 180 ⇒ 全部差异都落在各自场景的种子波动内
#       （Δfound 中位 +8，变好 21/40）⇒ 与现状**统计等效**。
#   附带收益：信息素场里不再有「恒定两千级」的人造团，那层渲染屏蔽随之也不需要了。
#   ⚠️ 若要恢复：_seed_blob 的实现见产出目录的报告/备份；直飞区需同时改回 150 并重新评估硬绕行场景。

# ============================== 计时器 ==============================
var _decay_timer: float = 0.0
var _last_redraw_ms: int = 0

# 颜色渐变表：6 个停靠点线性插值展开成 32 级查表（_STOPS_HOME / _STOPS_FOOD 各 6 个）。
# 【2026-09-25】由「单色 + 只改 alpha」改为多停靠点，解决「浓度差读不出来」：
#   ① 原来只有明暗、没有色相/饱和度变化 ⇒ 屏幕上全是同一个粉；
#   ② 原来窗口只有 30，而实测主图轨迹浓度 p50=15.1 / p90=90.6 ⇒ 几乎全部挤在最高一档，
#      整条走廊一个颜色。现在窗口开到 300 并对低端做对数抬升（见 _ramp_lift）。
# ★ t=0.50 处放的是**原配色** Color(1.0,0.4,0.6) / Color(0.1,0.9,0.1)，色调身份不变。
# 最浓端封顶在「中亮」而不是白 —— 顶到白会让浓区糊成一块，色差反而丢失。
# 【2026-09-25 晚 · 淡出消散】把 t=0.00 的 alpha 压到 0，低端（t<0.4）缓慢爬升：
#   背景：格子被清理时（v < pheromone_clean_threshold=3.0）是**瞬间清零 + 回收索引**的，
#         没有"逐渐消失"的余地。唯一能做的就是让它在清零前的最后一刻已经淡到近乎不可见。
#   旧色带在 v=3.0（映射到档 7）处 alpha 高达 0.699 ⇒ 与背景色差 67.9 / 85.9 级，
#     消失就是"一条实心玫红/绿突然闪掉" —— 这就是用户反馈的「很突兀」。
#   新色带同一点 alpha 只有 0.107 ⇒ 色差 8.3 / 11.7 级，肉眼上等价于淡出。
#   中高端（v ≥ 30，档 ≥ 17）与旧色带几乎完全一致 ⇒ 已有的浓淡层次不受影响。
#   更淡/更实的备选：见 D:\WorkBuddy产出\ant-sim-淡出消散_2026-09-25\（D 温和 / F 激进）。
var _STOPS_HOME: Array = [
	[0.00, Color(0.45, 0.16, 0.26, 0.00)],
	[0.20, Color(0.55, 0.19, 0.33, 0.05)],
	[0.38, Color(0.85, 0.30, 0.50, 0.45)],
	[0.50, Color(1.00, 0.40, 0.60, 0.80)],
	[0.75, Color(1.00, 0.56, 0.71, 0.94)],
	[1.00, Color(1.00, 0.74, 0.83, 1.00)],
]
var _STOPS_FOOD: Array = [
	[0.00, Color(0.14, 0.36, 0.20, 0.00)],
	[0.20, Color(0.12, 0.54, 0.24, 0.05)],
	[0.38, Color(0.06, 0.78, 0.18, 0.45)],
	[0.50, Color(0.10, 0.90, 0.10, 0.80)],
	[0.75, Color(0.28, 0.96, 0.30, 0.94)],
	[1.00, Color(0.60, 1.00, 0.62, 1.00)],
]
# 【2026-09-25 晚 · 双通道混色】两通道重叠区（同一格 TO_HOME 与 TO_FOOD 都有浓度）
#   的中间色。旧实现是两趟逐格 draw_rect（先红后绿），色带自带 alpha ⇒ 绿浓处把红
#   整个压掉，屏幕上看不出「这一段两条路都走过」。
#   红(≈340°)与绿(≈123°)在色相环上近乎互补，所以两条自然做法都不通：
#     「相加/滤色」会爆白（色带两端本来就趋白），「按占比在红绿之间插值」会互补中和成灰。
#   ⇒ 只能把中间色**显式写死**为饱和琥珀。只在两通道都有浓度时生效；
#     单通道区与旧输出逐位一致（见 _cell_color 的注释）。
# 【2026-09-25 晚 · 去浊】初值 (1.00, 0.72, 0.25) 是在**探针 dump 的深色底**上挑的；真机画面背景
#   当时是 main.tscn 的 GameBackground.color = 116 灰（⚠️ 2026-09-26 已压深到 82 灰，
#   见下方「背景调深」段；两轮的 ΔE 口径不同，见该段），叠上去后偏"土黄/奶黄"，
#   用户反馈「在灰底上不够鲜艳」。第一次只去浊 → (1.00, 0.55, 0.00)，用户反馈**仍不够鲜艳**。
# 【2026-09-25 深夜 · 定稿】改用 CIELAB 量化后看清了：「鲜艳」由**两个独立维度**决定 ——
#   ① 彩度 C*ab（换色相能动的部分）② 与灰底的**明度差 ΔL***（这一项权重大得多）。
#   主图 seed2 / 600 游戏秒的真实场，重叠区像素到灰底的**平均感知色差 ΔE*ab**：
#     现状 #FF8C00 (L*69.5 C*84.0) = 71.2   ← 基线
#     纯换色相到橙红 #FF4700 (L*57.8 C*96.3) = 76.1  （+7%，已是暖色里的彩度上限）
#     纯提亮到 #FFBC00 (L*80.3 C*83.4) = 75.4
#   ⇒ 单靠色相最多 +7%，**明度**才是主因。
#   定稿取 **#FFBC00**：H 44.7° 恰好落在红(≈340°)与绿(≈123°)的**正中**（理论中点 ≈51°）⇒
#   重叠色在语义上真正居中；同时 L* 80.3（比灰底亮 31）、C*ab 83.4（保持高饱和、不存在初版的"浊"）。
#   再叠加下面的 BLEND_ALPHA_BOOST ⇒ 重叠区平均 ΔE 71.2 → **77.8（+9.3%）**。
#   回退：上一版 `(1.00, 0.55, 0.00)`；最初琥珀 `(1.00, 0.72, 0.25)`。
# 【2026-09-26 · 背景调深】用户选定把真机背景从 116 灰压到 **82 灰**
#   （GameBackground.color = 0.32156863，5 个场景 main/_detour/_maze/_soft/_wall 同步改）。
#   动因：重叠格只占画面 ~2%，大片是背景 ⇒ 背景明度决定所有前色的观感。
#   同色只换背景（重叠格到背景的平均 ΔE*ab）：116 灰 77.8 ／ **82 灰 82.9** ／
#   51 灰 88.9 ／ 31 灰 94.3（粉 ΔE 27→30、绿 64→71 同步受益）。
#   纯显示层，与信息素、物理无关；网格线 grid_color alpha 0.3、UI Label 白字在深底上对比更高。
const BLEND_AMBER: Color = Color(1.00, 0.74, 0.00)

# 重叠区的"加实"系数：a' = a + (1-a) * min(ar, ag) * 该值。
#   动机：色带低端的 alpha 被刻意压过（淡出消散那轮），于是中低浓度的重叠格在灰底上
#   被冲淡成闷色 —— 这是"不鲜艳"的第二大来源，光换颜色补不回来。
#   用 min(ar, ag) 加权 ⇒ 单通道区（min=0）**自动**不受影响，
#   「单通道区与旧输出逐位一致」这条性质不需要额外分支就仍然成立。
#   实测（主图 seed2 / 600 游戏秒真实场，重叠格到灰底的平均 ΔE*ab）：
#     仅换色 #FFBC00 = 75.4 ／ 叠加本系数后 = 77.8（现状 #FF8C00 为 71.2）。
#     （以上为 116 灰背景下的值；背景压到 82 灰后同口径升到 82.9。）
#   设为 0.0 即完全退回旧的 `col.a = maxf(ar, ag)`。
const BLEND_ALPHA_BOOST: float = 0.5
var _ramp_home: Array = []
var _ramp_food: Array = []
var _ramp_sat: float = 300.0     # 参考浓度：t = 1 的位置（窗口）
var _ramp_lift: float = 1.0      # 对数映射的 v0（>0 走对数；<=0 退回线性）
var _ramp_log_den: float = 1.0   # log(1 + sat/v0)

# 统计（供调试/诊断读取）
var stat_deposits: int = 0
var stat_scans: int = 0
var stat_scan_null: int = 0

# =============================================================================
# 初始化
# =============================================================================
func _ready() -> void:
	_read_config()
	_setup_grid()
	_build_kernel()
	_build_ramps()

func _read_config() -> void:
	var c := game_config
	if c == null:
		return
	kernel_radius = clampi(c.pheromone_deposit_kernel_radius, 0, 4)
	vmax = maxf(c.pheromone_max_concentration, 1.0)
	decay_per_sec = maxf(c.pheromone_decay_per_sec, 0.0)
	clean_threshold = maxf(c.pheromone_clean_threshold, 0.0)
	sample_stride = maxi(c.pheromone_sample_stride, 1)
	peak_weight = c.pheromone_sensor_weight_power >= 1.5
	display_enabled = c.pheromone_display_enabled
	display_stride = maxi(c.pheromone_display_stride, 1)
	deposit_amount_scale = maxf(c.pheromone_deposit_scale, 0.0)

func _setup_grid() -> void:
	var vs: Vector2 = get_viewport_rect().size
	var w: float = world_bounds.size.x if world_bounds.size.x > 0.0 else vs.x
	var h: float = world_bounds.size.y if world_bounds.size.y > 0.0 else vs.y
	_gw = int(ceil(w / float(GRID_CELL_SIZE))) + GRID_MARGIN_CELLS
	_gh = int(ceil(h / float(GRID_CELL_SIZE))) + GRID_MARGIN_CELLS
	_n_cells = _gw * _gh
	_f_home.resize(_n_cells)
	_f_home.fill(0.0)
	_f_food.resize(_n_cells)
	_f_food.fill(0.0)
	_a_home = []
	_a_food = []

## 设置场覆盖的世界区域（应在模拟开始前调用一次；重复调用会清空已沉积的信息素）
func set_world_bounds(r: Rect2) -> void:
	if r.size.x <= 0.0 or r.size.y <= 0.0:
		return
	if r.size == world_bounds.size:
		return
	world_bounds = r
	_setup_grid()

# 沉积核：半径内的格子 + 三角衰减权重（中心 1.0，边缘趋近 0）
func _build_kernel() -> void:
	if _ker_radius == kernel_radius:
		return
	_ker_radius = kernel_radius
	_ker_dx = PackedInt32Array()
	_ker_dy = PackedInt32Array()
	_ker_w = PackedFloat32Array()
	var r: int = kernel_radius
	for dy in range(-r, r + 1):
		for dx in range(-r, r + 1):
			var d: float = sqrt(float(dx * dx + dy * dy))
			if d > float(r) + 0.001:
				continue
			_ker_dx.append(dx)
			_ker_dy.append(dy)
			# 三角权重：中心 1.0 → 边缘 0.25（保留非零权重，保证轨迹连续）
			_ker_w.append(1.0 - 0.75 * (d / maxf(float(r), 1.0)))
	_ker_count = _ker_dx.size()

# 颜色渐变表（32 级）
func _build_ramps() -> void:
	_ramp_home = _make_ramp(_STOPS_HOME)
	_ramp_food = _make_ramp(_STOPS_FOOD)
	var sat: float = maxf(game_config.pheromone_display_saturation, 1.0) if game_config else 300.0
	_ramp_sat = sat
	# 低端抬升 v0：v0=1 ⇒ t = log(1+v) / log(1+sat)，浓度每翻一倍、色带前进固定比例。
	# 必须抬低端：实测浓度是重尾的（主图轨迹 p50=15 而信标区到 1900，跨两个数量级），
	# 纯线性映射下「弱轨迹」全部落在最低几档、糊在一起，而强轨迹全部顶格。
	# 填 <= 0 表示退回线性（v/sat），保留这条后路以便对照。
	_ramp_lift = 1.0
	_ramp_log_den = log(1.0 + sat / _ramp_lift) if _ramp_lift > 0.0 else sat

func _make_ramp(stops: Array) -> Array:
	var out: Array = []
	for k in range(32):
		out.append(_sample_stops(stops, float(k) / 31.0))
	return out

func _sample_stops(stops: Array, t: float) -> Color:
	var ns: int = stops.size()
	if ns == 0:
		return Color(1, 1, 1, 1)
	if t <= float(stops[0][0]):
		return stops[0][1]
	for k in range(ns - 1):
		var ta: float = float(stops[k][0])
		var tb: float = float(stops[k + 1][0])
		if t <= tb:
			var fr: float = 0.0 if tb <= ta else (t - ta) / (tb - ta)
			return (stops[k][1] as Color).lerp(stops[k + 1][1] as Color, fr)
	return stops[ns - 1][1]

# =============================================================================
# 采样偏移表
# =============================================================================
func _disc_for(radius: float) -> int:
	# 半径量化到 DISC_RADIUS_STEP 的整数倍，作为缓存桶号
	var bucket: int = int(ceil(radius / DISC_RADIUS_STEP))
	if bucket < 1:
		bucket = 1
	if bucket >= _disc_dx_cache.size():
		_disc_dx_cache.resize(bucket + 1)
		_disc_dy_cache.resize(bucket + 1)
		_disc_ang_cache.resize(bucket + 1)
	if _disc_dx_cache[bucket] == null:
		_build_disc(bucket, float(bucket) * DISC_RADIUS_STEP)
	return bucket

func _build_disc(bucket: int, radius: float) -> void:
	var rc: int = int(ceil(radius / float(GRID_CELL_SIZE)))
	var s: int = sample_stride
	var dxs := PackedInt32Array()
	var dys := PackedInt32Array()
	var angs := PackedFloat32Array()
	for dy in range(-rc, rc + 1):
		if (dy % s) != 0:
			continue
		for dx in range(-rc, rc + 1):
			if (dx % s) != 0:
				continue
			var d: float = sqrt(float(dx * dx + dy * dy)) * float(GRID_CELL_SIZE)
			if d > radius:
				continue
			dxs.append(dx)
			dys.append(dy)
			angs.append(atan2(float(dy), float(dx)))
	_disc_dx_cache[bucket] = dxs
	_disc_dy_cache[bucket] = dys
	_disc_ang_cache[bucket] = angs

## 预乘网格宽度的扁平偏移表：flat[k] = dy[k]*gw + dx[k]（bucket 与盘形表一一对应）。
##
## 【为什么值得预表】探针内层循环原本每次迭代要算 `(py+dy)*gw + (px+dx)`，即
##   「两次 PackedInt32Array 读 + 一次整数乘法 + 两次越界判断」；
##   预表后变成「一次读 + 两次加法」——而探针是**整个项目最热的内层循环**：
##   2026-09-28 逐秒插桩实测，8 倍速下 `pick_heading_target` 占全部 CPU 的 50~70%
##   （每游戏秒 16ms、单次 ~38µs），是唯一占大头的项。
##
## 【为什么逐位等价】走的仍是同一批格子、同一个读取顺序、同一次数的浮点加法：
##   整数下标 `(py+dy)*gw + px+dx` 与 `py*gw+px + dy*gw+dx` 在 int64 下**精确相等**
##   （本项目的量级 ~10^5，不可能溢出）。
##   已用「状态指纹」逐位验证：同一 seed 下两版构建的每 30 游戏秒指纹完全相同
##   （seed 1/2/3 × 600 游戏秒 @8 倍速，以及 seed 1 × 600 游戏秒 @1 倍速）。
##
## 【为什么按 gw 失效】表里预乘了网格宽度；`set_world_bounds()` 改变网格尺寸时必须重建，
##   否则偏移会指到别的格子（静默算错，不报错）。
func _disc_flat_for(bucket: int) -> PackedInt32Array:
	if _disc_flat_gw != _gw:
		_disc_flat_cache.clear()
		_disc_flat_cache.resize(_disc_dx_cache.size())
		_disc_flat_gw = _gw
	if bucket >= _disc_flat_cache.size():
		_disc_flat_cache.resize(bucket + 1)
	var t = _disc_flat_cache[bucket]
	if t == null:
		var dxs: PackedInt32Array = _disc_dx_cache[bucket]
		var dys: PackedInt32Array = _disc_dy_cache[bucket]
		var n: int = dxs.size()
		var out := PackedInt32Array()
		out.resize(n)
		for k in n:
			out[k] = dys[k] * _gw + dxs[k]
		_disc_flat_cache[bucket] = out
		t = out
	return t

# =============================================================================
# 每帧：衰减 + 可视化刷新
# =============================================================================
func _process(delta: float) -> void:
	# 衰减按「游戏秒」计时（与倍速一致，保证不同倍速下信息素寿命相同）
	_decay_timer += delta
	while _decay_timer >= DECAY_INTERVAL:
		_decay_timer -= DECAY_INTERVAL
		_decay_channel(_f_home, _a_home)
		_decay_channel(_f_food, _a_food)

	# 可视化按「真实时间」刷新（避免 4 倍速下重绘次数 ×4）
	var now_ms: int = Time.get_ticks_msec()
	if now_ms - _last_redraw_ms >= REDRAW_INTERVAL_MS:
		_last_redraw_ms = now_ms
		if display_enabled:
			queue_redraw()

# 乘法衰减：v *= (1 - λ·dt)；降到阈值以下清零并回收索引。
# 一次遍历同时完成「衰减」和「清理」，不需要额外的清理周期。
func _decay_channel(field: Array, active: Array) -> void:
	if active.is_empty():
		return
	var keep: float = maxf(1.0 - decay_per_sec * DECAY_INTERVAL, 0.0)
	var th: float = clean_threshold
	var n: int = active.size()
	var w: int = 0
	for i in n:
		var idx: int = active[i]
		var v: float = field[idx] * keep
		if v <= th:
			field[idx] = 0.0
		else:
			field[idx] = v
			active[w] = idx
			w += 1
	if w != n:
		active.resize(w)

# =============================================================================
# 写入（沉积）
# =============================================================================
func add_pheromone(channel: int, gx: int, gy: int, amount: float) -> void:
	# 【2026-09-24 方案 C】允许 amount < 0（把已经铺浓的削薄）。
	# 趟末结算要把「行进中已连续投掉的总量」修正到 Q，走得太远时修正量为负；
	# 这里按格夹取到 0，场不会出现负值。正增量的行为与原来完全一致。
	if amount == 0.0:
		return
	var amt: float = amount * deposit_amount_scale
	var cap: float = vmax
	var gw: int = _gw
	var gh: int = _gh
	# 通道差异只在「读写哪一对（场数组, 活跃索引表）」上，所以取一次引用即可 ——
	# Array 是引用类型，field[idx] = nv 会直接写回 _f_home / _f_food
	# （同一个手法已用于 _decay_channel）。两分支此前是逐字重复的 18 行。
	var field: Array = _f_home if channel == Channel.TO_HOME else _f_food
	var active: Array = _a_home if channel == Channel.TO_HOME else _a_food
	for k in _ker_count:
		var nx: int = gx + _ker_dx[k]
		if nx < 0 or nx >= gw:
			continue
		var ny: int = gy + _ker_dy[k]
		if ny < 0 or ny >= gh:
			continue
		var idx: int = ny * gw + nx
		var v: float = field[idx]
		var nv: float = v + amt * _ker_w[k]
		if nv < 0.0:
			nv = 0.0
		elif nv > cap:
			nv = cap
		# 不变量：值由 0 变正 ⇒ 追加进活跃索引表；值归零只由 _decay_channel 负责回收。
		if v <= 0.0 and nv > 0.0:
			active.append(idx)
		field[idx] = nv
	stat_deposits += 1

# =============================================================================
# 读取
# =============================================================================
func get_pheromone(channel: int, gx: int, gy: int) -> float:
	if gx < 0 or gx >= _gw or gy < 0 or gy >= _gh:
		return 0.0
	if channel == Channel.TO_HOME:
		return _f_home[gy * _gw + gx]
	return _f_food[gy * _gw + gx]

func field_stats(channel: int) -> Dictionary:
	var field: Array = _f_home if channel == Channel.TO_HOME else _f_food
	var active: Array = _a_home if channel == Channel.TO_HOME else _a_food
	var mx: float = 0.0
	var sum: float = 0.0
	for i in active.size():
		var v: float = field[active[i]]
		sum += v
		if v > mx:
			mx = v
	var n: int = active.size()
	return {
		"cells": n,
		"max": mx,
		"mean": (sum / n) if n > 0 else 0.0,
	}

# =============================================================================
# 空间查询：加权中点（蚂蚁感知信息素的核心方法）
# -----------------------------------------------------------------------------
# 在感知半径内，对所有非零格子的中心做「浓度加权质心」。
#   - 权重：v²（peak_weight=true）会显著强化峰值，使蚂蚁跟着「最强的那条轨迹」走，
#     而不是被一大片低浓度背景（蚂蚁漫游时的随机沉积）拉平方向。
#   - 前方扇形：只感知前方 240°，避免被身后刚沉积的信号吸引而反复掉头。
#   - 退化保护：质心若离蚂蚁过近（< 1 格），说明信号场在该处没有梯度
#     （旧版场饱和时就会这样），此时返回 null 视为「无信号」，而不是给出一个
#     强度仍然拉满、方向却是随机的力——那是「蚂蚁绕小圈」的直接来源。
# 返回质心的世界坐标；无有效信号时返回 null。
# =============================================================================
func get_weighted_midpoint(channel: int, world_pos: Vector2, radius: float, forward_dir: Vector2) -> Variant:
	stat_scans += 1
	var bucket: int = _disc_for(radius)
	var dxs: PackedInt32Array = _disc_dx_cache[bucket]
	var dys: PackedInt32Array = _disc_dy_cache[bucket]
	var angs: PackedFloat32Array = _disc_ang_cache[bucket]
	var count: int = dxs.size()

	var gx: int = int(floor(world_pos.x / float(GRID_CELL_SIZE)))
	var gy: int = int(floor(world_pos.y / float(GRID_CELL_SIZE)))
	var fwd_ang: float = forward_dir.angle()
	var total_w: float = 0.0
	var sum_x: float = 0.0
	var sum_y: float = 0.0

	var field: Array = _f_home if channel == Channel.TO_HOME else _f_food
	var gw: int = _gw
	var gh: int = _gh
	var pw: bool = peak_weight

	for k in count:
		var nx: int = gx + dxs[k]
		if nx < 0 or nx >= gw:
			continue
		var ny: int = gy + dys[k]
		if ny < 0 or ny >= gh:
			continue
		var v: float = field[ny * gw + nx]
		if v <= 0.0:
			continue
		# 前方扇形过滤（用格子偏移方向近似真实方向，省掉每格的 normalize）
		if absf(wrapf(angs[k] - fwd_ang, -PI, PI)) > CONE_HALF_ANGLE:
			continue
		var w: float = v * v if pw else v
		total_w += w
		sum_x += float(nx) * w
		sum_y += float(ny) * w

	if total_w <= 0.0:
		stat_scan_null += 1
		return null

	var cx: float = sum_x / total_w
	var cy: float = sum_y / total_w
	# 退化保护：质心落在蚂蚁所在格子里 → 无梯度 → 视为无信号
	if absf(cx - float(gx)) < 1.0 and absf(cy - float(gy)) < 1.0:
		stat_scan_null += 1
		return null
	return Vector2(cx * float(GRID_CELL_SIZE) + HALF_CELL, cy * float(GRID_CELL_SIZE) + HALF_CELL)

# =============================================================================
# 概率式航向选择（规则④「按概率选下一步」的连续空间实现，2026-09-24）
# -----------------------------------------------------------------------------
# 【与标准蚁群的对应】把选择对象换成**候选航向**，与「在节点上按概率选一条边」严格对应：
#   1. 在**当前航向**两侧 ±spread_rad 内均匀取 candidates 个候选方向（= 这个节点上可走的边）；
#   2. 每个候选方向在 look_ahead 处取一个探针点，累加该点 probe_radius 邻域内的 Σv²
#      （=「如果我朝那边走一步，那边有多少信息素」）；
#   3. 权重再乘一个**直行先验** exp(-κ·(1-cos Δθ))：真实蚂蚁有运动持续性；而且在
#      「各候选权重相等」（场被削成平顶、或蚂蚁站在平坦顶点上）时由它接管决策，
#      让蚂蚁沿走廊直行，而不是在等权候选里乱挑方向。κ 不含任何地图几何信息。
#   4. **按权重抽一个候选方向**，返回该方向 look_ahead 处的点作为目标点。
#
# 【为什么不用「对浓度分布取加权质心」】质心是一阶矩 = 多峰的**平均**：
# 当场里同时存在多条轨迹时，它指向它们的**中间**（可能是没有轨迹的空地），
# 而且结果是**确定性**的 —— 弱候选永远选不中，这正是「一旦形成就锁死」的来源。
#
# 【为什么不用「把前方 240° 切成角向分格再抽一格」】实测会让蚂蚁在轨迹上乱窜：
# 分格权重度量的是「从我站立处看，那个角向楔形里总共有多少信息素」，
# 蚂蚁站在轨迹正中央时，一条穿过自身的长轨迹在 ±120° 内处处有质量
# （横向偏 10px、纵向仅 3px 的格子，角度就有 73°）⇒ 权重分布极宽 ⇒ 抽到 ±90° 是高频事件。
# 本函数把候选集限制在当前航向 ±spread_rad 内，**结构性**地排除了抽到反方向的可能。
#
# 【成本】candidates × 探针点数 = 15 × 5 = 75 次场读取，
# 明显低于旧版在最大扫描半径（100px、步长 2）下的 21×21 = 441 次。
#
# 返回目标点的世界坐标；无有效信号时返回 null（此时蚂蚁只靠 wander 直行）。
# =============================================================================
func pick_heading_target(channel: int, world_pos: Vector2, forward_dir: Vector2,
		candidates: int, spread_rad: float, look_ahead: float,
		probe_radius: float, heading_prior: float) -> Variant:
	stat_scans += 1
	if candidates < 2 or spread_rad <= 0.0:
		# 配置非法时退回确定性质心，保证任何配置下都有可用输出
		return get_weighted_midpoint(channel, world_pos, probe_radius, forward_dir)

	var bucket: int = _disc_for(probe_radius)
	var pdxs: PackedInt32Array = _disc_dx_cache[bucket]
	var pdys: PackedInt32Array = _disc_dy_cache[bucket]
	var pcount: int = pdxs.size()
	if pcount == 0:
		return null
	# 【性能】预乘 gw 的扁平偏移表（见 _disc_flat_for）：内层循环从「两次表读 + 一次乘法」
	# 压成「一次表读 + 两次加法」。纯整数运算 ⇒ 返回值逐位不变。
	var pflat: PackedInt32Array = _disc_flat_for(bucket)
	# 盘的格半径（= bucket，由 radius 量化而来）：探针点离网格边缘超过它时，
	# 整盘偏移都不可能越界 ⇒ 可整段跳过每格两次越界判断。
	# 【为什么这是最大的一笔】micro.gd 微基准（同算法只换这一处）：89.5µs → 47.5µs（快 1.9 倍）；
	# 整机实测（3 组交叉对照，8 倍速）：单次 37.6µs → 22.3µs（−41%），吞吐 199 → 287 步/秒（+44%）。
	var rc: int = int(ceil(float(bucket) * DISC_RADIUS_STEP / float(GRID_CELL_SIZE)))

	var field: Array = _f_home if channel == Channel.TO_HOME else _f_food
	var gw: int = _gw
	var gh: int = _gh
	var pw: bool = peak_weight
	var cell: float = float(GRID_CELL_SIZE)
	var base_ang: float = forward_dir.angle()
	var step: float = (2.0 * spread_rad) / float(candidates - 1)

	if _cand_w.size() != candidates:
		_cand_w.resize(candidates)
		_cand_dir.resize(candidates)

	var total: float = 0.0
	for i in candidates:
		var a: float = base_ang - spread_rad + step * float(i)
		var dir := Vector2(cos(a), sin(a))
		_cand_dir[i] = dir
		# 探针点：从当前位置沿候选方向走 look_ahead
		var probe: Vector2 = world_pos + dir * look_ahead
		var px: int = int(floor(probe.x / cell))
		var py: int = int(floor(probe.y / cell))
		var w: float = 0.0
		if px >= rc and px + rc < gw and py >= rc and py + rc < gh:
			# ---- 快路径：整个盘都落在网格内部 ⇒ 无越界可能 ----
			# 省掉每格两次比较 + 一次下标乘法；读取的格子、顺序、浮点加法次数与慢路径完全一致。
			var base: int = py * gw + px
			for k in pcount:
				var v: float = field[base + pflat[k]]
				if v > 0.0:
					w += v * v if pw else v
		else:
			# ---- 慢路径：贴近网格边缘（只有蚂蚁走到地图最外圈时才会进）----
			for k in pcount:
				var nx: int = px + pdxs[k]
				if nx < 0 or nx >= gw:
					continue
				var ny: int = py + pdys[k]
				if ny < 0 or ny >= gh:
					continue
				var v2: float = field[ny * gw + nx]
				if v2 <= 0.0:
					continue
				w += v2 * v2 if pw else v2
		# 直行先验（运动持续性）：中心候选系数 1.0，随 Δθ 单调下降
		if heading_prior > 0.0:
			w *= exp(-heading_prior * (1.0 - cos(a - base_ang)))
		_cand_w[i] = w
		total += w

	if total <= 0.0:
		stat_scan_null += 1
		return null

	# 按权重抽样一个候选方向（在累计权重轴上取一个均匀随机点）
	var r: float = randf() * total
	var acc: float = 0.0
	var chosen: int = candidates - 1
	for i2 in candidates:
		acc += _cand_w[i2]
		if r <= acc:
			chosen = i2
			break
	var cdir: Vector2 = _cand_dir[chosen]
	return world_pos + cdir * look_ahead

# =============================================================================
# 坐标换算
# =============================================================================
func world_to_grid(world_pos: Vector2) -> Vector2i:
	return Vector2i(
		int(floor(world_pos.x / float(GRID_CELL_SIZE))),
		int(floor(world_pos.y / float(GRID_CELL_SIZE)))
	)

func grid_to_world(grid_pos: Vector2i) -> Vector2:
	return Vector2(
		float(grid_pos.x) * float(GRID_CELL_SIZE) + HALF_CELL,
		float(grid_pos.y) * float(GRID_CELL_SIZE) + HALF_CELL
	)

# =============================================================================
# 可视化
# =============================================================================
func _draw() -> void:
	if not game_config:
		return

	# 辅助网格线
	var viewport_size: Vector2 = get_viewport_rect().size
	for x in range(0, int(viewport_size.x) + 1, GRID_LINE_SPACING):
		draw_line(Vector2(x, 0), Vector2(x, viewport_size.y), game_config.grid_color)
	for y in range(0, int(viewport_size.y) + 1, GRID_LINE_SPACING):
		draw_line(Vector2(0, y), Vector2(viewport_size.x, y), game_config.grid_color)

	if not display_enabled:
		return

	var cs: float = float(GRID_CELL_SIZE)
	var s: int = display_stride
	_draw_pheromone(cs, s)

# 信息素场绘制。旧版是两趟 _draw_channel（先红后绿）由 painter 叠加决定观感、绿必然
# 覆盖红；现在合并成一次遍历，每格只画一次、颜色由两通道共同决定（见 _cell_color）。
# （2026-09-26 之前这里另有一段「食物气味区整片跳过」的逻辑，随食物信标一起删除。）
func _draw_pheromone(cs: float, s: int) -> void:
	var gw: int = _gw
	# ① TO_HOME 的活跃格：颜色同时看 TO_FOOD，重叠即出琥珀
	for i in _a_home.size():
		var idx: int = _a_home[i]
		var gy: int = idx / gw
		var gx: int = idx - gy * gw
		# 抽样绘制：显示层不需要逐格精度，减少 draw 调用量
		if s > 1 and (((gx % s) != 0) or ((gy % s) != 0)):
			continue
		_draw_cell(gx, gy, cs, s, _cell_color(_f_home[idx], _f_food[idx]))
	# ② 只有 TO_FOOD 的格。TO_HOME 侧 >0 的已在 ① 以混合色画过，必须跳过，
	#    否则同一格会被画两次、第二次的 alpha 又叠上去。
	for j in _a_food.size():
		var idx2: int = _a_food[j]
		if _f_home[idx2] > 0.0:
			continue
		var gy2: int = idx2 / gw
		var gx2: int = idx2 - gy2 * gw
		if s > 1 and (((gx2 % s) != 0) or ((gy2 % s) != 0)):
			continue
		_draw_cell(gx2, gy2, cs, s, _cell_color(0.0, _f_food[idx2]))

# 单格的颜色（含 alpha）。两通道各自的色带色按 alpha 占比，在「红 → 琥珀 → 绿」上取色；
# 不透明度取较强一方（因为只画一次，不再靠 painter 叠加），重叠区再按 BLEND_ALPHA_BOOST 加实。
# 关键性质：某一侧 alpha=0 时权重 w 精确为 0.0 / 1.0 ⇒ 输出与该通道的单色逐位一致
# （Color.lerp 的 lerpf(a,b,0)=a、lerpf(a,b,1)=b 都是精确的），所以单通道区观感零变化；
# 下面的 alpha 加成以 minf(ar, ag) 加权 ⇒ 一侧为 0 时系数恰为 0，不触碰单通道区，
# 该性质因此不需要任何额外分支就仍然成立（这也正是不能用 `if ar>0 and ag>0` 的原因）。
func _cell_color(v_home: float, v_food: float) -> Color:
	var cr: Color = _ramp_home[_ramp_tier(v_home)]
	var cg: Color = _ramp_food[_ramp_tier(v_food)]
	var ar: float = cr.a
	var ag: float = cg.a
	var total: float = ar + ag
	if total <= 0.0:
		return Color(0.0, 0.0, 0.0, 0.0)      # 全透明 ⇒ 调用方画了也看不见
	var w: float = ag / total                  # 绿所占权重
	var col: Color
	if w <= 0.5:
		col = Color(cr.r, cr.g, cr.b).lerp(BLEND_AMBER, w * 2.0)
	else:
		col = BLEND_AMBER.lerp(Color(cg.r, cg.g, cg.b), (w - 0.5) * 2.0)
	col.a = maxf(ar, ag)
	# 加实强度按「较弱一侧的浓度」min(ar, ag) **连续加权**：
	#   两侧都浓 ⇒ 明显加实；一浓一淡、或两侧都只是刚过阈值的淡痕 ⇒ 几乎不动。
	#   ⚠️ 不能写成 `if ar>0 and ag>0: a += (1-a)*BOOST` —— 那样 alpha≈0.01 的
	#   潜在重叠格会被直接抬到 0.5，等于把淡痕变成可见，整片画面变脏（实测差异 13%）。
	#   写成乘法后，单通道区 min=0 ⇒ 自动无变化，「逐位一致」性质无需额外 if 保护。
	col.a += (1.0 - col.a) * minf(ar, ag) * BLEND_ALPHA_BOOST
	return col

func _draw_cell(gx: int, gy: int, cs: float, s: int, col: Color) -> void:
	if col.a <= 0.0:
		return
	draw_rect(Rect2(float(gx) * cs, float(gy) * cs, cs * float(s), cs * float(s)), col)

# 浓度 → 色带档位。默认走对数（先把弱轨迹抬起来，再让强轨迹拉开）；
# _ramp_lift <= 0 时退回线性 v/sat。
func _ramp_tier(v: float) -> int:
	var tt: float = (log(1.0 + v / _ramp_lift) / _ramp_log_den) if _ramp_lift > 0.0 else (v / _ramp_sat)
	return int(clampf(tt, 0.0, 1.0) * 31.0)
