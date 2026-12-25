import SwiftUI

/// The header of the meeting page's left pane: the tabs at the leading edge, the buttons at the
/// trailing edge. The buttons are offered only the room the tabs leave, so a `ViewThatFits` there
/// picks its shorter form. When no form fits (German, or "Done editing"), the buttons go under the
/// tabs with their full words. Without this the row grew past its pane (#4506).
struct MeetingPaneHeaderLayout: Layout {
  var spacing: CGFloat
  var lineSpacing: CGFloat

  private struct Plan {
    var size: CGSize
    var tabs: CGSize
    var buttonsOffer: CGFloat?
    var stacked: Bool
  }

  private func plan(width: CGFloat?, subviews: Subviews) -> Plan {
    let tabs = subviews.first?.sizeThatFits(.unspecified) ?? .zero
    guard subviews.count > 1 else {
      return Plan(
        size: CGSize(width: width ?? tabs.width, height: tabs.height), tabs: tabs,
        buttonsOffer: nil, stacked: false)
    }
    let room = width.map { max(0, $0 - tabs.width - spacing) }
    let inline = subviews[1].sizeThatFits(ProposedViewSize(width: room, height: nil))
    if inline.width <= room ?? .infinity {
      return Plan(
        size: CGSize(
          width: width ?? tabs.width + spacing + inline.width,
          height: max(tabs.height, inline.height)),
        tabs: tabs, buttonsOffer: room, stacked: false)
    }
    let below = subviews[1].sizeThatFits(ProposedViewSize(width: width, height: nil))
    return Plan(
      size: CGSize(
        width: width ?? max(tabs.width, below.width),
        height: tabs.height + lineSpacing + below.height),
      tabs: tabs, buttonsOffer: width, stacked: true)
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    plan(width: proposal.width, subviews: subviews).size
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    let plan = plan(width: bounds.width, subviews: subviews)
    let firstLine = plan.stacked ? plan.tabs.height : bounds.height
    subviews.first?.place(
      at: CGPoint(x: bounds.minX, y: bounds.minY + firstLine / 2), anchor: .leading,
      proposal: .unspecified)
    guard subviews.count > 1 else { return }
    subviews[1].place(
      at: CGPoint(x: bounds.maxX, y: plan.stacked ? bounds.maxY : bounds.midY),
      anchor: plan.stacked ? .bottomTrailing : .trailing,
      proposal: ProposedViewSize(width: plan.buttonsOffer, height: nil))
  }
}
