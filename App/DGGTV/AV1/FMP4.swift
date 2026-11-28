import Foundation

/// Reads the fragmented MP4 that HLS streams send: the setup chunk
/// (`init.mp4`) says what the tracks are, and each media chunk (`.m4s`) holds
/// a run of samples for each. Only what playing AngelThump's AV1 needs.
enum FMP4 {
    struct Track {
        enum Kind { case video, audio, other }
        var id: UInt32 = 0
        var kind: Kind = .other
        var timescale: UInt32 = 1
        /// The sample entry's four letters, `av01`, `mp4a`, `avc1`...
        var codec = ""
        /// AV1: the sequence header from `av1C`.
        var configOBUs = Data()
        /// AAC: the ES descriptor from `esds`, which is what Apple's decoder
        /// takes as its "magic cookie".
        var esDescriptor = Data()
        var sampleRate: Double = 0
        var channels: UInt32 = 0
        var width = 0, height = 0
        var defaultDuration: UInt32 = 0
        var defaultSize: UInt32 = 0
        var defaultFlags: UInt32 = 0
    }

    struct Init {
        var tracks: [UInt32: Track] = [:]
        var video: Track? { tracks.values.first { $0.kind == .video } }
        var audio: Track? { tracks.values.first { $0.kind == .audio } }
    }

    struct Sample {
        let trackID: UInt32
        /// In the track's timescale.
        let decodeTime: Int64
        let compositionOffset: Int32
        let duration: UInt32
        let isSync: Bool
        let data: Data
        var presentationTime: Int64 { decodeTime + Int64(compositionOffset) }
    }

    enum ParseError: Error { case truncated, missing(String) }

    // MARK: - Setup chunk

    static func parseInit(_ data: Data) throws -> Init {
        var result = Init()
        let d = [UInt8](data)
        guard let moov = boxes(d, 0, d.count).first(where: { $0.type == "moov" }) else {
            throw ParseError.missing("moov")
        }
        let moovKids = boxes(d, moov.body, moov.end)
        for trak in moovKids where trak.type == "trak" {
            var t = Track()
            for b in boxes(d, trak.body, trak.end) {
                switch b.type {
                case "tkhd":
                    let v = d[b.body]
                    t.id = be32(d, b.body + (v == 1 ? 20 : 12))
                case "mdia":
                    try parseMdia(d, b, into: &t)
                default: break
                }
            }
            result.tracks[t.id] = t
        }
        if let mvex = moovKids.first(where: { $0.type == "mvex" }) {
            for trex in boxes(d, mvex.body, mvex.end) where trex.type == "trex" {
                let id = be32(d, trex.body + 4)
                result.tracks[id]?.defaultDuration = be32(d, trex.body + 12)
                result.tracks[id]?.defaultSize = be32(d, trex.body + 16)
                result.tracks[id]?.defaultFlags = be32(d, trex.body + 20)
            }
        }
        return result
    }

    private static func parseMdia(_ d: [UInt8], _ mdia: Box, into t: inout Track) throws {
        for b in boxes(d, mdia.body, mdia.end) {
            switch b.type {
            case "mdhd":
                t.timescale = be32(d, b.body + (d[b.body] == 1 ? 20 : 12))
            case "hdlr":
                switch fourCC(d, b.body + 8) {
                case "vide": t.kind = .video
                case "soun": t.kind = .audio
                default: t.kind = .other
                }
            case "minf":
                guard let stbl = boxes(d, b.body, b.end).first(where: { $0.type == "stbl" }),
                      let stsd = boxes(d, stbl.body, stbl.end).first(where: { $0.type == "stsd" })
                else { continue }
                // Full box (4) + entry count (4), then the first entry.
                guard let entry = boxes(d, stsd.body + 8, stsd.end).first else { continue }
                t.codec = entry.type
                if t.kind == .video {
                    t.width = Int(be16(d, entry.body + 24))
                    t.height = Int(be16(d, entry.body + 26))
                    // VisualSampleEntry's fixed part is 78 bytes.
                    for c in boxes(d, entry.body + 78, entry.end) where c.type == "av1C" {
                        // 4 bytes of av1C fields, then the config OBUs.
                        if c.end > c.body + 4 { t.configOBUs = Data(d[(c.body + 4)..<c.end]) }
                    }
                } else if t.kind == .audio {
                    t.channels = UInt32(be16(d, entry.body + 16))
                    t.sampleRate = Double(be32(d, entry.body + 24) >> 16)
                    // AudioSampleEntry's fixed part is 28 bytes.
                    for c in boxes(d, entry.body + 28, entry.end) where c.type == "esds" {
                        t.esDescriptor = Data(d[(c.body + 4)..<c.end])
                    }
                }
            default: break
            }
        }
    }

    // MARK: - Media chunks

    /// Every sample in a chunk, for the tracks the setup chunk named.
    static func parseSegment(_ data: Data, init setup: Init) throws -> [Sample] {
        let d = [UInt8](data)
        var samples: [Sample] = []
        for moof in boxes(d, 0, d.count) where moof.type == "moof" {
            for traf in boxes(d, moof.body, moof.end) where traf.type == "traf" {
                try parseTraf(d, traf, moofStart: moof.start, setup: setup, data: data, into: &samples)
            }
        }
        return samples
    }

    private static func parseTraf(_ d: [UInt8], _ traf: Box, moofStart: Int, setup: Init,
                                  data: Data, into samples: inout [Sample]) throws {
        let kids = boxes(d, traf.body, traf.end)
        guard let tfhd = kids.first(where: { $0.type == "tfhd" }) else { throw ParseError.missing("tfhd") }
        let flags = be24(d, tfhd.body + 1)
        let trackID = be32(d, tfhd.body + 4)
        guard let track = setup.tracks[trackID] else { return }
        var p = tfhd.body + 8
        var base = moofStart
        if flags & 0x1 != 0 { base = Int(be64(d, p)); p += 8 }
        if flags & 0x2 != 0 { p += 4 } // sample description index
        var defDuration = track.defaultDuration, defSize = track.defaultSize, defFlags = track.defaultFlags
        if flags & 0x8 != 0 { defDuration = be32(d, p); p += 4 }
        if flags & 0x10 != 0 { defSize = be32(d, p); p += 4 }
        if flags & 0x20 != 0 { defFlags = be32(d, p); p += 4 }

        var time: Int64 = 0
        if let tfdt = kids.first(where: { $0.type == "tfdt" }) {
            time = d[tfdt.body] == 1 ? Int64(be64(d, tfdt.body + 4)) : Int64(be32(d, tfdt.body + 4))
        }
        // With several runs and no data offset, each follows the last.
        var cursor = base
        for trun in kids where trun.type == "trun" {
            let version = d[trun.body]
            let tf = be24(d, trun.body + 1)
            let count = Int(be32(d, trun.body + 4))
            var q = trun.body + 8
            var offset = cursor
            if tf & 0x1 != 0 { offset = base + Int(Int32(bitPattern: be32(d, q))); q += 4 }
            var firstFlags: UInt32?
            if tf & 0x4 != 0 { firstFlags = be32(d, q); q += 4 }
            for i in 0..<count {
                var duration = defDuration, size = defSize
                var sampleFlags = i == 0 ? (firstFlags ?? defFlags) : defFlags
                var cto: Int32 = 0
                if tf & 0x100 != 0 { duration = be32(d, q); q += 4 }
                if tf & 0x200 != 0 { size = be32(d, q); q += 4 }
                if tf & 0x400 != 0 { sampleFlags = be32(d, q); q += 4 }
                if tf & 0x800 != 0 {
                    let raw = be32(d, q); q += 4
                    cto = version == 0 ? Int32(clamping: raw) : Int32(bitPattern: raw)
                }
                guard q <= trun.end, offset >= 0, offset + Int(size) <= d.count else { throw ParseError.truncated }
                // sample_is_non_sync_sample is bit 16.
                let isSync = sampleFlags & 0x10000 == 0
                samples.append(Sample(trackID: trackID, decodeTime: time, compositionOffset: cto,
                                      duration: duration, isSync: isSync,
                                      data: data.subdata(in: offset..<(offset + Int(size)))))
                offset += Int(size)
                time += Int64(duration)
            }
            cursor = offset
        }
    }

    // MARK: - Boxes

    struct Box {
        let type: String
        let start: Int
        let body: Int
        let end: Int
    }

    static func boxes(_ d: [UInt8], _ from: Int, _ to: Int) -> [Box] {
        var out: [Box] = []
        var o = from
        while o + 8 <= to {
            var size = Int(be32(d, o))
            var header = 8
            if size == 1, o + 16 <= to { size = Int(be64(d, o + 8)); header = 16 }
            if size == 0 { size = to - o }
            guard size >= header, o + size <= to else { break }
            out.append(Box(type: fourCC(d, o + 4), start: o, body: o + header, end: o + size))
            o += size
        }
        return out
    }

    private static func fourCC(_ d: [UInt8], _ o: Int) -> String {
        guard o + 4 <= d.count else { return "" }
        return String(decoding: d[o..<(o + 4)], as: UTF8.self)
    }
    private static func be16(_ d: [UInt8], _ o: Int) -> UInt16 {
        guard o + 2 <= d.count else { return 0 }
        return UInt16(d[o]) << 8 | UInt16(d[o + 1])
    }
    private static func be24(_ d: [UInt8], _ o: Int) -> UInt32 {
        guard o + 3 <= d.count else { return 0 }
        return UInt32(d[o]) << 16 | UInt32(d[o + 1]) << 8 | UInt32(d[o + 2])
    }
    private static func be32(_ d: [UInt8], _ o: Int) -> UInt32 {
        guard o + 4 <= d.count else { return 0 }
        return UInt32(d[o]) << 24 | UInt32(d[o + 1]) << 16 | UInt32(d[o + 2]) << 8 | UInt32(d[o + 3])
    }
    private static func be64(_ d: [UInt8], _ o: Int) -> UInt64 {
        UInt64(be32(d, o)) << 32 | UInt64(be32(d, o + 4))
    }
}
