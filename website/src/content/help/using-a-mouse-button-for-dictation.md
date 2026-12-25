---
title: "Using a Mouse Button for Dictation"
description: "Start dictation from a side button on a gaming mouse by making the button send a keyboard key."
category: "recording-and-keybinds"
section: "Recording"
order: 7
keywords: ["mouse", "mouse button", "gaming mouse", "side buttons", "thumb buttons", "razer", "naga", "logitech", "mmo mouse", "extra buttons", "bind mouse button", "middle click", "scroll wheel click", "start dictation with mouse", "hotkey on mouse", "keybind on mouse", "bind mouse to keybind", "nothing appears in keybind box", "f13", "karabiner"]
related: ["customizing-your-keybind"]
updated: 2026-12-25
deflection: "can_resolve"
---
Most extra buttons on a gaming mouse can start dictation. The **Keybinds** page only accepts keyboard keys, so you cannot pick a mouse button from a list, though extra mouse buttons usually send keyboard keys already or can be remapped to send one.

### Find out what my mouse button sends

The keybind field shows the exact key EnviousWispr receives when you press a button.

1. **Open Keybinds.** Click the EnviousWispr icon in your menu bar, choose **Open EnviousWispr**, and go to **Keybinds**.
2. **Select the keybind field.** Click the keys field (labeled **Change**) in the **Start / stop recording** row.
3. **Press one of the extra buttons on your mouse.** Press a side button or a thumb button, not left or right click.

Whatever appears in the field is what that button sends:

| What appears in the box | What it means | What to do |
| :--- | :--- | :--- |
| `F13`, or another key you never type | The button is already sending an unused key. | Nothing more. It saves, and you are done. |
| A letter, number or punctuation mark | The button sends a key you type with. | Remap it first, or your keybind fires every time you type that character. |
| A modifier such as Right Option | The button is acting as a modifier. | It works, though holding the button changes what your other keys and clicks do everywhere. |
| Nothing changes, and a message appears below | The button already sends a keyboard shortcut that EnviousWispr refuses (such as a reserved Mac shortcut or a conflict). | Remap the button to an unused key such as `F13`, then try again. |
| Nothing changes, with no message below | The button may send Escape (which cancels keybind capture without changing the field or showing a message), a mouse click, or a media event EnviousWispr cannot bind. | See the section on buttons the box cannot capture. |

A twelve-button thumb grid often sends the number row, so the buttons come through as `1`, `2`, `3` and so on. Every mouse is different, so check yours in the field.

Pressing the button in an ordinary text field is a rough check, though it cannot tell everything apart: a button set to F13, an arrow key or a modifier types no character, so silence in a text field looks the same as a button that sends nothing. Checking in the keybind field identifies keys EnviousWispr binds or refuses, though a button mapped to Escape cancels capture without changing the field or showing a message.

### Make a mouse button send a key nothing else uses

Sending `4` is not practical on its own, because setting `4` as your keybind would intercept that key everywhere you type. Point the button at an unused key first, then assign that key in **Keybinds**.

**An unused key such as `F13` works well.** Most Mac keyboards stop at F12, so `F13` through `F20` are usually unused for typing.

1. **Remap the button to F13 in your mouse software.** Open your gaming mouse software and assign keyboard key `F13` to the mouse button you want to dictate with.
2. **Assign the mouse button in Keybinds.** Click the keys field (labeled **Change**) in the **Start / stop recording** row and press the mouse button. Confirm `F13` appears in the field with no refusal message beneath it.
3. **Test in a text box.** Click into any text field and press the mouse button. Confirm recording starts and the floating recording bar appears on screen.

### My mouse software does not run on macOS

Several manufacturers offer limited macOS support, and Razer Synapse 3 does not run on macOS at all. You have two ways around that:

- **Configure it on a Windows PC:** Many gaming mice store button mappings in onboard memory, so a profile saved on Windows keeps working when you plug the mouse into your Mac. Check whether your model supports onboard profiles before relying on this.
- **Remap on the Mac with Karabiner-Elements:** [Karabiner-Elements](https://karabiner-elements.pqrs.org) is a free keyboard customizer for macOS that can remap keys per device. It can turn `1` coming from your mouse into `F13` while leaving `1` on your keyboard untouched, and its bundled EventViewer shows what each button currently sends.

### Nothing appears in the keybind box

If the **Start / stop recording** field stays unchanged when you press a button, check beneath the field first. A refusal message there means the button sends a keyboard shortcut EnviousWispr cannot save (such as a standard Mac shortcut or a conflict with another EnviousWispr keybind).

If no refusal message appears below the field, it does not rule out keyboard input on its own. The button may be sending an event EnviousWispr does not accept as a keybind or uses to cancel capture:

- **Escape:** A button mapped to Escape sends a keyboard key that cancels keybind capture and closes the recorder without changing the field or showing a refusal message.
- **A real mouse click:** Scroll-wheel click (middle click) is the common case, and browsers already use it to open links in new tabs and close tabs.
- **A media key:** Buttons mapped to play, pause, volume or track skip send media events rather than bindable keyboard keys.

To use any of these buttons:

1. **Assign a keyboard key in your mouse software.** Open your mouse software and map the button to an unused keyboard key such as `F13`. If your mouse software does not show what the button sends, inspect it with the EventViewer bundled with [Karabiner-Elements](https://karabiner-elements.pqrs.org).
2. **Select the keybind field.** Open **Keybinds** and click the **Start / stop recording** field (labeled **Change**).
3. **Bind and test the button.** Press the mouse button so `F13` saves without a refusal message, then press it in a text box to confirm recording starts.

### Which recording mode suits a mouse button

Once the mouse button is assigned as your keybind, it works in both modes. **Push to Talk** records while you hold the button, while **Toggle** mode starts on one press and stops on the next. **Toggle** mode often suits a mouse button better, because holding a side mouse button down while speaking is more tiring than holding a keyboard key. See [Customizing Your Keybind](/help/customizing-your-keybind/) for more on keybind options.
