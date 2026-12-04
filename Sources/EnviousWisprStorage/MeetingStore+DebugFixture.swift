#if DEBUG
  import Darwin
  import EnviousWisprCore
  import Foundation

  extension MeetingStore {
    /// Holds the staging directory's advisory lock until the importer is done
    /// with it. A process exit releases the lock even when cleanup could not run.
    package final class FixtureStaging: Sendable {
      package let store: MeetingStore
      private let lease: Int32

      fileprivate init(store: MeetingStore, lease: Int32) {
        self.store = store
        self.lease = lease
      }

      deinit { close(lease) }

      package func remove() throws {
        try FileManager.default.removeItem(at: store.root)
      }
    }

    package func fixtureStagingStore(for meetingID: UUID) throws -> FixtureStaging {
      try prepareRoot()
      // Keep creation and lease acquisition indivisible to another launch's
      // abandoned-folder scan. Never hold this root lock during file conversion.
      return try DurableJSONFile.withExclusiveLock(on: fixtureStagingIndex, blocking: true) {
        let location = fixtureStagingRoot(for: meetingID)
        try FileManager.default.createDirectory(
          at: location, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        guard let lease = Self.acquireFixtureLease(at: location) else {
          try? FileManager.default.removeItem(at: location)
          throw StoreError.privacySetupFailed
        }
        return FixtureStaging(store: MeetingStore(root: location), lease: lease)
      }
    }

    /// The staged directory already contains audio, the ready record and its History
    /// receipt. Move the complete UUID directory into the live store in one step.
    package func publishFixtureFolder(meetingID: UUID) throws {
      let staging = MeetingStore(root: fixtureStagingRoot(for: meetingID))
      let source = staging.folder(for: meetingID)
      let destination = folder(for: meetingID)
      let directory = root.path.withCString { open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
      guard directory >= 0 else { throw StoreError.syncFailed(errno) }
      defer { close(directory) }
      historyChanges?.begin()
      defer { historyChanges?.finish(.meeting(meetingID)) }
      let files = FileManager.default
      try files.moveItem(at: source, to: destination)
      guard fsync(directory) == 0 else {
        let failure = errno
        // History has not yet received a row. Put the folder back in staging
        // when possible; if the volume refuses that too, its receipt remains
        // with the folder and normal launch recovery settles it.
        try? files.moveItem(at: destination, to: source)
        throw StoreError.syncFailed(failure)
      }
    }

    package func removeAbandonedFixtureStaging() throws {
      let files = FileManager.default
      guard files.fileExists(atPath: root.path) else { return }
      let locations = try files.contentsOfDirectory(at: root, includingPropertiesForKeys: [])
        .filter {
          let name = $0.lastPathComponent
          return name.hasPrefix(".fixture-") && UUID(uuidString: String(name.dropFirst(9))) != nil
        }
      guard !locations.isEmpty else { return }
      try DurableJSONFile.withExclusiveLock(on: fixtureStagingIndex, blocking: true) {
        for location in locations {
          guard let lease = Self.acquireFixtureLease(at: location) else { continue }
          defer { close(lease) }
          try? files.removeItem(at: location)
        }
      }
    }

    private static func acquireFixtureLease(at directory: URL) -> Int32? {
      let fd = directory.path.withCString { open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
      guard fd >= 0 else { return nil }
      if flock(fd, LOCK_EX | LOCK_NB) == 0 { return fd }
      close(fd)
      return nil
    }

    private var fixtureStagingIndex: URL {
      root.appendingPathComponent(".fixture-staging")
    }

    private func fixtureStagingRoot(for meetingID: UUID) -> URL {
      root.appendingPathComponent(".fixture-\(meetingID.uuidString)", isDirectory: true)
    }
  }
#endif
