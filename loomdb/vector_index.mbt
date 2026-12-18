// ──────────────────────────────────────────────────────────────
// C5 IVF 倒排文件索引：确定性 k-means 簇划分 + 质心点积 nprobe 簇选择 +
// 簇内精确点积堆 top-k。构建/查询全路径无随机源——id 升序输入（Map 迭代
// 序无关化）、均匀取样初始质心、固定迭代轮数、质心求和按簇内 id 序、
// 平手取索引小簇——「同向量同数据 → 同结果」（PLAN 验收确定性）。
// 归簇与查询同用点积最大（与检索语义一致；归一化 embedding 下与 L2 最近
// 等价）。近似模式为 Box::search_vectors 的 opt-in（nprobe 参数），默认
// 精确路径不变；nprobe ≥ 簇数时覆盖全部簇 = 精确解（wbtest 锁死）。
// ──────────────────────────────────────────────────────────────

///|
/// IVF 索引：簇质心 + 各簇成员 id（构建时 entries 按 id 升序遍历 → 各簇
/// 成员天然字典序，簇内遍历顺序确定性）
pub(all) struct IvfIndex {
  centroids : Array[Array[Double]]
  members : Array[Array[String]]
}

///|
/// 确定性 k-means 构建：entries 已按 id 升序；k_eff = min(k, N)；初始
/// 质心 = id 序均匀取样；iters 轮「点积最大归簇（平手取小索引）→ 簇均值
/// 重算（求和按 id 序）」；空簇保留旧质心。浮点求和顺序固定 → 同数据
/// 重建结果逐字节一致。
fn build_ivf_index(
  entries : Array[(String, Array[Double])],
  k : Int32,
  iters : Int32,
) -> IvfIndex {
  let n = entries.length()
  let dim = if n > 0 { entries[0].1.length() } else { 0 }
  let k_eff = if k < 1 { 1 } else if k > n { n } else { k }
  // 初始质心：均匀取样（确定性——无随机源）
  let centroids : Array[Array[Double]] = []
  for c in 0..<k_eff {
    centroids.push(entries[(c * n) / k_eff].1)
  }
  let mut members : Array[Array[String]] = []
  for _ in 0..<iters {
    members = []
    let sums : Array[Array[Double]] = []
    let counts : Array[Int32] = []
    for _c in 0..<k_eff {
      members.push([])
      sums.push(Array::make(dim, 0.0))
      counts.push(0)
    }
    for e in entries {
      let vec = e.1
      let mut best = 0
      let mut best_score = vector_dot(vec, centroids[0])
      for c in 1..<k_eff {
        let score = vector_dot(vec, centroids[c])
        if score > best_score {
          best_score = score
          best = c
        }
      }
      members[best].push(e.0)
      counts[best] = counts[best] + 1
      let sum = sums[best]
      for d in 0..<dim {
        sum[d] = sum[d] + vec[d]
      }
    }
    for c in 0..<k_eff {
      if counts[c] > 0 {
        let sum = sums[c]
        let count = counts[c].to_double()
        let centroid = Array::make(dim, 0.0)
        for d in 0..<dim {
          centroid[d] = sum[d] / count
        }
        centroids[c] = centroid
      }
      // 空簇保留旧质心（确定性）
    }
  }
  { centroids, members, }
}

///|
/// IVF 簇数启发式：N 向量下取 min(32, max(1, N/128 + 1))——10k → 32 簇
///（每簇 ~312）、256 → 3 簇、N ≤ 128 → 1 簇（nprobe=1 即全扫，近似模式
/// 退化为精确）。低基数簇保查询命中密度，高簇数保召回可调空间。
fn ivf_cluster_count(n : Int32) -> Int32 {
  let raw = n / 128 + 1
  if raw < 1 {
    1
  } else if raw > 32 {
    32
  } else {
    raw
  }
}

///|
/// IVF 查询：质心点积降序取前 nprobe 簇（平手取索引小——显式 tie-break
/// 保证确定性）→ 选中簇成员精确点积 → 堆 top-k → 排序键重排（score 降序
/// / id 升序，与精确路径同一契约）。nprobe ≥ 簇数覆盖全部向量 = 精确解。
/// lookup 防御性过滤：成员 id 在向量集缺失或维度不符时跳过（理论上不可
/// 达——索引与向量集同源且写时失效重建）。
fn ivf_search(
  index : IvfIndex,
  lookup : (String) -> Array[Double]?,
  query : Array[Double],
  limit : Int32,
  nprobe : Int32,
) -> Array[VectorHit] {
  let cluster_count = index.centroids.length()
  let order : Array[(Double, Int32)] = []
  for c in 0..<cluster_count {
    order.push((vector_dot(query, index.centroids[c]), c))
  }
  order.sort_by(fn(a, b) {
    if a.0 > b.0 {
      -1
    } else if a.0 < b.0 {
      1
    } else {
      a.1.compare(b.1)
    }
  })
  let probe = if nprobe < cluster_count { nprobe } else { cluster_count }
  let heap : Array[VectorHit] = []
  for i in 0..<probe {
    for vid in index.members[order[i].1] {
      match lookup(vid) {
        Some(vec) =>
          if vec.length() == query.length() {
            vector_hit_heap_offer(
              heap,
              limit,
              { id: vid, score: vector_dot(query, vec), },
            )
          }
        None => ()
      }
    }
  }
  heap.sort_by(vector_hit_rank)
  heap
}
