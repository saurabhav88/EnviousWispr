// Verifies a Sparkle EdDSA update signature with the PUBLIC key only (#5569).
//
// Installed apps accept an update only when its enclosure signature verifies with the
// SUPublicEDKey in their own Info.plist. `sign_update --verify` reads the private key, so it
// cannot prove that. This check uses the public key, the way the installed app does.
//
// Usage: swift scripts/ci/verify-sparkle-signature.swift <file> <base64-signature> <base64-public-key>
// Exit 0: valid. Exit 1: invalid signature. Exit 2: bad input.
// Uses only Apple's CryptoKit, so the signing machine runs no third-party code for it.

import CryptoKit
import Foundation

let args = CommandLine.arguments
guard args.count == 4 else {
  FileHandle.standardError.write(
    Data("usage: verify-sparkle-signature.swift <file> <signature> <public-key>\n".utf8))
  exit(2)
}
guard let file = FileManager.default.contents(atPath: args[1]) else {
  FileHandle.standardError.write(Data("cannot read \(args[1])\n".utf8))
  exit(2)
}
guard let signature = Data(base64Encoded: args[2]), signature.count == 64 else {
  FileHandle.standardError.write(Data("signature is not a 64-byte base64 EdDSA signature\n".utf8))
  exit(2)
}
guard let keyData = Data(base64Encoded: args[3]),
  let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData)
else {
  FileHandle.standardError.write(Data("public key is not a 32-byte base64 ed25519 key\n".utf8))
  exit(2)
}
if key.isValidSignature(signature, for: file) {
  print("Sparkle signature valid for \(args[1]) with SUPublicEDKey \(args[3])")
  exit(0)
}
FileHandle.standardError.write(
  Data("Sparkle signature does NOT verify with SUPublicEDKey \(args[3])\n".utf8))
exit(1)
