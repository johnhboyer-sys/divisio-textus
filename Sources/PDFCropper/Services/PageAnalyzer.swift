import Foundation
import CoreGraphics

/// Heuristics that seed each page's split line, classification, and crop boxes.
/// Everything here is best-effort — the user corrects results in the editor.
enum PageAnalyzer {

    struct Result {
        var classification: PageClassification
        var splitX: Double
        var leftCrop: CropRect
        var rightCrop: CropRect
        /// No content was found on that side (a blank page).
        var leftBlank = false
        var rightBlank = false
        /// Whole page only: what each side shows of its sheet (see `sheet`).
        var leftSheet: Sheet?
        var rightSheet: Sheet?
    }

    /// The padding round the ink a text block takes in, as a share of the page.
    static let textPad = 0.012

    /// Analyze one rendered page. `forced` (spread or single) overrides the
    /// automatic guess, e.g. when the user changes a page's type; `split` keeps a
    /// gutter already found instead of looking for it again. `target` says what
    /// the crops take in; for whole pages, `turns` are the angles each side of
    /// `cgImage` was straightened by, so the crops keep clear of the corners
    /// the turn left empty. `region` is the page's trim: the type, split and
    /// crops are found inside it (the caller paints the rest as scanner bed).
    static func analyze(cgImage: CGImage, as forced: PageClassification? = nil, split: Double? = nil,
                        target: CropTarget = .text, turns: (left: Double, right: Double) = (0, 0),
                        region: CropRect = .full) -> Result {
        var r = analyzeText(cgImage: cgImage, as: forced, split: split, region: region)
        guard target == .page, let g = GrayBuffer(cgImage: cgImage) else { return r }
        // Never less than the text block: on a tight scan turned a long way, the
        // corners left empty can reach into the printed text, and text beats a
        // clean corner.
        func page(_ side: Range<Double>, _ turned: Double, _ text: CropRect, _ blank: Bool,
                  edges: (left: Double?, right: Double?) = (nil, nil)) -> CropRect {
            var (found, seen) = paperBox(g, xRange: side, turned: turned)
            // Past a band beyond the page's edge (see `outerBand`), nothing is page.
            if let e = edges.left, e > found.minX { found.width = max(0, found.maxX - e); found.x = e }
            if let e = edges.right, e < found.maxX { found.width = max(0, e - found.minX) }
            var paper = found
            // A spread's page runs to the split, its fold (John, 2026-11-20): the
            // fold's shadow is part of the page, so the page keeps its true size.
            if r.classification == .spread {
                if side.upperBound == r.splitX { paper.width = r.splitX - paper.minX }
                else { paper.width = paper.maxX - r.splitX; paper.x = r.splitX }
            }
            guard !blank else { return paper }
            // Where the sheet meets the scanner's background, the text block's
            // padding stops at the sheet's edge (John, 2026-11-23): its ink stays.
            var t = text
            if seen[0], t.minX < found.minX { let e = min(found.minX, t.minX + textPad); t.width -= e - t.x; t.x = e }
            if seen[1], t.maxX > found.maxX { t.width = max(found.maxX, t.maxX - textPad) - t.x }
            if seen[2], t.minY < found.minY { let e = min(found.minY, t.minY + textPad); t.height -= e - t.y; t.y = e }
            if seen[3], t.maxY > found.maxY { t.height = max(found.maxY, t.maxY - textPad) - t.y }
            return paper.union(t)
        }
        // The sheet's edges are looked for in finer detail: a page size is
        // measured to the percent.
        let fine = GrayBuffer(cgImage: cgImage, maxDim: 1600) ?? g
        let lo = region.minX, hi = region.maxX
        // A band beyond a page's outer edge is no print: the text stops at the edge.
        func trimmed(_ text: CropRect, _ blank: Bool, left: Bool, right: Bool, width: Double) -> (CropRect, (left: Double?, right: Double?)) {
            guard !blank else { return (text, (nil, nil)) }
            var t = text
            let l = left ? outerBand(g, text: t, fromLeft: true, pageWidth: width) : nil
            if let l { t.width -= l - t.x; t.x = l }
            let r = right ? outerBand(g, text: t, fromLeft: false, pageWidth: width) : nil
            if let r { t.width = r - t.x }
            return (t, (l, r))
        }
        if r.classification == .spread {
            let (lt, le) = trimmed(r.leftCrop, r.leftBlank, left: true, right: false, width: r.splitX - lo)
            let (rt, re) = trimmed(r.rightCrop, r.rightBlank, left: false, right: true, width: hi - r.splitX)
            r.leftSheet = sheet(fine, xRange: lo..<r.splitX, turned: turns.left, text: r.leftBlank ? nil : lt)
            r.rightSheet = sheet(fine, xRange: r.splitX..<hi, turned: turns.right, text: r.rightBlank ? nil : rt)
            r.leftCrop = page(lo..<r.splitX, turns.left, lt, r.leftBlank, edges: le)
            r.rightCrop = page(r.splitX..<hi, turns.right, rt, r.rightBlank, edges: re)
        } else {
            let (t, e) = trimmed(r.leftCrop, r.leftBlank, left: true, right: true, width: hi - lo)
            r.leftSheet = sheet(fine, xRange: lo..<hi, turned: turns.left, text: r.leftBlank ? nil : t)
            r.leftCrop = page(lo..<hi, turns.left, t, r.leftBlank, edges: e)
        }
        return r
    }

    /// Beyond a page's outer edge, a band the page's height that the text block took
    /// in: the edges of the leaves below it (Freudenthal 1999, scan 80) or a strip of
    /// bed tilted by straightening (Riezler 1940). Walking in from the block's outer
    /// side (`fromLeft`, else its right): ink within the padding, then columns of it,
    /// together inked in 90% of the scan's whole height (text leaves the space between
    /// its lines white; a picture, a table or a rule has margins above and below), 1%
    /// to 12% of the page (`pageWidth`, a share of the scan) wide (a thick book's leaves), then a gap with no
    /// more than specks of ink (1% of the rows; a corner of bed in the scan's top or foot 5% aside), then print. Returns where the page begins (the gap's
    /// outer end, normalized), or nil (Codex review, 2026-11-23). A band whose inner
    /// edge has a rule turning in from it is a frame's side, and print; so is one that
    /// runs off neither the scan's top nor its foot, or whose innermost ink keeps to
    /// the text's lines (line numbers beside it).
    static func outerBand(_ g: GrayBuffer, text: CropRect, fromLeft: Bool, pageWidth: Double) -> Double? {
        let W = g.width, H = g.height
        let y0 = max(0, Int(text.minY * Double(H))), y1 = min(H, Int((text.maxY * Double(H)).rounded(.up)))
        let x0 = max(0, Int(text.minX * Double(W))), x1 = min(W, Int((text.maxX * Double(W)).rounded(.up)))
        guard y1 - y0 > 20, x1 - x0 > 20 else { return nil }
        let ink = g.paperLevel(columns: x0..<x1) * 0.75
        func inked(_ x: Int, _ y: Int) -> Bool { Double(g.value(x, y)) < ink }
        // Columns are judged inside the scan's top and foot 5%, where a corner of bed may reach in.
        let middle = (H / 20)..<(H - H / 20)
        func rows(_ x: Int) -> Int { middle.filter { inked(x, $0) }.count }
        let step = fromLeft ? 1 : -1, start = fromLeft ? x0 : x1 - 1
        func inside(_ x: Int) -> Bool { x >= x0 && x < x1 }
        let pad = Int((textPad * Double(W)).rounded(.up)) + 2, clear = max(1, H / 100)
        let page = pageWidth * Double(W)
        let widest = Int(page * 0.12), narrowest = max(2, Int(page * 0.01)), gapWidth = max(3, W / 200)
        var x = start
        while inside(x), abs(x - start) <= pad, rows(x) <= clear { x += step }
        guard inside(x), abs(x - start) <= pad else { return nil }
        let first = x
        var last = x, gap = 0
        var covered = [Bool](repeating: false, count: H)
        while inside(x), abs(x - first) <= widest + gapWidth {
            if rows(x) > clear {
                last = x; gap = 0
                for y in 0..<H where inked(x, y) { covered[y] = true }
            } else {
                gap += 1
                if gap >= gapWidth { break }
            }
            x += step
        }
        let width = abs(last - first) + 1
        guard gap >= gapWidth, width >= narrowest, width <= widest,
              10 * covered.filter({ $0 }).count >= 9 * covered.count else { return nil }
        // It runs off the scan's top or foot (within 2%), as leaves' edges and bed
        // do; a picture or a rule has its margins (Codex review, round 3).
        let edgeRows = max(1, H / 50)
        guard covered[..<edgeRows].contains(true) || covered[(H - edgeRows)...].contains(true) else { return nil }
        // Its innermost ink (back to the first white column, at most a quarter of
        // it) is no column of line numbers: those keep to the text's lines and leave
        // the white between them white; the fading edges of leaves fleck it too
        // (Codex review, rounds 3 and 4). Judged from 4 rows up; specks that happen
        // to sit on the lines only leave a strip of bed in.
        var inner = [Bool](repeating: false, count: H)
        var c = last
        while abs(c - last) < max(1, width / 4), rows(c) > clear {
            for y in middle where inked(c, y) { inner[y] = true }
            c -= step
        }
        var lines = [Bool](repeating: false, count: H)
        var p = x
        while inside(p), rows(p) <= clear { p += step }
        for c in stride(from: p, to: p + step * max(4, W / 50), by: step) where inside(c) {
            for y in middle where inked(c, y) { lines[y] = true }
        }
        // Ink running on from the middle's top or foot, past breaks of a row or
        // two, is bed over the sheet's corner (Freudenthal 23, 107), not numbers.
        var lo = middle.lowerBound, hi = middle.upperBound
        while lo < hi, (lo..<min(hi, lo + 3)).contains(where: { inner[$0] }) { lo += 1 }
        while hi > lo, (max(lo, hi - 3)..<hi).contains(where: { inner[$0] }) { hi -= 1 }
        let innerRows = (lo..<hi).filter { inner[$0] }
        if innerRows.count >= 4 {
            let between = innerRows.filter { y in !(max(0, y - 1)...min(H - 1, y + 1)).contains { lines[$0] } }.count
            guard 10 * between >= innerRows.count else { return nil }
        }
        // A frame's side, not a band: a rule turns in from the band's inner edge
        // and runs on across the gap (the score's synth-2-0: a frame beside a soft
        // shadow). Leaves' edges and bed stop at the gap. Bed over the sheet's
        // corner turns in too, but is inked on back to the scan's top or foot,
        // bar a row or two (Freudenthal 34, 56); a frame's rule has paper there.
        let reach = gapWidth + max(4, W / 50)
        for y in 0..<H {
            var k = last, run = 0, miss = 0
            while inside(k), miss <= 1, run < reach {
                if inked(k, y) { run += miss + 1; miss = 0 } else { miss += 1 }
                k += step
            }
            guard run >= reach else { continue }
            let c = last + step * (reach / 2)
            let toEdge = y < H / 2 ? 0..<y : (y + 1)..<H
            if toEdge.filter({ !inked(c, $0) }).count > 2 { return nil }
        }
        // Print beyond the gap: the band is not the whole block.
        var k = x
        while inside(k), rows(k) <= clear { k += step }
        guard inside(k) else { return nil }
        return Double(fromLeft ? last + 1 : last) / Double(W)
    }

    private static func analyzeText(cgImage: CGImage, as forced: PageClassification?, split: Double?,
                                    region: CropRect) -> Result {
        guard let gray = GrayBuffer(cgImage: cgImage) else {
            return Result(classification: .spread,
                          splitX: 0.5,
                          leftCrop: CropRect(x: 0.02, y: 0.02, width: 0.46, height: 0.96),
                          rightCrop: CropRect(x: 0.52, y: 0.02, width: 0.46, height: 0.96))
        }

        let aspect = Double(cgImage.width) * region.width / (Double(cgImage.height) * region.height)
        // Landscape-ish pages are almost certainly two-page spreads; tall pages
        // are likely a single page. This is just a starting guess.
        let isSpread = forced.map { $0 == .spread } ?? (aspect >= 1.15)

        let splitX = isSpread ? (split ?? detectGutter(gray, region: region)) : 0.5

        if isSpread {
            let left = textBounds(gray, xRange: region.minX..<splitX)
            let right = textBounds(gray, xRange: splitX..<region.maxX)
            return Result(classification: .spread,
                          splitX: splitX,
                          leftCrop: left.crop,
                          rightCrop: right.crop,
                          leftBlank: left.blank,
                          rightBlank: right.blank)
        } else {
            let whole = textBounds(gray, xRange: region.minX..<region.maxX)
            return Result(classification: .single,
                          splitX: 0.5,
                          leftCrop: whole.crop,
                          rightCrop: CropRect(x: 0.52, y: 0.02, width: 0.46, height: 0.96),
                          leftBlank: whole.blank)
        }
    }

    /// Find the gutter. Many scans have a binding shadow, a dark band down the
    /// middle: that is the gutter. Others show a clean white gap between the
    /// pages, often off center: then the gutter is the middle of the widest
    /// ink-free run of columns in the central 30–70% of the spread, even a narrow
    /// one when nothing wider is there. All of it within `region`, the page's trim.
    static func detectGutter(_ g: GrayBuffer, region: CropRect = .full) -> Double {
        let W = Double(g.width), H = Double(g.height)
        // The trim in pixels, and a share of its width from its left edge.
        let rx0 = max(0, Int(W * region.minX)), rx1 = min(g.width, Int(W * region.maxX))
        let ry0 = max(0, Int(H * region.minY)), ry1 = min(g.height, Int(H * region.maxY))
        let rw = rx1 - rx0
        func across(_ f: Double) -> Int { rx0 + Int(Double(rx1 - rx0) * f) }
        let lo = across(0.30)
        let hi = across(0.70)
        guard hi > lo, ry1 > ry0 else { return region.minX + region.width / 2 }

        let paper = g.paperLevel(columns: rx0..<rx1)

        // 1. A binding shadow, deep or soft grey, or just the fold's thin line:
        //    the darkest central column that is inked nearly top to bottom. A
        //    dark picture reaching the middle has paper above and below it,
        //    text never fills a column more than about 40%, and a frame's side
        //    has the frame's top and bottom running off its ends.
        let shadowLo = across(0.40), shadowHi = across(0.60)
        let rows0 = ry0 + (ry1 - ry0) / 20, rows1 = ry1 - (ry1 - ry0) / 20
        func inkedRows(_ x: Int) -> Int { (rows0..<rows1).filter { Double(g.value(x, $0)) < paper * 0.75 }.count }
        // A box's side has rules running off from its ends; a fold has none,
        // and runs on to the scan's edge, where a dark edge line can meet it
        // (so ends in the top and bottom 5% don't count). Every stretch of ink
        // down the column has its ends looked at (a lighter row or two bridged),
        // not just the first and last ink in it: a strip of scanner bed at the
        // scan's edge, or a heading set above a box, can share the column
        // beyond the box's corners. A short stretch in a break of the line,
        // with the line going on just above and below it (a head's underline
        // touching the fold), is no side; nor is a rule running off both ways
        // where the line goes on just past it (one crossing a broken fold).
        // `slope`: the line leans, by that many columns a row, through x at mid-height.
        // `whole`: its ends in the outer 5% of rows count too, short of the
        // scan's edge, where a thin rule turning off one way only is a frame's
        // corner (an edge line runs off both ways; bed is no thin rule).
        func cornered(_ x0: Int, _ rows: Range<Int>, slope: Double = 0, whole: Bool = false) -> Bool {
            let midRow = (ry0 + ry1) / 2
            func at(_ y: Int) -> Int { min(g.width - 1, max(0, x0 + Int((Double(y - midRow) * slope).rounded()))) }
            let inked = rows.filter { y in (max(0, at(y) - 1)...min(g.width - 1, at(y) + 1)).contains { Double(g.value($0, y)) < paper * 0.75 } }
            let long = max(3, (ry1 - ry0) / 25), near = max(4, (ry1 - ry0) / 50)
            var ends: [(row: Int, onward: Bool)] = []          // onward: the line goes on just past this end
            var start = 0
            for i in inked.indices where i == inked.count - 1 || inked[i + 1] - inked[i] > 3 {
                let top = inked[start], bottom = inked[i]
                let above = start > 0 && top - inked[start - 1] <= near
                let below = i < inked.count - 1 && inked[i + 1] - bottom <= near
                if bottom - top + 1 >= long || !(above && below) {
                    ends.append((top, above))
                    ends.append((bottom, below))
                }
                start = i + 1
            }
            let reach = max(3, rw * 3 / 100)
            // A rule leaning with the line drifts across rows: a pixel above or below counts.
            let drift = slope == 0 ? 0 : 1
            func rule(_ y: Int, _ step: Int) -> Bool {
                var n = 0, cx = at(y) + 2 * step
                func inked(_ x: Int) -> Bool {
                    (max(0, y - drift)...min(g.height - 1, y + drift)).contains { Double(g.value(x, $0)) < paper * 0.75 }
                }
                while cx >= 0, cx < g.width, n < reach, inked(cx) { n += 1; cx += step }
                return n >= reach
            }
            return ends.contains { end in
                let by = max(0, end.row - 2)...min(g.height - 1, end.row + 2)
                guard end.row > rows0 && end.row < rows1 else {
                    func thin(_ y: Int, _ step: Int) -> Bool {
                        rule(y, step) && !(y - 4 >= 0 && rule(y - 4, step)) && !(y + 4 < g.height && rule(y + 4, step))
                    }
                    // Not where the line runs off the scan or trim: what lies beyond is unseen.
                    return whole && end.row - ry0 > 4 && ry1 - 1 - end.row > 4
                        && by.contains { thin($0, -1) != thin($0, 1) } && !by.contains { rule($0, -1) && rule($0, 1) }
                }
                return by.contains { rule($0, -1) || rule($0, 1) }
                    && !(end.onward && by.contains { rule($0, -1) && rule($0, 1) })
            }
        }
        // Facing pages have much the same inner margins, so the fold lies about
        // midway between the two pages' text, a little off where a page curves.
        // Dense dark areas (a black shadow, a picture, the scanner bed) are not
        // text and are passed over; with no text near on one side, any place goes.
        func darkShare(_ x: Int) -> Double {
            Double((rows0..<rows1).filter { Double(g.value(x, $0)) < paper * 0.5 }.count) / Double(rows1 - rows0)
        }
        // Midway between the nearest text on either side of x, if there is text
        // on both sides within reach and nothing dark (a picture, say) there.
        func textMiddle(_ x: Int) -> Double? {
            let reach = rw * 15 / 100, band = darkShare(x) > 0.45
            func textEdge(_ step: Int) -> Int? {
                // Past the fold's own mark: a dark band with its ragged edges,
                // or a few columns for a thin line.
                var cx = x + step * max(2, rw / 200)
                if band { cx = x; while cx >= 0, cx < g.width, abs(cx - x) <= reach, darkShare(cx) > 0.005 { cx += step } }
                while cx >= 0, cx < g.width, abs(cx - x) <= reach {
                    let dark = darkShare(cx)
                    if dark > 0.005 && dark <= 0.45 { return cx }
                    cx += step
                }
                return nil
            }
            guard let l = textEdge(-1), let r = textEdge(1) else { return nil }
            let m = (l + r) / 2
            guard (m - 1...m + 1).allSatisfy({ darkShare($0) <= 0.005 }) else { return nil }
            return Double(l + r) / 2
        }
        func centred(_ x: Int) -> Bool {
            guard let m = textMiddle(x) else { return true }
            return abs(Double(x) - m) <= max(2, Double(rw) * 0.02)
        }
        var darkestX = across(0.5), darkestMean = Double.greatestFiniteMagnitude
        var shadowX: Int?, shadowMean = Double.greatestFiniteMagnitude
        for x in shadowLo..<shadowHi {
            let m = g.columnMean(x)
            if m < darkestMean { darkestMean = m; darkestX = x }
            guard m < shadowMean else { continue }
            let full = { (x: Int) in Double(inkedRows(x)) >= 0.85 * Double(rows1 - rows0) }
            guard full(x) else { continue }
            // A thin line with box corners is a frame's side, not the fold.
            let near = max(2, rw / 130)
            let thin = !(x - near >= 0 && full(x - near)) && !(x + near < g.width && full(x + near))
            if thin && cornered(x, ry0..<ry1) { continue }
            shadowMean = m; shadowX = x
        }
        if let shadowX { return Double(shadowX) / Double(g.width) }

        // 1b. A softer binding shadow, too pale to count as ink: paper greyed
        //     nearly top to bottom (text leaves a column's usual level alone; a
        //     picture leaves paper above and below it), darkest at the fold and
        //     clearly lighter again on both sides (unlike light falling off
        //     across the whole scan). Between it and white paper on one side
        //     there must be no print, only the fold's own line and shadow
        //     grain: a tinted panel with print beside it is no fold. And it too
        //     lies about midway between the pages' text.
        func median(_ x: Int) -> Double {
            let values = (rows0..<rows1).map { g.value(x, $0) }.sorted()
            return Double(values[values.count / 2])
        }
        var foldX: Int?, foldLevel = Double.greatestFiniteMagnitude
        func shaded(_ x: Int) -> Bool {
            Double((rows0..<rows1).filter { Double(g.value(x, $0)) < paper * 0.93 }.count) >= 0.85 * Double(rows1 - rows0)
        }
        for x in shadowLo..<shadowHi where shaded(x) {
            let near = max(2, rw / 130)                       // a frame's side, as in step 1
            let thin = !(x - near >= 0 && shaded(x - near)) && !(x + near < g.width && shaded(x + near))
            if thin && cornered(x, ry0..<ry1) { continue }
            let level = median(x)
            if level < foldLevel { foldLevel = level; foldX = x }
        }
        if let foldX {
            let reach = max(2, rw * 8 / 100), lighter = foldLevel + 0.1 * paper
            let left = (max(0, foldX - reach)..<foldX).contains { median($0) >= lighter }
            let right = ((foldX + 1)..<min(g.width, foldX + reach + 1)).contains { median($0) >= lighter }
            func share(_ x: Int, below level: Double) -> Double {
                Double((rows0..<rows1).filter { Double(g.value(x, $0)) < paper * level }.count) / Double(rows1 - rows0)
            }
            func clear(_ step: Int) -> Bool {
                var x = foldX + step * max(2, rw / 200)       // past the fold's own line
                while x >= 0, x < g.width {
                    if share(x, below: 0.75) <= 0.005 { return true }   // white paper
                    if share(x, below: 0.5) > 0.005 { return false }    // print, even a line or two: far darker than shadow grain
                    x += step
                }
                return false
            }
            if left && right && (clear(-1) || clear(1)) {
                if centred(foldX) { return Double(foldX) / Double(g.width) }
                if let m = textMiddle(foldX) { return m / Double(g.width) }
            }
        }

        // 1c. The fold's thin line on a scan laid a degree or two off square: no
        //     one column holds it, but a straight line leaning that little does,
        //     inked nearly top to bottom as step 1 asks (text never lines up so).
        //     The fold runs on to the page's top and bottom; a frame's side,
        //     leaning with the page, stops short of them, at its corners. The
        //     fold is where the line crosses the page's middle row.
        do {
            let midRow = (ry0 + ry1) / 2, span = rows1 - rows0, end = max(1, span / 20)
            let lean = max(2, Int(Double(ry1 - ry0) * tan(2.0 * .pi / 180)))     // columns over the trim's height
            func at(_ x: Int, _ y: Int, _ slope: Double) -> Int { x + Int((Double(y - midRow) * slope).rounded()) }
            // Rows inked within a pixel of the line (all, first 5%, last 5%), and how dark the line runs.
            func along(_ x: Int, _ slope: Double) -> (inked: Int, top: Int, bottom: Int, dark: Int) {
                var n = 0, top = 0, bottom = 0, dark = 0
                for y in rows0..<rows1 {
                    let cx = at(x, y, slope)
                    guard cx >= 1, cx < g.width - 1 else { continue }
                    if Double(min(g.value(cx - 1, y), g.value(cx, y), g.value(cx + 1, y))) < paper * 0.75 {
                        n += 1
                        if y < rows0 + end { top += 1 }
                        if y >= rows1 - end { bottom += 1 }
                    }
                    dark += 255 - Int(g.value(cx, y))
                }
                return (n, top, bottom, dark)
            }
            // The line inked in the most rows, then the darkest: a fold's line
            // runs unbroken, where a path along a comb's teeth has gaps.
            var best: (x: Int, inked: Int, dark: Int)?
            for d in -lean...lean where abs(d) >= 2 {
                let slope = Double(d) / Double(ry1 - ry0)
                for x in shadowLo..<shadowHi {
                    let a = along(x, slope)
                    guard Double(a.inked) >= 0.85 * Double(span), 2 * a.top >= end, 2 * a.bottom >= end else { continue }
                    if let b = best, a.inked < b.inked || (a.inked == b.inked && a.dark <= b.dark) { continue }
                    if cornered(x, ry0..<ry1, slope: slope, whole: true) { continue }
                    best = (x, a.inked, a.dark)
                }
            }
            if let best { return Double(best.x) / Double(g.width) }
        }

        // 2. A white gap: columns with (almost) no ink, ignoring the top and
        //    bottom 5% where scan edges and running heads can stray across,
        //    and scanner bed showing above or below the book: rows dark across
        //    nearly all the middle of the spread, as no line of print is, nor
        //    a picture on one page.
        let inkLevel = paper * 0.75
        func bed(_ y: Int) -> Bool { 10 * (lo..<hi).filter { Double(g.value($0, y)) < paper * 0.5 }.count >= 9 * (hi - lo) }
        var top = rows0, bottom = rows1
        while top < bottom, bed(top) { top += 1 }
        while bottom > top, bed(bottom - 1) { bottom -= 1 }
        let (y0, y1) = top < bottom ? (top, bottom) : (rows0, rows1)
        let maxInk = max(1, (y1 - y0) / 200)          // up to 0.5% specks
        func isEmpty(_ x: Int) -> Bool {
            var ink = 0
            for y in y0..<y1 where Double(g.value(x, y)) < inkLevel {
                ink += 1
                if ink > maxInk { return false }
            }
            return true
        }
        var runs: [(start: Int, length: Int)] = []
        var runStart: Int?
        for x in lo...hi {
            if x < hi && isEmpty(x) {
                if runStart == nil { runStart = x }
            } else if let start = runStart {
                runs.append((start, x - start))
                runStart = nil
            }
        }
        // A fold drawn as a thin line, too broken (or tilted) for step 1, cuts
        // the gap in two: the gap is both halves, and the fold is the line.
        // So does one that wanders or breaks across a narrow band (Wallace
        // 1957), inked down at least half the page in long strokes: text in so
        // narrow a strip is cut short by the space between its lines. It runs
        // off the page at its top or bottom, where a printed rule stops short
        // of both, and no line of it ends in a frame's corner. The fold is then
        // the middle of the band's ink.
        func line(_ xs: Range<Int>) -> Int? {
            guard !xs.isEmpty else { return nil }
            let share = { (x: Int) in Double((y0..<y1).filter { Double(g.value(x, $0)) < inkLevel }.count) / Double(y1 - y0) }
            guard let x = xs.max(by: { share($0) < share($1) }) else { return nil }
            if xs.count <= max(2, rw / 160) && share(x) >= 0.5 { return x }
            // Fainter (Freudenthal 1999): a line a pixel or two wide, drifting from
            // column to column, dark in part and grey on down the page: in nearly
            // every row a little darker than the paper. Text in so narrow a strip
            // leaves the space between its lines white.
            if xs.count <= max(2, rw / 160) {
                // Its grey part may drift into the white columns beside its ink.
                let near = max(0, xs.lowerBound - 2)..<min(g.width, xs.upperBound + 2)
                let grey = (y0..<y1).filter { y in near.contains { Double(g.value($0, y)) < paper * 0.93 } }.count
                if 20 * grey >= 17 * (y1 - y0), !xs.contains(where: { cornered($0, y0..<y1) }) { return x }
            }
            guard xs.count <= max(2, rw / 32) else { return nil }
            let stroke = max(3, (y1 - y0) / 25)
            let inked = (y0..<y1).map { y in xs.contains { Double(g.value($0, y)) < inkLevel } }
            var long = 0, run = 0
            for row in inked + [false] {
                if row { run += 1 } else { if run >= stroke { long += run }; run = 0 }
            }
            guard 2 * long >= y1 - y0 else { return nil }
            let end = (y1 - y0) / 20 + 1
            guard inked.prefix(end).contains(true) || inked.suffix(end).contains(true),
                  !xs.contains(where: { cornered($0, y0..<y1) }) else { return nil }
            let weights = xs.map(share), total = weights.reduce(0, +)
            return Int((zip(xs, weights).map { Double($0) * $1 }.reduce(0, +) / total).rounded())
        }
        // A white column or two between a band's strokes is part of the band.
        let sliver = max(2, rw / 400)
        if runs.contains(where: { $0.length > sliver }) { runs.removeAll { $0.length <= sliver } }
        // Two runs with one such line between them, and no other beside them
        // (each page's frame, say), are one gap whose middle is the fold, if
        // the two pages' inner margins either side of it are much alike (one
        // page's frame has its narrow inside margin on one side).
        let links = runs.indices.dropLast().map { line((runs[$0].start + runs[$0].length)..<runs[$0 + 1].start) }
        // The holes of a comb or spiral binding down the gap: a narrow band of
        // like marks one under the next, evenly spaced, down nearly all the
        // page (print is not set so: folios and line numbers are few, and
        // uneven). The fold hides among them, and facing pages' inner margins
        // match, so it lies midway between the two pages' text: the gaps on
        // either side of the band are one, its middle the fold, if that middle
        // is clear of print and there is text beyond both. The middle may fall
        // among the marks only if they are clearly bigger than the text's
        // x-height (taken as half its lines' height): a column of bullets is
        // print-sized and, unlike holes, must not be split.
        // Returns the marks' usual height, or nil for no binding.
        func binding(_ xs: Range<Int>) -> Int? {
            guard !xs.isEmpty, xs.count <= max(2, rw / 25) else { return nil }
            var marks: [(top: Int, length: Int)] = [], run = 0
            for y in y0...y1 {
                if y < y1 && xs.contains(where: { Double(g.value($0, y)) < inkLevel }) { run += 1 }
                else if run > 0 { marks.append((y - run, run)); run = 0 }
            }
            guard marks.count >= 10 else { return nil }
            // Each mark solid (a tooth, a hole; digits fill far less of their
            // box), and none wider than the rest (a folio against a hole).
            var widths: [Int] = [], solid = 0
            for m in marks {
                var x0 = Int.max, x1 = Int.min, ink = 0
                for y in m.top..<(m.top + m.length) {
                    for x in xs where Double(g.value(x, y)) < inkLevel { x0 = min(x0, x); x1 = max(x1, x); ink += 1 }
                }
                widths.append(x1 - x0 + 1)
                if 2 * ink >= (x1 - x0 + 1) * m.length { solid += 1 }
            }
            let lengths = marks.map(\.length).sorted(), sortedWidths = widths.sorted()
            let pitches = zip(marks, marks.dropFirst()).map { $1.top - $0.top }.sorted()
            let length = lengths[lengths.count / 2], pitch = pitches[pitches.count / 2]
            let width = sortedWidths[sortedWidths.count / 2]
            let alike = marks.filter { 2 * $0.length >= length && $0.length <= 2 * length }.count
            let even = pitches.filter { 4 * abs($0 - pitch) <= pitch }.count
            let reach = marks[marks.count - 1].top + marks[marks.count - 1].length - marks[0].top
            let found = 10 * alike >= 9 * marks.count && 10 * even >= 8 * pitches.count && 10 * reach >= 8 * (y1 - y0)
                && 10 * solid >= 9 * marks.count && widths.allSatisfy { 2 * $0 <= 3 * width }
            return found ? length : nil
        }
        // The usual height of the lines of print in columns xs.
        func lineHeight(_ xs: Range<Int>) -> Int? {
            guard !xs.isEmpty else { return nil }
            var lines: [Int] = [], run = 0
            for y in y0...y1 {
                if y < y1 && xs.contains(where: { Double(g.value($0, y)) < inkLevel }) { run += 1 }
                else if run > 0 { lines.append(run); run = 0 }
            }
            return lines.isEmpty ? nil : lines.sorted()[lines.count / 2]
        }
        var gaps: [(start: Int, length: Int, fold: Int?)] = []
        var k = 0
        while k < runs.count {
            let band = k + 1 < runs.count ? (runs[k].start + runs[k].length)..<runs[k + 1].start : 0..<0
            let span = k + 1 < runs.count ? runs[k + 1].start + runs[k + 1].length - runs[k].start : 0
            if k < links.count, let x = links[k], k == 0 || links[k - 1] == nil, k + 1 >= links.count || links[k + 1] == nil,
               3 * min(runs[k].length, runs[k + 1].length) >= max(runs[k].length, runs[k + 1].length), !cornered(x, y0..<y1) {
                gaps.append((runs[k].start, runs[k + 1].start + runs[k + 1].length - runs[k].start, x))
                k += 2
            } else if links.indices.contains(k), links[k] == nil, runs[k].start > lo, runs[k].start + span < hi,
                      let holes = binding(band), isEmpty(runs[k].start + span / 2) || (band.contains(runs[k].start + span / 2)
                        && lineHeight((runs[k].start + span)..<min(g.width, runs[k].start + span + rw / 20)).map { 4 * holes >= 3 * $0 } == true) {
                gaps.append((runs[k].start, span, runs[k].start + span / 2))
                k += 2
            } else {
                gaps.append((runs[k].start, runs[k].length, nil))
                k += 1
            }
        }
        // Widest gap wins; on a tie, the one nearer the middle.
        let mid = Double(across(0.5))
        func center(_ gap: (start: Int, length: Int, fold: Int?)) -> Double { Double(gap.start) + Double(gap.length) / 2 }
        let widest = gaps.max { a, b in
            a.length < b.length || (a.length == b.length && abs(center(a) - mid) > abs(center(b) - mid))
        }
        if let fold = widest?.fold { return Double(fold) / Double(g.width) }
        let best = widest.map { (start: $0.start, length: $0.length) }
        // A real gutter (two page margins) is wide; a narrow gap is more likely a
        // gap in a table or between columns of one page.
        // A gap's middle can land on a running head or folio that the test above
        // ignored up in the top or bottom strip; within the gap, prefer the
        // widest part that is clear over the full height. The outermost 1% of
        // rows is the scan's or trim's edge, where the fold can show as well.
        func middle(of run: (start: Int, length: Int)) -> Double {
            let edge = max(1, (ry1 - ry0) / 100)
            func clear(_ x: Int) -> Bool {
                var ink = 0
                for y in (ry0 + edge)..<max(ry0 + edge, ry1 - edge) where Double(g.value(x, y)) < inkLevel {
                    ink += 1
                    if ink > maxInk { return false }
                }
                return true
            }
            var bestClear: (start: Int, length: Int)?, start: Int?
            for x in run.start...(run.start + run.length) {
                if x < run.start + run.length && clear(x) {
                    if start == nil { start = x }
                } else if let s = start {
                    if x - s > (bestClear?.length ?? 1) { bestClear = (s, x - s) }
                    start = nil
                }
            }
            // Only a real share of the gap, though: a dark scanner bed along
            // the bottom can leave just a sliver beside one page's text clear.
            let chosen = bestClear.flatMap { 3 * $0.length >= run.length ? $0 : nil } ?? run
            return (Double(chosen.start) + Double(chosen.length) / 2) / Double(g.width)
        }
        if let best, best.length >= max(2, rw * 3 / 100) { return middle(of: best) }

        // 3. Pages trimmed close at the binding leave only a narrow gap; it still
        //    beats any column of text.
        if let best, best.length >= 2 { return middle(of: best) }

        // 4. Nothing clear: the darkest central column.
        return Double(darkestX) / Double(g.width)
    }

    /// Bounding box of "content" (dark pixels) within a horizontal sub-range of
    /// the page. Returns a normalized CropRect (full-page coordinates) padded
    /// slightly so we don't shave glyphs. Solid dark scan shadows along the edges
    /// (the binding/gutter band, black scan borders) are trimmed off first so they
    /// aren't mistaken for content.
    static func contentBounds(_ g: GrayBuffer, xRange: Range<Double>) -> (crop: CropRect, blank: Bool) {
        bounds(g, xRange: xRange, more: false)
    }

    /// The text block a page is cropped to: what `contentBounds` finds, widened
    /// by print it leaves out (a picture by the edge, strokes over a shadow).
    /// Never smaller than `contentBounds`, and blank only when that is.
    static func textBounds(_ g: GrayBuffer, xRange: Range<Double>) -> (crop: CropRect, blank: Bool) {
        let found = contentBounds(g, xRange: xRange), more = bounds(g, xRange: xRange, more: true)
        guard !found.blank, !more.blank else { return found }
        var crop = found.crop.union(more.crop)
        let x0 = max(crop.x, xRange.lowerBound)
        crop.width = max(0, min(crop.maxX, xRange.upperBound) - x0)
        crop.x = x0
        return (crop, false)
    }

    private static func bounds(_ g: GrayBuffer, xRange: Range<Double>, more: Bool) -> (crop: CropRect, blank: Bool) {
        // Every result stays inside its region, to the last fraction of a pixel
        // (some paths work in whole pixels and round).
        var found = findContent(g, xRange: xRange, more: more)
        let x0 = max(found.crop.x, xRange.lowerBound)
        found.crop.width = max(0, min(found.crop.maxX, xRange.upperBound) - x0)
        found.crop.x = x0
        return found
    }

    /// The sheet of paper within a horizontal sub-range of the page, margins
    /// included: everything but the scanner background around it (a black band,
    /// a dark lid, the book block's streaks beside it) and a black fold at the
    /// gutter. A scan cut at the paper's edge is all page. `turned` is the angle
    /// the region was straightened by, about its own center; the crop keeps clear
    /// of the corners that turn left empty.
    static func paperBounds(_ g: GrayBuffer, xRange: Range<Double>, turned degrees: Double = 0) -> CropRect {
        paperBox(g, xRange: xRange, turned: degrees).rect
    }

    /// paperBounds, and for each edge (left, right, top, bottom) whether it is
    /// paper meeting background: false where the paper ran to the region's own
    /// edge or the turn's empty corners moved it.
    private static func paperBox(_ g: GrayBuffer, xRange: Range<Double>, turned degrees: Double)
        -> (rect: CropRect, seen: [Bool]) {
        let x0 = max(0, Int(Double(g.width) * xRange.lowerBound))
        let x1 = min(g.width, Int(Double(g.width) * xRange.upperBound))
        let whole = CropRect(x: xRange.lowerBound, y: 0, width: max(0, xRange.upperBound - xRange.lowerBound), height: 1)
        guard x1 > x0, g.height > 0 else { return (whole, [false, false, false, false]) }

        // Which pixels the turn filled in: those outside the turned rectangle.
        let cx = Double(x0 + x1) / 2, cy = Double(g.height) / 2
        let hw = Double(x1 - x0) / 2, hh = Double(g.height) / 2
        let turned = abs(degrees) > 0.01
        let rad = degrees * .pi / 180, cosT = cos(rad), sinT = sin(rad)
        func scanned(_ x: Int, _ y: Int) -> Bool {
            guard turned else { return true }
            let dx = Double(x) + 0.5 - cx, dy = cy - (Double(y) + 0.5)      // y up, as the turn was made
            return abs(dx * cosT + dy * sinT) <= hw - 1.5 && abs(-dx * sinT + dy * cosT) <= hh - 1.5
        }

        // Background is far darker than the paper; ink is too, but no line of
        // print is dark nearly end to end.
        let dark = g.paperLevel(columns: x0..<x1) * 0.5
        func share(_ pixels: [(Int, Int)]) -> Double? {
            var n = 0, d = 0
            for (x, y) in pixels where scanned(x, y) { n += 1; if Double(g.value(x, y)) < dark { d += 1 } }
            return n * 2 >= pixels.count ? Double(d) / Double(n) : nil      // nil: mostly filled in
        }
        // Walk in from an edge past background lines, allowing short gaps between
        // them (the book block's streaks) and a light strip before the first (the
        // scanner glass's border; a line behind that strip must also be `unbroken`).
        // Returns the first line of paper.
        func paperStart(from start: Int, toward end: Int, line: (Int) -> Double?, unbroken: (Int, Int) -> Bool) -> Int {
            let step = end >= start ? 1 : -1, span = abs(end - start)
            let leadIn = max(1, span * 3 / 100), maxGap = max(1, span * 15 / 1000)
            var last: Int?, i = start
            while i != end {
                if let s = line(i) {
                    if s >= 0.9 && (last != nil || i == start || unbroken(i, abs(i - start))) { last = i }
                    else if let l = last { if abs(i - l) > maxGap { break } }
                    else if abs(i - start) > leadIn { break }
                }
                i += step
            }
            return last.map { $0 + step } ?? start
        }

        func unbroken(_ pixels: [(Int, Int)], frame: Int? = nil) -> Bool {
            !brokenByPaper(pixels.count, frame: frame, isBed: { i in
                let (x, y) = pixels[i]
                return scanned(x, y) && Double(g.value(x, y)) < dark / 2
            }) { i in
                let (x, y) = pixels[i]
                return scanned(x, y) && Double(g.value(x, y)) >= dark
            }
        }

        // Columns, then rows within them, twice over: a sheet short of the scan's
        // height leaves background above and below every column at first.
        var left = x0, right = x1, top = 0, bottom = g.height
        for _ in 0..<2 {
            let ys = top..<bottom
            let column = { (x: Int) in ys.map { (x, $0) } }
            left = paperStart(from: x0, toward: x1, line: { share(column($0)) }, unbroken: { unbroken(column($0), frame: $1) })
            right = max(left, paperStart(from: x1 - 1, toward: left - 1, line: { share(column($0)) }, unbroken: { unbroken(column($0), frame: $1) }) + 1)
            let xs = left..<right
            let row = { (y: Int) in xs.map { ($0, y) } }
            top = paperStart(from: 0, toward: g.height, line: { share(row($0)) }, unbroken: { y, _ in unbroken(row(y)) })
            bottom = max(top, paperStart(from: g.height - 1, toward: top - 1, line: { share(row($0)) }, unbroken: { y, _ in unbroken(row(y)) }) + 1)
        }

        // Keep inside the largest upright box the turned scan still covers: half
        // sizes (a, b) with both of its corners' constraints just met,
        // a·cos + b·sin = w/2 and a·sin + b·cos = h/2 (less a pixel and a half).
        // Straightening turns a few degrees; past 45° no upright box is meant.
        let found = (left, right, top, bottom)
        if turned {
            let c = abs(cosT), s = abs(sinT), W = hw - 1.5, H = hh - 1.5
            let a = c > s ? (W * c - H * s) / (c * c - s * s) : 0, b = c > s ? (H * c - W * s) / (c * c - s * s) : 0
            left = max(left, Int((cx - a).rounded(.up))); right = min(right, Int((cx + a).rounded(.down)))
            top = max(top, Int((cy - b).rounded(.up))); bottom = min(bottom, Int((cy + b).rounded(.down)))
        }
        guard right > left, bottom > top else { return (whole, [false, false, false, false]) }
        let seen = [left == found.0 && left != x0, right == found.1 && right != x1,
                    top == found.2 && top != 0, bottom == found.3 && bottom != g.height]
        // An edge that stayed at the region's own edge is exactly that edge.
        let minX = left == x0 ? xRange.lowerBound : Double(left) / Double(g.width)
        let maxX = right == x1 ? xRange.upperBound : Double(right) / Double(g.width)
        let minY = top == 0 ? 0 : Double(top) / Double(g.height)
        let maxY = bottom == g.height ? 1 : Double(bottom) / Double(g.height)
        return (CropRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY), seen)
    }

    /// Trim: where the book lies on a scan with a wide band of scanner background
    /// beside it (a book shot with its cover open on a black ground), or nil. Only
    /// sides where that band is wide are trimmed: the thin bed strip of an
    /// ordinary flatbed scan is left to the crops.
    static func findBook(_ cgImage: CGImage) -> CropRect? {
        guard let g = GrayBuffer(cgImage: cgImage) else { return nil }
        let (paper, _) = paperBox(g, xRange: 0..<1, turned: 0)
        let wide = 0.08
        let minX = paper.minX >= wide ? paper.minX : 0, maxX = 1 - paper.maxX >= wide ? paper.maxX : 1
        let minY = paper.minY >= wide ? paper.minY : 0, maxY = 1 - paper.maxY >= wide ? paper.maxY : 1
        let r = CropRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        guard r.width < 1 || r.height < 1, r.width >= 0.2, r.height >= 0.2 else { return nil }
        return r
    }

    /// What one book page shows of its own sheet, for the book's page size: its
    /// text block (nil on a blank page) and each sheet edge that can be trusted,
    /// normalized like a crop (nil where it can't).
    struct Sheet: Codable, Equatable {
        var text: CropRect?
        var minX, maxX, minY, maxY: Double?
    }

    /// The sheet's edges around `text`. Walking out from the text, the margin is
    /// clean paper up to the sheet's edge. There the paper meets the scanner
    /// background or a fold, and the edge can be trusted; or it meets a strip of
    /// the neighbouring leaves' edges (lines, or a grey band, the height of the
    /// page), and the sheet ends where the strip begins. A scan cut inside the
    /// paper (the image's own border), a corner left empty by straightening, or a
    /// stray mark in the margin give no edge.
    static func sheet(_ g: GrayBuffer, xRange: Range<Double>, turned degrees: Double = 0, text: CropRect?) -> Sheet {
        guard let text else { return Sheet() }
        let (paper, seen) = paperBox(g, xRange: xRange, turned: degrees)
        let W = Double(g.width), H = Double(g.height)
        let L = Int((paper.minX * W).rounded()), R = Int((paper.maxX * W).rounded())
        let T = Int((paper.minY * H).rounded()), B = Int((paper.maxY * H).rounded())
        let tx0 = max(L, Int((text.minX * W).rounded(.down))), tx1 = min(R, Int((text.maxX * W).rounded(.up)))
        let ty0 = max(T, Int((text.minY * H).rounded(.down))), ty1 = min(B, Int((text.maxY * H).rounded(.up)))
        guard R > L, B > T, tx1 > tx0, ty1 > ty0 else { return Sheet(text: text) }
        let level = g.paperLevel(columns: L..<R)
        // A line of the margin (a column beside the text, or a row above or below
        // it, across the text's own extent): clean paper, or part of a strip.
        func line(_ i: Int, vertical: Bool) -> (clean: Bool, strip: Bool) {
            let span = vertical ? ty0..<ty1 : tx0..<tx1
            var dark = 0, sum = 0
            for j in span {
                let v = Int(vertical ? g.value(i, j) : g.value(j, i))
                sum += v
                if Double(v) < 0.75 * level { dark += 1 }
            }
            let share = Double(dark) / Double(span.count), mean = Double(sum) / Double(span.count)
            return (share <= 0.02 && mean >= 0.88 * level, share >= 0.5 || mean < 0.88 * level)
        }
        // From the text's edge `from` out to the paper's edge `to` (exclusive of it).
        func edge(from: Int, to: Int, step: Int, vertical: Bool, seen: Bool, extent: Int) -> Int? {
            var i = from
            while i != to {
                if !line(i, vertical: vertical).clean { break }
                i += step
            }
            // A margin of clean paper first (not the text block running out to
            // the paper's edge, or print cut off by the scan's border).
            guard abs(i - from) >= max(2, extent / 50) else { return nil }
            if i == to { return seen ? to : nil }               // clean to the paper's edge
            // A strip of leaves, out to the paper's edge: thin, and a line of it
            // the page's length (a stray mark in the margin is short).
            guard abs(to - i) <= max(4, extent * 8 / 100) else { return nil }
            var k = i, hit = false
            while k != to {
                if line(k, vertical: vertical).strip { hit = true; break }
                k += step
            }
            return hit ? i - step : nil                          // the last clean line
        }
        let spanX = R - L, spanY = B - T
        var s = Sheet(text: text)
        // Edges as normalized positions: a left/top edge sits before its first
        // clean line, a right/bottom one after its last.
        if let e = edge(from: tx0 - 1, to: L - 1, step: -1, vertical: true, seen: seen[0], extent: spanX) {
            s.minX = e == L - 1 ? paper.minX : Double(e) / W
        }
        if let e = edge(from: tx1, to: R, step: 1, vertical: true, seen: seen[1], extent: spanX) {
            s.maxX = e == R ? paper.maxX : Double(e + 1) / W
        }
        if let e = edge(from: ty0 - 1, to: T - 1, step: -1, vertical: false, seen: seen[2], extent: spanY) {
            s.minY = e == T - 1 ? paper.minY : Double(e) / H
        }
        if let e = edge(from: ty1, to: B, step: 1, vertical: false, seen: seen[3], extent: spanY) {
            s.maxY = e == B ? paper.maxY : Double(e + 1) / H
        }
        return s
    }

    /// A line broken by a stretch of paper over 1.5% of its length. A scanner band
    /// runs on to the scan's ends, past at most a thin strip of glass; a plate has
    /// its margins above and below, however tall it is. `frame` (for a column): the
    /// width of the light strip between it and the scan's side. Paper at both its
    /// ends as wide as that strip (within 2 px), under 3% of its length, is the
    /// glass's white frame round a band (Wallace 1992: about 2% of the height,
    /// one width all round), if the band between is solid bed (`isBed` in 98% of
    /// it): a printed picture, however dark, has its lighter parts (Codex review).
    private static func brokenByPaper(_ length: Int, frame: Int? = nil, isBed: (Int) -> Bool = { _ in false },
                                      isPaper: (Int) -> Bool) -> Bool {
        let limit = max(1, length * 15 / 1000)
        var start = 0, end = length
        if let frame, frame > limit {
            let strip = max(1, length * 3 / 100)
            var a = 0, b = length
            while a < strip, isPaper(a) { a += 1 }
            while length - b < strip, b > a, isPaper(b - 1) { b -= 1 }
            let top = a, foot = length - b
            if top < strip, foot < strip, abs(top - frame) <= 2, abs(foot - frame) <= 2,
               50 * (a..<b).filter(isBed).count >= 49 * (b - a) { start = a; end = b }
        }
        var run = 0
        for i in start..<end {
            if isPaper(i) { run += 1; if run > limit { return true } } else { run = 0 }
        }
        return false
    }

    /// `more`: also keep the print the rules marked "(more)" below take in.
    private static func findContent(_ g: GrayBuffer, xRange: Range<Double>, more: Bool) -> (crop: CropRect, blank: Bool) {
        let x0 = max(0, Int(Double(g.width) * xRange.lowerBound))
        let x1 = min(g.width, Int(Double(g.width) * xRange.upperBound))
        guard x1 > x0 else {
            return (CropRect(x: xRange.lowerBound, y: 0.02,
                             width: max(0.02, xRange.upperBound - xRange.lowerBound),
                             height: 0.96), false)
        }

        // Threshold relative to the paper's brightness. Pixels darker than ~75% of
        // it count as content.
        let paper = g.paperLevel(columns: x0..<x1)
        let threshold = paper * 0.75
        // Ignore stray specks: a line needs >1% of its span dark.
        let minRunFraction = 0.01

        // Trim solid dark shadow bands inward from each edge. A text line/column is
        // sparsely dark (<15% here); a scan-shadow stripe is near-solid (>50%), so
        // that gap cleanly separates them. Bands are trimmed before the content scan
        // so the binding shadow and black scan borders never anchor the crop.
        let bandThreshold = paper * 0.5
        let bandFraction = 0.5

        func columnDarkFraction(_ x: Int, _ yLo: Int, _ yHi: Int) -> Double {
            guard yHi > yLo else { return 0 }
            var dark = 0
            for y in yLo..<yHi where Double(g.value(x, y)) < bandThreshold { dark += 1 }
            return Double(dark) / Double(yHi - yLo)
        }
        func rowDarkFraction(_ y: Int, _ xLo: Int, _ xHi: Int) -> Double {
            guard xHi > xLo else { return 0 }
            var dark = 0
            for x in xLo..<xHi where Double(g.value(x, y)) < bandThreshold { dark += 1 }
            return Double(dark) / Double(xHi - xLo)
        }

        // Walk inward from an edge and return where a dark band ends. The band may
        // sit behind a thin light strip (the edge of the scanner glass) and end in
        // ragged streaks where it meets the page block, so allow a short light run
        // before the first solid line and short gaps between solid lines.
        // A band that starts right at the edge only needs to be mostly dark; one
        // behind a light strip must run nearly the full length, as a scanner band
        // does, unbroken by paper, so a dark picture just inside the margin isn't
        // mistaken for one.
        func bandEnd(from start: Int, toward end: Int, span: Int,
                     darkness: (Int) -> Double, unbroken: (Int, Int) -> Bool, isStreak: (Int) -> Bool) -> Int {
            let step = end >= start ? 1 : -1
            let leadIn = max(1, span * 3 / 100)       // light strip allowed before the band
            let maxGap = max(1, span * 15 / 1000)     // gap allowed between streaks
            var lastSolid: Int?
            var x = start
            while x != end {
                // Past the solid band, fainter lines (the page block's edge) still
                // belong to it; text is never that continuous down one line.
                let behindStrip = lastSolid == nil && x != start
                if (darkness(x) > (behindStrip ? 0.85 : bandFraction) && (!behindStrip || unbroken(x, abs(x - start))))
                    || (lastSolid != nil && isStreak(x)) {
                    lastSolid = x
                } else if let solid = lastSolid {
                    if abs(x - solid) > maxGap { break }
                } else if abs(x - start) > leadIn {
                    break
                }
                x += step
            }
            guard let solid = lastSolid else { return start }
            return solid + step
        }

        // Vertical bands first (full height), then horizontal bands within the
        // already-narrowed width so a leftover side band can't skew the row test.
        let spanW = x1 - x0
        func columnInk(_ x: Int) -> Double {
            var dark = 0
            for y in 0..<g.height where Double(g.value(x, y)) < threshold { dark += 1 }
            return Double(dark) / Double(g.height)
        }
        func rowInk(_ y: Int, _ xLo: Int, _ xHi: Int) -> Double {
            guard xHi > xLo else { return 0 }
            var dark = 0
            for x in xLo..<xHi where Double(g.value(x, y)) < threshold { dark += 1 }
            return Double(dark) / Double(xHi - xLo)
        }
        func columnUnbroken(_ x: Int, _ lead: Int) -> Bool {
            !brokenByPaper(g.height, frame: lead, isBed: { Double(g.value(x, $0)) < paper * 0.25 }) { Double(g.value(x, $0)) >= threshold }
        }
        func rowUnbroken(_ y: Int, _ xLo: Int, _ xHi: Int) -> Bool {
            !brokenByPaper(xHi - xLo) { Double(g.value(xLo + $0, y)) >= threshold }
        }
        let streak = 0.35
        // A column inked over most of its height is a shadow, not text, even when
        // it is only grey: a soft binding shadow (tilted, once its half has been
        // straightened), the darkening where the page curls. Text never fills a
        // column more than about 40%. A row is held to "nearly end to end": a
        // line of bold type can ink half a row.
        var bx0 = bandEnd(from: x0, toward: x1, span: spanW,
                          darkness: { max(columnDarkFraction($0, 0, g.height), columnInk($0)) },
                          unbroken: columnUnbroken,
                          isStreak: { columnInk($0) > streak })
        var bx1 = max(bx0, bandEnd(from: x1 - 1, toward: bx0 - 1, span: spanW,
                                   darkness: { max(columnDarkFraction($0, 0, g.height), columnInk($0)) },
                                   unbroken: columnUnbroken,
                                   isStreak: { columnInk($0) > streak }) + 1)
        // A shadow that runs at a slant (the binding shadow, once its half has
        // been straightened) fills no single column. Row by row, though, it is
        // ink starting at the region's edge in nearly every row, where text near
        // an edge leaves the gaps between its lines empty. Trim to where that edge
        // ink ends in nearly every row, if it is shadow-narrow (a full-height
        // plate at the gutter is far wider, and stays).
        func slantedShadowEnd(from start: Int, step: Int) -> Int? {
            let depth = max(4, spanW * 8 / 100), wedge = depth / 2
            func inside(_ x: Int) -> Bool { x >= x0 && x < x1 }
            var ends: [(y: Double, end: Double)] = [], sampled = 0
            for y in stride(from: 0, to: g.height, by: 2) {
                sampled += 1
                var x = start, k = 0
                while k < wedge && inside(x) && Double(g.value(x, y)) >= threshold { x += step; k += 1 }
                guard k < wedge && inside(x) else { continue }
                var gap = 0
                while k < depth && gap <= 1 && inside(x) {
                    if Double(g.value(x, y)) < threshold { gap = 0 } else { gap += 1 }
                    x += step; k += 1
                }
                guard k < depth && inside(x) else { return nil }     // ink running deep: not a shadow
                ends.append((Double(y), Double(abs(x - start))))
            }
            guard !ends.isEmpty, ends.count * 10 >= sampled * 8 else { return nil }   // 80% of rows; text reaches about half
            // The shadow's inner edge is a straight line, slanted or not; rows where
            // letters touch the shadow run deeper. Fit the line without them and
            // cut just past its deepest point, so those letters stay.
            var kept = ends, fit = (a: 0.0, b: 0.0)
            for _ in 0..<3 {
                let n = Double(kept.count), sy = kept.reduce(0) { $0 + $1.y }, se = kept.reduce(0) { $0 + $1.end }
                let syy = kept.reduce(0) { $0 + $1.y * $1.y }, sye = kept.reduce(0) { $0 + $1.y * $1.end }
                let b = n * syy - sy * sy > 0 ? (n * sye - sy * se) / (n * syy - sy * sy) : 0
                fit = ((se - b * sy) / n, b)
                let next = kept.filter { $0.end <= fit.a + fit.b * $0.y + 2 }
                guard next.count >= ends.count / 2, next.count < kept.count else { break }
                kept = next
            }
            let deepest = max(fit.a, fit.a + fit.b * Double(g.height - 1)) + 2
            return start + step * Int(min(Double(depth), deepest).rounded(.up))
        }
        if bx1 - bx0 > spanW / 2 {
            // From the region's own edge: the column test may have taken part of it.
            if let e = slantedShadowEnd(from: x0, step: 1) { bx0 = max(bx0, e) }
            if let e = slantedShadowEnd(from: x1 - 1, step: -1) { bx1 = min(bx1, e + 1) }
        }
        let by0 = bandEnd(from: 0, toward: g.height, span: g.height,
                          darkness: { max(rowDarkFraction($0, bx0, bx1), rowInk($0, bx0, bx1) > 0.85 ? 1 : 0) },
                          unbroken: { y, _ in rowUnbroken(y, bx0, bx1) },
                          isStreak: { rowInk($0, bx0, bx1) > streak })
        let by1 = max(by0, bandEnd(from: g.height - 1, toward: by0 - 1, span: g.height,
                                   darkness: { max(rowDarkFraction($0, bx0, bx1), rowInk($0, bx0, bx1) > 0.85 ? 1 : 0) },
                                   unbroken: { y, _ in rowUnbroken(y, bx0, bx1) },
                                   isStreak: { rowInk($0, bx0, bx1) > streak }) + 1)

        func fullSubRange() -> CropRect {
            var r = CropRect(x: xRange.lowerBound, y: 0,
                             width: max(0.02, xRange.upperBound - xRange.lowerBound),
                             height: 1)
            r.normalize()
            return r
        }

        // If trimming consumed the whole region (e.g. a full-bleed dark photo),
        // keep all of the page rather than cropping it to nothing.
        guard bx1 > bx0, by1 > by0 else { return (fullSubRange(), false) }

        // A wedge of scanner bed beside a page that lay turned on the glass (or
        // one that straightening it left) narrows down the page, so no column is
        // dark enough to trim. Row by row it is ink running in from the region's
        // edge, in nearly every row of a long stretch, its end moving smoothly;
        // text near an edge leaves the gaps between its lines empty, and its
        // words end anywhere. Those runs, and the grey fringe along them, count
        // for nothing below. A run reaching far past the trimmed band is a
        // picture, and stays. (More:) so is a block with paper above and below
        // it: a wedge of bed runs on from the scan's top or bottom, or narrows
        // away to nothing at the region's edge.
        let leadIn = max(1, spanW * 3 / 100), reach = max(4, spanW * 8 / 100)
        func edgeRun(_ y: Int, from start: Int, step: Int, limit: Int) -> Int {
            func inside(_ x: Int) -> Bool { x >= x0 && x < x1 }
            var x = start, k = 0
            while k < leadIn && inside(x) && Double(g.value(x, y)) >= threshold { x += step; k += 1 }
            guard inside(x), Double(g.value(x, y)) < threshold else { return 0 }
            var last = k, gap = 0
            while inside(x) && gap <= 2 && k <= limit {
                if Double(g.value(x, y)) < threshold { last = k; gap = 0 } else { gap += 1 }
                x += step; k += 1
            }
            return k > limit ? 0 : last + 3        // the run, and 2 px of fringe past it
        }
        var lo = [Int](repeating: x0, count: g.height), hi = [Int](repeating: x1, count: g.height)
        func wedge(from start: Int, step: Int, limit: Int, apply: (Int, Int) -> Void) {
            var runs = [Int](repeating: 0, count: g.height)
            for y in by0..<by1 { runs[y] = edgeRun(y, from: start, step: step, limit: limit) }
            // The wedge's edge is where most rows nearby end: a mark printed
            // over it lengthens only its own few rows.
            let half = max(2, (by1 - by0) / 40)
            let edge = (0..<g.height).map { y -> Int in
                guard y >= by0 && y < by1 else { return 0 }
                let near = runs[max(by0, y - half)..<min(by1, y + half + 1)].sorted()
                return near[near.count / 2]
            }
            let corner = max(2, (by1 - by0) / 50)
            var y = by0
            while y < by1 {
                guard runs[y] > 0 else { y += 1; continue }
                var end = y, gap = 0, k = y + 1
                while k < by1 && gap <= 2 { if runs[k] > 0 { end = k; gap = 0 } else { gap += 1 }; k += 1 }
                let rows = (y...end).filter { runs[$0] > 0 }
                let steps = zip(rows, rows.dropFirst()).map { abs(runs[$1] - runs[$0]) }.sorted()
                if end - y + 1 >= (by1 - by0) / 10, rows.count * 10 >= (end - y + 1) * 9,
                   steps.isEmpty || steps[steps.count / 2] <= 2,
                   !more || y - by0 <= corner || by1 - 1 - end <= corner || runs[y] <= 5 || runs[end] <= 5 {
                    for r in rows { apply(r, edge[r]) }
                }
                y = end + 1
            }
        }
        wedge(from: x0, step: 1, limit: bx0 - x0 + reach) { y, run in lo[y] = max(lo[y], x0 + run) }
        wedge(from: x1 - 1, step: -1, limit: x1 - bx1 + reach) { y, run in hi[y] = min(hi[y], x1 - run) }
        /// Ink, outside any wedge of scanner bed. (Past a trimmed band, ink is told
        /// from shadow another way, below.)
        func ink(_ x: Int, _ y: Int) -> Bool { x >= lo[y] && x < hi[y] && Double(g.value(x, y)) < threshold }

        var top = by1, bottom = by0 - 1, left = bx1, right = bx0 - 1

        // Rows skip a thin strip along each side: a straightened page can leave a
        // few pixels of a scanner band there in every row.
        let sideStrip = max(1, (bx1 - bx0) * 15 / 1000)
        func scanRows(_ xs: Range<Int>) {
            top = by1; bottom = by0 - 1
            for y in by0..<by1 {
                var darkInRow = 0
                for x in xs where ink(x, y) {
                    darkInRow += 1
                }
                if darkInRow > Int(Double(bx1 - bx0) * minRunFraction) {
                    top = min(top, y); bottom = max(bottom, y)
                }
            }
        }
        let rowX0 = min(bx1, bx0 + sideStrip), rowX1 = max(rowX0, bx1 - sideStrip)
        scanRows(rowX0..<rowX1)
        // Columns are judged against the height of the content the rows found, not
        // the whole page: a page holding a single line (a chapter's last line, a
        // footnote) would otherwise have no column dark enough and read as blank.
        let contentHeight = bottom >= top ? bottom - top + 1 : by1 - by0
        var columnDark = [Int](repeating: 0, count: max(0, bx1 - bx0))
        for x in bx0..<bx1 {
            var darkInCol = 0
            for y in by0..<by1 where ink(x, y) {
                darkInCol += 1
            }
            columnDark[x - bx0] = darkInCol
            if darkInCol > Int(Double(contentHeight) * minRunFraction) {
                left = min(left, x); right = max(right, x)
            }
        }

        // The book block's edge (the other pages' edges, seen as thin streaks
        // beside a scanner band or at the fold) is a narrow cluster of tall ink
        // at the very edge of what was found, then a clear gap before the text.
        // A folio is short and a column of line numbers is wide; they stay.
        var leftLimit = x0, rightLimit = x1 - 1
        var edgeStrips: [ClosedRange<Int>] = []        // left out as the book block's edge
        if right > left {
            let isContent = { (x: Int) in columnDark[x - bx0] > Int(Double(contentHeight) * minRunFraction) }
            let narrow = max(2, (bx1 - bx0) / 50), clear = max(3, (bx1 - bx0) / 50)
            // The longest unbroken run of ink down column x: a streak runs on, a
            // column of line numbers breaks at every number.
            func longestRunDown(_ x: Int) -> Int {
                var best = 0, run = 0
                for y in by0..<by1 { if Double(g.value(x, y)) < threshold { run += 1; best = max(best, run) } else { run = 0 } }
                return best
            }
            // A fold line can end in a blot where it meets the scan's top or bottom:
            // ink only near that edge, beside the line.
            let edgeRows = max(1, (by1 - by0) * 15 / 100), touch = max(1, (by1 - by0) / 50)
            let middle = (by0 + edgeRows)..<max(by0 + edgeRows, by1 - edgeRows)
            func dark(_ x: Int, _ rows: Range<Int>) -> Bool { rows.contains { Double(g.value(x, $0)) < threshold } }
            func midInk(_ x: Int) -> Bool {
                middle.filter { Double(g.value(x, $0)) < threshold }.count > Int(Double(contentHeight) * minRunFraction)
            }
            func blot(_ x: Int) -> Bool { !midInk(x) && (dark(x, by0..<(by0 + touch)) || dark(x, (by1 - touch)..<by1)) }
            /// The first column of content past the strip, and the strip's own inner edge.
            func strip(from start: Int, step: Int) -> (next: Int, last: Int)? {
                var x = start, last = start, line = start, tallest = 0, longest = 0
                var rowsInked = Set<Int>()
                // A fold line on a straightened page runs at a slant, across more
                // columns than its width, and ends in blots: look on, up to a clear gap.
                while (x - start) * step <= 4 * narrow + 2 && (x - last) * step < clear && x >= left && x <= right {
                    if isContent(x) {
                        if !blot(x) { line = x }
                        last = x; tallest = max(tallest, columnDark[x - bx0]); longest = max(longest, longestRunDown(x))
                        for y in by0..<by1 where Double(g.value(x, y)) < threshold { rowsInked.insert(y) }
                    }
                    x += step
                }
                // The line is narrow in nearly every row it inks, however it drifts
                // (the start of the text is not).
                func thinInRows() -> Bool {
                    var rows = 0, thin = 0
                    for y in middle {
                        let xs = stride(from: start, through: line, by: step).filter { Double(g.value($0, y)) < threshold }
                        guard let a = xs.first, let b = xs.last else { continue }
                        rows += 1
                        if abs(b - a) <= narrow { thin += 1 }
                    }
                    return rows > 0 && thin * 100 >= rows * 90
                }
                // Or a dashed streak: ink in at least half the rows over a long span
                // (line numbers fill a few percent of theirs).
                let span = (rowsInked.max() ?? 0) - (rowsInked.min() ?? 0) + 1
                let dashed = Double(span) >= 0.3 * Double(by1 - by0) && rowsInked.count * 2 >= span
                // Tall, or right at the scan's own border (nothing printed sits
                // there with a clear gap inside it), however short.
                let border = max(2, (bx1 - bx0) * 15 / 1000)
                let atBorder = step > 0 ? last - bx0 <= border : bx1 - 1 - last <= border
                let streak = Double(tallest) >= 0.12 * Double(by1 - by0) && (Double(longest) >= 0.04 * Double(by1 - by0) || dashed)
                let width = (line - start) * step
                guard width <= narrow || thinInRows(), streak || atBorder else { return nil }
                var next = last + step
                while next >= left && next <= right && !isContent(next) { next += step }
                guard next >= left && next <= right, (next - last) * step >= clear else { return nil }
                return (next, last)
            }
            let before = (left, right)
            if let s = strip(from: left, step: 1) { leftLimit = max(bx0, s.next - clear + 1); edgeStrips.append(left...s.last); left = s.next }
            if let s = strip(from: right, step: -1) { rightLimit = min(bx1 - 1, s.next + clear - 1); edgeStrips.append(s.last...right); right = s.next }
            // The strip's ink was in every row: count the rows again without it.
            if before != (left, right) {
                let from = max(rowX0, left)
                scanRows(from..<max(from, min(rowX1, right + 1)))
            }
        }

        // A scanner's edge or the glass's border can leave a thin straight line
        // across the page beyond the text, near the scan's top or bottom. It is
        // one solid run of ink, rows thin, set off by a clear gap. (A footer line
        // or folio is broken into letters, and stays.)
        if bottom > top && right >= left {
            let thin = max(2, (by1 - by0) / 200), clearRows = max(3, (by1 - by0) / 50)
            let rowLimit = Int(Double(bx1 - bx0) * minRunFraction)
            func darkCount(_ y: Int) -> Int { (left...right).filter { Double(g.value($0, y)) < threshold }.count }
            func longestRun(_ y: Int) -> Int {
                var best = 0, run = 0
                for x in left...right { if Double(g.value(x, y)) < threshold { run += 1; best = max(best, run) } else { run = 0 } }
                return best
            }
            func ruleStrip(from start: Int, step: Int) -> Int? {
                var y = start, last = start, solid = 0
                while (y - start) * step <= thin + 2 && y >= top && y <= bottom {
                    if darkCount(y) > rowLimit { last = y; solid = max(solid, longestRun(y)) }
                    y += step
                }
                // ...and only near the scan's top or bottom: a printed rule under a
                // heading or above a footer is set well inside the page.
                let nearBorder = step < 0 ? by1 - 1 - start <= (by1 - by0) / 25 : start - by0 <= (by1 - by0) / 25
                guard nearBorder, (last - start) * step <= thin, Double(solid) >= 0.2 * Double(bx1 - bx0) else { return nil }
                var next = last + step
                while next >= top && next <= bottom && darkCount(next) <= rowLimit { next += step }
                guard next >= top && next <= bottom, (next - last) * step >= clearRows else { return nil }
                return next
            }
            if let n = ruleStrip(from: bottom, step: -1) { bottom = n }
            if let n = ruleStrip(from: top, step: 1) { top = n }
        }

        // A line that runs past the rest of the block (a long line, a heading set
        // out into the margin) has too little ink for the column test. Follow its
        // ink outward from each side while the gaps stay word-sized (2% of the
        // width: small type on half a spread has wide gaps for its size), so the crop
        // never cuts it; a speck out in the margin is too far away to reach.
        if bottom >= top && right >= left {
            let maxGap = max(2, (bx1 - bx0) / 50)
            // Paler ink counts here (tiny type's thin strokes): this only ever
            // extends from text already found, so paper grain can't start it.
            let pale = paper * 0.85
            // Past a trimmed band or shadow, letters can still be printed over the
            // shadow's paler part: there a pixel is ink when it is clearly darker
            // than the brightest pixel near it in its row (a smooth shadow never is).
            // A shadow is no valley: inside one, only a pixel clearly darker than
            // the brightest pixel on each side of it within a few pixels is ink.
            // Those must be lit: in the scanner's black bed, or a black stripe by
            // the fold, noise makes valleys too: the light must be a fifth of the
            // paper's. (More:) print can be on paper in deep shade, though, and
            // there the shade itself is the light: away from a column whose middle
            // level is under a tenth of the paper's (the bed), a tenth will do.
            var shade = [Double](repeating: 0, count: x1 - x0)
            for x in x0..<x1 where more {
                var hist = [Int](repeating: 0, count: 256), seen = 0
                for y in by0..<by1 { hist[Int(g.value(x, y))] += 1 }
                for (v, n) in hist.enumerated() {
                    seen += n
                    if seen * 2 > by1 - by0 { shade[x - x0] = Double(v); break }
                }
            }
            func valley(_ x: Int, _ y: Int) -> Bool {
                var leftMax: UInt8 = 0, rightMax: UInt8 = 0
                for xx in max(x0, x - 6)..<x { leftMax = max(leftMax, g.value(xx, y)) }
                for xx in min(x1, x + 1)..<min(x1, x + 7) { rightMax = max(rightMax, g.value(xx, y)) }
                let lit = Double(min(leftMax, rightMax))
                let bed = shade[max(0, x - x0 - 6)..<min(x1 - x0, x - x0 + 7)].contains { $0 < 0.1 * paper }
                return lit >= (more && !bed ? 0.1 : 0.2) * paper && Double(g.value(x, y)) < 0.7 * lit   // print, not mottling or noise
            }
            func isInk(_ x: Int, _ y: Int) -> Bool {
                guard x < bx0 || x >= bx1 else { return x >= lo[y] && x < hi[y] && Double(g.value(x, y)) < pale }
                return valley(x, y)
            }
            // A column inked over half its height is shading, not a line's tail.
            // Inside a shadow, a stroke runs at least 3 pixels down; the shadow's
            // own mottling leaves flecks of a pixel or two.
            // Nor does a stroke run on past a line's height (3% of the page): a
            // narrow black shadow between paper and the fold looks like print
            // across, but runs unbroken down the page, and its ragged edge leaves
            // long runs and flecks of a pixel or two among them. (More:) a heading's
            // stroke may run on to 12% of the page if no flecks share its column.
            func hasInk(_ x: Int) -> Bool {
                let inShadow = x < bx0 || x >= bx1
                var count = 0, run = 0, longest = 0, flecks = 0
                for y in top...(bottom + 1) {
                    if y <= bottom && isInk(x, y) { count += 1; run += 1; longest = max(longest, run) }
                    else { if run > 0 && run < 3 { flecks += 1 }; run = 0 }
                }
                let stroke = longest >= 3 && (longest <= max(3, (by1 - by0) * 3 / 100)
                                              || (more && longest <= (by1 - by0) * 12 / 100 && flecks == 0))
                return count > 0 && count * 2 <= bottom - top + 1 && (stroke || !inShadow)
            }
            var gap = 0, x = right + 1
            while x <= rightLimit && gap <= maxGap {
                if hasInk(x) { right = x; gap = 0 } else { gap += 1 }
                x += 1
            }
            gap = 0; x = left - 1
            while x >= leftLimit && gap <= maxGap {
                if hasInk(x) { left = x; gap = 0 } else { gap += 1 }
                x -= 1
            }

            // Marks printed on a trimmed shadow (line numbers in the margin, over
            // the page's darkened edge) are found however far from the text they
            // sit: columns of valley ink in short runs, more than one run down the
            // page. A band's streaks run on; a speck is a single run.
            func marks(_ x: Int) -> Bool {
                // Runs at least 3 pixels tall (a digit's stroke; a shadow's mottling
                // leaves flecks of a pixel or two), at most 3% of the page.
                var count = 0, runs = 0, run = 0, longest = 0, all = 0
                func close() { if run >= 3 { runs += 1; count += run; longest = max(longest, run) }; run = 0 }
                for y in top...bottom {
                    if valley(x, y) { run += 1; all += 1 } else { close() }
                }
                close()
                return count >= max(3, Int(Double(bottom - top + 1) * minRunFraction)) && runs >= 2
                    && all * 2 <= bottom - top + 1 && longest <= max(3, (by1 - by0) * 3 / 100)
            }
            // The trimmed zones: a band or shadow cut off the side, and any edge strip removed.
            // A printed mark is several pixels wide; a fleck of dust is one.
            // Not in a strip of the book block's edge: a wavy fold line crosses
            // each column in short runs too.
            func supported(_ x: Int) -> Bool {
                !edgeStrips.contains { $0.contains(x) } && marks(x) && ((x > x0 && marks(x - 1)) || (x + 1 < x1 && marks(x + 1)))
            }
            if let far = stride(from: x1 - 1, through: min(bx1, rightLimit + 1), by: -1).first(where: supported) {
                right = max(right, far)
            }
            if let far = stride(from: x0, through: max(bx0 - 1, leftLimit - 1), by: 1).first(where: supported) {
                left = min(left, far)
            }
        }

        // A line of its own beside the text block (a running foot set off to the
        // side, a folio, a caption): a band of content rows with nothing in the
        // block's columns. Its small type can be too short for the column test.
        // A speck is smaller than any line of type, and stays out. So does a strip
        // of the book block's edge, already left out above (but not the gap beside it).
        if bottom > top && right >= left {
            let rowLimit = Int(Double(bx1 - bx0) * minRunFraction)
            let minThick = max(2, (by1 - by0) / 250), minWide = max(3, (bx1 - bx0) / 100)
            let cols = (rowX0..<rowX1).filter { x in !edgeStrips.contains { $0.contains(x) } }
            var y = top
            while y <= bottom {
                guard cols.filter({ ink($0, y) }).count > rowLimit else { y += 1; continue }
                var end = y
                while end + 1 <= bottom && cols.filter({ ink($0, end + 1) }).count > rowLimit { end += 1 }
                let inBlock = (y...end).contains { yy in (left...right).contains { ink($0, yy) } }
                if !inBlock && end - y + 1 >= minThick {
                    // Its ink across the band, column by column: a line of type is
                    // pieces side by side (letters, digits); dust is one piece.
                    let inked = cols.map { x in (y...end).contains { ink(x, $0) } }
                    var lo = Int.max, hi = Int.min, pieces = 0
                    for (i, on) in inked.enumerated() where on {
                        if i == 0 || !inked[i - 1] || cols[i] != cols[i - 1] + 1 { pieces += 1 }
                        lo = min(lo, cols[i]); hi = max(hi, cols[i])
                    }
                    if pieces >= 2 && hi - lo + 1 >= minWide { left = min(left, lo); right = max(right, hi) }
                }
                y = end + 1
            }
        }

        // Fallback to the full sub-range if we found nothing.
        // Nothing found (a blank page): the page area left once bands are trimmed.
        // A box under 3% of the page in both directions is a speck of dust, not
        // content (a one-line title is far wider), and so is one at most 2 px
        // thick (a stray scan line; at analysis size, 800 px at most, no line of
        // text or printed rule is that thin): treat the page as blank.
        let boxW = right - left + 1, boxH = bottom - top + 1
        let speck = right >= left && bottom >= top
            && ((Double(boxW) < 0.03 * Double(bx1 - bx0) && Double(boxH) < 0.03 * Double(by1 - by0))
                || boxW <= 2 || boxH <= 2)
        // So is a wedge of scanner bed in a corner, left by a sheet laid a little
        // turned: a box in the corner, under 3% of the page tall, a third of it
        // as dark as bed (a line of print, so thin, is paler over its box). Only
        // the ink joined to the wedge, from the page's edge, is judged: any mark
        // of its own in the box (a folio beside the wedge) is print.
        func cornerWedge() -> Bool {
            guard right >= left, bottom >= top, Double(boxH) < 0.03 * Double(by1 - by0),
                  top <= by0 || bottom >= by1 - 1, left <= bx0 || right >= bx1 - 1 else { return false }
            func inked(_ x: Int, _ y: Int) -> Bool { Double(g.value(x, y)) < threshold }
            var joined = Set<Int>(), queue: [(Int, Int)] = []
            let edge = top <= by0 ? top : bottom
            for x in left...right where inked(x, edge) { joined.insert(edge * g.width + x); queue.append((x, edge)) }
            while let (x, y) = queue.popLast() {
                for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)]
                where nx >= left && nx <= right && ny >= top && ny <= bottom && inked(nx, ny) && !joined.contains(ny * g.width + nx) {
                    joined.insert(ny * g.width + nx); queue.append((nx, ny))
                }
            }
            var dark = 0
            for y in top...bottom {
                for x in left...right where inked(x, y) {
                    guard joined.contains(y * g.width + x) else { return false }
                    if Double(g.value(x, y)) < bandThreshold { dark += 1 }
                }
            }
            return 3 * dark >= boxW * boxH
        }
        if bottom < top || right < left || speck || cornerWedge() {
            var r = CropRect(x: Double(bx0) / Double(g.width), y: Double(by0) / Double(g.height),
                             width: Double(bx1 - bx0) / Double(g.width), height: Double(by1 - by0) / Double(g.height))
            r.normalize()
            return (r, true)
        }

        // A page number above or below the text can be too narrow for the row test:
        // a digit is under 1% of the width. Rows of ink in the text's columns count
        // when they are a digit's height, no taller than a line (3% of the page),
        // more than a speck's 2 px wide, upright or in pieces side by side, and within
        // 15% of the page of the text. Dust is smaller or further off, a scratch too
        // thin or too long, and ink running off the scan's top or bottom is the scan's.
        let textRows = top...bottom
        let digit = max(4, (by1 - by0) * 75 / 10000), tallest = max(digit, (by1 - by0) * 3 / 100)
        let furthest = (by1 - by0) * 15 / 100
        func folioInk(_ y: Int) -> Bool { !textRows.contains(y) && (left...right).contains { ink($0, y) } }
        var y = by0
        while y < by1 {
            guard folioInk(y) else { y += 1; continue }
            var end = y
            while end + 1 < by1 && folioInk(end + 1) { end += 1 }
            let inked = (left...right).filter { x in (y...end).contains { ink(x, $0) } }
            let pieces = zip(inked, inked.dropFirst()).filter { $1 != $0 + 1 }.count + 1
            let tall = end - y + 1, wide = inked.last! - inked.first! + 1
            if y > by0 && end < by1 - 1 && tall >= digit && tall <= tallest && wide > 2 && (tall >= wide || pieces >= 2)
                && max(textRows.lowerBound - end, y - textRows.upperBound) <= furthest {
                top = min(top, y); bottom = max(bottom, end)
            }
            y = end + 1
        }

        let pad = textPad
        var rect = CropRect(
            x: Double(left) / Double(g.width) - pad,
            y: Double(top) / Double(g.height) - pad,
            width: Double(right - left) / Double(g.width) + 2 * pad,
            height: Double(bottom - top) / Double(g.height) + 2 * pad
        )
        // The padding stops at the split, so it never takes in the facing page.
        let x0Clamped = max(rect.x, xRange.lowerBound)
        rect.width = min(rect.maxX, xRange.upperBound) - x0Clamped
        rect.x = x0Clamped
        // A box narrower than the smallest crop grows inward, staying on its side.
        let minWidth = min(0.02, xRange.upperBound - xRange.lowerBound)
        if rect.width < minWidth {
            rect.x = min(rect.x, xRange.upperBound - minWidth)
            rect.width = minWidth
        }
        rect.normalize()
        // normalize() can still widen a box in a region narrower than its minimum.
        let x0Final = max(rect.x, xRange.lowerBound)
        rect.width = min(rect.maxX, xRange.upperBound) - x0Final
        rect.x = x0Final
        return (rect, false)
    }
}
