import SwiftUI

/// #4923: the Choose Apps repair box (approved mock `JkRtqru19JvgjZLiTDHM8d`, version
/// `1796513539-8c5e`; copy verbatim). Shown when Accessibility is allowed with "Choose Apps" on
/// macOS 27.3, which blocks the dictation key; the four steps switch it to "Override System
/// Protections". #5625: it stays while that repair is under way, so removing the app from the
/// list does not take the steps away. Each host supplies its own approved button, whose action must call
/// `PermissionsService.openAccessibilitySettings()`. Setup puts its footer line outside the box.
/// #5647: while the app's own limited restart is on its way, the box says only that: no steps,
/// no button.
struct ChooseAppsRepairBox<Action: View>: View {
  /// Which window draws the box: Setup's `firstRun` type or the Settings type.
  enum Host { case setup, settings }

  let host: Host
  /// The limited repair restart was refused: the box adds the manual quit-and-reopen line.
  let restartRefused: Bool
  /// The limited restart is admitted and still wanted. Wins over `restartRefused`.
  let restartPending: Bool
  let action: Action

  init(
    host: Host, restartRefused: Bool, restartPending: Bool, @ViewBuilder action: () -> Action
  ) {
    self.host = host
    self.restartRefused = restartRefused
    self.restartPending = restartPending
    self.action = action()
  }

  private var titleFont: Font { host == .setup ? .firstRunLabel : .stRowLabel }
  private var textFont: Font { host == .setup ? .firstRunCaption : .stHelper }
  private var primary: Color { host == .setup ? .obTextPrimary : .stTextPrimary }
  private var secondary: Color { host == .setup ? .obTextSecondary : .stTextSecondary }

  var body: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.xl) {
      if restartPending {
        header(
          Text(
            "Almost done",
            comment:
              "Title of the Accessibility permission box while EnviousWispr is about to restart itself."
          ))
        line(
          Text(
            "EnviousWispr will restart by itself to finish.",
            comment:
              "Accessibility permission box: the app restarts on its own; the user does nothing."
          ))
      } else {
        header(Text("Uh oh! Let's fix your permission."))
        line(
          "You picked **Choose Apps**, so EnviousWispr can't hear your dictation key. **Override System Protections** sounds scary, but it is how EnviousWispr hears your key and pastes into the app you are using."
        )
        VStack(alignment: .leading, spacing: DesignSpacing.xs) {
          line("1. Click **Open Settings**.")
          line("2. Select EnviousWispr and click **−** to remove it.")
          line("3. Click **+** and add EnviousWispr again.")
          line("4. Click **Override System Protections**.")
        }
        VStack(alignment: .leading, spacing: DesignSpacing.xs) {
          line("EnviousWispr restarts by itself after step 4.")
          if restartRefused {
            line("If nothing changes, quit and reopen EnviousWispr.")
          }
        }
        action
      }
    }
    .padding(.vertical, DesignSpacing.xl)
    .padding(.horizontal, DesignSpacing.xxl)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: DesignRadius.xl, style: .continuous).fill(Color.stWarningSoft)
    )
    .accessibilityElement(children: .contain)
  }

  private func header(_ title: Text) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.md) {
      Image(systemName: "exclamationmark.triangle.fill")
        .font(titleFont)
        .foregroundStyle(Color.stWarning)
        .accessibilityHidden(true)
      title
        .font(titleFont)
        .foregroundStyle(primary)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityAddTraits(.isHeader)
    }
  }

  private func line(_ text: LocalizedStringKey) -> some View {
    line(Text(text))
  }

  private func line(_ text: Text) -> some View {
    text
      .font(textFont)
      .foregroundStyle(secondary)
      .fixedSize(horizontal: false, vertical: true)
  }
}
