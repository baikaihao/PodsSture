// SPDX-License-Identifier: BSD-2-Clause
// Copyright (c) 2026, PodsSture by PodsStats（baikaihao） https://github.com/baikaihao/PodsSture

import Foundation
import simd

/// 每次严格读取同一窗口的 60 帧，单位为 g 和弧度每秒，采样率 25 Hz。
/// 233 个运动特征和 339 个相对摆动特征的顺序须与训练时完全相同。
enum HeadFeatures {
    typealias V = SIMD3<Double>
    typealias M = simd_double3x3
    static let count = 572
    // 前 23 项是加速度摘要，接着 23 项是角速度摘要。两组的首项均为向量长度的算术平均。
    static func isLowMotion(_ features: [Float]) -> Bool {
        features.count == count && features[0] < 0.014 && features[23] < 0.11
    }
    private static let identity = matrix_identity_double3x3

    private static func sum(_ v: [Double]) -> Double { v.reduce(0, +) }
    private static func average(_ v: [Double]) -> Double { sum(v) / Double(v.count) }
    private static func average(_ v: [V]) -> V { v.reduce(.zero, +) / Double(v.count) }
    private static func square(_ v: [Double]) -> Double { v.reduce(0) { $0 + $1 * $1 } }
    private static func square(_ v: [V]) -> Double { v.reduce(0) { $0 + simd_length_squared($1) } }
    private static func rms(_ v: [Double]) -> Double { sqrt(square(v) / Double(v.count)) }
    private static func rms(_ v: [V]) -> Double { sqrt(square(v) / Double(v.count)) }
    private static func range(_ v: [Double]) -> Double { v.max()! - v.min()! }
    private static func center(_ v: [Double]) -> [Double] {
        let m = average(v)
        return v.map { $0 - m }
    }
    private static func center(_ v: [V]) -> [V] {
        let m = average(v)
        return v.map { $0 - m }
    }
    private static func quantile(_ sorted: [Double], _ p: Double) -> Double {
        let x = Double(sorted.count - 1) * p, i = Int(x)
        let h = sorted[i], t = sorted[min(i + 1, sorted.count - 1)]
        return h + (t - h) * (x - Double(i))
    }
    private static func cosine(_ a: [Double], _ b: [Double]) -> Double {
        var product = 0.0
        for i in a.indices { product += a[i] * b[i] }
        return product / (sqrt(square(a) * square(b)) + 1e-11)
    }
    private static func block(_ x: [Double], _ n: Int) -> [Double] {
        stride(from: 0, through: x.count - n, by: n).map { x[$0..<$0+n].reduce(0,+) / Double(n) }
    }
    private static func block(_ x: [V], _ n: Int) -> [V] {
        var out = [V]()
        for i in stride(from: 0, through: x.count - n, by: n) {
            out.append(x[i..<(i + n)].reduce(.zero, +) / Double(n))
        }
        return out
    }
    private static func integral(_ x: [V]) -> [V] {
        var v = V.zero
        return x.map { v += $0; return v / 25 }
    }
    private static func smooth(_ v: [V], _ n: Int) -> [V] {
        var values = [V.zero]
        for x in v { values.append(values.last! + x) }
        return (n...v.count).map { (values[$0] - values[$0 - n]) / Double(n) }
    }
    private static func difference(_ v: [V]) -> [V] { (1..<v.count).map { v[$0] - v[$0 - 1] } }
    private static func component(_ x: [V], _ i: Int) -> [Double] { x.map { $0[i] } }
    private static func magnitude(_ x: [V]) -> [Double] { x.map { simd_length($0) } }
    private static func gram(_ a: [V], _ b: [V]) -> M {
        var x = V.zero, y = V.zero, z = V.zero
        for i in a.indices {
            x += a[i] * b[i].x
            y += a[i] * b[i].y
            z += a[i] * b[i].z
        }
        return M(x, y, z)
    }
    private static func trace(_ a: M) -> Double { a[0].x + a[1].y + a[2].z }

    // 只处理对称半正定的三阶协方差矩阵。近乎常量的输入不能除以零。
    private static func eigenRMS(_ w: [V]) -> V {
        let z = center(w)
        var c = gram(z, z) * (1 / Double(w.count))
        // 近秩一的矩阵若用反余弦求根，最小两个特征值的相对误差会放大。
        // Jacobi 旋转直接消去非对角元素，三阶矩阵的运算量很小。
        for _ in 0..<12 {
            var p = 0, q = 1
            if abs(c[0][2]) > abs(c[p][q]) { p = 0; q = 2 }
            if abs(c[1][2]) > abs(c[p][q]) { p = 1; q = 2 }
            let b = c[p][q]
            if abs(b) < abs(trace(c)) * 1e-16 || b == 0 { break }
            let delta = (c[q][q] - c[p][p]) / (2 * b)
            let t = (delta >= 0 ? 1.0 : -1.0) / (abs(delta) + hypot(delta, 1))
            let co = 1 / sqrt(1 + t*t), si = co*t
            c[p][p] -= t*b
            c[q][q] += t*b
            c[p][q] = 0
            c[q][p] = 0
            let j = 3 - p - q
            let x = co * c[j][p] - si * c[j][q]
            let y = si * c[j][p] + co * c[j][q]
            c[j][p] = x
            c[p][j] = x
            c[j][q] = y
            c[q][j] = y
        }
        let eigen = [c[0][0],c[1][1],c[2][2]].sorted()
        return V(sqrt(max(0,eigen[0])), sqrt(max(0,eigen[1])), sqrt(max(0,eigen[2])))
    }

    private static let spectralWindows: [[SIMD2<Double>]] = {
        (1...31).map { k in
            (0..<60).map { j in
                let angle = 2 * Double.pi * Double(j)
                let weight = (0.5 - 0.5 * cos(angle / 59)) / 60
                let v = -angle * Double(k) / 72
                return SIMD2(cos(v), sin(v)) * weight
            }
        }
    }()
    private static func spectrum(_ values: [V]) -> [Double] {
        let z = center(values)
        let power = spectralWindows.map { band in
            var r = V.zero, t = V.zero
            for j in z.indices {
                r += z[j] * band[j].x
                t += z[j] * band[j].y
            }
            return simd_length_squared(r) + simd_length_squared(t)
        }
        var f = [Double]()
        let total = sum(power) + 1e-12
        for bins in [0..<2, 2..<4, 4..<8, 8..<14, 14..<22, 22..<31] {
            let p = power[bins].reduce(0,+)
            f.append(contentsOf: [sqrt(p), p / total])
        }
        f.append(power.max()! / total)
        f.append(power.indices.reduce(0.0) { $0 + Double($1 + 1) * power[$1] } / total)
        return f
    }
    private static func basics(_ a: [V], _ g: [V]) -> [Double] {
        var b = [Double](), f = [Double](), s = [Double]()
        let da = difference(a), dg = difference(g)
        for (v, d) in [(a, da), (g, dg)] {
            for w in [v, d] {
                let h = magnitude(w)
                let mean = average(h), r = rms(h)
                let ordered = h.sorted(), vec = simd_length(average(w))
                let bins = block(h, 12)
                let lo = bins.min()!, hi = bins.max()!
                b += [mean, r, rms(center(h)), vec, quantile(ordered, 0.10), quantile(ordered, 0.5),
                      quantile(ordered, 0.9), lo, hi, lo / (hi + 1e-8), vec / (mean + 1e-8)]
                for j in 0..<3 {
                    let u = rms(component(w, j))
                    s += [u, u / (r + 1e-9)]
                }
                let e = eigenRMS(w)
                f += [e.x,e.y,e.z, e.x / (e.z + 1e-9), e.y / (e.z + 1e-9)]
            }
            let start = b.count - 22
            b.append(b[start+11] / (b[start] + 1e-8))
            let u = integral(v)
            let ext = simd_length(V(range(component(u, 0)), range(component(u, 1)), range(component(u, 2))))
            f += [ext, ext / (b[start] + 1e-8), magnitude(u).max()!]
            for n in [4,12,24] {
                let m = block(v, n)
                let q = rms(m)
                var residual = 0.0
                for j in 0..<(m.count * n) { residual += simd_length_squared(v[j] - m[j/n]) }
                f += [q, q / (b[start+1] + 1e-8), sqrt(residual / Double(m.count * n))]
            }
            f += spectrum(v)
            f += spectrum(magnitude(v).map { V($0,0,0) })
        }
        precondition(b.count == 46 && f.count == 100)
        for index in [0,11,7,8,1,12,3,4,6,5,15,17,16,22] {
            b.append(b[index] / (b[index + 23] + 1e-7))
        }
        for index in [10,13,16,19,15,18,21,22,24,26,28,30,32] {
            f.append(f[index] / (f[index + 50] + 1e-8))
        }
        for (u,v) in [(a,g),(da,dg),(Array(a.dropFirst()),dg),(block(a,8),block(g,8))] {
            let h = magnitude(u), r = magnitude(v)
            b += [cosine(h,r), cosine(center(h),center(r)), average(h) / (average(r) + 1e-9)]
            for j in 0..<3 { s.append(cosine(component(u,j),component(v,j))) }
            var parallel = 0.0, cross = V.zero, level = 0.0
            for i in u.indices {
                parallel += abs(simd_dot(u[i],v[i]))
                cross += simd_cross(u[i],v[i])
                level += h[i] * r[i]
            }
            let den = level + Double(u.count) * 1e-10
            let p = gram(u,v)
            let norm = sqrt(simd_length_squared(p[0]) + simd_length_squared(p[1]) + simd_length_squared(p[2]))
            f += [parallel / den, simd_length(cross) / den, norm / (sqrt(square(u) * square(v)) + 1e-10)]
        }
        precondition(b.count == 72 && f.count == 125 && s.count == 36)
        return b + f + s
    }

    private static let cosines: [[Double]] = {
        (0..<60).map { k in
            let gain = sqrt((k == 0 ? 1.0 : 2.0) / 60)
            return (0..<60).map { gain * cos(Double.pi * Double(k) * (Double($0) + 0.5) / 60) }
        }
    }()
    private static func transform(_ v: [V]) -> [V] {
        cosines.map { row in
            var a = V.zero
            for i in v.indices { a += row[i] * v[i] }
            return a
        }
    }
    private static func relate(_ x: [V], _ y: [V]) -> [Double] {
        let a = magnitude(x), g = magnitude(y), t = a.sorted()
        let u = rms(a), v = rms(g)
        let xx = component(x,0), xy = component(x,1), yx = component(y,0), yy = component(y,1)
        var cross = V.zero, dot = 0.0
        for i in x.indices { cross += simd_cross(x[i],y[i]); dot += simd_dot(x[i],y[i]) }
        var d = [u,v,u / (v + 0.0001),cosine(a,g),cosine(center(a),center(g))]
        d.append(simd_length(cross / Double(x.count)) / (u * v + 0.00001))
        d.append(abs(dot) / (sqrt(square(x)) * sqrt(square(y)) + 1e-8))
        d += [cosine(xx,yy),cosine(xy,yx)]
        for j in 0..<3 { d += [rms(component(x,j)),rms(component(y,j))] }
        let horizontal = sqrt((square(xx) + square(xy)) / Double(x.count))
        let angular = sqrt((square(yx) + square(yy)) / Double(y.count))
        d += [horizontal / (rms(component(x,2)) + 0.0001), rms(yx) / (v + 0.0001), rms(component(y,2)) / (v + 0.0001)]
        d += [horizontal / (angular + 0.0001), rms(xx) / (rms(xy) + 0.0001),
              quantile(t,0.25) / (quantile(t,0.75) + 0.0001),
              rms(xx) / (rms(yy) + 0.0001), rms(xy) / (rms(yx) + 0.0001)]
        precondition(d.count == 23)
        return d
    }
    private static func rigid(_ a: [V], _ g: [V]) -> [Double] {
        let p = gram(g,g)
        let matrix = identity * (trace(p) + 0.000001) - p
        var h = V.zero
        for i in g.indices { h += simd_cross(a[i],g[i]) }
        let r = matrix.inverse * h
        let diff = a.indices.map { a[$0] - simd_cross(g[$0],r) }
        let residual = sqrt(square(diff))
        return [simd_length(r),r.x,r.y,r.z,residual / (sqrt(square(a)) + 1e-6),residual,
                magnitude(block(diff,6)).min()!, rms(component(diff,2)) / (rms(diff) + 0.00001)]
    }
    private static func sway(_ acc: [V], _ rate: [V]) -> [Double] {
        // 只需要相对第一帧的旋转。用相邻角速度的平均量积分，不使用绝对朝向。
        var m = identity
        var a = [V](), g = [V](), alpha = [V]()
        for i in acc.indices {
            if i > 0 {
                let r = (rate[i] + rate[i - 1]) / 50
                let angle = simd_length(r)
                if angle > 1e-18 { m = m * M(simd_quatd(angle: angle, axis: r / angle)) }
            }
            a.append(m * (acc[i] * 9.80665))
            g.append(m * rate[i])
            if i > 0 && i+1 < rate.count {
                alpha.append(m * ((rate[i+1] - rate[i-1]) * 12.5))
            }
        }
        let lowA = center(a), lowG = center(g)
        let middle = Array(a[1..<59])
        var out = relate(lowA,lowG) + relate(center(middle),alpha)
        let ta = transform(a), tg = transform(g)
        for k in [1..<4,4..<9,9..<17,17..<27,27..<45,45..<60] {
            out += relate(Array(ta[k]),Array(tg[k]))
        }
        for z in [ta,tg] {
            for i in -1..<3 {
                let u = i < 0 ? magnitude(z) : component(z,i)
                for (lo,mid,hi) in [(1,6,36),(5,15,35),(1,15,60)] {
                    out.append(rms(Array(u[lo..<mid])) / (rms(Array(u[mid..<hi])) + 0.00001))
                }
            }
        }
        for n in [5,13,27] {
            let sa = center(smooth(a,n)), sg = center(smooth(g,n))
            out += relate(sa,sg)
            for z in [sa,sg] {
                let p = magnitude(z)
                out += [p.min()!,p.max()!,simd_length(z[0] - z.last!) / (rms(p) + 0.0001)]
            }
        }
        let vel = integral(lowA), angle = integral(g), position = integral(center(vel))
        for i in 0..<3 {
            let r = component(angle,i)
            out += [rms(center(component(vel,i))),rms(center(r)),range(r),range(component(position,i))]
        }
        out += rigid(Array(lowA[1..<59]),alpha)
        out += rigid(lowA,lowG)
        out += rigid(Array(ta[1..<12]),Array(tg[1..<12]))
        out += rigid(vel,g)
        precondition(out.count == 339)
        return out
    }

    static func extract(acceleration: [V], rotation: [V]) -> [Float]? {
        guard acceleration.count == 60 && rotation.count == 60 else { return nil }
        guard acceleration.allSatisfy({ simd_length_squared($0) < 10000 }),
              rotation.allSatisfy({ simd_length_squared($0) < 1_000_000 }) else { return nil }
        let output = (basics(acceleration,rotation) + sway(acceleration,rotation)).map(Float.init)
        guard output.count == count, output.allSatisfy(\.isFinite) else { return nil }
        return output
    }
}
