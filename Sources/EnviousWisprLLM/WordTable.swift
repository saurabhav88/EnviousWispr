import CryptoKit
import Foundation

/// How common a word is, from `DictionaryJudgeData/words.bin` (#5673). The file is mapped, so
/// only the pages that are read use memory.
///
/// Little endian: u32 `first[65537]`, then u32 `key[n]` and u8 `step[n]`. The SHA-256 of the lower
/// case word gives the bucket (first 2 bytes) and the key (next 4 bytes), both big endian. Keys
/// are sorted inside a bucket. A step is half a Zipf point. See `scripts/dictionary-judge/build.py`.
struct WordTable: Sendable {
  enum LoadError: Error, Equatable {
    case malformed
  }

  private static let buckets = 1 << 16
  private static let header = (buckets + 1) * 4

  private let data: Data
  private let count: Int

  init(url: URL) throws {
    try self.init(data: Data(contentsOf: url, options: .alwaysMapped))
  }

  /// Refuses a file whose size does not fit its own word count, or whose buckets run backwards.
  init(data: Data) throws {
    guard data.count >= Self.header else { throw LoadError.malformed }
    let count = data.withUnsafeBytes { Self.u32($0, at: Self.buckets * 4) }
    guard data.count == Self.header + count * 5,
      data.withUnsafeBytes({ bytes in
        var previous = 0
        for bucket in 0...Self.buckets {
          let start = Self.u32(bytes, at: bucket * 4)
          guard start >= previous, start <= count else { return false }
          previous = start
        }
        return Self.u32(bytes, at: 0) == 0
      })
    else { throw LoadError.malformed }
    self.data = data
    self.count = count
  }

  /// Twice the Zipf frequency of a lower case word, or 0 when the table does not know it.
  func steps(of word: String) -> Int {
    let hash = Array(SHA256.hash(data: Data(word.utf8)).prefix(6))
    let bucket = Int(hash[0]) << 8 | Int(hash[1])
    let key = hash[2...].reduce(0) { $0 << 8 | Int($1) }
    return data.withUnsafeBytes { bytes in
      var low = Self.u32(bytes, at: bucket * 4)
      var high = Self.u32(bytes, at: (bucket + 1) * 4)
      while low < high {
        let middle = (low + high) / 2
        let found = Self.u32(bytes, at: Self.header + middle * 4)
        if found == key { return Int(bytes[Self.header + count * 4 + middle]) }
        if found < key { low = middle + 1 } else { high = middle }
      }
      return 0
    }
  }

  private static func u32(_ bytes: UnsafeRawBufferPointer, at offset: Int) -> Int {
    Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
  }
}
