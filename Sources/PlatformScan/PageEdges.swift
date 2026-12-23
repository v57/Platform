import Foundation

/// Where a page's edges are in a small picture of it, in plain Swift: the straight lines its brightness changes along
/// (a Hough transform), and of the four-sided shapes they make the one whose sides are edges all along. For systems
/// without a page detector of their own.
nonisolated enum PageEdges {
  /// The longer side of the picture `quad` works on.
  static let side = 240

  private struct Line {
    /// The normal's angle (0..<π) and the distance from the corner along it
    var angle: Double
    var distance: Double
    var votes: Double
  }

  /// `rgba`: 4 bytes a pixel, rows top to bottom. nil when no page stands out.
  static func quad(rgba: [UInt8], width: Int, height: Int) -> PageQuad? {
    guard width >= 32, height >= 32, rgba.count >= width * height * 4 else { return nil }
    var gray = [Float](repeating: 0, count: width * height)
    for i in 0..<width * height { gray[i] = Float(rgba[i * 4]) * 0.3 + Float(rgba[i * 4 + 1]) * 0.59 + Float(rgba[i * 4 + 2]) * 0.11 }
    // Text and texture are fine detail, the page's border isn't.
    for _ in 0..<3 { gray = blurred(gray, width: width, height: height) }

    var strength = [Float](repeating: 0, count: width * height)
    var direction = [Float](repeating: 0, count: width * height)
    for y in 1..<height - 1 {
      for x in 1..<width - 1 {
        let i = y * width + x
        let right = gray[i - width + 1] + 2 * gray[i + 1] + gray[i + width + 1]
        let left = gray[i - width - 1] + 2 * gray[i - 1] + gray[i + width - 1]
        let below = gray[i + width - 1] + 2 * gray[i + width] + gray[i + width + 1]
        let above = gray[i - width - 1] + 2 * gray[i - width] + gray[i - width + 1]
        let gx = right - left, gy = below - above
        strength[i] = (gx * gx + gy * gy).squareRoot()
        direction[i] = Float(atan2(Double(gy), Double(gx)))
      }
    }
    // The strongest tenth of the picture, and never less than a faint step.
    let sorted = strength.sorted()
    let threshold = max(sorted[sorted.count * 9 / 10], 12)
    var isEdge = [Bool](repeating: false, count: width * height)
    for y in 2..<height - 2 {
      for x in 2..<width - 2 {
        let i = y * width + x
        guard strength[i] >= threshold else { continue }
        // Only the ridge: the strongest across the edge.
        let dx = Int(cos(Double(direction[i])).rounded()), dy = Int(sin(Double(direction[i])).rounded())
        let step = dy * width + dx
        isEdge[i] = strength[i] >= strength[i + step] && strength[i] >= strength[i - step]
      }
    }

    let lines = strongestLines(isEdge, strength, direction, width: width, height: height)
    return bestQuad(lines, isEdge, width: width, height: height)
  }

  private static func blurred(_ source: [Float], width: Int, height: Int) -> [Float] {
    var result = source
    for y in 1..<height - 1 {
      for x in 1..<width - 1 {
        let i = y * width + x
        let rows = source[i - width - 1] + source[i - width] + source[i - width + 1] + source[i - 1] + source[i] + source[i + 1]
        result[i] = (rows + source[i + width - 1] + source[i + width] + source[i + width + 1]) / 9
      }
    }
    return result
  }

  private static func strongestLines(
    _ isEdge: [Bool], _ strength: [Float], _ direction: [Float], width: Int, height: Int
  ) -> [Line] {
    let angles = 90, reach = Int(hypot(Double(width), Double(height)).rounded(.up))
    let buckets = 2 * reach / 2 + 1
    let sines = (0..<angles).map { sin(Double($0) * .pi / Double(angles)) }
    let cosines = (0..<angles).map { cos(Double($0) * .pi / Double(angles)) }
    var votes = [Double](repeating: 0, count: angles * buckets)
    for y in 0..<height {
      for x in 0..<width where isEdge[y * width + x] {
        // A line runs across the change of brightness: only the angles near it get the vote.
        var normal = Double(direction[y * width + x])
        if normal < 0 { normal += .pi }
        let center = Int((normal / .pi * Double(angles)).rounded())
        for offset in -4...4 {
          let a = (center + offset + angles) % angles
          let distance = Double(x) * cosines[a] + Double(y) * sines[a]
          votes[a * buckets + Int((distance + Double(reach)) / 2)] += 1
        }
      }
    }
    var lines: [Line] = []
    while lines.count < 16 {
      guard let best = votes.indices.max(by: { votes[$0] < votes[$1] }), votes[best] >= Double(min(width, height)) / 6 else { break }
      let a = best / buckets, d = best % buckets
      lines.append(Line(angle: Double(a) * .pi / Double(angles), distance: Double(d) * 2 + 1 - Double(reach), votes: votes[best]))
      // Nothing else this close to it. Past the last angle the distance's sign turns.
      for da in -5...5 {
        let wraps = a + da < 0 || a + da >= angles
        let other = (a + da + angles) % angles
        let center = wraps ? buckets - 1 - d : d
        for db in -5...5 where (0..<buckets).contains(center + db) { votes[other * buckets + center + db] = 0 }
      }
    }
    return lines
  }

  private static func bestQuad(_ lines: [Line], _ isEdge: [Bool], width: Int, height: Int) -> PageQuad? {
    let w = Double(width), h = Double(height)
    func between(_ a: Line, _ b: Line) -> Double {
      let turn = abs(a.angle - b.angle)
      return min(turn, .pi - turn)
    }
    func crossing(_ a: Line, _ b: Line) -> PagePoint? {
      let determinant = cos(a.angle) * sin(b.angle) - sin(a.angle) * cos(b.angle)
      guard abs(determinant) > 0.2 else { return nil }
      let x = (a.distance * sin(b.angle) - b.distance * sin(a.angle)) / determinant
      let y = (b.distance * cos(a.angle) - a.distance * cos(b.angle)) / determinant
      guard x > -0.03 * w, x < 1.03 * w, y > -0.03 * h, y < 1.03 * h else { return nil }
      return PagePoint(x: x, y: y)
    }
    /// How much of a side lies on edges
    func support(_ a: PagePoint, _ b: PagePoint) -> Double {
      let length = hypot(b.x - a.x, b.y - a.y), count = max(8, Int(length / 2))
      let nx = -(b.y - a.y) / max(length, 1), ny = (b.x - a.x) / max(length, 1)
      var hits = 0
      for i in 1..<count {
        let t = Double(i) / Double(count)
        let found = [-2.0, -1, 0, 1, 2].contains { off in
          let x = Int((a.x + (b.x - a.x) * t + nx * off).rounded()), y = Int((a.y + (b.y - a.y) * t + ny * off).rounded())
          return x >= 0 && y >= 0 && x < width && y < height && isEdge[y * width + x]
        }
        if found { hits += 1 }
      }
      return Double(hits) / Double(count - 1)
    }

    var pairs: [(Line, Line)] = []
    for (i, a) in lines.enumerated() {
      for b in lines[(i + 1)...] where between(a, b) < 0.6 { pairs.append((a, b)) }
    }
    var best: (quad: PageQuad, score: Double)?
    for (i, one) in pairs.enumerated() {
      for two in pairs[(i + 1)...] where between(one.0, two.0) > 0.9 && between(one.1, two.1) > 0.9 {
        guard let a = crossing(one.0, two.0), let b = crossing(one.0, two.1), let c = crossing(one.1, two.1), let d = crossing(one.1, two.0)
        else { continue }
        let corners = [a, b, c, d]
        var area = 0.0
        for k in 0..<4 {
          let p = corners[k], q = corners[(k + 1) % 4]
          area += p.x * q.y - q.x * p.y
        }
        area = abs(area) / 2 / (w * h)
        guard area > 0.15 else { continue }
        let supports = (0..<4).map { support(corners[$0], corners[($0 + 1) % 4]) }
        guard let weakest = supports.min(), weakest > 0.45 else { continue }
        let score = supports.reduce(0, +) / 4 + weakest / 2 + area / 4
        if score > (best?.score ?? 0) { best = (ordered(corners, width: w, height: h), score) }
      }
    }
    return best?.quad
  }

  /// The corners by where they are: clockwise from the one nearest the picture's top left.
  private static func ordered(_ corners: [PagePoint], width: Double, height: Double) -> PageQuad {
    let cx = corners.map(\.x).reduce(0, +) / 4, cy = corners.map(\.y).reduce(0, +) / 4
    let around = corners.sorted { atan2($0.y - cy, $0.x - cx) < atan2($1.y - cy, $1.x - cx) }
    let first = around.indices.min { around[$0].x + around[$0].y < around[$1].x + around[$1].y } ?? 0
    let points = (0..<4).map { index -> PagePoint in
      let p = around[(first + index) % 4]
      return PagePoint(x: min(max(p.x / width, 0), 1), y: min(max(p.y / height, 0), 1))
    }
    return PageQuad(topLeft: points[0], topRight: points[1], bottomRight: points[2], bottomLeft: points[3])
  }
}
