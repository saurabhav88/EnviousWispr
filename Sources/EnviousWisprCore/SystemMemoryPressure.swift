import Foundation

/// macOS's memory pressure level at the moment of the call (#5537).
///
/// A kernel read, not a copy of the last change event: a copy starts at normal, so it says
/// normal after a launch on a Mac that was already under pressure. Nil means unreadable and is
/// never read as normal.
public enum SystemMemoryPressure {
  public static func current() -> OutsideStopContext.MemoryPressure? {
    var value: Int32 = 0
    var size = MemoryLayout<Int32>.size
    guard sysctlbyname("kern.memorystatus_vm_pressure_level", &value, &size, nil, 0) == 0 else {
      return nil
    }
    return level(kernelValue: value)
  }

  /// The kernel reports the memory-pressure source's own flags: 1 normal, 2 warning, 4 critical.
  package static func level(kernelValue: Int32) -> OutsideStopContext.MemoryPressure? {
    switch kernelValue {
    case 1: .normal
    case 2: .warning
    case 4: .critical
    default: nil
    }
  }
}
