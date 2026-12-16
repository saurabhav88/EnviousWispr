import Foundation
import Observation

/// Owns the "open this settings tab next" signal that menu actions and
/// in-app shortcuts hand off to the sidebar. Extracted from the former root state per
/// epic #763 (PR2, issue #765).
@MainActor
@Observable
final class NavigationCoordinator {
  private(set) var pendingDestination: SettingsDestination?

  func request(_ destination: SettingsDestination) {
    pendingSharedMedia = nil
    pendingExternalReveal = nil
    opensSpeechModelList = false
    pendingDestination = destination
  }

  func consume() {
    pendingDestination = nil
  }

  /// #5414: the Engine page should show its speech model list open when it next appears.
  private(set) var opensSpeechModelList = false

  /// Opens Dictation Settings on the Engine page with the model list open.
  func requestSpeechModelList() {
    request(.dictation(.engine))
    opensSpeechModelList = true
  }

  func consumeSpeechModelList() { opensSpeechModelList = false }

  private(set) var pendingSharedMedia: SharedMediaTransfer.Claim?

  func requestSharedMedia(_ claim: SharedMediaTransfer.Claim) -> Bool {
    guard pendingSharedMedia == nil else { return false }
    pendingDestination = nil
    pendingExternalReveal = nil
    pendingSharedMedia = claim
    return true
  }

  func takeSharedMedia(matching url: URL) -> SharedMediaTransfer.Claim? {
    guard pendingSharedMedia?.url == url else { return nil }
    let selected = pendingSharedMedia
    pendingSharedMedia = nil
    return selected
  }

  func cancelSharedMedia() {
    pendingSharedMedia = nil
  }

  /// #4353 D4: the model menu a screen should open when its card next appears or is already
  /// on screen. One at a time; a newer ask replaces an unconsumed one.
  private(set) var pendingModelMenu: ModelMenuRequest?

  func requestModelMenu(on surface: ProviderSetupSurface) {
    pendingModelMenu = ModelMenuRequest(surface: surface)
  }

  /// Consumes exactly the request the card saw, so a newer one is never lost.
  func consumeModelMenu(_ request: ModelMenuRequest) {
    if pendingModelMenu == request { pendingModelMenu = nil }
  }

  /// #4353 D4: one Settings control to bring into view and ring, through the same arrival a
  /// search result uses (scrolls only when it is not fully visible). Consumed by the window.
  private(set) var pendingReveal: SettingsMapID?

  func requestReveal(_ id: SettingsMapID) { pendingReveal = id }

  func consumeReveal() { pendingReveal = nil }

  /// #5073: an external deep-link that carries both its destination page/tab and its arrival
  /// highlight in one guarded Settings transition (`SettingsView` routes it through
  /// `.externalReveal`). Mutually exclusive with `pendingDestination` and `pendingSharedMedia` so
  /// whichever external navigation arrived last wins in every order.
  private(set) var pendingExternalReveal: SettingsMapID?

  func requestExternalReveal(_ id: SettingsMapID) {
    pendingDestination = nil
    pendingSharedMedia = nil
    pendingExternalReveal = id
  }

  func consumeExternalReveal() { pendingExternalReveal = nil }
}
