extends Node2D
class_name FoodManager

# 负责生成和管理场景中的食物

@export var food_scene: PackedScene  # 食物场景
@export var food_position_node: Node2D  # 食物位置节点（可以拖动）
@export var game_config: GameConfig  # 游戏配置引用

const FOOD_SIZE: float = 2.0  # 食物大小
const FOOD_SPACING: float = 1.0  # 食物间距

## 粗层「4 格小块」的边长以 2 的幂表示（L1_SHIFT=2 ⇒ 小块 = 4×4 格 = 12px）：
## 用移位而不是除法，是因为分层查找要按块坐标定位，移位在 GDScript 里便宜得多。
## 【为什么取 4 格】见 nearest_food_position 的「分层查找」说明。一句话：层越粗、最坏路径
## 扫的块数越少，但每块要展开的细格越多（4² vs 8²）；在 100px（= 35 格）这个半径上，
## 4 格层的最坏块数 ≈ 360、8 格层 ≈ 120 但每块要展开 64 格 ⇒ 4 格层的综合代价更低。
const L1_SHIFT: int = 2
const L1_SIZE: int = 1 << L1_SHIFT
## 剪枝下界的「安全余量」（格）。查询点是连续坐标，落在格中心 ±0.5 之内，
## 而块级下界是按**格下标**算的 ⇒ 它可能比真实距离大最多 0.5 格。
## 不减掉这 0.5 就会出现「把一粒其实更近的食物剪掉」的静默错误（结果仍是一粒食物，
## 只是不是最近的 —— 统计上完全看不出来）。减掉后下界仍然很紧，代价可忽略。
const LB_SLACK: float = 0.5

## 食物群的实际包围盒（世界坐标）。给蚂蚁做「是否可能碰到食物」的快速过滤，
## 避免每帧每只蚂蚁都做一次物理点查询。
var food_bounds: Rect2 = Rect2()

# ===== 食物占用位图：供「离自己最近的那一粒」查找（逐颗粒吸引）=====
# 【为什么需要它】食物是按 FOOD_SIZE+FOOD_SPACING = 3px 的方格一层层铺出来的，
# 所以「哪一格还有食物」天然可以做成一张位图。而蚂蚁侧要做的查询是
# 「离我最近的那一粒在哪」—— 若改用物理形状查询（intersect_shape），
# 半径几十 px 的圆一次会返回**上百个**碰撞体（堆内覆盖率 44.6%），
# 100 只蚂蚁每帧都发的话开销不可接受；位图查找是纯整数运算、零内存分配。
# 【一致性】蚂蚁搬走食物必须走 take_food()（而不是自己 queue_free），
# 否则位图会留下「幽灵格」，蚂蚁就会朝已经被搬空的格子跑。
var _grid_step: float = 0.0              # 格距（= FOOD_SIZE + FOOD_SPACING）
var _grid_base: Vector2 = Vector2.ZERO   # 网格坐标 (0,0) 的世界坐标
var _grid_n: int = 0                     # 网格边长（格子数）
var _grid_half: int = 0                  # 索引偏移：网格坐标 gx ∈ [-half, half] → 下标 gx + half
var _occupied: PackedByteArray = PackedByteArray()
var _remaining: int = 0                  # 还剩多少粒（被搬走一粒就减一）

# ===== 粗层「4 格小块占用」表：nearest_food_position 的分层查找用它剪枝 =====
# 【为什么需要】原实现是「单格切比雪夫环扫」：代价是 Θ(环数²)。感知半径 100px（= 35 格）时
# 最坏要扫 4761 个细格（实测 ~1.4ms/次）；而「食物快搬空」时蚂蚁恰好大量落在
# 「半径内确实没有食物」的区域，每次调用都会走满这条最坏路径。
# 有了粗层，最坏路径变成「逐环剪枝」：落在粗层上的整数比较只有上百次。
# 【为什么必须是精确剪枝、而不是保守预筛】粗层被用来**跳过整块**，所以必须保证
# 「剪掉的一定不可能更近」。否则返回的那一粒就不是最近的，蚂蚁会被静默指去错的颗粒
# —— 这种错在统计量上完全看不出来。本层用的是可证明的下界，因此返回值与
# 全表暴力扫描逐位一致（对照实验见报告）。
var _l1_count: PackedInt32Array = PackedInt32Array()
var _n_l1: int = 0                       # 粗层块表边长（块数）

# ===== 「还剩哪几粒」活表：食物稀疏时改走一次线性扫描 =====
# 【为什么需要】空间索引的代价与「食物密度」无关，而与**查询点周围扫过的空区域**无关 ——
# 搬空期恰恰是「周围一片空」的极端情形，索引反而最慢（实测单次可达 ~1.5ms，见报告）。
# 而活表线性扫描的代价是 Θ(剩余粒数)：食物越少越快，**与症状方向正好相反**。
# 两条路径的分界点由 nfp_scan_threshold 决定（见 nearest_food_position）。
# 【为什么顺序无关】扫描只求「距离最小」，不需要任何次序 ⇒ 搬走一粒时用
# swap-remove（末位填到空位）即可，O(1)，不必保持原顺序。
# ⚠️ **存的是网格坐标（整数格号），不是世界坐标**。这是 2026-09-27 对照实验纠正过来的：
#    原先存世界坐标、用「以查询点为心的世界方框」预筛，而两条通道约定的口径是
#    「以**最近格心**为心的整格方框（切比雪夫 ≤ max_ring）」——两者最多差半格（1.5px），
#    会让扫描通道漏掉堆缘那几粒。统一成网格坐标后，两条通道可证明与暴力扫描逐位一致。
var _live_g: PackedVector2Array = PackedVector2Array()    # 剩余每一粒的**网格坐标**
var _live_cell: PackedInt32Array = PackedInt32Array()     # 与 _live_g 平行的格号（0 基下标）
var _live_slot: PackedInt32Array = PackedInt32Array()     # 格号 → 活表下标（-1 = 已搬走）
var _live_n: int = 0                                      # 活表有效长度（= _remaining）
## 剩余粒数 ≤ 此值时改用活表线性扫描；0 表示从不扫描（永远走空间索引，仅供 A/B 对照）。
var nfp_scan_threshold: int = 600

func _ready():
	# 初始化食物
	spawn_foods()

func spawn_foods():
	if not game_config or not food_position_node:
		return

	var total_count = game_config.food_initial_count
	var step = FOOD_SIZE + FOOD_SPACING

	# 估算一个足够大的搜索范围
	var estimated_radius = sqrt(float(total_count) * step * step / PI) * 2.0
	var grid_range = int(ceil(estimated_radius / step))

	# 生成所有候选点，存储为 {dist_sq, pos, gx, gy}
	# ⚠️ 排序键仍然是前两项（dist_sq, pos），而 pos 在候选集中唯一 ⇒
	#    追加 gx/gy 不会改变取前 N 个的顺序（逐位复现原来的食物布局）。
	var candidates = []
	for gx in range(-grid_range, grid_range + 1):
		for gy in range(-grid_range, grid_range + 1):
			var pos = Vector2(float(gx) * step, float(gy) * step)
			var dist_sq = pos.x * pos.x + pos.y * pos.y
			candidates.append([dist_sq, pos, gx, gy])

	# 按距离排序（比较第一个元素）
	candidates.sort()

	# 取前N个，生成食物
	var base_pos = food_position_node.global_position

	# 网格下标表：格子 (gx,gy) 的世界坐标 = _grid_base + (gx,gy) * _grid_step
	_grid_step = step
	_grid_base = base_pos
	_grid_half = grid_range
	_grid_n = 2 * grid_range + 1
	_occupied = PackedByteArray()
	_occupied.resize(_grid_n * _grid_n)
	_occupied.fill(0)
	# 粗层块表：块数按上取整；最后一行/列那块可能是残缺的（不足 4 格），照样统计在内。
	_n_l1 = (_grid_n + L1_SIZE - 1) >> L1_SHIFT
	_l1_count = PackedInt32Array()
	_l1_count.resize(_n_l1 * _n_l1)
	_l1_count.fill(0)
	# 活表：初始为空，下面边生成边填；_live_slot 以 -1 表示「这一格没有食物」
	_live_g = PackedVector2Array()
	_live_cell = PackedInt32Array()
	_live_slot = PackedInt32Array()
	_live_slot.resize(_grid_n * _grid_n)
	_live_slot.fill(-1)
	_live_n = 0

	var min_x: float = INF
	var min_y: float = INF
	var max_x: float = -INF
	var max_y: float = -INF
	var n: int = mini(total_count, candidates.size())
	for i in range(n):
		var food = food_scene.instantiate()
		food.position = candidates[i][1]
		add_child(food)
		var cell: int = _cell_index(candidates[i][2], candidates[i][3])
		var wp: Vector2 = base_pos + candidates[i][1]
		_occupied[cell] = 1
		# 同步活表（存**网格坐标**；格号 ↔ 活表下标互查表就地建立）
		_live_slot[cell] = _live_n
		_live_cell.append(cell)
		_live_g.append(Vector2(candidates[i][2], candidates[i][3]))
		_live_n += 1
		# 同步粗层块计数（0 基格下标 → 所属块）
		var igx: int = candidates[i][2] + _grid_half
		var igy: int = candidates[i][3] + _grid_half
		_l1_count[((igy >> L1_SHIFT) * _n_l1) + (igx >> L1_SHIFT)] += 1
		min_x = minf(min_x, wp.x)
		min_y = minf(min_y, wp.y)
		max_x = maxf(max_x, wp.x)
		max_y = maxf(max_y, wp.y)
	_remaining = n

	if n > 0:
		var m: float = FOOD_SIZE * 0.5 + 1.0
		food_bounds = Rect2(min_x - m, min_y - m, (max_x - min_x) + m * 2.0, (max_y - min_y) + m * 2.0)

# ===== 网格下标与占用查询 =====
# 【2026-09-27】原有一个 `_occupied_at(gx, gy)` 小函数（越界判断 + 位图取址）已删除：
# nearest_food_position 的热点内层循环把它内联了（同样的条件、同样的下标、同样的比较），
# 它因此没有任何调用者。GDScript 里函数调用相对整数运算很贵，内联是那次纯加速的一部分。

## 网格坐标 → 位图下标。越界由调用方先挡掉。
func _cell_index(gx: int, gy: int) -> int:
	return (gy + _grid_half) * _grid_n + (gx + _grid_half)

## 还剩多少粒食物（被搬走会实时减少；与场景里的 Food 子节点数一致）
func remaining_food() -> int:
	return _remaining

# ===== 逐颗粒吸引：找「离 from 最近的那一粒食物」=====

## 返回离 from 最近的那一粒食物的世界坐标；max_dist 内没有（或已搬空）则返回 Vector2.INF。
##
## 【用来做什么】觅食蚁的「食物直飞」目标 = 这一粒（逐颗粒吸引）。**没有「整堆吸引力」这回事**：
## 目标不存在时调用方不施力，而不是退回某个「堆心」（见 Ant._food_attraction_target）。
##
## 【分层查找：单格 → 4 格块，逐环剪枝】
##   单格切比雪夫环扫的代价是 Θ(环数²)：感知半径 100px（= 35 格）时最坏要扫 4761 个细格，
##   实测约 1.4ms/次。而「食物快搬空」时蚂蚁恰好大量落在**半径内确实没有食物**的区域，
##   每次调用都要走满这条最坏路径 ⇒ 必须换算法。
##   现在分两层：以查询格所在**4×4 块**为中心按环由内向外扫块；只有存活的块才展开它那 16 个细格。
##   两条剪枝都是**可证明的下界**（剪掉的一定不可能更近），所以返回值与全表暴力扫描**逐位一致**：
##     A. 环级（保守）：块环 dl 上任意细格到查询格的距离 ≥ dl·4 − 3
##        （查询格在自己块内最多偏 3 格 ⇒ 整环的最坏偏移）
##     B. 块级（精确）：用查询格在自己块内的偏移 ox/oy 算出该块到查询格的**精确**最小格距
##        —— 比环级紧得多，环级会放行 3 格的余量。它才是常态下真正起作用的那条。
##   ⇒ 蚂蚁站在堆里：环 0（自己那格）或环 0 的块内 16 格就命中，约 1~17 次比较。
##   ⇒ 附近确实没有食物（搬空期）：只扫到环级下界越界为止，落点是**粗层**的几百次比较，
##     而不再是 4761 次细格比较。
##
## 【历史】① 2026-09-27 早先版本是「单格环扫 + 8 格块的保守预筛」，最坏 305us（半径 45px）。
##   ② 感知半径提到 100px 后（见 game_config.ant_food_sense_radius）单格环扫的最坏量翻了 5 倍，
##   于是改为「4 格块两层精确剪枝」；8 格块预筛随之删除（4 格层已包含它、且更细）。
##   ③ 但真机逐秒实测（2026-09-27，8 倍速）显示：搬空期 4 格块版单次 ~130us、
##   旧单格版 ~90us —— **微基准挑出来的"更优"版本在真实负载上反而更慢**，
##   而且整轮墙钟 100s vs 75s。原因：微基准用的是几个合成点，真实查询点几乎全部落在
##   「堆外围 + 附近无食物」的稀疏带上，那里决定代价的是"要扫多远才碰到食物"，
##   与块的粗细关系不大。⇒ 引入活表线性扫描（代价 Θ(剩余粒数)，与症状方向相反），
##   两通道按 nfp_scan_threshold 切换。
##
## 【双通道】剩余粒数 ≤ nfp_scan_threshold 走 `_nearest_by_scan`（活表线性扫描）；
##   否则走 `_nearest_by_index`（4 格块分层剪枝）。两条通道的**判定口径完全相同**：
##   候选 = 到查询点的**切比雪夫距离 ≤ max_ring 格**的有食物格，取其中欧氏距离最小者
##   （max_ring = ceil(max_dist / _grid_step)，与暴力对照 nfpcheck.gd 同口径）。
##   唯一差别是**并列时的选择**（两者都是"最近"，距离逐位相同）：索引版按环序先命中者优先，
##   扫描版按活表顺序先命中者优先。并列只在查询点**恰好落在格心**时可能发生，
##   真实蚂蚁坐标是连续量 ⇒ 实际不会触发。
func nearest_food_position(from: Vector2, max_dist: float) -> Vector2:
	if _live_n <= 0:
		return Vector2.INF
	if nfp_scan_threshold > 0 and _live_n <= nfp_scan_threshold:
		return _nearest_by_scan(from, max_dist)
	return _nearest_by_index(from, max_dist)


## 通道 A：活表线性扫描。代价 Θ(剩余粒数)，**食物越少越快**。
## 【口径】与索引通道、与暴力对照**完全同一套**：候选 = 格号满足
## `max(|gx−cx|, |gy−cy|) ≤ max_ring`（cx/cy = 查询点最近格心）的活表条目，
## 取其中「到查询点的欧氏距离（格为单位）」最小者。
## ⚠️ 这里刻意**不**改用「以查询点为心的世界方框」预筛：那样会与整格口径差最多半格（1.5px），
##    在堆缘会静默漏掉最近的那一粒（对照实验实测过，见类头注释）。
func _nearest_by_scan(from: Vector2, max_dist: float) -> Vector2:
	var max_ring: int = int(ceilf(max_dist / _grid_step))
	var g: Vector2 = (from - _grid_base) / _grid_step
	var cx: int = int(roundf(g.x))
	var cy: int = int(roundf(g.y))
	var pos: PackedVector2Array = _live_g
	var cnt: int = _live_n
	var best_d2: float = INF
	var bx: int = cx
	var by: int = cy
	var found: bool = false
	for i in range(cnt):
		var p: Vector2 = pos[i]
		var ix: int = int(p.x)
		var iy: int = int(p.y)
		# 切比雪夫半径（整格口径）：只需两次整数减法 + 比较，先把远粒整批挡掉
		if absi(ix - cx) > max_ring or absi(iy - cy) > max_ring:
			continue
		var dx: float = g.x - p.x
		var dy: float = g.y - p.y
		var d2: float = dx * dx + dy * dy
		if d2 < best_d2:
			best_d2 = d2
			bx = ix
			by = iy
			found = true
	if not found:
		return Vector2.INF
	return _grid_base + Vector2(bx, by) * _grid_step


## 通道 B：4 格块分层剪枝（食物稠密时用，见上面「分层查找」说明）。
func _nearest_by_index(from: Vector2, max_dist: float) -> Vector2:
	if _remaining <= 0 or _grid_n <= 0:
		return Vector2.INF
	# 换到网格坐标系：格子 (gx,gy) 的中心就在整数坐标 (gx,gy) 上
	var g: Vector2 = (from - _grid_base) / _grid_step
	var cx: int = int(roundf(g.x))
	var cy: int = int(roundf(g.y))
	var max_ring: int = int(ceilf(max_dist / _grid_step))

	# 局部化：下面每格都要读位图，用局部变量省掉「成员查表」这一项开销
	var occ: PackedByteArray = _occupied
	var n: int = _grid_n
	var half: int = _grid_half
	var qix: int = cx + half            # 查询格在**0 基下标空间**的坐标
	var qiy: int = cy + half

	var best_x: int = cx                # 返回的是「网格坐标」（= 世界坐标去掉 _grid_base 再除以 _grid_step）
	var best_y: int = cy
	var best_d: float = INF             # 已找到的最近距离（单位 = 格，欧氏）

	# ---------------- ① 自己脚下这一格 ----------------
	# 堆里 44.6% 的格有食物 ⇒ 这条快路径在稠密区命中率很高，命中后 best_d ≤ 1。
	if qix >= 0 and qiy >= 0 and qix < n and qiy < n and occ[qiy * n + qix] == 1:
		var dx0: float = g.x - float(cx)
		var dy0: float = g.y - float(cy)
		best_d = sqrt(dx0 * dx0 + dy0 * dy0)

	# ---------------- ② 4 格块分层环扫 ----------------
	if _n_l1 > 0:
		var lbx: int = qix >> L1_SHIFT
		var lby: int = qiy >> L1_SHIFT
		var ox: int = qix - (lbx << L1_SHIFT)     # 查询格在自身块内的偏移，0..L1_SIZE-1
		var oy: int = qiy - (lby << L1_SHIFT)
		var dl_max: int = (max_ring >> L1_SHIFT) + 2
		for dl in range(dl_max + 1):
			# ---- 剪枝 A（环级，保守下界）：dl·4 − 3 随 dl 单调不减 ⇒ 可以 break ----
			if dl > 0:
				var lb_ring: float = float(dl * L1_SIZE - (L1_SIZE - 1)) - LB_SLACK
				if lb_ring >= best_d or lb_ring > float(max_ring):
					break
			# 块环 dl 的周长（dl==0 时只有查询自己所在的一块）
			var perim: int = 1 if dl == 0 else 8 * dl
			for t in perim:
				var ddx: int = 0
				var ddy: int = 0
				if dl > 0:
					if t < 2 * dl:
						ddx = -dl + t
						ddy = -dl
					elif t < 4 * dl:
						ddx = dl
						ddy = -dl + (t - 2 * dl)
					elif t < 6 * dl:
						ddx = dl - (t - 4 * dl)
						ddy = dl
					else:
						ddx = -dl
						ddy = dl - (t - 6 * dl)
				# ---- 剪枝 B（块级，精确下界）----
				# 块在 x 方向覆盖的细格区间到查询格的**最小**距离：
				#   ddx>0 → 左端最近：ddx·4 − ox
				#   ddx<0 → 右端最近：|ddx|·4 − 3 + ox
				#   ddx=0 → 查询格就在这一列里：0
				var ax: int = 0
				if ddx > 0:
					ax = ddx * L1_SIZE - ox
				elif ddx < 0:
					ax = -ddx * L1_SIZE - (L1_SIZE - 1) + ox
				var ay: int = 0
				if ddy > 0:
					ay = ddy * L1_SIZE - oy
				elif ddy < 0:
					ay = -ddy * L1_SIZE - (L1_SIZE - 1) + oy
				var lb_block: float = float(maxi(ax, ay)) - LB_SLACK
				if lb_block >= best_d:
					continue
				var bx: int = lbx + ddx
				var by: int = lby + ddy
				if bx < 0 or by < 0 or bx >= _n_l1 or by >= _n_l1:
					continue
				if _l1_count[by * _n_l1 + bx] == 0:
					continue
				# ---- 展开这一块的 L1_SIZE² 个细格 ----
				var y0: int = by << L1_SHIFT
				var x0: int = bx << L1_SHIFT
				for yy in range(y0, y0 + L1_SIZE):
					if yy < 0 or yy >= n:
						continue
					# ★ 逐格切比雪夫过滤（**必需**，不是冗余）：块是 4×4，整块的环号不等于每格的环号 ——
					# 环 4 的块里就有切比雪夫 19 格的细格，而 max_ring 可能只有 15。
					# 缺了这一步，感知半径会被悄悄放大最多 ~5 格（15px）：对照实验里
					# 「max_ring=15 却返回切比雪夫 18/19 格的食物」正是这个原因（见报告）。
					if absi(yy - qiy) > max_ring:
						continue
					var row: int = yy * n
					var wy: float = float(yy - half)
					var dy: float = g.y - wy
					for xx in range(x0, x0 + L1_SIZE):
						if xx < 0 or xx >= n or occ[row + xx] == 0:
							continue
						if absi(xx - qix) > max_ring:
							continue
						var dx: float = g.x - float(xx - half)
						var d2: float = dx * dx + dy * dy
						if d2 < best_d * best_d:
							best_d = sqrt(d2)
							best_x = xx - half
							best_y = yy - half
	if best_d == INF:
		return Vector2.INF
	return _grid_base + Vector2(best_x, best_y) * _grid_step

# ===== 搬走一粒食物 =====

## 把一粒食物真正从场景里移除（queue_free），并同步占用位图。
## 【蚂蚁侧必须走这里】直接对 Food 节点 queue_free 会留下「幽灵格」——
## 位图里那一格仍是「有食物」，后来的蚂蚁就会朝一个已经被搬空的格子跑。
## 返回是否真的移除了（已被别的蚂蚁排队删除 / 无效节点 ⇒ false）。
func take_food(food: Node2D) -> bool:
	if food == null or not is_instance_valid(food) or food.is_queued_for_deletion():
		return false
	# 食物必然落在网格点上，所以由世界坐标反推格号是精确的
	var g: Vector2 = (food.global_position - _grid_base) / _grid_step
	var igx: int = int(roundf(g.x)) + _grid_half
	var igy: int = int(roundf(g.y)) + _grid_half
	var idx: int = igy * _grid_n + igx
	if idx >= 0 and idx < _occupied.size() and _occupied[idx] == 1:
		_occupied[idx] = 0
		_remaining = maxi(_remaining - 1, 0)
		# 同步活表：把这一格换成**末位那一粒**，再把长度减一（swap-remove，O(1)）。
		# 顺序无关 ⇒ 不需要保序；漏掉这一步的后果是活表里留下「幽灵粒」，
		# 蚂蚁会被指向一个已经被搬空的点（和位图幽灵格是同一类错误）。
		var slot: int = _live_slot[idx]
		if slot >= 0 and slot < _live_n:
			var last: int = _live_n - 1
			if slot != last:
				_live_g[slot] = _live_g[last]
				_live_cell[slot] = _live_cell[last]
				_live_slot[_live_cell[slot]] = slot
			_live_n = last
			_live_slot[idx] = -1
		# 同步粗层块计数：**必须维护**。粗层若一直显示「这里还有食物」，剪枝就会失效 ——
		# 失效的后果分两级：计数偏大（漏减）⇒ 只是白展开 16 个格子（变慢，不会算错）；
		# 因此减到 0 才停手，靠 `> 0` 判断防止出现负数（负数会被当成"可能有食物"而白跑）。
		var bx: int = igx >> L1_SHIFT
		var by: int = igy >> L1_SHIFT
		if bx >= 0 and by >= 0 and bx < _n_l1 and by < _n_l1:
			var bi: int = by * _n_l1 + bx
			if _l1_count[bi] > 0:
				_l1_count[bi] -= 1
	food.queue_free()
	return true
