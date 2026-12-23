import SwiftUI

/// #4923: the Choose Apps repair box (approved mock `JkRtqru19JvgjZLiTDHM8d`, version
/// `1796513539-8c5e`; copy verbatim). Shown when Accessibility is allowed with "Choose Apps" on
/// macOS 27.3, which blocks the dictation key; the four steps switch it to "Override System
/// Protections". #5625: it stays while that repair is under way, so removing the app from the
/// list does not take the steps away. Each host supplies its own approved button, whose action must call
/// `PermissionsService.openAccessibilitySettings()`. Setup puts its footer line outside the box.
struct ChooseAppsRepairBox<Action: View>: View {
  /// Which window draws the box: Setup's `firstRun` type or the Settings type.
  enum Host { case setup, settings }

  let host: Host
  /// The limited repair restart was refused: the box adds the manual quit-and-reopen line.
  let restartRefused: Bool
  let action: Action

  init(host: Host, restartRefused: Bool, @ViewBuilder action: () -> Action) {
    self.host = host
    self.restartRefused = restartRefused
    self.action = action()
  }

  private var titleFont: Font { host == .setup ? .firstRunLabel : .stRowLabel }
  private var textFont: Font { host == .setup ? .firstRunCaption : .stHelper }
  private var primary: Color { host == .setup ? .obTextPrimary : .stTextPrimary }
  private var secondary: Color { host == .setup ? .obTextSecondary : .stTextSecondary }

  var body: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.xl) {
      HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.md) {
        Image(systemName: "exclamationmark.triangle.fill")
          .font(titleFont)
          .foregroundStyle(Color.stWarning)
          .accessibilityHidden(true)
        Text("Uh oh! Let's fix your permission.")
          .font(titleFont)
          .foregroundStyle(primary)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityAddTraits(.isHeader)
      }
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
    .padding(.vertical, DesignSpacing.xl)
    .padding(.horizontal, DesignSpacing.xxl)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: DesignRadius.xl, style: .continuous).fill(Color.stWarningSoft)
    )
    .accessibilityElement(children: .contain)
  }

  private func line(_ text: LocalizedStringKey) -> some View {
    Text(text)
      .font(textFont)
      .foregroundStyle(secondary)
      .fixedSize(horizontal: false, vertical: true)
  }
}
