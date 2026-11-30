import CoreLocation
import Foundation

/// What was recorded earlier at the point you are passing right now.
struct RaceReadout: Equatable {
    /// Speed on the previous completed pass, m/s.
    var previous: Float?
    /// Slowest and fastest ever recorded here, including the pass in progress, m/s.
    var minimum: Float?
    var maximum: Float?
    /// How many passes have touched this point.
    var passes: Int = 0

    static let empty = RaceReadout()
    var hasHistory: Bool { passes > 0 }
}

// MARK: - On-disk block

/// One geographic block of track points, exactly as stored in its own JSON file.
///
/// Parallel arrays rather than an array of structs: the lookup is a linear scan over a handful
/// of candidates, and this layout keeps the numbers it touches next to each other in cache.
/// It also makes the JSON compact — arrays of bare numbers, no repeated keys.
private struct RaceBlockFile: Codable {
    var v: Int = RaceStore.schemaVersion
    /// South-west corner of the block; every point is stored in metres from here.
    var lat0: Double
    var lon0: Double
    var x: [Float] = []
    var y: [Float] = []
    /// Unit vector of the direction of travel (east, north). Comparing directions is then one
    /// dot product instead of angle arithmetic that has to wrap around 360°.
    var dirX: [Float] = []
    var dirY: [Float] = []
    /// Speed on the previous completed pass; `RaceStore.noValue` until a pass has finished here.
    /// A negative marker rather than NaN: JSONEncoder refuses to write NaN at all.
    var last: [Float] = []
    var mn: [Float] = []
    var mx: [Float] = []
    var n: [Int32] = []
}

// MARK: - In-memory block

/// A loaded block: the on-disk arrays plus a small uniform sub-grid over them.
///
/// The sub-grid is the reason a lookup stays O(1): instead of scanning every point in the block
/// it scans only the cells within the match radius, which normally hold a few points.
private final class RaceBlock {

    static let side = 8   // sub-grid is side × side cells

    let key: RaceStore.BlockKey
    let lat0: Double
    let lon0: Double
    let metresPerLon: Double
    let width: Float      // block extent in metres, east
    let height: Float     // block extent in metres, north
    let cellW: Float
    let cellH: Float

    var x: ContiguousArray<Float>
    var y: ContiguousArray<Float>
    var dirX: ContiguousArray<Float>
    var dirY: ContiguousArray<Float>
    var last: ContiguousArray<Float>
    var mn: ContiguousArray<Float>
    var mx: ContiguousArray<Float>
    var n: ContiguousArray<Int32>
    /// Speed staged by the pass in progress, parallel to the arrays above. Not persisted:
    /// it folds into `last` when the pass ends.
    var staged: ContiguousArray<Float>

    /// Point indices per sub-grid cell.
    private var cells: [[Int32]]

    var isDirty = false
    var count: Int { x.count }

    init(key: RaceStore.BlockKey, file: RaceBlockFile) {
        self.key = key
        self.lat0 = file.lat0
        self.lon0 = file.lon0
        self.metresPerLon = RaceStore.metresPerDegreeLat * cos(file.lat0 * .pi / 180)
        self.width = Float(RaceStore.lonStep * metresPerLon)
        self.height = Float(RaceStore.latStep * RaceStore.metresPerDegreeLat)
        self.cellW = width / Float(Self.side)
        self.cellH = height / Float(Self.side)

        self.x = ContiguousArray(file.x)
        self.y = ContiguousArray(file.y)
        self.dirX = ContiguousArray(file.dirX)
        self.dirY = ContiguousArray(file.dirY)
        self.last = ContiguousArray(file.last)
        self.mn = ContiguousArray(file.mn)
        self.mx = ContiguousArray(file.mx)
        self.n = ContiguousArray(file.n)
        self.staged = ContiguousArray(repeating: RaceStore.noValue, count: file.x.count)

        self.cells = Array(repeating: [], count: Self.side * Self.side)
        for i in 0..<file.x.count {
            cells[cellIndex(x: file.x[i], y: file.y[i])].append(Int32(i))
        }
    }

    convenience init(key: RaceStore.BlockKey) {
        self.init(key: key, file: RaceBlockFile(lat0: key.lat0, lon0: key.lon0))
    }

    func snapshot() -> RaceBlockFile {
        RaceBlockFile(lat0: lat0, lon0: lon0,
                      x: Array(x), y: Array(y), dirX: Array(dirX), dirY: Array(dirY),
                      last: Array(last), mn: Array(mn), mx: Array(mx), n: Array(n))
    }

    // MARK: Geometry

    /// Position in metres from this block's corner. Valid outside the block too (neighbour lookups).
    func local(_ c: CLLocationCoordinate2D) -> (Float, Float) {
        let ex = (c.longitude - lon0) * metresPerLon
        let ny = (c.latitude - lat0) * RaceStore.metresPerDegreeLat
        return (Float(ex), Float(ny))
    }

    private func cellIndex(x px: Float, y py: Float) -> Int {
        let cx = min(max(Int(px / cellW), 0), Self.side - 1)
        let cy = min(max(Int(py / cellH), 0), Self.side - 1)
        return cy * Self.side + cx
    }

    // MARK: Hot path

    /// Index of the nearest point within `radius` whose direction of travel agrees with
    /// (`ndx`, `ndy`), or nil. Pure arithmetic: squared distances, no trigonometry, no square roots.
    func nearest(px: Float, py: Float, ndx: Float, ndy: Float, radius: Float) -> Int? {
        guard !x.isEmpty else { return nil }

        let r2 = radius * radius
        let ringX = max(Int((radius / cellW).rounded(.up)), 1)
        let ringY = max(Int((radius / cellH).rounded(.up)), 1)
        let cx = Int(px / cellW)
        let cy = Int(py / cellH)

        var bestIndex: Int?
        var bestDistance = r2

        for gy in (cy - ringY)...(cy + ringY) {
            guard gy >= 0, gy < Self.side else { continue }
            for gx in (cx - ringX)...(cx + ringX) {
                guard gx >= 0, gx < Self.side else { continue }
                for raw in cells[gy * Self.side + gx] {
                    let i = Int(raw)
                    let ddx = x[i] - px
                    let ddy = y[i] - py
                    let d2 = ddx * ddx + ddy * ddy
                    guard d2 < bestDistance else { continue }
                    // Same direction of travel: dot product of unit vectors above cos(50°).
                    guard dirX[i] * ndx + dirY[i] * ndy > RaceStore.directionTolerance else { continue }
                    bestDistance = d2
                    bestIndex = i
                }
            }
        }
        return bestIndex
    }

    func readout(at i: Int) -> RaceReadout {
        RaceReadout(previous: last[i] < 0 ? nil : last[i],
                    minimum: mn[i] < 0 ? nil : mn[i],
                    maximum: mx[i] < 0 ? nil : mx[i],
                    passes: Int(n[i]))
    }

    /// Folds a sample into an existing point.
    func update(_ i: Int, speed: Float) {
        if staged[i] < 0 {
            staged[i] = speed
            n[i] += 1
        } else {
            staged[i] = max(staged[i], speed)
        }
        mn[i] = mn[i] < 0 ? speed : min(mn[i], speed)
        mx[i] = mx[i] < 0 ? speed : max(mx[i], speed)
        isDirty = true
    }

    func append(px: Float, py: Float, ndx: Float, ndy: Float, speed: Float) {
        let i = Int32(x.count)
        x.append(px); y.append(py)
        dirX.append(ndx); dirY.append(ndy)
        last.append(RaceStore.noValue)
        mn.append(speed); mx.append(speed)
        n.append(1)
        staged.append(speed)
        cells[cellIndex(x: px, y: py)].append(i)
        isDirty = true
    }

    /// Pass finished: the speeds it staged become "the previous pass".
    func commitPass() {
        for i in 0..<staged.count where staged[i] >= 0 {
            last[i] = staged[i]
            staged[i] = RaceStore.noValue
            isDirty = true
        }
    }
}

// MARK: - Store

/// Track points recorded in Race mode, kept as separate JSON blocks on disk.
///
/// Everything on the per-fix path happens in memory: blocks are loaded and saved by a background
/// queue, and the one for the ground ahead is fetched before you reach it. A lookup that finds its
/// block resident costs a few dozen float comparisons; one that does not returns "no data" rather
/// than waiting on the disk.
@MainActor
final class RaceStore {

    static let shared = RaceStore()

    static let schemaVersion = 1
    /// "No speed recorded yet". Speeds are never negative, and unlike NaN this survives JSON.
    static let noValue: Float = -1
    static let metresPerDegreeLat = 111_320.0
    /// Block size in degrees. ~222 m north-south; east-west narrows with latitude.
    static let latStep = 0.002
    static let lonStep = 0.002
    /// A recorded point counts as "here" within this many metres.
    static let matchRadius: Float = 25
    /// A sample closer than this to an existing point updates it instead of adding a new one.
    static let mergeRadius: Float = 12
    /// cos(50°) — how far the direction of travel may differ and still count as the same pass.
    static let directionTolerance: Float = 0.64
    /// How far ahead along the current heading to pull blocks in before they are needed.
    static let prefetchMetres = 300.0
    /// Blocks kept in memory; the farthest are dropped past this.
    static let residentLimit = 96

    /// Identifies a block and names its file.
    struct BlockKey: Hashable {
        let iLat: Int
        let iLon: Int

        init(_ c: CLLocationCoordinate2D) {
            iLat = Int(floor(c.latitude / RaceStore.latStep))
            iLon = Int(floor(c.longitude / RaceStore.lonStep))
        }
        init(iLat: Int, iLon: Int) { self.iLat = iLat; self.iLon = iLon }

        var lat0: Double { Double(iLat) * RaceStore.latStep }
        var lon0: Double { Double(iLon) * RaceStore.lonStep }
        var fileName: String { "\(iLat)_\(iLon).json" }
        var centre: CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: lat0 + RaceStore.latStep / 2,
                                   longitude: lon0 + RaceStore.lonStep / 2)
        }
    }

    private var blocks: [BlockKey: RaceBlock] = [:]
    private var loading: Set<BlockKey> = []
    /// Keys whose file is known not to exist, so a miss does not hit the disk again.
    private var absent: Set<BlockKey> = []

    private let io = DispatchQueue(label: "com.glasseshud.race.io", qos: .utility)
    private let directory: URL
    private var saveScheduled = false

    private(set) var pointCount = 0

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        directory = base.appendingPathComponent("Race/blocks", isDirectory: true)
        io.async { [directory] in
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    // MARK: - Lookup and recording (per GPS fix, main thread)

    /// Reads the history at `coordinate` and folds `speed` into it. Returns what to show.
    /// Never touches the disk: a block that is not resident yet is requested and skipped.
    @discardableResult
    func visit(coordinate: CLLocationCoordinate2D, headingDegrees: Double, speed: Float,
               recording: Bool) -> RaceReadout {
        let h = headingDegrees * .pi / 180
        let ndx = Float(sin(h))
        let ndy = Float(cos(h))

        ensureResident(around: coordinate, headingDegrees: headingDegrees, speed: Double(speed))

        // The match radius can reach into a neighbouring block, so check the ones close enough.
        var best: (block: RaceBlock, index: Int, distance: Float)?
        for key in candidateKeys(for: coordinate) {
            guard let block = blocks[key] else { continue }
            let (px, py) = block.local(coordinate)
            guard let i = block.nearest(px: px, py: py, ndx: ndx, ndy: ndy, radius: Self.matchRadius) else { continue }
            let ddx = block.x[i] - px, ddy = block.y[i] - py
            let d2 = ddx * ddx + ddy * ddy
            if best == nil || d2 < best!.distance {
                best = (block, i, d2)
            }
        }

        guard recording else {
            guard let best else { return .empty }
            return best.block.readout(at: best.index)
        }

        if let best, best.distance <= Self.mergeRadius * Self.mergeRadius {
            // Read the history before folding this sample in, so "previous" stays the previous pass.
            let readout = best.block.readout(at: best.index)
            best.block.update(best.index, speed: speed)
            scheduleSave()
            return RaceReadout(previous: readout.previous,
                               minimum: min(readout.minimum ?? speed, speed),
                               maximum: max(readout.maximum ?? speed, speed),
                               passes: max(readout.passes, 1))
        }

        // Nothing close enough: start a new point in the block this coordinate belongs to.
        let key = BlockKey(coordinate)
        guard let block = blocks[key] else {
            // Still loading. Report whatever the neighbourhood knows and drop this sample.
            return best.map { $0.block.readout(at: $0.index) } ?? .empty
        }
        let (px, py) = block.local(coordinate)
        block.append(px: px, py: py, ndx: ndx, ndy: ndy, speed: speed)
        pointCount += 1
        scheduleSave()
        return RaceReadout(previous: best?.block.readout(at: best!.index).previous,
                           minimum: speed, maximum: speed, passes: 1)
    }

    /// Pass finished: stage → "previous pass" in every resident block.
    func commitPass() {
        for block in blocks.values { block.commitPass() }
        flush()
    }

    // MARK: - Residency

    /// The blocks whose points could fall within the match radius of this coordinate.
    private func candidateKeys(for c: CLLocationCoordinate2D) -> [BlockKey] {
        let key = BlockKey(c)
        var keys = [key]

        let mPerLon = Self.metresPerDegreeLat * cos(c.latitude * .pi / 180)
        let offsetX = Float((c.longitude - key.lon0) * mPerLon)
        let offsetY = Float((c.latitude - key.lat0) * Self.metresPerDegreeLat)
        let width = Float(Self.lonStep * mPerLon)
        let height = Float(Self.latStep * Self.metresPerDegreeLat)
        let r = Self.matchRadius

        let left = offsetX < r, right = offsetX > width - r
        let down = offsetY < r, up = offsetY > height - r

        if left  { keys.append(BlockKey(iLat: key.iLat, iLon: key.iLon - 1)) }
        if right { keys.append(BlockKey(iLat: key.iLat, iLon: key.iLon + 1)) }
        if down  { keys.append(BlockKey(iLat: key.iLat - 1, iLon: key.iLon)) }
        if up    { keys.append(BlockKey(iLat: key.iLat + 1, iLon: key.iLon)) }
        if left  && down { keys.append(BlockKey(iLat: key.iLat - 1, iLon: key.iLon - 1)) }
        if right && down { keys.append(BlockKey(iLat: key.iLat - 1, iLon: key.iLon + 1)) }
        if left  && up   { keys.append(BlockKey(iLat: key.iLat + 1, iLon: key.iLon - 1)) }
        if right && up   { keys.append(BlockKey(iLat: key.iLat + 1, iLon: key.iLon + 1)) }
        return keys
    }

    /// Makes sure the current neighbourhood — and the ground ahead — is in memory.
    private func ensureResident(around c: CLLocationCoordinate2D, headingDegrees: Double, speed: Double) {
        for key in candidateKeys(for: c) { request(key) }

        // Prefetch along the heading: by the time you arrive the block is already loaded.
        let ahead = max(Self.prefetchMetres, speed * 10)
        let h = headingDegrees * .pi / 180
        let mPerLon = Self.metresPerDegreeLat * cos(c.latitude * .pi / 180)
        let target = CLLocationCoordinate2D(
            latitude: c.latitude + ahead * cos(h) / Self.metresPerDegreeLat,
            longitude: c.longitude + ahead * sin(h) / mPerLon)
        request(BlockKey(target))
        request(BlockKey(CLLocationCoordinate2D(
            latitude: (c.latitude + target.latitude) / 2,
            longitude: (c.longitude + target.longitude) / 2)))

        if blocks.count > Self.residentLimit { evict(around: c) }
    }

    private func request(_ key: BlockKey) {
        guard blocks[key] == nil, !loading.contains(key) else { return }
        if absent.contains(key) {
            blocks[key] = RaceBlock(key: key)   // empty block, ready to collect points
            return
        }
        loading.insert(key)
        let url = directory.appendingPathComponent(key.fileName)
        io.async { [weak self] in
            let file = (try? Data(contentsOf: url)).flatMap {
                try? JSONDecoder().decode(RaceBlockFile.self, from: $0)
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.loading.remove(key)
                guard self.blocks[key] == nil else { return }
                if let file, file.v == Self.schemaVersion {
                    let block = RaceBlock(key: key, file: file)
                    self.blocks[key] = block
                    self.pointCount += block.count
                } else {
                    self.absent.insert(key)
                    self.blocks[key] = RaceBlock(key: key)
                }
            }
        }
    }

    /// Drops the blocks farthest from the current position. Distance, not recency: on a track you
    /// come back to where you were, and the far blocks are the ones you will not need next.
    private func evict(around c: CLLocationCoordinate2D) {
        let keep = Set(candidateKeys(for: c))
        let ranked = blocks.keys
            .filter { !keep.contains($0) }
            .map { key -> (BlockKey, Double) in
                let d = CLLocation(latitude: key.centre.latitude, longitude: key.centre.longitude)
                    .distance(from: CLLocation(latitude: c.latitude, longitude: c.longitude))
                return (key, d)
            }
            .sorted { $0.1 > $1.1 }

        for (key, _) in ranked.prefix(blocks.count - Self.residentLimit + 8) {
            guard let block = blocks[key] else { continue }
            if block.isDirty { save(block) }
            pointCount -= block.count
            blocks.removeValue(forKey: key)
        }
    }

    // MARK: - Persistence (background queue)

    private func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.saveScheduled = false
            self?.flush()
        }
    }

    /// Writes out every block that changed. Encoding happens on the background queue.
    func flush() {
        for block in blocks.values where block.isDirty {
            save(block)
        }
    }

    private func save(_ block: RaceBlock) {
        block.isDirty = false
        let snapshot = block.snapshot()
        let url = directory.appendingPathComponent(block.key.fileName)
        io.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Forgets every recorded point, on disk and in memory.
    func reset() {
        blocks.removeAll()
        absent.removeAll()
        pointCount = 0
        let directory = self.directory
        io.async {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    /// Number of block files on disk, for the phone UI.
    func countStoredBlocks(_ completion: @escaping (Int) -> Void) {
        let directory = self.directory
        io.async {
            let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            let count = files.filter { $0.hasSuffix(".json") }.count
            DispatchQueue.main.async { completion(count) }
        }
    }
}
