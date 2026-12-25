---
title: "Paste Not Working?"
description: "What to do when your dictation does not appear in your app."
category: "pasting-your-text"
section: "Paste System"
order: 3
keywords: ["paste not working", "wont paste", "nothing pastes", "text not appearing", "goes to the wrong app", "vs code", "slack", "discord", "notion", "no text in my app", "paste again", "paste last dictation", "dictation disappeared", "copied press cmd v", "text went to another window"]
related: ["accessibility-permission-not-working", "how-text-gets-pasted-into-your-app", "transcript-history"]
updated: 2026-12-25
deflection: "show_but_always_send"
---
If your dictation did not appear in the app you were typing in, use **Paste last dictation** (**Control Command V**) to paste it again, or **Copy last dictation** (**Control Command C**) if Accessibility is off. Then check the Accessibility permission and confirm your cursor was inside a text box when you started recording.

### Get my last dictation back

You can reuse your latest dictation with a shortcut or from the menu bar:

1. **Click into your target text box.** Place your cursor where you want the text to appear.
2. **Paste automatically with Paste last dictation.** Press your **Paste last dictation** keys (**Control Command V** by default), or click the EnviousWispr icon in your menu bar and choose **Paste Last Dictation**.
3. **Copy and paste manually if needed.** Press your **Copy last dictation** keys (**Control Command C** by default), then press Cmd+V. Your saved shortcuts appear under **Keybinds**; see [Customizing Your Keybind](/help/customizing-your-keybind/).

Pasting automatically needs the macOS Accessibility permission. Without it, clicking **Paste Last Dictation** in the menu bar opens Permissions settings, and the paste keybind does nothing. **Copy last dictation** works whether or not Accessibility is granted.

### Nothing was typed and Accessibility may be off

macOS requires explicit Accessibility permission before any app can type or paste text into other windows. A missing or broken Accessibility grant is the most common reason dictated text fails to appear.

1. **Open Permissions.** In EnviousWispr, open **App Settings** > **Permissions**.
2. **Check the Accessibility row.** If it shows **Fix Now**, click it. If it shows **Open System Settings** or **Uh oh! Let's fix your permission.**, follow the macOS-specific steps in [Accessibility Permission Not Working](/help/accessibility-permission-not-working/).

If the row shows **Allowed**, EnviousWispr currently sees full access, though what EnviousWispr sees can occasionally differ from System Settings. [Accessibility Permission Not Working](/help/accessibility-permission-not-working/) covers every state, including **Choose Apps** on macOS 27.3.

### The cursor was not in a text box

EnviousWispr targets the original app, window and text box your cursor was inside when you started recording (retrying the text box lookup inside that original app if needed). Click directly into your target text box first, confirm the text cursor is blinking, then press your keybind and speak.

### The text went to a different app or window

If you switched windows while dictating, EnviousWispr still targets the original app, window and text box where you started talking, even when you have multiple windows of the same app open (such as two browser windows). Anchoring the target at recording start prevents a slower AI polish from dropping text into the wrong window if you switch tasks mid-sentence.

If that original window closed before your text finished, EnviousWispr leaves the words on your clipboard and shows **Copied. Press ⌘V to paste** so you can paste them yourself, unless a newer clipboard write suppressed the copy fallback.

### Dictation fails in VS Code, Slack, Discord or Notion

Some apps built on web technology report that they accepted pasted text and then silently drop it. EnviousWispr uses fallback delivery routes that handle most of these cases. If your text still does not appear, bring the app to the front and click directly inside the text box before pressing your recording keybind.

### The notice says the text is on my clipboard

When Accessibility is missing, EnviousWispr shows **Auto-paste needs Accessibility** (with a **Grant** button, which gives no copy confirmation) or **Copied. Press ⌘V to paste**. When EnviousWispr cannot deliver your text automatically, or detects that a paste landed nowhere in a supported app, it copies your dictation and shows **Copied. Press ⌘V to paste** unless a newer clipboard write suppressed the copy fallback.

1. **Check the text box first.** Some apps display pasted words a moment late, so your text may already be there.
2. **Paste manually when a copy is confirmed.** If **Copied. Press ⌘V to paste** appears, click into a text box and press Cmd+V.
3. **Recover text if there is no copy confirmation.** If you see **Auto-paste needs Accessibility** (with **Grant**) or no copy notice appears because a newer clipboard write suppressed the copy fallback, press **Copy last dictation** (**Control Command C** by default) and paste with Cmd+V, or open **History**.
4. **Verify Accessibility and focus.** Confirm EnviousWispr has Accessibility permission under **App Settings** > **Permissions**, then click directly into a text box before your next dictation.

When the copy fallback places your words on the clipboard after a missed paste, whatever you copied beforehand is replaced. If you are unsure what is currently on your clipboard, click into a text box and press **Control Command V** (or choose **Paste Last Dictation** in the menu bar menu). If it does nothing immediately after a dictation finishes, wait a moment and try again.

### My paste failed but no notice appeared

EnviousWispr can only tell that a paste went nowhere when the target app reports enough information about your cursor position. In apps that hide cursor state, a missed paste shows no notice and your clipboard is handled normally: if **Restore clipboard after paste** is on, your previous clipboard returns. Use **Paste Last Dictation** or **History** to recover and paste the text.
