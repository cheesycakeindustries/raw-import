import SwiftUI
import AppKit
import ImageIO
import UniformTypeIdentifiers

// MARK: - Konfiguration

let rawExtensions: Set<String> = [
    "arw", "srf", "sr2",          // Sony
    "raf",                        // Fujifilm
    "dng",                        // Adobe / Leica / Smartphones
    "nef", "nrw",                 // Nikon
    "cr2", "cr3", "crw",          // Canon
    "orf",                        // Olympus / OM System
    "rw2", "rwl",                 // Panasonic / Leica
    "pef",                        // Pentax
    "srw",                        // Samsung
    "3fr", "fff", "iiq", "x3f", "erf", "mos", "mrw", "kdc", "dcr"
]

/// Fotos bis 31.12.2026 -> "21.11.2026", ab 1.1.2027 -> "2027-01-01"
func folderName(for date: Date) -> String {
    let cal = Calendar(identifier: .gregorian)
    let year = cal.component(.year, from: date)
    let f = DateFormatter()
    f.locale = Locale(identifier: "de_DE_POSIX")
    f.calendar = cal
    f.timeZone = .current
    f.dateFormat = year < 2027 ? "dd.MM.yyyy" : "yyyy-MM-dd"
    return f.string(from: date)
}

/// Aufnahmedatum aus EXIF, sonst Erstellungsdatum der Datei
func captureDate(of url: URL) -> Date {
    if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
       let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let candidates = [
            exif?[kCGImagePropertyExifDateTimeOriginal] as? String,
            exif?[kCGImagePropertyExifDateTimeDigitized] as? String,
            tiff?[kCGImagePropertyTIFFDateTime] as? String
        ]
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        for c in candidates.compactMap({ $0 }) {
            if let d = f.date(from: c.trimmingCharacters(in: .whitespaces)) { return d }
        }
    }
    let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
    return values?.creationDate ?? values?.contentModificationDate ?? Date()
}

func fileSize(_ url: URL) -> Int64 {
    Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1)
}

func findRawFiles(in source: URL) -> [URL] {
    var files: [URL] = []
    if let en = FileManager.default.enumerator(at: source, includingPropertiesForKeys: [.isRegularFileKey],
                                               options: [.skipsHiddenFiles]) {
        for case let u as URL in en where rawExtensions.contains(u.pathExtension.lowercased()) {
            files.append(u)
        }
    }
    return files.sorted { $0.path < $1.path }
}

func yearDir(for date: Date, target: URL) -> URL {
    let year = Calendar(identifier: .gregorian).component(.year, from: date)
    return target.appendingPathComponent("RAW", isDirectory: true)
        .appendingPathComponent(String(year), isDirectory: true)
}

/// Ereignis für Ordnernamen bereinigen (keine / oder :)
func sanitizeEvent(_ s: String) -> String {
    s.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Alle vorhandenen Ordner eines Tages: "21.11.2026" und "21.11.2026 <Ereignis>"
func existingDayFolders(for date: Date, target: URL) -> [URL] {
    let key = folderName(for: date)
    let dir = yearDir(for: date, target: target)
    let items = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey],
                                                              options: [.skipsHiddenFiles])) ?? []
    return items.filter { u in
        let n = u.lastPathComponent
        let isDir = (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        return isDir && (n == key || n.hasPrefix(key + " "))
    }.sorted { $0.lastPathComponent < $1.lastPathComponent }
}

/// Ereignis aus einem vorhandenen Ordner des Tages (für Vorbelegung)
func existingEvent(for date: Date, target: URL?) -> String {
    guard let target else { return "" }
    let key = folderName(for: date)
    for f in existingDayFolders(for: date, target: target) {
        let n = f.lastPathComponent
        if n.count > key.count { return String(n.dropFirst(key.count + 1)) }
    }
    return ""
}

/// Zielordner: mit Ereignis "21.11.2026 Hochzeit", ohne Ereignis ein vorhandener Tagesordner oder "21.11.2026"
func dayFolder(for date: Date, event: String, target: URL) -> URL {
    let key = folderName(for: date)
    let ev = sanitizeEvent(event)
    let yd = yearDir(for: date, target: target)
    if !ev.isEmpty { return yd.appendingPathComponent(key + " " + ev, isDirectory: true) }
    return existingDayFolders(for: date, target: target).first ?? yd.appendingPathComponent(key, isDirectory: true)
}

/// Schon gesichert = in irgendeinem Ordner dieses Tages liegt die Datei mit gleicher Größe
/// (oder eine verortete Kopie, deren Originalgröße im Dateiattribut steht)
func existingCopy(of file: URL, date: Date, target: URL) -> URL? {
    for d in existingDayFolders(for: date, target: target) {
        let c = d.appendingPathComponent(file.lastPathComponent)
        if FileManager.default.fileExists(atPath: c.path)
            && (fileSize(c) == fileSize(file) || sourceSize(of: c) == fileSize(file)) { return c }
    }
    return nil
}

func isImported(_ file: URL, date: Date, target: URL?) -> Bool {
    guard let target else { return false }
    return existingCopy(of: file, date: date, target: target) != nil
}

/// Eine Datei importieren. Ergebnis: 0 kopiert, 1 übersprungen, 2 Fehler + Protokollzeile
func importOne(_ file: URL, date: Date, event: String, target: URL, geo: GeoOptions? = nil) -> (Int, String) {
    let fm = FileManager.default
    if let c = existingCopy(of: file, date: date, target: target) {
        // Schon gesichert: Ort trotzdem nachtragen, falls ein Track geladen ist
        let g = geo.map { geotag(c, sourceSize: fileSize(file), date: date, geo: $0) } ?? ""
        return (1, "⏭  \(file.lastPathComponent) – schon in \(c.deletingLastPathComponent().lastPathComponent)" + g)
    }
    let dayDir = dayFolder(for: date, event: event, target: target)
    let dest = dayDir.appendingPathComponent(file.lastPathComponent)
    do {
        try fm.createDirectory(at: dayDir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: dest.path) {
            return (2, "⚠️  \(file.lastPathComponent) – andere Datei mit gleichem Namen in \(dayDir.lastPathComponent), nicht überschrieben")
        }
        let tmp = dayDir.appendingPathComponent("." + file.lastPathComponent + ".part")
        try? fm.removeItem(at: tmp)
        try fm.copyItem(at: file, to: tmp)
        guard fileSize(tmp) == fileSize(file) else {
            try? fm.removeItem(at: tmp)
            return (2, "❌  \(file.lastPathComponent) – Größe stimmt nach dem Kopieren nicht")
        }
        try fm.moveItem(at: tmp, to: dest)
        let g = geo.map { geotag(dest, sourceSize: fileSize(file), date: date, geo: $0) } ?? ""
        return (0, "✅  \(file.lastPathComponent) → RAW/\(dayDir.deletingLastPathComponent().lastPathComponent)/\(dayDir.lastPathComponent)" + g)
    } catch {
        return (2, "❌  \(file.lastPathComponent) – \(error.localizedDescription)")
    }
}

// MARK: - GPS aus einem GPX-Track

struct TrackPoint { let time: Date; let lat: Double; let lon: Double; let ele: Double? }
struct GeoFix { let lat: Double; let lon: Double; let ele: Double? }

/// Liest Trackpunkte (trkpt, rtept, wpt mit Zeitstempel) aus einer GPX-Datei
final class GPXReader: NSObject, XMLParserDelegate {
    private var points: [TrackPoint] = []
    private var lat: Double?, lon: Double?, ele: Double?, time: Date?
    private var inPoint = false
    private var text = ""

    static func read(_ url: URL) -> [TrackPoint] {
        guard let p = XMLParser(contentsOf: url) else { return [] }
        let r = GPXReader()
        p.delegate = r
        _ = p.parse()
        return r.points
    }

    private func local(_ name: String) -> String { String(name.split(separator: ":").last ?? Substring(name)) }

    static func parseTime(_ s: String) -> Date? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let a = ISO8601DateFormatter()
        a.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = a.date(from: t) { return d }
        let b = ISO8601DateFormatter()
        b.formatOptions = [.withInternetDateTime]
        return b.date(from: t)
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        let n = local(elementName)
        if n == "trkpt" || n == "rtept" || n == "wpt" {
            inPoint = true
            lat = attributeDict["lat"].flatMap { Double($0) }
            lon = attributeDict["lon"].flatMap { Double($0) }
            ele = nil; time = nil
        }
        text = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        let n = local(elementName)
        guard inPoint else { return }
        switch n {
        case "ele": ele = Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
        case "time": time = GPXReader.parseTime(text)
        case "trkpt", "rtept", "wpt":
            if let lat, let lon, let time, abs(lat) <= 90, abs(lon) <= 180 {
                points.append(TrackPoint(time: time, lat: lat, lon: lon, ele: ele))
            }
            inPoint = false
        default: break
        }
        text = ""
    }
}

struct Track {
    let points: [TrackPoint]   // nach Zeit sortiert
    init(points: [TrackPoint]) { self.points = points.sorted { $0.time < $1.time } }
    var isEmpty: Bool { points.isEmpty }

    /// Höchstens so weit (Sekunden) neben dem Track wird ein Punkt noch genommen
    static let tolerance: TimeInterval = 120
    /// Lücken bis zu dieser Länge werden linear überbrückt
    static let maxGap: TimeInterval = 600

    func fix(at t: Date) -> GeoFix? {
        guard let first = points.first, let last = points.last else { return nil }
        if t <= first.time { return first.time.timeIntervalSince(t) <= Track.tolerance ? GeoFix(first) : nil }
        if t >= last.time { return t.timeIntervalSince(last.time) <= Track.tolerance ? GeoFix(last) : nil }
        // erster Punkt, der nach t liegt
        var lo = 0, hi = points.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if points[mid].time <= t { lo = mid + 1 } else { hi = mid }
        }
        let a = points[lo - 1], b = points[lo]
        let gap = b.time.timeIntervalSince(a.time)
        if gap <= Track.maxGap {
            let f = gap > 0 ? t.timeIntervalSince(a.time) / gap : 0
            var e: Double? = nil
            if let ea = a.ele, let eb = b.ele { e = ea + (eb - ea) * f }
            return GeoFix(lat: a.lat + (b.lat - a.lat) * f, lon: a.lon + (b.lon - a.lon) * f, ele: e)
        }
        let da = t.timeIntervalSince(a.time), db = b.time.timeIntervalSince(t)
        if min(da, db) <= Track.tolerance { return GeoFix(da <= db ? a : b) }
        return nil
    }
}

extension GeoFix {
    init(_ p: TrackPoint) { self.init(lat: p.lat, lon: p.lon, ele: p.ele) }
}

struct GeoOptions {
    let track: Track
    /// wird zur Aufnahmezeit addiert (Kamerauhr-Korrektur)
    let offset: TimeInterval
    /// Koordinaten auch in die RAW-Kopie schreiben (nur TIFF-basierte Formate)
    let embed: Bool
}

/// "+2:00" (Min:Sek), "-1:30:00" (Std:Min:Sek), "5" (Minuten); leer = 0
func parseOffset(_ s: String) -> TimeInterval? {
    var t = s.trimmingCharacters(in: .whitespaces)
    if t.isEmpty { return 0 }
    var sign = 1.0
    if t.hasPrefix("-") || t.hasPrefix("−") { sign = -1; t.removeFirst() } else if t.hasPrefix("+") { t.removeFirst() }
    let parts = t.split(separator: ":", omittingEmptySubsequences: false)
        .map { Double($0.replacingOccurrences(of: ",", with: ".")) }
    guard !parts.isEmpty, parts.count <= 3, parts.allSatisfy({ $0 != nil && $0! >= 0 }) else { return nil }
    let v = parts.map { $0! }
    switch v.count {
    case 1: return sign * v[0] * 60
    case 2: return sign * (v[0] * 60 + v[1])
    default: return sign * (v[0] * 3600 + v[1] * 60 + v[2])
    }
}

/// GPS-Koordinaten, die schon in der Datei stehen
func gpsInFile(_ url: URL) -> GeoFix? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
          let g = props[kCGImagePropertyGPSDictionary] as? [CFString: Any],
          let la = g[kCGImagePropertyGPSLatitude] as? Double,
          let lo = g[kCGImagePropertyGPSLongitude] as? Double else { return nil }
    let s = (g[kCGImagePropertyGPSLatitudeRef] as? String) == "S" ? -1.0 : 1.0
    let w = (g[kCGImagePropertyGPSLongitudeRef] as? String) == "W" ? -1.0 : 1.0
    return GeoFix(lat: s * la, lon: w * lo, ele: g[kCGImagePropertyGPSAltitude] as? Double)
}

func pixelSize(_ url: URL) -> (Int, Int)? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
          let w = props[kCGImagePropertyPixelWidth] as? Int,
          let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
    return (w, h)
}

/// XMP-Begleitdatei (DSC01234.xmp) mit den Koordinaten. true = geschrieben, nil = gab es schon
func writeXMPSidecar(for raw: URL, fix: GeoFix) -> Bool? {
    let x = raw.deletingPathExtension().appendingPathExtension("xmp")
    if FileManager.default.fileExists(atPath: x.path) { return nil }
    func coord(_ v: Double, _ pos: String, _ neg: String) -> String {
        let a = abs(v), d = Int(a)
        return String(format: "%d,%.6f", d, (a - Double(d)) * 60) + (v >= 0 ? pos : neg)
    }
    var alt = ""
    if let e = fix.ele {
        alt = "\n   exif:GPSAltitude=\"\(Int((abs(e) * 100).rounded()))/100\"\n   exif:GPSAltitudeRef=\"\(e >= 0 ? 0 : 1)\""
    }
    let xml = """
    <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
    <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="RAW Import">
     <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
      <rdf:Description rdf:about=""
        xmlns:exif="http://ns.adobe.com/exif/1.0/"
       exif:GPSVersionID="2.3.0.0"
       exif:GPSLatitude="\(coord(fix.lat, "N", "S"))"
       exif:GPSLongitude="\(coord(fix.lon, "E", "W"))"\(alt)
       exif:GPSMapDatum="WGS-84"/>
     </rdf:RDF>
    </x:xmpmeta>
    <?xpacket end="w"?>

    """
    return (try? xml.write(to: x, atomically: true, encoding: .utf8)) != nil
}

/// Formate, deren Kopie RAW Import selbst um GPS ergänzen darf (TIFF-Aufbau)
let embeddableExtensions: Set<String> = ["arw", "srf", "sr2", "nef", "nrw", "dng", "pef", "cr2"]

/// Hängt ein GPS-Verzeichnis und eine Kopie von IFD0 (mit Verweis darauf) ans Dateiende und biegt
/// den Zeiger im Dateikopf auf die neue IFD0 um. Alle bisherigen Daten bleiben unverändert an ihrem Platz.
func embedGPS(in data: Data, fix: GeoFix) -> Data? {
    let b = [UInt8](data)
    guard b.count > 16 else { return nil }
    let le: Bool
    if b[0] == 0x49 && b[1] == 0x49 { le = true } else if b[0] == 0x4D && b[1] == 0x4D { le = false } else { return nil }
    func u16(_ o: Int) -> Int { le ? Int(b[o]) | Int(b[o + 1]) << 8 : Int(b[o]) << 8 | Int(b[o + 1]) }
    func u32(_ o: Int) -> Int {
        le ? Int(b[o]) | Int(b[o + 1]) << 8 | Int(b[o + 2]) << 16 | Int(b[o + 3]) << 24
           : Int(b[o]) << 24 | Int(b[o + 1]) << 16 | Int(b[o + 2]) << 8 | Int(b[o + 3])
    }
    func p16(_ v: Int) -> [UInt8] { le ? [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] : [UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
    func p32(_ v: Int) -> [UInt8] {
        let x = [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
        return le ? x : Array(x.reversed())
    }
    guard u16(2) == 42 else { return nil }
    let ifd0 = u32(4)
    guard ifd0 >= 8, ifd0 + 2 <= b.count else { return nil }
    let n = u16(ifd0)
    guard n > 0, ifd0 + 2 + 12 * n + 4 <= b.count else { return nil }
    var entries: [[UInt8]] = (0..<n).map { Array(b[(ifd0 + 2 + 12 * $0)..<(ifd0 + 14 + 12 * $0)]) }
    let next = Array(b[(ifd0 + 2 + 12 * n)..<(ifd0 + 6 + 12 * n)])

    func rat(_ num: Int, _ den: Int) -> [UInt8] { p32(num) + p32(den) }
    func dms(_ v: Double) -> [UInt8] {
        let a = abs(v), d = Int(a), m = Int((a - Double(d)) * 60)
        let s = (a - Double(d) - Double(m) / 60) * 3600
        return rat(d, 1) + rat(m, 1) + rat(Int((s * 10000).rounded()), 10000)
    }
    typealias Item = (tag: Int, type: Int, count: Int, value: [UInt8])
    let latRef: UInt8 = fix.lat >= 0 ? 0x4E : 0x53   // N / S
    let lonRef: UInt8 = fix.lon >= 0 ? 0x45 : 0x57   // E / W
    var items: [Item] = []
    items.append((tag: 0x00, type: 1, count: 4, value: [2, 3, 0, 0]))     // GPSVersionID 2.3
    items.append((tag: 0x01, type: 2, count: 2, value: [latRef, 0]))
    items.append((tag: 0x02, type: 5, count: 3, value: dms(fix.lat)))
    items.append((tag: 0x03, type: 2, count: 2, value: [lonRef, 0]))
    items.append((tag: 0x04, type: 5, count: 3, value: dms(fix.lon)))
    if let e = fix.ele {
        let altRef: UInt8 = e >= 0 ? 0 : 1
        items.append((tag: 0x05, type: 1, count: 1, value: [altRef]))
        items.append((tag: 0x06, type: 5, count: 1, value: rat(Int((abs(e) * 100).rounded()), 100)))
    }
    let datum: [UInt8] = Array("WGS-84".utf8) + [0]
    let method: [UInt8] = Array("ASCII".utf8) + [0, 0, 0] + Array("GPS".utf8)
    items.append((tag: 0x12, type: 2, count: datum.count, value: datum))
    items.append((tag: 0x1B, type: 7, count: method.count, value: method))

    var out = b
    while out.count % 4 != 0 { out.append(0) }
    let gpsOff = out.count
    let dataOff = gpsOff + 2 + 12 * items.count + 4
    var ent: [UInt8] = [], blob: [UInt8] = []
    for it in items {
        ent += p16(it.tag) + p16(it.type) + p32(it.count)
        if it.value.count <= 4 {
            ent += it.value + [UInt8](repeating: 0, count: 4 - it.value.count)
        } else {
            ent += p32(dataOff + blob.count)
            blob += it.value
            if blob.count % 2 == 1 { blob.append(0) }
        }
    }
    out += p16(items.count) + ent + p32(0) + blob
    while out.count % 4 != 0 { out.append(0) }
    let newIfd0 = out.count
    func tag(_ e: [UInt8]) -> Int { le ? Int(e[0]) | Int(e[1]) << 8 : Int(e[0]) << 8 | Int(e[1]) }
    entries.removeAll { tag($0) == 0x8825 }
    entries.append(p16(0x8825) + p16(4) + p32(1) + p32(gpsOff))
    entries.sort { tag($0) < tag($1) }
    out += p16(entries.count) + entries.flatMap { $0 } + next
    guard out.count < Int(UInt32.max) else { return nil }
    let h = p32(newIfd0)
    out[4] = h[0]; out[5] = h[1]; out[6] = h[2]; out[7] = h[3]
    return Data(out)
}

let sourceSizeAttribute = "io.github.cheesycakeindustries.rawimport.sourcesize"

/// Merkt sich an der Kopie die Größe des Originals (die Kopie ist nach dem Verorten größer)
func setSourceSize(_ url: URL, _ size: Int64) {
    let v = Array(String(size).utf8)
    url.withUnsafeFileSystemRepresentation { p in
        guard let p else { return }
        _ = v.withUnsafeBytes { setxattr(p, sourceSizeAttribute, $0.baseAddress, $0.count, 0, 0) }
    }
}

func sourceSize(of url: URL) -> Int64? {
    url.withUnsafeFileSystemRepresentation { p -> Int64? in
        guard let p else { return nil }
        var buf = [UInt8](repeating: 0, count: 32)
        let cap = buf.count
        let n = getxattr(p, sourceSizeAttribute, &buf, cap, 0, 0)
        guard n > 0 else { return nil }
        return Int64(String(decoding: buf[0..<n], as: UTF8.self))
    }
}

/// Schreibt GPS in die Datei: erst in eine Kopie, die geprüft wird (Koordinaten lesbar, Bildgröße gleich),
/// erst dann wird die Datei ersetzt. Bei jedem Fehler bleibt sie unverändert.
func embedInFile(_ url: URL, fix: GeoFix, sourceSize size: Int64) -> Bool {
    let fm = FileManager.default
    guard let before = pixelSize(url),
          let data = try? Data(contentsOf: url),
          let out = embedGPS(in: data, fix: fix) else { return false }
    let tmp = url.deletingLastPathComponent()
        .appendingPathComponent("." + url.deletingPathExtension().lastPathComponent + ".gps." + url.pathExtension)
    try? fm.removeItem(at: tmp)
    guard (try? out.write(to: tmp)) != nil else { return false }
    guard let g = gpsInFile(tmp), abs(g.lat - fix.lat) < 1e-4, abs(g.lon - fix.lon) < 1e-4,
          let after = pixelSize(tmp), after == before else {
        try? fm.removeItem(at: tmp)
        return false
    }
    do { _ = try fm.replaceItemAt(url, withItemAt: tmp) } catch {
        try? fm.removeItem(at: tmp)
        return false
    }
    setSourceSize(url, size)
    return true
}

/// Ort für eine gesicherte Datei eintragen. Ergebnis: Zusatz für die Protokollzeile
func geotag(_ file: URL, sourceSize: Int64, date: Date, geo: GeoOptions) -> String {
    guard let fix = geo.track.fix(at: date.addingTimeInterval(geo.offset)) else {
        return "  · kein GPS-Punkt zur Aufnahmezeit"
    }
    if gpsInFile(file) != nil { return "  · hat schon GPS" }
    var parts: [String] = []
    switch writeXMPSidecar(for: file, fix: fix) {
    case .some(true): parts.append("XMP")
    case .none: parts.append("XMP vorhanden")
    default: parts.append("XMP-Fehler")
    }
    if geo.embed && embeddableExtensions.contains(file.pathExtension.lowercased()) {
        parts.append(embedInFile(file, fix: fix, sourceSize: sourceSize) ? "in RAW" : "RAW unverändert")
    }
    return String(format: "  📍 %.5f, %.5f", fix.lat, fix.lon) + " (" + parts.joined(separator: ", ") + ")"
}

struct CardFile: Identifiable {
    let url: URL
    let date: Date
    let size: Int64
    let imported: Bool
    var id: URL { url }
    var name: String { url.lastPathComponent }
}

func scanCard(source: URL, target: URL?) -> [CardFile] {
    findRawFiles(in: source).map { u in
        let d = captureDate(of: u)
        return CardFile(url: u, date: d, size: fileSize(u), imported: isImported(u, date: d, target: target))
    }
}

func formatBytes(_ b: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
}

func findSDCard() -> URL? {
    let keys: [URLResourceKey] = [.volumeIsRemovableKey, .volumeIsEjectableKey]
    let vols = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys,
                                                     options: [.skipHiddenVolumes]) ?? []
    for v in vols {
        let dcim = v.appendingPathComponent("DCIM")
        if FileManager.default.fileExists(atPath: dcim.path) { return v }
    }
    return nil
}

// MARK: - Import-Logik

@MainActor
final class Importer: ObservableObject {
    @Published var source: URL? = findSDCard()
    @Published var target: URL? = UserDefaults.standard.url(forKey: "target")
    @Published var running = false
    @Published var total = 0
    @Published var done = 0
    @Published var copied = 0
    @Published var skipped = 0
    @Published var failed = 0
    @Published var status = "Bereit."
    @Published var log: [String] = []
    @Published var ejectWhenDone = UserDefaults.standard.bool(forKey: "eject")

    // GPS
    @Published var gpxFiles: [URL] = []
    @Published var track = Track(points: [])
    @Published var offsetText = UserDefaults.standard.string(forKey: "gpsOffset") ?? "" {
        didSet { UserDefaults.standard.set(offsetText, forKey: "gpsOffset") }
    }
    @Published var embedGPS = UserDefaults.standard.object(forKey: "embedGPS") as? Bool ?? true {
        didSet { UserDefaults.standard.set(embedGPS, forKey: "embedGPS") }
    }
    var offsetValid: Bool { parseOffset(offsetText) != nil }

    var gpsSummary: String {
        guard let a = track.points.first, let b = track.points.last else { return "– kein Track geladen –" }
        let f = DateFormatter(); f.dateFormat = "dd.MM. HH:mm"
        let t = DateFormatter(); t.dateFormat = "HH:mm"
        let files = gpxFiles.count == 1 ? gpxFiles[0].lastPathComponent : "\(gpxFiles.count) GPX-Dateien"
        let end = Calendar.current.isDate(a.time, inSameDayAs: b.time) ? t.string(from: b.time) : f.string(from: b.time)
        return "\(files) · \(track.points.count) Punkte · \(f.string(from: a.time)) – \(end)"
    }

    func chooseGPX() {
        let p = NSOpenPanel()
        p.canChooseFiles = true
        p.canChooseDirectories = false
        p.allowsMultipleSelection = true
        p.allowedContentTypes = [UTType(filenameExtension: "gpx") ?? .xml]
        p.prompt = "Track laden"
        guard p.runModal() == .OK, !p.urls.isEmpty else { return }
        let urls = p.urls
        Task.detached(priority: .userInitiated) { [self] in
            let pts = urls.flatMap { GPXReader.read($0) }
            await MainActor.run {
                self.gpxFiles = urls
                self.track = Track(points: pts)
                if pts.isEmpty { self.log.append("⚠️  In den GPX-Dateien wurden keine Trackpunkte mit Zeit gefunden.") }
            }
        }
    }

    func clearGPX() { gpxFiles = []; track = Track(points: []) }

    private var task: Task<Void, Never>?

    func chooseFolder(prompt: String) -> URL? {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.allowsMultipleSelection = false
        p.prompt = prompt
        return p.runModal() == .OK ? p.url : nil
    }

    func setTarget(_ url: URL) {
        target = url
        UserDefaults.standard.set(url, forKey: "target")
    }

    func cancel() { task?.cancel() }

    // MARK: SD-Karte aufräumen

    @Published var cardFiles: [CardFile] = []
    @Published var marked: Set<URL> = []
    @Published var cleanBusy = false
    @Published var confirmDelete = false
    @Published var cleanStatus = "Liste noch nicht geladen."

    /// Ereignis je Tag, Schlüssel = Datumsordnername ("21.11.2026")
    @Published var events: [String: String] = [:]

    struct Day: Identifiable { let key: String; let date: Date; let count: Int; let gps: Int; var id: String { key } }
    var days: [Day] {
        let off = parseOffset(offsetText) ?? 0
        var d: [String: (Date, Int, Int)] = [:]
        for f in cardFiles {
            let k = folderName(for: f.date)
            let hit = !track.isEmpty && track.fix(at: f.date.addingTimeInterval(off)) != nil ? 1 : 0
            d[k] = (d[k]?.0 ?? f.date, (d[k]?.1 ?? 0) + 1, (d[k]?.2 ?? 0) + hit)
        }
        return d.map { Day(key: $0.key, date: $0.value.0, count: $0.value.1, gps: $0.value.2) }.sorted { $0.date < $1.date }
    }

    var markedFiles: [CardFile] { cardFiles.filter { marked.contains($0.url) } }

    func loadCard() {
        guard let source else { cardFiles = []; marked = []; cleanStatus = "Keine SD-Karte gewählt."; return }
        let target = self.target
        cleanBusy = true
        cleanStatus = "Lese SD-Karte …"
        Task.detached(priority: .userInitiated) { [self] in
            let files = scanCard(source: source, target: target)
            await MainActor.run {
                self.cardFiles = files
                // Ereignisse aus vorhandenen Ordnern vorbelegen, eigene Eingaben behalten
                for f in files {
                    let k = folderName(for: f.date)
                    if (self.events[k] ?? "").isEmpty { self.events[k] = existingEvent(for: f.date, target: target) }
                }
                self.marked = self.marked.intersection(files.map(\.url))
                let imp = files.filter(\.imported).count
                self.cleanStatus = "\(files.count) RAW-Dateien auf der Karte, davon \(imp) im Ziel gesichert."
                    + (target == nil ? " (Kein Ziel gewählt – Sicherung nicht prüfbar.)" : "")
                self.cleanBusy = false
            }
        }
    }

    func markAll() { marked = Set(cardFiles.map(\.url)) }
    func markImported() { marked = Set(cardFiles.filter(\.imported).map(\.url)) }
    func markNone() { marked = [] }

    func deleteMarked() {
        let urls = markedFiles.map(\.url)
        cleanBusy = true
        cleanStatus = "Lösche \(urls.count) Dateien …"
        Task.detached(priority: .userInitiated) { [self] in
            let fm = FileManager.default
            var ok = 0, failed = 0
            for u in urls {
                do {
                    try fm.removeItem(at: u)
                    ok += 1
                    // macOS-Begleitdatei auf FAT/exFAT-Karten mit entfernen
                    let ad = u.deletingLastPathComponent().appendingPathComponent("._" + u.lastPathComponent)
                    try? fm.removeItem(at: ad)
                } catch { failed += 1 }
            }
            let (ok2, failed2) = (ok, failed)
            await MainActor.run {
                let ok = ok2, failed = failed2
                self.marked = []
                self.log.append("🗑  \(ok) Dateien von der SD-Karte gelöscht" + (failed > 0 ? ", \(failed) Fehler" : "") + ".")
                self.cleanBusy = false
                self.loadCard()
            }
        }
    }

    func start() {
        guard let source, let target else { return }
        UserDefaults.standard.set(ejectWhenDone, forKey: "eject")
        running = true
        total = 0; done = 0; copied = 0; skipped = 0; failed = 0
        log = []
        status = "Suche RAW-Dateien …"
        let eject = ejectWhenDone
        let events = self.events
        let geo: GeoOptions? = track.isEmpty ? nil
            : GeoOptions(track: track, offset: parseOffset(offsetText) ?? 0, embed: embedGPS)

        task = Task.detached(priority: .userInitiated) { [self] in
            let files = findRawFiles(in: source)
            let count = files.count
            await MainActor.run { self.total = count; self.status = "\(count) RAW-Dateien gefunden." }

            for file in files {
                if Task.isCancelled { break }
                let date = captureDate(of: file)
                let (k0, line) = importOne(file, date: date, event: events[folderName(for: date)] ?? "", target: target, geo: geo)
                let l = line, k = k0
                await MainActor.run {
                    self.done += 1
                    switch k { case 0: self.copied += 1; case 1: self.skipped += 1; default: self.failed += 1 }
                    self.log.append(l)
                    self.status = "Datei \(self.done) von \(self.total)"
                }
            }

            let cancelled = Task.isCancelled
            await MainActor.run {
                self.running = false
                if cancelled {
                    self.status = "Abgebrochen – \(self.copied) kopiert, \(self.skipped) übersprungen."
                } else {
                    self.status = "Fertig: \(self.copied) kopiert, \(self.skipped) übersprungen, \(self.failed) Fehler."
                }
            }

            await MainActor.run { self.loadCard() }
            if eject && !cancelled {
                let ok = (try? NSWorkspace.shared.unmountAndEjectDevice(at: source)) != nil
                await MainActor.run {
                    self.log.append(ok ? "⏏️  SD-Karte ausgeworfen." : "⚠️  SD-Karte konnte nicht ausgeworfen werden.")
                    if ok { self.source = nil }
                }
            }
            if !cancelled {
                await MainActor.run { _ = NSSound(named: "Glass")?.play() }
            }
        }
    }
}

// MARK: - Oberfläche

struct ContentView: View {
    @StateObject private var imp = Importer()

    var body: some View {
        TabView {
            importView.tabItem { Text("Import") }
            CleanupView(imp: imp).tabItem { Text("SD-Karte aufräumen") }
        }
        .padding(12)
        .frame(minWidth: 760, minHeight: 720)
        .onAppear { imp.loadCard() }
    }

    var importView: some View {
        VStack(alignment: .leading, spacing: 14) {
            row(title: "Quelle (SD-Karte)", url: imp.source, button: "Wählen …") {
                if let u = imp.chooseFolder(prompt: "Als Quelle verwenden") { imp.source = u; imp.loadCard() }
            } extra: {
                Button("Erkennen") { imp.source = findSDCard(); imp.loadCard() }
            }
            row(title: "Ziel (darin wird RAW/ angelegt)", url: imp.target, button: "Wählen …") {
                if let u = imp.chooseFolder(prompt: "Als Ziel verwenden") { imp.setTarget(u); imp.loadCard() }
            } extra: { EmptyView() }

            gpsRow

            Text("Struktur: RAW/Jahr/Datum Ereignis – z. B. RAW/2026/21.11.2026 Hochzeit, ab 2027 als 2027-01-01 Hochzeit")
                .font(.caption).foregroundStyle(.secondary)

            HStack {
                Text("Tage auf der Karte").font(.headline)
                Spacer()
                Button("Karte lesen") { imp.loadCard() }.disabled(imp.running || imp.cleanBusy || imp.source == nil)
            }
            if imp.days.isEmpty {
                Text(imp.cleanBusy ? "Lese SD-Karte …" : "Noch keine Fotos gelesen – „Karte lesen“ klicken.")
                    .foregroundStyle(.secondary).font(.callout)
            } else {
                List(imp.days) { d in
                    HStack {
                        Text(d.key).monospacedDigit().frame(width: 95, alignment: .leading)
                        Text("\(d.count) Fotos").foregroundStyle(.secondary).monospacedDigit()
                            .frame(width: 80, alignment: .leading)
                        if !imp.track.isEmpty {
                            Text("📍 \(d.gps)").monospacedDigit()
                                .foregroundStyle(d.gps == d.count ? Color.primary : Color.orange)
                                .frame(width: 55, alignment: .leading)
                                .help("\(d.gps) von \(d.count) Fotos liegen im GPS-Track")
                        }
                        TextField("Ereignis (optional), z. B. Hochzeit Anna", text: Binding(
                            get: { imp.events[d.key] ?? "" },
                            set: { imp.events[d.key] = $0 }))
                            .textFieldStyle(.roundedBorder)
                            .disabled(imp.running)
                    }
                }
                .frame(minHeight: 90, maxHeight: 170)
            }

            HStack {
                Toggle("SD-Karte danach auswerfen", isOn: $imp.ejectWhenDone)
                Spacer()
                if imp.running {
                    Button("Abbrechen") { imp.cancel() }
                } else {
                    Button("Import starten") { imp.start() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(imp.source == nil || imp.target == nil || (!imp.track.isEmpty && !imp.offsetValid))
                }
            }

            ProgressView(value: Double(imp.done), total: Double(max(imp.total, 1)))
            HStack {
                Text(imp.status)
                Spacer()
                Text("✅ \(imp.copied)   ⏭ \(imp.skipped)   ❌ \(imp.failed)").monospacedDigit()
            }.font(.callout)

            ScrollViewReader { proxy in
                List(Array(imp.log.enumerated()), id: \.offset) { i, l in
                    Text(l).font(.system(.caption, design: .monospaced)).id(i)
                }
                .onChange(of: imp.log.count) { _, n in
                    if n > 0 { proxy.scrollTo(n - 1, anchor: .bottom) }
                }
            }
        }
        .padding(12)
    }

    var gpsRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("GPS-Track (optional)").font(.headline)
            HStack {
                Text(imp.gpsSummary)
                    .foregroundStyle(imp.track.isEmpty ? .secondary : .primary)
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !imp.track.isEmpty {
                    Button("Entfernen") { imp.clearGPX() }.disabled(imp.running)
                }
                Button("GPX wählen …") { imp.chooseGPX() }.disabled(imp.running)
            }
            if !imp.track.isEmpty {
                HStack {
                    Text("Kamerauhr-Korrektur")
                    TextField("0:00", text: $imp.offsetText)
                        .textFieldStyle(.roundedBorder).frame(width: 80)
                        .foregroundStyle(imp.offsetValid ? Color.primary : Color.red)
                        .disabled(imp.running)
                    Text("Min:Sek – z. B. +2:00, wenn die Kamera 2 Min. nachgeht")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Toggle("Auch in die RAW-Datei schreiben", isOn: $imp.embedGPS)
                        .disabled(imp.running)
                        .help("Schreibt die Koordinaten zusätzlich in die Kopie im Ziel (ARW, NEF, DNG, PEF, CR2). Die SD-Karte bleibt unverändert. Eine .xmp-Datei daneben gibt es immer.")
                }
            }
        }
    }

    @ViewBuilder
    func row<E: View>(title: String, url: URL?, button: String, action: @escaping () -> Void,
                      @ViewBuilder extra: () -> E) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            HStack {
                Text(url?.path ?? "– nicht gewählt –")
                    .foregroundStyle(url == nil ? .secondary : .primary)
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                extra()
                Button(button, action: action).disabled(imp.running)
            }
        }
    }
}

struct CleanupView: View {
    @ObservedObject var imp: Importer

    private let dateFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "dd.MM.yyyy HH:mm"; return f
    }()

    var body: some View {
        let sel = imp.markedFiles
        let notSaved = sel.filter { !$0.imported }.count
        let selSize = sel.reduce(Int64(0)) { $0 + $1.size }

        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Karte: " + (imp.source?.path ?? "– keine –"))
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Liste neu laden") { imp.loadCard() }.disabled(imp.cleanBusy || imp.running)
            }
            HStack {
                Button("Alle") { imp.markAll() }
                Button("Nur gesicherte") { imp.markImported() }
                Button("Keine") { imp.markNone() }
                Spacer()
                Text("\(sel.count) von \(imp.cardFiles.count) ausgewählt · \(formatBytes(selSize))")
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            .disabled(imp.cleanBusy || imp.cardFiles.isEmpty)

            Table(imp.cardFiles) {
                TableColumn("") { f in
                    Toggle("", isOn: Binding(
                        get: { imp.marked.contains(f.url) },
                        set: { on in if on { imp.marked.insert(f.url) } else { imp.marked.remove(f.url) } }
                    )).labelsHidden()
                }.width(24)
                TableColumn("Datei") { f in Text(f.name) }
                TableColumn("Aufnahme") { f in Text(dateFmt.string(from: f.date)).monospacedDigit() }
                TableColumn("Größe") { f in Text(formatBytes(f.size)).monospacedDigit() }
                TableColumn("Im Ziel") { f in
                    Text(f.imported ? "✅ gesichert" : "⚠️ nicht gesichert")
                        .foregroundStyle(f.imported ? Color.primary : Color.orange)
                }
            }

            HStack {
                Text(imp.cleanStatus).font(.callout)
                Spacer()
                Button("Ausgewählte löschen …", role: .destructive) { imp.confirmDelete = true }
                    .disabled(sel.isEmpty || imp.cleanBusy || imp.running)
            }
        }
        .padding(12)
        .onAppear { if !imp.running { imp.loadCard() } }
        .alert("\(sel.count) RAW-Dateien endgültig löschen?", isPresented: $imp.confirmDelete) {
            Button("Endgültig löschen", role: .destructive) { imp.deleteMarked() }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text("\(formatBytes(selSize)) werden von der SD-Karte gelöscht. Das kann nicht rückgängig gemacht werden."
                 + (notSaved > 0 ? "\n\n⚠️ Achtung: \(notSaved) davon sind NICHT im Zielordner gesichert!" : ""))
        }
    }
}

@main
struct RAWImportApp: App {
    init() {
        // Testmodus: RAWImport --test-folder <datei>  gibt Zielordnernamen aus
        let a = CommandLine.arguments
        if a.count == 3, a[1] == "--test-folder" {
            let d = captureDate(of: URL(fileURLWithPath: a[2]))
            print(folderName(for: d)); exit(0)
        }
        // Testmodus: RAWImport --test-import <karte> <ziel> <Ereignis> [<gpx> [<korrektur>]]
        if (5...7).contains(a.count), a[1] == "--test-import" {
            var geo: GeoOptions? = nil
            if a.count >= 6 {
                geo = GeoOptions(track: Track(points: GPXReader.read(URL(fileURLWithPath: a[5]))),
                                 offset: a.count == 7 ? (parseOffset(a[6]) ?? 0) : 0, embed: true)
            }
            for f in findRawFiles(in: URL(fileURLWithPath: a[2])) {
                print(importOne(f, date: captureDate(of: f), event: a[4], target: URL(fileURLWithPath: a[3]), geo: geo).1)
            }
            exit(0)
        }
        // Testmodus: RAWImport --test-gpx <gpx> "<yyyy-MM-dd HH:mm:ss>" [<korrektur>]  gibt den Ort aus
        if (4...5).contains(a.count), a[1] == "--test-gpx" {
            let track = Track(points: GPXReader.read(URL(fileURLWithPath: a[2])))
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
            guard let d = f.date(from: a[3]) else { print("Datum?"); exit(1) }
            let off = a.count == 5 ? (parseOffset(a[4]) ?? 0) : 0
            if let x = track.fix(at: d.addingTimeInterval(off)) {
                print(String(format: "%.6f %.6f", x.lat, x.lon) + (x.ele.map { String(format: " %.1f", $0) } ?? ""))
            } else { print("kein Punkt") }
            exit(0)
        }
        // Testmodus: RAWImport --test-embed <datei> <lat> <lon>  schreibt GPS in die Datei (Kopie nehmen!)
        if a.count == 5, a[1] == "--test-embed" {
            let u = URL(fileURLWithPath: a[2])
            let fix = GeoFix(lat: Double(a[3]) ?? 0, lon: Double(a[4]) ?? 0, ele: 56.4)
            let ok = embedInFile(u, fix: fix, sourceSize: fileSize(u))
            print(ok ? "eingebettet" : "nicht eingebettet", gpsInFile(u).map { String(format: "%.5f %.5f", $0.lat, $0.lon) } ?? "-")
            exit(ok ? 0 : 1)
        }
        // Testmodus: RAWImport --test-scan <karte> <ziel>
        if a.count == 4, a[1] == "--test-scan" {
            for f in scanCard(source: URL(fileURLWithPath: a[2]), target: URL(fileURLWithPath: a[3])) {
                print(f.name, f.imported ? "gesichert" : "fehlt")
            }
            exit(0)
        }
    }
    var body: some Scene {
        WindowGroup("RAW Import") { ContentView() }
            .windowResizability(.contentMinSize)
    }
}
