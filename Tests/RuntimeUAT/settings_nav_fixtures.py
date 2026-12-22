"""Modelled Settings windows for `settings_nav --self-test` (#3385).

Founder 2026-10-02 (#3385): wrapping supersedes the horizontal scrolling
fixture; clipped wrapped tabs must fail without a scrolling rescue.

A `FakeSettings` holds the window's state (selected page, remembered tab, the wrapped strip's geometry, engine choices open or not, the microphone choice) and builds a fresh dictionary tree
on every `root()` call, the way the real tree is re-read after a press. Presses mutate the
state through the elements' `_press` callbacks, so `settings_nav.navigate` and friends run
their real code paths. No app, process, input device, audio, defaults or network is touched.
"""
import settings_nav as sn

# German tab names are lane C draft fixtures, not verified catalog lookups.
GERMAN = {
    "Selected": "Ausgewählt", "Not selected": "Nicht ausgewählt", "Auto": "Automatisch",
    "History": "Verlauf", "What's New": "Neuigkeiten", "Appearance": "Erscheinungsbild",
    "Dictation Settings": "Diktiereinstellungen", "Keybinds": "Tastenkürzel",
    "Transcribe a File": "Datei transkribieren", "AI Polish": "KI-Feinschliff",
    "Dictionary": "Wörterbuch", "Snippets": "Textbausteine", "Permissions": "Berechtigungen",
    "What's New & Updates": "Neuigkeiten & Updates", "Send feedback": "Feedback senden",
    "No new release notes": "Keine neuen Versionshinweise", "New release notes": "Neue Versionshinweise",
    "All release notes on GitHub": "Alle Versionshinweise auf GitHub",
    "Check for Updates…": "Nach Updates suchen…",
    "App Settings": "App-Einstellungen", "Privacy": "Datenschutz", "Recordings": "Aufnahmen", "Licenses": "Lizenzen", "Check for Updates": "Nach Updates suchen",
    "Engine": "Engine", "Microphone": "Mikrofon", "Live Preview": "Live-Vorschau",
    "Recording Pill": "Aufnahmeanzeige", "Chimes": "Signaltöne", "Clipboard": "Zwischenablage",
    "Input device": "Eingabegerät", "Choose a microphone": "Mikrofon auswählen",
    "Built-in": "Integriert",
    # #3438 leave question: the shipped German catalog values.
    "Leave anyway": "Trotzdem verlassen", "Finish setup": "Einrichtung abschließen",
    "Pick another model": "Anderes Modell wählen", "Go back to %@": "Zurück zu %@",
    "Finish AI polish setup": "KI-Nachbearbeitung fertig einrichten",
    "Apple Intelligence is turned off": "Apple Intelligence ist deaktiviert",
    "Apple Intelligence wasn't enabled": "Apple Intelligence war nicht aktiviert",
    "The download is still in progress. Until setup finishes, text is pasted without AI polish.":
        "Der Download läuft noch. Bis die Einrichtung fertig ist, wird Text ohne "
        "KI-Nachbearbeitung eingefügt.",
}


def el(role, title="", value="", desc="", children=(), frame=None, press=None):
    return {"AXRole": role, "AXTitle": title, "AXValue": value, "AXDescription": desc,
            "AXChildren": list(children), "_frame": frame, "_press": press}


class FakeSettings:
    def __init__(self, german=False, open_=True, press_result=True, press_lands=True,
                 strip_width=476, tab_width=120, duplicate_sidebar_label=None,
                 description_only=True, strip_group=True, clip_height=None, tab_dx=0):
        self.german = german
        self.open = open_
        self.page = "History"
        self.remembered_tab = "Engine"
        self.app_tab = "Appearance"
        self.strip_width = strip_width
        self.tab_width = tab_width
        self.strip_group = strip_group     # row groups under the wrapping group
        self.clip_height = clip_height     # optional ancestor scroll viewport
        self.tab_dx = tab_dx               # deliberately broken horizontal placement
        self.press_result = press_result   # what AXPress REPORTS
        self.press_lands = press_lands     # whether the press CHANGES anything
        self.duplicate_sidebar_label = duplicate_sidebar_label
        self.description_only = description_only
        # The SPEECH MODEL card. `models`: name -> where it stands on this Mac ("ready",
        # "none", "downloading", "paused", "failed"); `in_use` is a ready model or None.
        # `list_mode`: None (closed), "choose" or "remove".
        self.models = {"Parakeet Ultra": "ready", "Cohere Large": "none",
                       "Cohere Small": "none", "Whisper": "ready"}
        self.in_use = "Parakeet Ultra"
        self.list_mode = None
        # The stored choice is a UID ("" = Auto); Auto opens `auto_uid`. (uid, name, badge).
        self.input_uid = ""
        self.auto_uid = "BuiltInMicrophoneDevice"
        self.devices = [("BuiltInMicrophoneDevice", "MacBook Pro Microphone", "Built-in"),
                        ("BlackHole2ch_UID", "BlackHole 2ch", None),
                        ("AppleUSBAudioEngine:Studio", "Studio Mic", "USB")]
        self.uid_unreadable = False
        self.menu_open = False
        # #3606: the shipping dropdown is a SwiftUI popover the window publishes away from
        # the button. `extra_popover`: None, "guide" (an unrelated "Learn more" popover open
        # at the same time) or "list" (a second popover that also offers the choices).
        self.menu_in_window = False
        self.extra_popover = None
        self.presses = []
        self.scrolls = 0
        self.cancels = 0
        # #3438: leaving AI Polish asks first. None, "actionable" or "informational".
        self.leave_question = None
        self.leave_title = "Finish AI polish setup"
        # #4333: which places guard an unfinished engine ("dictation" = AI Polish,
        # "meetingSummary" = EnviousMeet > Summaries), and how the question is drawn: None (an
        # older build's AXSheet beside the sidebar), "card" (the app's card with its scope
        # suffix, modal: the window shows nothing else) or "plain" (the card, no suffix).
        self.guards = {"dictation"}
        self.card = None
        self.meet_tab = "General"
        self.asking_tab = None          # the tab the person tried to reach, if any
        self.asking_scope = None        # the place the question guards
        self.search_query = ""          # open Settings search results hide sidebar and page
        self.search_dismissed = False   # the query is kept but its results panel is closed
        self.search_results = []        # result rows shown in the open panel (buttons)
        self.card_on_any_press = False  # a question no guarded place explains (row O4)
        self.answer_keeps_place = False # an answer closes the card but the place stays
        self.blank_sidebar_reads = 0    # sidebar values unreadable for this many reads after
        self.absent_sidebar_reads = 0   # sidebar missing from the tree for this many reads after
        self.root_reads = 0             # tree reads so far
        self.ask_at_read = None         # the app raises a question toward History on this read
        self.dismiss_at_read = None     # the person closes the question on this read
        self.flicker_sidebar_reads = 0  # after an answer, every other read lacks the sidebar
        self.card_and_land = False      # a press both lands AND shows a question beside it
        self.duplicate_reads = 0        # two questions on this many reads, then one
        self.drop_suffix_at_read = None # the card stops naming its place on this read
        self.info_message = 0           # which informational message (download, check, ready)
        self.go_back_provider = None    # offers "Go back to <provider>" when set
        self.provider = "OpenAI"
        self.asking = None              # the page the person tried to reach
        self.duplicate_question = False # two leave sheets (must refuse)
        # A long content list (History). Its first row repeats every sidebar label, so a search
        # that reads it finds two sidebars and refuses; a search that skips it finds one.
        self.long_list_rows = 0
        self.unrelated_sheet = False    # another app alert with an OK button (must be ignored)
        self.unrelated_leave_sheet = False  # an alert with "Leave anyway" and another title
        # Each question shown has its own identity; replacing it changes the identity.
        self.question_id = 0
        self.replace_question_at_read = None  # replace the question on this tree read
        self.reads_while_asking = 0

    # ---- shown text ---------------------------------------------------------
    def t(self, english):
        return GERMAN.get(english, english) if self.german else english

    def sel(self, on, activity=None):
        base = self.t("Selected") if on else self.t("Not selected")
        return f"{base}. {activity}" if activity else base

    # None: the remembered tab alone reads Selected. "none": no tab does. "two": the
    # remembered tab AND Engine both do (a strip the harness must refuse to read).
    tab_selection = None

    def _tab_selected(self, tab):
        if self.tab_selection == "none":
            return False
        if self.tab_selection == "two":
            return tab in (self.remembered_tab, "Engine")
        if self.page == "EnviousMeet":
            return tab == self.meet_tab
        return tab == (self.app_tab if self.page == "App Settings" else self.remembered_tab)

    def named(self, role, english, value="", frame=None, press=None):
        if self.description_only:
            return el(role, desc=self.t(english), value=value, frame=frame, press=press)
        return el(role, title=self.t(english), value=value, frame=frame, press=press)

    # ---- actions ------------------------------------------------------------
    def _act(self, name, change):
        def press():
            self.presses.append(name)
            if self.press_lands:
                change()
            return self.press_result
        return press

    def _select_page(self, page):
        def change():
            here = self._guarded_here()
            if (here and self.leave_question) or self.card_on_any_press:
                self._ask(page, None, here)   # the question appears; the page does not change
                if self.card_and_land:
                    self.page = page
                return
            self.page = page
        return self._act(f"page:{page}", change)

    def _guarded_here(self):
        if self.page == "AI Polish" and "dictation" in self.guards:
            return "dictation"
        if (self.page == "EnviousMeet" and self.meet_tab == "Summaries"
                and "meetingSummary" in self.guards):
            return "meetingSummary"
        return None

    def _ask(self, page, tab, scope):
        self.asking, self.asking_tab, self.asking_scope = page, tab, scope
        self.question_id += 1
        self.reads_while_asking = 0

    def _leave(self, name, change):
        return self._act(f"leave:{name}", change)

    def leave_sheet(self):
        target, target_tab = self.asking, self.asking_tab

        def go(page_after, tab_after=None, commits=True):
            def change():
                self.asking = self.asking_tab = None
                if self.answer_keeps_place:
                    return
                if commits:
                    self.search_query = ""   # every committed navigation ends the search
                self.page = page_after
                if tab_after is not None:
                    self.meet_tab = tab_after
            return change
        summary = self.asking_scope == "meetingSummary"
        if self.leave_question == "informational":
            # PolishSetupLeaveDialog.swift: the download, the check and the getting-ready forms.
            start = ("The download is still in progress. Until setup finishes, ",
                     "Until this check finishes, ", "Until it is ready, ")[self.info_message]
            return self._identified(el("AXSheet", children=[
                el("AXStaticText", value=self.t(start + (
                    "EnviousMeet can't write meeting summaries." if summary
                    else "text is pasted without AI polish."))),
                self.named("AXButton", "OK", press=self._leave("ok", go(target, target_tab)))]))
        stay = (go("EnviousMeet", "Summaries", commits=False) if summary
                else go("AI Polish", commits=False))
        buttons = [self.named("AXButton", "Finish setup",
                              press=self._leave("finish_setup", stay))]
        if self.go_back_provider:
            def back():
                self.provider = self.go_back_provider
                go(target, target_tab)()
            label = self.t("Go back to %@").replace("%@", self.go_back_provider)
            buttons.append(el("AXButton", desc=label, press=self._leave("go_back", back)))
        buttons.append(self.named("AXButton", "Leave anyway",
                                  press=self._leave("leave_anyway", go(target, target_tab))))
        return self._identified(el("AXSheet", children=[
            el("AXStaticText", value=self.t(self.leave_title))] + buttons))

    def _identified(self, sheet):
        sheet["_question"] = self.question_id
        if self.card:
            # #4473: the app's card is a group, not a sheet; #4333 adds the scope in DEBUG.
            sheet["AXRole"] = "AXGroup"
            sheet["AXIdentifier"] = sn.LEAVE_CARD_ID + (
                f".{self.asking_scope}" if self.card == "card" and self.asking_scope else "")
        return sheet

    def _select_tab(self, tab):
        def change():
            if self.page == "App Settings": self.app_tab = tab
            elif self.page == "EnviousMeet":
                here = self._guarded_here()
                if (here and self.leave_question and tab != "Summaries") or self.card_on_any_press:
                    self._ask("EnviousMeet", tab, here)
                else:
                    self.meet_tab = tab
            else: self.remembered_tab = tab
        return self._act(f"tab:{tab}", change)

    # ---- tree ---------------------------------------------------------------
    def root(self):
        self.root_reads += 1
        if self.root_reads == self.ask_at_read:
            self._ask("History", None, self._guarded_here())
        if self.root_reads == self.dismiss_at_read:
            self.asking = self.asking_tab = None
        if self.root_reads == self.drop_suffix_at_read:
            self.card = "plain"
        window_children = []
        if self.open:
            window_children = [self.sidebar_tree(), self.content_tree()] + self.window_popovers()
            if self.blank_sidebar_reads > 0 and self.asking is None:
                self.blank_sidebar_reads -= 1
            if self.absent_sidebar_reads > 0 and self.asking is None:
                self.absent_sidebar_reads -= 1
                window_children = []   # the tree is still settling: only the search field
            if self.flicker_sidebar_reads > 0 and self.asking is None:
                self.flicker_sidebar_reads -= 1
                if self.flicker_sidebar_reads % 2:
                    window_children = window_children[1:]   # the sidebar is not back yet
            if self.long_list_rows:
                decoy = [self.named("AXButton", page, value=self.sel(False)) for page in sn.PAGES]
                rows = [el("AXRow", children=[el("AXCell", children=decoy)])]
                rows += [el("AXRow", children=[el("AXStaticText", value=f"dictation {i}")])
                         for i in range(1, self.long_list_rows)]
                window_children.append(el("AXOutline", children=rows))
            if self.search_query:
                field = el("AXTextField", value=self.search_query)
                field["AXPlaceholderValue"] = "Search settings"
                # `searchPanelBlocksBackground`: open results hide the sidebar and the page.
                results = [self.named("AXButton", r) for r in self.search_results]
                window_children = ([field] + results if not self.search_dismissed
                                   else [field] + window_children)
            if self.asking is not None:
                self.reads_while_asking += 1
                if self.reads_while_asking == self.replace_question_at_read:
                    self.question_id += 1   # a different question took its place
                if self.card:
                    window_children = []    # the card is modal to accessibility (#4473)
                window_children.append(self.leave_sheet())
                if self.duplicate_question or self.duplicate_reads > 0:
                    self.duplicate_reads = max(0, self.duplicate_reads - 1)
                    window_children.append(self.leave_sheet())
            if self.unrelated_leave_sheet:
                window_children.append(el("AXSheet", children=[
                    el("AXStaticText", value="Quit the other thing?"),
                    self.named("AXButton", "Leave anyway",
                               press=self._act("unrelated:leave", lambda: None))]))
            if self.unrelated_sheet:
                window_children.append(el("AXSheet", children=[
                    el("AXStaticText", value="Something else happened."),
                    self.named("AXButton", "OK")]))
        return el("AXApplication", children=[el("AXWindow", title="EnviousWispr",
                                                 children=window_children,
                                                 frame={"x": 100, "y": 100, "width": 900,
                                                        "height": 700})])

    def sidebar_tree(self):
        rows = []
        for page in sn.PAGES:
            activity = "Dictionary enrichment in progress" if page == "Dictionary" else None
            value = self.sel(page == self.page, activity)
            if self.blank_sidebar_reads > 0 and self.asking is None:
                value = ""
            row = self.named("AXButton", page, value=value, press=self._select_page(page))
            if page == "EnviousMeet":
                # #4346: the real row is spoken with its BETA tag, "EnviousMeet, Beta".
                key = "AXDescription" if self.description_only else "AXTitle"
                row[key] = f"{self.t(page)}, {self.t('Beta')}"
            rows.append(row)
        if self.duplicate_sidebar_label:
            rows.append(self.named("AXButton", self.duplicate_sidebar_label, value=self.sel(False)))
        return el("AXScrollArea", children=[el("AXGroup", children=rows)],
                  frame={"x": 100, "y": 100, "width": 200, "height": 700})

    def content_tree(self):
        kids = []
        # A decoy in the CONTENT named like a sidebar page and a tab: a whole-app fuzzy
        # lookup would press these.
        kids.append(self.named("AXButton", "Dictionary", value=""))
        kids.append(self.named("AXButton", "Engine", value=""))
        if self.page in sn.TABS:
            tabs = []
            per_row = max(1, int(self.strip_width // self.tab_width))
            row_count = (len(sn.TABS[self.page]) + per_row - 1) // per_row
            for i, tab in enumerate(sn.TABS[self.page]):
                x = 320 + (i % per_row) * self.tab_width + self.tab_dx
                y = 120 + (i // per_row) * 52
                tabs.append(self.named("AXButton", tab, value=self.sel(self._tab_selected(tab)),
                                       frame={"x": x, "y": y, "width": self.tab_width - 4,
                                              "height": 52},
                                       press=self._select_tab(tab)))
            if self.strip_group:
                # Both rows are modelled in AX. Groups do not clip; only a window
                # or a scroll viewport decides whether a wrapped tab is visible.
                tabs = [el("AXGroup", children=tabs[i:i + per_row])
                        for i in range(0, len(tabs), per_row)]
            strip = el("AXGroup", children=tabs,
                       frame={"x": 320, "y": 120, "width": self.strip_width,
                              "height": row_count * 52})
            if self.clip_height is not None:
                strip = el("AXScrollArea", children=[strip],
                           frame={"x": 320, "y": 120, "width": self.strip_width,
                                  "height": self.clip_height})
            kids.append(strip)
            if self.remembered_tab == "Engine":
                kids += self.engine_tree()
            if self.remembered_tab == "Microphone":
                kids.append(self.input_tree())
        return el("AXGroup", children=kids,
                  frame={"x": 310, "y": 100, "width": 690, "height": 700})

    # The action word a model row ends with in the pick list, by install state.
    ROW_ACTIONS = {"ready": "Use", "none": "Download & use", "downloading": "Pause",
                   "paused": "Resume", "failed": "Try Again"}

    def _set_list(self, mode):
        return self._act(f"list:{mode}", lambda: setattr(self, "list_mode", mode))

    def _row(self, name):
        state = self.models[name]
        if self.list_mode == "remove":
            action = "Remove" if state == "ready" else None
            value = ("In use, " if name == self.in_use else "") + "Size, 632 MB"
            row = el("AXButton", desc=name, value=value + (f", {action}" if action else ""))
            return row

        def press():
            if name == self.in_use:
                self.list_mode = None
            elif state == "ready":
                self.in_use, self.list_mode = name, None
            else:
                self.models[name] = "downloading"      # a download starts
        action = "Close" if name == self.in_use else self.ROW_ACTIONS[state]
        value = "Fastest, Wait time, 0.3 s, Languages, 25, Size, 632 MB" + (
            ", In use" if name == self.in_use else "")
        return el("AXButton", desc=name, value=value + (f", {action}" if action else ""),
                  press=self._act(f"row:{name}:{action}", press))

    def engine_tree(self):
        # A "Change" elsewhere on the page (before the card), named like the card's opener.
        out = [self.named("AXButton", "Change preview engine"),
               self.named("AXButton", "Change", press=self._act("decoy-change", lambda: None)),
               el("AXHeading", desc="SPEECH MODEL")]
        if self.list_mode is None:
            out.append(el("AXStaticText", value=self.in_use or "No model in use"))
            if self.in_use:
                out.append(el("AXStaticText", value="In use"))
            out.append(self.named("AXButton", "Change" if self.in_use else "Choose",
                                  press=self._act("change", lambda: setattr(self, "list_mode",
                                                                            "choose"))))
        else:
            remove = self.list_mode == "remove"
            out.append(el("AXStaticText", value="Remove a model" if remove else "Choose a model"))
            out.append(self.named("AXButton", "Back" if remove else "Close",
                                  press=self._act("back" if remove else "close", lambda: setattr(
                                      self, "list_mode", "choose" if remove else None))))
            out += [self._row(n) for n in self.models]
            if not remove and "ready" in self.models.values():
                out.append(self.named("AXButton", "Remove a model", press=self._act(
                    "remove-a-model", lambda: setattr(self, "list_mode", "remove"))))
        # Past the card: the model's own section, with a button named like a model.
        out += [el("AXHeading", desc=(self.in_use or "").upper()),
                el("AXButton", desc="Whisper", value="Fastest, 99+ languages, Use")]
        return out

    def device(self, uid):
        return next(((n, b) for u, n, b in self.devices if u == uid), None)

    def input_value(self):
        """As `MicrophoneDevicePicker` builds it: "<name or placeholder>[, <detail>]"."""
        auto = self.input_uid == ""
        found = self.device(self.auto_uid if auto else self.input_uid)
        name, badge = found if found else (self.t("Choose a microphone"), None)
        badge = self.t(badge) if badge else None
        if auto:
            detail = self.t("Auto") + (f" · {badge}" if badge else "")
        else:
            detail = badge
        return name + (f", {detail}" if detail else "")

    def read_uid(self):
        if self.uid_unreadable:
            raise sn.PreferenceError("preferredInputDeviceIDOverride: defaults exited 1")
        return self.input_uid

    def input_items(self, role):
        items = [el(role, title=self.t("Auto"), press=self._act(
            "input:Auto", lambda: self._set_input("")))]
        for uid, name, badge in self.devices:
            title = name + (f" · {self.t(badge)}" if badge else "")
            items.append(el(role, title=title, press=self._act(
                f"input:{name}", lambda uid=uid: self._set_input(uid))))
        return items

    def window_popovers(self):
        """Popovers the window publishes outside their controls (#3606), nested the way
        macOS 27 nests the microphone dropdown: three levels below the window."""
        pops = []
        if self.menu_open and self.menu_in_window:
            pops.append(el("AXGroup", children=[el("AXGroup", children=[
                el("AXPopover", children=self.input_items("AXButton"))])]))
        if self.extra_popover == "guide":
            pops.append(el("AXPopover", children=[el("AXStaticText", value="Bluetooth tips"),
                                                  el("AXButton", title="Done")]))
        elif self.extra_popover == "list":
            pops.append(el("AXPopover", children=self.input_items("AXButton")))
        return pops

    def input_tree(self):
        menu_children = []
        if self.menu_open and not self.menu_in_window:
            items = [el("AXMenuItem", title=self.t("Auto"), press=self._act(
                "input:Auto", lambda: self._set_input("")))]
            for uid, name, badge in self.devices:
                title = name + (f" · {self.t(badge)}" if badge else "")
                items.append(el("AXMenuItem", title=title, press=self._act(
                    f"input:{name}", lambda uid=uid: self._set_input(uid))))
            menu_children = [el("AXMenu", children=items)]
        return el("AXMenuButton", desc=self.t("Input device"), value=self.input_value(),
                  children=menu_children,
                  press=self._act("input-open", lambda: setattr(self, "menu_open", True)))

    def _set_input(self, uid):
        self.input_uid = uid
        self.menu_open = False

    # ---- the adapter ----------------------------------------------------------
    def ax(self):
        clock = {"t": 0.0}

        def sleep(s):
            clock["t"] += s

        def cancel(menu):
            self.cancels += 1
            self.presses.append("cancel")
            self.menu_open = False

        a = sn.AX(
            get_attr=lambda e, k: e.get(k) if isinstance(e, dict) else None,
            children=lambda e: e.get("AXChildren") or [],
            press=lambda e: e["_press"]() if e.get("_press") else False,
            frame=lambda e: e.get("_frame"),
            terms=lambda text: [text] + ([GERMAN[text]] if self.german and text in GERMAN else []),
            sleep=sleep, clock=lambda: clock["t"], same=_same_element)
        # Trap any future attempt to rescue clipped tabs by scrolling.
        def scroll(element):
            self.scrolls += 1
            raise AssertionError("wrapped tabs must never scroll")
        a.scroll_to_visible = scroll
        a.cancel = cancel
        return a


def _same_element(a, b):
    """The modelled tree is rebuilt on every read, so a leave question keeps its identity in
    `_question` (the way the live tree's element stays the same element); anything else is
    the same only as the same object or an equal value."""
    if isinstance(a, dict) and isinstance(b, dict) and "_question" in a and "_question" in b:
        return a["_question"] == b["_question"]
    return a is b or a == b


def _nav(fake, page, tab=None, **kw):
    ax = fake.ax()
    return sn.navigate(ax, fake.root, page, tab, **kw)


def raising_cases():
    """(why, fn, exception) rows: each must raise that exception."""
    def no_tab_selected():
        f = FakeSettings()
        f.page, f.tab_selection = "Dictation Settings", "none"
        _nav(f, "Dictation Settings")

    def two_tabs_selected_remembered():
        f = FakeSettings()
        f.page, f.remembered_tab, f.tab_selection = "Dictation Settings", "Chimes", "two"
        _nav(f, "Dictation Settings")

    def two_tabs_selected_explicit():
        f = FakeSettings()
        f.page, f.remembered_tab, f.tab_selection = "Dictation Settings", "Chimes", "two"
        _nav(f, "Dictation Settings", "Engine")

    def wrong_region():
        # A content button named "Dictionary" sits beside the sidebar row: the lookup must
        # still pick the sidebar's, so a SECOND sidebar row of that name is what refuses.
        f = FakeSettings(duplicate_sidebar_label="Dictionary")
        _nav(f, "Dictionary")

    def press_reports_ok_but_nothing_lands():
        f = FakeSettings(press_lands=False, press_result=True)
        _nav(f, "Keybinds")

    def tab_never_lands():
        f = FakeSettings()
        _nav(f, "Dictation Settings")
        f.press_lands = False
        _nav(f, "Dictation Settings", "Chimes")

    def frames_unreadable():
        f = FakeSettings()
        f.page = "Dictation Settings"
        ax = f.ax()
        ax.frame = lambda e: None
        sn.navigate(ax, f.root, "Dictation Settings", "Clipboard")

    def change_ambiguous():
        f = FakeSettings()
        f.page, f.remembered_tab = "Dictation Settings", "Engine"
        ax = f.ax()
        real_root = f.root

        def doubled():
            r = real_root()
            content = r["AXChildren"][0]["AXChildren"][1]
            kids = content["AXChildren"]
            # a second opener INSIDE the card, right after the first
            at = max(i for i, k in enumerate(kids) if k.get("AXDescription") == "Change")
            kids.insert(at + 1, f.named("AXButton", "Change"))
            return r
        sn.choose_engine(ax, doubled, "Whisper")

    def engine_page(**kw):
        f = FakeSettings(**kw)
        f.page, f.remembered_tab = "Dictation Settings", "Engine"
        return f

    def refuse_model(label, setup=None):
        f = engine_page()
        if setup:
            setup(f)
        try:
            sn.choose_engine(f.ax(), f.root, label)
        finally:
            # a refusal never presses a row, and a list the call opened is closed again
            assert not [p for p in f.presses if p.startswith("row:")], f.presses
            assert f.list_mode is None, f.list_mode
            assert f.presses.count("change") <= 1, f.presses
            assert "decoy-change" not in f.presses, f.presses

    def not_downloaded_model():
        refuse_model("Cohere Small")

    def model_in_use_row():
        refuse_model("Parakeet Ultra")

    def paused_model():
        refuse_model("Cohere Large", lambda f: f.models.update({"Cohere Large": "paused"}))

    def failed_model():
        refuse_model("Cohere Large", lambda f: f.models.update({"Cohere Large": "failed"}))

    def downloading_model():
        refuse_model("Cohere Large", lambda f: f.models.update({"Cohere Large": "downloading"}))

    def remove_view_row():
        f = engine_page()
        f.list_mode = "remove"
        sn.choose_engine(f.ax(), f.root, "Whisper")

    def two_rows_one_model():
        f = engine_page()
        f.list_mode = "choose"
        ax = f.ax()
        real_root = f.root

        def doubled():
            r = real_root()
            kids = r["AXChildren"][0]["AXChildren"][1]["AXChildren"]
            at = max(i for i, k in enumerate(kids) if k.get("AXDescription") == "Whisper"
                     and k.get("AXValue", "").endswith(", Use") and "Fastest, Wait time" in k["AXValue"])
            kids.insert(at + 1, dict(kids[at]))
            return r
        sn.choose_engine(ax, doubled, "Whisper")

    def no_opener_in_card():
        f = engine_page()
        ax = f.ax()
        real_root = f.root

        def decoy_only():   # only the Change before the heading remains
            r = real_root()
            kids = r["AXChildren"][0]["AXChildren"][1]["AXChildren"]
            heading = next(i for i, k in enumerate(kids) if k.get("AXDescription") == "SPEECH MODEL")
            kids[:] = [k for i, k in enumerate(kids)
                       if not (i > heading and k.get("AXDescription") == "Change")]
            return r
        sn.choose_engine(ax, decoy_only, "Whisper")

    def opener_never_opens():
        f = engine_page(press_lands=False)
        sn.choose_engine(f.ax(), f.root, "Whisper")

    def row_press_never_lands():
        f = engine_page()
        ax = f.ax()
        real_press = ax.press

        def press(e):
            if e.get("AXDescription") == "Whisper":
                f.presses.append("row-swallowed")
                return True
            return real_press(e)
        ax.press = press
        sn.choose_engine(ax, f.root, "Whisper")

    def two_speech_headings():
        f = engine_page()
        ax = f.ax()
        real_root = f.root

        def doubled():
            r = real_root()
            kids = r["AXChildren"][0]["AXChildren"][1]["AXChildren"]
            kids.append(el("AXHeading", desc="SPEECH MODEL"))
            return r
        sn.choose_engine(ax, doubled, "Whisper")

    def mic(**kw):
        f = FakeSettings(**kw)
        f.page, f.remembered_tab = "Dictation Settings", "Microphone"
        return f, f.ax()

    def input_ambiguous():
        f, ax = mic()
        f.devices.append(("Studio2", "Studio Mic", None))   # two items read "Studio Mic[ · …]"
        sn.select_input(ax, f.root, f.read_uid, auto=False, name="Studio Mic", cancel=ax.cancel)

    def input_two_popovers():
        f, ax = mic()
        f.menu_in_window = True
        f.extra_popover = "list"   # a second popover that also offers the choices
        sn.select_input(ax, f.root, f.read_uid, auto=False, name="BlackHole 2ch", cancel=ax.cancel)

    def input_missing():
        f = FakeSettings()
        f.page, f.remembered_tab = "Dictation Settings", "Engine"
        sn.select_input(f.ax(), f.root, f.read_uid, auto=True)

    def uid_unreadable_capture():
        f, ax = mic()
        f.uid_unreadable = True
        sn.read_input(ax, f.root, f.read_uid, cancel=ax.cancel)

    def unresolved_named_device():
        f, ax = mic()
        f.input_uid = "UnpluggedHeadset"        # stored, but not among the connected devices
        sn.read_input(ax, f.root, f.read_uid, cancel=ax.cancel)

    def display_contradicts_store():
        f, ax = mic()
        f.input_uid = "AppleUSBAudioEngine:Studio"
        ax2 = f.ax()
        sn.display_candidates(ax2, f.input_value(), auto=True)

    def both_readings_listed():
        # "Studio" over USB and a device NAMED "Studio, USB" (no known transport) both read
        # "Studio, USB" and both appear in the menu: no reading of the value is safe.
        f, ax = mic()
        f.devices = [("A", "Studio", "USB"), ("B", "Studio, USB", None)]
        f.input_uid = "B"
        sn.read_input(ax, f.root, f.read_uid, cancel=ax.cancel)

    def ambiguous_without_menu_access():
        f, ax = mic()
        f.devices = [("B", "Studio, USB", None)]
        f.input_uid = "B"
        sn.read_input(ax, f.root, f.read_uid)

    def restore_lands_on_other_uid():
        # Two devices share a name; restoring by name alone could pick the wrong one, so the
        # stored UID must match the captured one or the restore fails.
        f, ax = mic()
        f.devices = [("U1", "Desk Mic", None), ("U2", "Desk Mic 2", None)]
        f.input_uid = "U1"
        choice = sn.InputChoice("U1", "Desk Mic")
        f.input_uid = "U2"
        f.devices = [("U2", "Desk Mic", None)]   # U1 gone; U2 now carries the same name
        sn.restore_input(ax, f.root, f.read_uid, choice, cancel=ax.cancel)

    def select_named_variant_never_reports_the_other():
        # A "Studio" over USB and B named "Studio, USB" (no transport) both read
        # "Studio, USB". With A stored, asking for B must press B and then verify B by its
        # resolved name, which the menu cannot settle: it fails, never returns A.
        f, ax = mic()
        f.devices = [("A", "Studio", "USB"), ("B", "Studio, USB", None)]
        f.input_uid = "A"
        sn.select_input(ax, f.root, f.read_uid, auto=False, name="Studio, USB", cancel=ax.cancel)

    def duplicate_names_refuse_at_capture():
        # Two devices named "Desk Mic": capturing either would later refuse to restore, after
        # the caller had already switched the audio, so the capture itself refuses.
        f, ax = mic()
        f.devices = [("U1", "Desk Mic", None), ("U2", "Desk Mic", None)]
        f.input_uid = "U1"
        sn.read_input(ax, f.root, f.read_uid, cancel=ax.cancel)

    def duplicate_auto_refuses_at_capture():
        # An aggregate device NAMED "Auto" makes two "Auto" items; Auto could not be put back.
        f, ax = mic()
        f.devices.append(("AGG", "Auto", None))
        sn.read_input(ax, f.root, f.read_uid, cancel=ax.cancel)

    def menu_that_will_not_close_refuses():
        f, ax = mic()
        f.input_uid = "AppleUSBAudioEngine:Studio"
        ax.cancel = lambda menu: None          # the cancel is refused; the menu stays open
        sn.read_input(ax, f.root, f.read_uid, cancel=ax.cancel)

    def legacy_restore_record():
        sn.InputChoice.from_json({"auto": False, "shown": "Studio Mic"})

    def wrapped_second_row_clipped():
        f = FakeSettings(clip_height=52)
        try:
            _nav(f, "Dictation Settings", "Clipboard")
        finally:
            assert f.scrolls == 0 and "tab:Clipboard" not in f.presses

    def wrapped_tab_clipped_horizontally():
        f = FakeSettings(tab_dx=-221)
        _nav(f, "Dictation Settings", "Engine")

    def remembered_page_with_clipped_tab():
        f = FakeSettings(clip_height=52)
        _nav(f, "Dictation Settings")

    def selection_moves_tab_outside_viewport():
        f = FakeSettings()
        old_select = f._select_tab
        def select(tab):
            action = old_select(tab)
            def press():
                result = action()
                f.tab_dx = 1000
                return result
            return press
        f._select_tab = select
        try:
            _nav(f, "Dictation Settings", "Clipboard")
        finally:
            assert f.scrolls == 0

    def closed_window_no_opener():
        f = FakeSettings(open_=False)
        _nav(f, "History")

    def app_refuses(page="App Settings", tab="Privacy", **kwargs):
        f = FakeSettings(**kwargs)
        _nav(f, page, tab)

    return [
        ("App tab selection must land", lambda: app_refuses(press_lands=False), sn.NavigationError),
        ("App wrapped tabs must be visible", lambda: app_refuses(clip_height=52, strip_width=240), sn.NavigationError),
        ("App content cannot replace a sidebar row", lambda: app_refuses(duplicate_sidebar_label="App Settings"), sn.NavigationError),
        ("removed standalone Permissions is refused", lambda: sn.validate_route("Permissions"), sn.RouteError),
        ("removed standalone Appearance is refused", lambda: sn.validate_route("Appearance"), sn.RouteError),
        ("no selected tab is never a success with an unknown tab", no_tab_selected,
         sn.NavigationError),
        ("two selected tabs fail the remembered route", two_tabs_selected_remembered,
         sn.NavigationError),
        ("two selected tabs fail an explicit route even when the asked tab is one of them",
         two_tabs_selected_explicit, sn.NavigationError),
        ("a tab without its page is refused before any action",
         lambda: sn.validate_route(None, "Engine"), sn.RouteError),
        ("a tab on a page without tabs is refused",
         lambda: sn.validate_route("Keybinds", "Engine"), sn.RouteError),
        ("an unknown tab is refused", lambda: sn.validate_route("Dictation Settings", "Sounds"),
         sn.RouteError),
        ("a removed page name is refused, not translated (Transcription)",
         lambda: sn.validate_route("Transcription"), sn.RouteError),
        ("a removed page name is refused (Your Words)",
         lambda: sn.validate_route("Your Words"), sn.RouteError),
        ("Check for Updates is an action, not a page",
         lambda: sn.validate_route("Check for Updates"), sn.RouteError),
        ("Diagnostics is refused on a known release build",
         lambda: sn.validate_route("Diagnostics", debug_build=False), sn.RouteError),
        ("a duplicate label INSIDE the sidebar refuses rather than choosing", wrong_region,
         sn.NavigationError),
        ("a press that reports OK but changes nothing fails",
         press_reports_ok_but_nothing_lands, sn.NavigationError),
        ("a tab press that never lands fails", tab_never_lands, sn.NavigationError),
        ("unreadable frames refuse instead of assuming the tab is on screen", frames_unreadable,
         sn.NavigationError),
        ("two 'Change' buttons in the SPEECH MODEL card refuse", change_ambiguous,
         sn.NavigationError),
        ("a model that is not downloaded (Download & use) is refused, nothing pressed",
         not_downloaded_model, sn.ModelActionRefused),
        ("the model already in use is refused", model_in_use_row, sn.ModelActionRefused),
        ("a paused download (Resume) is refused", paused_model, sn.ModelActionRefused),
        ("a failed download (Try Again) is refused", failed_model, sn.ModelActionRefused),
        ("a running download (Pause) is refused", downloading_model, sn.ModelActionRefused),
        ("a row in Remove a model (Remove) is refused", remove_view_row, sn.ModelActionRefused),
        ("two rows for one model refuse", two_rows_one_model, sn.NavigationError),
        ("a card with no Change of its own refuses (a Change elsewhere is not pressed)",
         no_opener_in_card, sn.NavigationError),
        ("a Change that never opens the list fails", opener_never_opens, sn.NavigationError),
        ("a row press that never lands fails", row_press_never_lands, sn.NavigationError),
        ("two SPEECH MODEL headings refuse", two_speech_headings, sn.NavigationError),
        ("two menu items matching one device refuse", input_ambiguous, sn.NavigationError),
        ("a missing Input device control refuses", input_missing, sn.NavigationError),
        ("two open popovers that both offer the choices refuse (#3606)",
         input_two_popovers, sn.NavigationError),
        ("an unreadable stored microphone UID refuses before any change",
         uid_unreadable_capture, sn.PreferenceError),
        ("a chosen device that is not connected (placeholder shown) refuses",
         unresolved_named_device, sn.NavigationError),
        ("a display that contradicts the stored choice refuses", display_contradicts_store,
         sn.NavigationError),
        ("a value two listed devices could both produce refuses", both_readings_listed,
         sn.NavigationError),
        ("an ambiguous value with no way to read the menu refuses",
         ambiguous_without_menu_access, sn.NavigationError),
        ("a restore landing on another device with the same name fails on its UID",
         restore_lands_on_other_uid, sn.NavigationError),
        ("a restore record without a UID is refused", legacy_restore_record, sn.PreferenceError),
        ("asking for 'Studio, USB' while 'Studio' over USB is stored never reports Studio",
         select_named_variant_never_reports_the_other, sn.NavigationError),
        ("two devices with one name refuse at capture, before any routing",
         duplicate_names_refuse_at_capture, sn.NavigationError),
        ("a device named 'Auto' makes Auto refuse at capture, before any routing",
         duplicate_auto_refuses_at_capture, sn.NavigationError),
        ("a menu whose AX cancel does not close it refuses the capture",
         menu_that_will_not_close_refuses, sn.NavigationError),
        ("a wrapped second row clipped by an ancestor viewport fails without rescue",
         wrapped_second_row_clipped, sn.NavigationError),
        ("a wrapped tab clipped by the window fails", wrapped_tab_clipped_horizontally,
         sn.NavigationError),
        ("returning to a remembered page also refuses clipped tabs",
         remembered_page_with_clipped_tab, sn.NavigationError),
        ("a selected value cannot pass after selection moves tabs out of view",
         selection_moves_tab_outside_viewport, sn.NavigationError),
        ("a closed window with no opener fails instead of pressing anything",
         closed_window_no_opener, sn.NavigationError),
        ("an unknown engine label is refused",
         lambda: sn.choose_engine(FakeSettings().ax(), FakeSettings().root, "Turbo"), sn.RouteError),
        ("an old card name is refused as an unknown model",
         lambda: sn.choose_engine(FakeSettings().ax(), FakeSettings().root, "All Languages"),
         sn.RouteError),
        ("an unknown model id is refused",
         lambda: sn.choose_model(FakeSettings().ax(), FakeSettings().root, "turbo"), sn.RouteError),
    ]


def valued_cases():
    """(why, got, want) rows. Each block runs on its own: one that raises becomes a FAILED row
    naming it, so a broken path never hides the rows of the blocks after it."""
    rows = []
    blocks = []

    def block_0(rows):
        ax_en = FakeSettings().ax()
        ax_de = FakeSettings(german=True).ax()
        st = sn.selection_state
        rows += [
            ("'Selected' reads selected", st(ax_en, "Selected"), True),
            ("'Not selected' reads NOT selected (no substring match)", st(ax_en, "Not selected"), False),
            ("a compound selected value reads selected",
             st(ax_en, "Selected. Dictionary enrichment in progress"), True),
            ("a compound unselected value reads not selected",
             st(ax_en, "Not selected. Importing in progress"), False),
            ("German 'Ausgewählt. …' reads selected", st(ax_de, "Ausgewählt. Importieren läuft"), True),
            ("German 'Nicht ausgewählt' reads not selected", st(ax_de, "Nicht ausgewählt"), False),
            ("an empty value is unknown, not unselected", st(ax_en, ""), None),
        ]

    blocks.append(('selection values', block_0))

    def block_1(rows):
        # Navigation in English with the content decoys present.
        f = FakeSettings()
        r = _nav(f, "Dictionary")
        rows.append(("the sidebar row is pressed, not the content decoy of the same name",
                     (r.page, f.page, f.presses), ("Dictionary", "Dictionary", ["page:Dictionary"])))

    blocks.append(('Navigation in English with the content decoys present', block_1))

    def block_2(rows):
        # German tree, English request.
        f = FakeSettings(german=True)
        r = _nav(f, "Dictation Settings", "Chimes")
        rows.append(("English names reach a German sidebar and strip",
                     (f.page, f.remembered_tab), ("Dictation Settings", "Chimes")))

    blocks.append(('German tree, English request', block_2))

    def block_3(rows):
        # Labels only in AXTitle (no description) still resolve.
        f = FakeSettings(description_only=False)
        _nav(f, "Snippets")
        rows.append(("a row named by AXTitle resolves too", f.page, "Snippets"))

    blocks.append(('Labels only in AXTitle (no description) still resolve', block_3))

    def block_4(rows):
        # A press that reports FAILURE but lands is a success.
        f = FakeSettings(press_result=False)
        r = _nav(f, "AI Polish")
        rows.append(("a press reporting failure whose state lands still succeeds", f.page, "AI Polish"))

    blocks.append(('A press that reports FAILURE but lands is a success', block_4))

    def block_5(rows):
        # Remembered parent: no tab keeps the remembered tab; explicit tab overrides it.
        f = FakeSettings()
        f.remembered_tab = "Chimes"
        r = _nav(f, "Dictation Settings")
        rows.append(("nav(page) keeps the remembered tab and presses no tab",
                     (r.shown_tab, [p for p in f.presses if p.startswith("tab:")]), ("Chimes", [])))
        r = _nav(f, "Dictation Settings", "Engine")
        rows.append(("an explicit tab overrides the remembered one", (r.tab, f.remembered_tab),
                     ("Engine", "Engine")))

    blocks.append(('Remembered parent: no tab keeps the remembered tab; explicit tab overrides it', block_5))

    def gift_menu(rows):
        for german in (False, True):
            f = FakeSettings(german=german)
            showing = {"open": False, "presses": 0}
            def toggle():
                # A real toolbar button toggles: pressing it while open closes the dropdown.
                showing["presses"] += 1
                showing["open"] = not showing["open"]
            unread = {"value": "No new release notes"}
            # The real title is a header (AXHeading); German keeps the plain-text shape too.
            pop_el = el("AXPopover", children=[f.named("AXStaticText" if german else "AXHeading",
                                                       "What's New"),
                f.named("AXButton", "Check for Updates…"),
                f.named("AXLink", "All release notes on GitHub")])
            def root():
                toolbar = el("AXToolbar", children=[
                    f.named("AXButton", sn.GIFT_CAPTION, value=f.t(unread["value"]), press=toggle),
                    f.named("AXButton", "Send feedback")])
                return el("AXWindow", children=[toolbar] + ([pop_el] if showing["open"] else []))
            pop = sn.open_gift(f.ax(), root, skip_unread=True)
            rows.append((f"gift dropdown observed, German={german}", pop["AXRole"], "AXPopover"))
            again = sn.open_gift(f.ax(), root)
            rows.append((f"an open dropdown is reused, not toggled shut, German={german}",
                         (again is pop, showing["presses"], showing["open"]), (True, 1, True)))
            showing.update(open=False, presses=0)
            unread["value"] = "New release notes"
            try:
                sn.open_gift(f.ax(), root)
                got = "opened"
            except sn.NavigationError:
                got = "refused"
            rows.append((f"an unread gift is never opened (it would mark notes read), German={german}",
                         (got, showing["presses"]), ("refused", 0)))
            pop = sn.open_gift(f.ax(), root, skip_unread=True)
            rows.append((f"an accepted unread gift stays unopened, German={german}",
                         (pop, showing["presses"], showing["open"]), (None, 0, False)))
            unread["value"] = "Unexpected release note state"
            try:
                sn.open_gift(f.ax(), root, skip_unread=True)
                got = "accepted"
            except sn.NavigationError:
                got = "refused"
            rows.append((f"an unknown gift state is refused, German={german}",
                         (got, showing["presses"]), ("refused", 0)))
    blocks.append(("Gift dropdown", gift_menu))

    def app_tabs(rows):
        for german in (False, True):
            f = FakeSettings(german=german)
            for tab in ("Appearance", "Permissions", "Privacy", "Recordings", "Licenses"):
                route = _nav(f, "App Settings", tab)
                rows.append((f"App Settings {tab}, German={german}", route.shown_tab, tab))
            _nav(f, "History")
            rows.append(("App sidebar return remembers Licenses", _nav(f, "App Settings").shown_tab, "Licenses"))
            rows.append(("App explicit override", _nav(f, "App Settings", "Privacy").shown_tab, "Privacy"))
            _nav(f, "Dictation Settings", "Chimes")
            rows.append(("App and Dictation remember independently", _nav(f, "App Settings").shown_tab, "Privacy"))
    blocks.append(("App Settings tabs", app_tabs))

    def block_6(rows):
        f = FakeSettings()
        for tab in sn.TABS["Dictation Settings"]:
            _nav(f, "Dictation Settings", tab)
        rows.append(("all six tabs across both rows are selected without scrolling",
                     (f.scrolls, f.remembered_tab), (0, "Clipboard")))
        strip = sn.tab_strip(f.ax(), f.root(), "Dictation Settings")
        frames = [f.ax().frame(sn.unique_control(f.ax(), strip, tab))
                  for tab in sn.TABS["Dictation Settings"]]
        rows.append(("the fixture actually models two distinct rows",
                     sorted(set(frame["y"] for frame in frames)), [120, 172]))

    blocks.append(('Wrapped tabs: every tab is visible and selectable', block_6))

    def block_7(rows):
        # Already on the route: nothing is pressed again, the state is still re-read.
        f = FakeSettings()
        _nav(f, "Dictation Settings", "Engine")
        before = list(f.presses)
        _nav(f, "Dictation Settings", "Engine")
        rows.append(("an already-landed route presses nothing", list(f.presses), before))

        # An external change after a cached navigation is seen: state is re-read, not trusted.
        f.remembered_tab = "Live Preview"     # the user clicked another tab
        _nav(f, "Dictation Settings", "Engine")
        rows.append(("a tab changed behind the harness's back is re-selected",
                     f.remembered_tab, "Engine"))

    blocks.append(('Already on the route: nothing is pressed again, the state is still re-read', block_7))

    def block_8(rows):
        # A closed window with an opener opens it first.
        f = FakeSettings(open_=False)
        _nav(f, "App Settings", "Permissions", open_settings=lambda: setattr(f, "open", True))
        rows.append(("a closed window is opened, then the page selected", f.page, "App Settings"))

    blocks.append(('A closed window with an opener opens it first', block_8))

    def block_9(rows):
        # Speech model: opens the card's own Change once, presses a "Use" row, requires the
        # list closed and the card naming the model as in use.
        f = FakeSettings()
        f.page, f.remembered_tab = "Dictation Settings", "Engine"
        sn.choose_engine(f.ax(), f.root, "Whisper")
        rows.append(("choose_engine opens the card's Change, not another one, and lands",
                     (f.in_use, f.list_mode, f.presses.count("change"), "decoy-change" in f.presses),
                     ("Whisper", None, 1, False)))
        sn.choose_engine(f.ax(), f.root, "Parakeet Ultra")
        rows.append(("restoring the model re-opens Change before pressing",
                     (f.in_use, f.presses.count("change")), ("Parakeet Ultra", 2)))
        f.list_mode = "choose"
        sn.choose_engine(f.ax(), f.root, "Whisper")
        rows.append(("an open list is used as it is: Change is not pressed again",
                     (f.in_use, f.presses.count("change")), ("Whisper", 2)))
        f = FakeSettings()
        f.page, f.remembered_tab = "Dictation Settings", "Engine"
        f.models["Cohere Small"] = "ready"
        sn.choose_model(f.ax(), f.root, "cohere-small")
        rows.append(("choose_model takes a stored id and presses that model's row",
                     (f.in_use, list(f.presses)),
                     ("Cohere Small", ["change", "row:Cohere Small:Use"])))
        sn.choose_model(f.ax(), f.root, "parakeet")
        rows.append(("choose_model finds Parakeet under whichever name it shows",
                     f.in_use, "Parakeet Ultra"))
        f = FakeSettings()
        f.page, f.remembered_tab = "Dictation Settings", "Engine"
        f.in_use = None
        sn.choose_engine(f.ax(), f.root, "Whisper")
        rows.append(("with no model in use the card's Choose opens the list",
                     (f.in_use, f.presses), ("Whisper", ["change", "row:Whisper:Use"])))
        f = FakeSettings()
        f.page, f.remembered_tab = "Dictation Settings", "Engine"
        try:
            sn.choose_engine(f.ax(), f.root, "Cohere Small")
        except sn.ModelActionRefused:
            pass
        rows.append(("a refused model leaves the list closed and starts nothing",
                     (f.list_mode, f.models["Cohere Small"], f.presses), (None, "none",
                                                                          ["change", "close"])))

    blocks.append(('Speech model: the card\'s own Change, a Use row, list closed and card naming it', block_9))

    def block_10(rows):
        # Microphone: the stored UID is the choice; the display only names it.
        f, ax = FakeSettings(), None
        f.page, f.remembered_tab = "Dictation Settings", "Microphone"
        ax = f.ax()
        got = sn.read_input(ax, f.root, f.read_uid, cancel=ax.cancel)
        rows.append(("Auto reads as Auto (stored UID empty), naming the device it resolved to",
                     got, sn.InputChoice("", "MacBook Pro Microphone")))
        picked = sn.select_input(ax, f.root, f.read_uid, auto=False, name="Studio Mic",
                                 cancel=ax.cancel)
        rows.append(("a decorated item ('Studio Mic · USB') is chosen by name and its UID stored",
                     (f.input_uid, picked), ("AppleUSBAudioEngine:Studio",
                                             sn.InputChoice("AppleUSBAudioEngine:Studio", "Studio Mic"))))
        rows.append(("a chosen device reads back by its stored UID",
                     sn.read_input(ax, f.root, f.read_uid, cancel=ax.cancel),
                     sn.InputChoice("AppleUSBAudioEngine:Studio", "Studio Mic")))
        sn.restore_input(ax, f.root, f.read_uid, got, cancel=ax.cancel)
        rows.append(("Auto is restored as Auto (UID empty), not as the device it shows",
                     f.input_uid, ""))
        f.menu_open = True
        start = len(f.presses)
        sn.select_input(ax, f.root, f.read_uid, auto=False, name="BlackHole 2ch", cancel=ax.cancel)
        rows.append(("a stale open menu is cancelled through AX before the menu is opened",
                     (f.presses[start:start + 2], f.input_uid), (["cancel", "input-open"],
                                                                 "BlackHole2ch_UID")))
        # BlackHole is now stored. Asking for another named device must press it and report
        # it, never report the stored one back (the stored choice alone does not answer it).
        other = sn.select_input(ax, f.root, f.read_uid, auto=False, name="Studio Mic",
                                cancel=ax.cancel)
        rows.append(("choosing a named device while a different device is stored reports the named one",
                     (f.input_uid, other), ("AppleUSBAudioEngine:Studio",
                                            sn.InputChoice("AppleUSBAudioEngine:Studio", "Studio Mic"))))
        rows.append(("an InputChoice round-trips through the restore file with its UID",
                     sn.InputChoice.from_json(sn.InputChoice("BlackHole2ch_UID", "BlackHole 2ch").to_json()),
                     sn.InputChoice("BlackHole2ch_UID", "BlackHole 2ch")))

        def mic_with(devices, uid, auto_uid=None, german=False):
            f = FakeSettings(german=german)
            f.page, f.remembered_tab = "Dictation Settings", "Microphone"
            f.devices, f.input_uid = devices, uid
            if auto_uid:
                f.auto_uid = auto_uid
            return f, f.ax()

        f, ax = mic_with([("C1", "Studio, microphone", None)], "C1")
        rows.append(("a comma inside a device name stays in the name",
                     sn.read_input(ax, f.root, f.read_uid, cancel=ax.cancel),
                     sn.InputChoice("C1", "Studio, microphone")))
        f, ax = mic_with([("C2", "Studio, Auto", None)], "C2")
        rows.append(("a device NAMED 'Studio, Auto' is a chosen device, not Auto",
                     sn.read_input(ax, f.root, f.read_uid, cancel=ax.cancel),
                     sn.InputChoice("C2", "Studio, Auto")))
        f, ax = mic_with([("C3", "Studio", None)], "", auto_uid="C3")
        rows.append(("Auto resolving to 'Studio' (no badge) reads as Auto naming Studio",
                     sn.read_input(ax, f.root, f.read_uid, cancel=ax.cancel), sn.InputChoice("", "Studio")))
        f, ax = mic_with([("C4", "Studio, USB", None), ("C5", "Other", "USB")], "C4")
        menus_before = f.presses.count("input-open")
        rows.append(("'Studio, USB' with no transport is settled by the menu as the whole name",
                     (sn.read_input(ax, f.root, f.read_uid, cancel=ax.cancel), f.cancels,
                      f.presses.count("input-open") - menus_before),
                     (sn.InputChoice("C4", "Studio, USB"), 1, 1)))
        f, ax = mic_with([("C6", "Studio", "USB")], "C6")
        rows.append(("'Studio' over USB is settled by the menu as Studio",
                     sn.read_input(ax, f.root, f.read_uid, cancel=ax.cancel), sn.InputChoice("C6", "Studio")))
        f, ax = mic_with([], "", auto_uid="none-connected")
        rows.append(("Auto with nothing resolved reads as Auto with no name",
                     sn.read_input(ax, f.root, f.read_uid, cancel=ax.cancel), sn.InputChoice("", None)))
        f, ax = mic_with([("G1", "MacBook Pro Microphone", "Built-in")], "", auto_uid="G1",
                         german=True)
        rows.append(("German Auto ('Automatisch · Integriert') reads as Auto",
                     sn.read_input(ax, f.root, f.read_uid, cancel=ax.cancel),
                     sn.InputChoice("", "MacBook Pro Microphone")))

        # #3606: the shipping dropdown is a popover published in the WINDOW, not under the
        # button. Reading, choosing and restoring must all work through it.
        f = FakeSettings()
        f.page, f.remembered_tab = "Dictation Settings", "Microphone"
        f.menu_in_window = True
        ax = f.ax()
        got = sn.read_input(ax, f.root, f.read_uid, cancel=ax.cancel)
        picked = sn.select_input(ax, f.root, f.read_uid, auto=False, name="BlackHole 2ch",
                                 cancel=ax.cancel)
        sn.restore_input(ax, f.root, f.read_uid, got, cancel=ax.cancel)
        rows.append(("a dropdown published in the window (not under the button) is read, "
                     "chosen from and restored",
                     (got, picked, f.input_uid, f.menu_open),
                     (sn.InputChoice("", "MacBook Pro Microphone"),
                      sn.InputChoice("BlackHole2ch_UID", "BlackHole 2ch"), "", False)))
        # An unrelated popover already open (a "Learn more" guide) is never taken for the
        # microphone list: the dropdown is still pressed open, and only it is cancelled.
        f = FakeSettings()
        f.page, f.remembered_tab = "Dictation Settings", "Microphone"
        f.menu_in_window, f.extra_popover = True, "guide"
        ax = f.ax()
        got = sn.read_input(ax, f.root, f.read_uid, cancel=ax.cancel)
        rows.append(("an unrelated open popover is ignored: the dropdown is pressed and read",
                     (got, f.presses.count("input-open"), f.cancels),
                     (sn.InputChoice("", "MacBook Pro Microphone"), 1, 1)))

    blocks.append(('Microphone: the stored UID is the choice; the display only names it', block_10))

    def block_11(rows):
        # Stored settings: the shared domain, the app's own fallbacks, refusals.
        st = sn.stored
        rows += [
            ("a missing key is the shipped default", st(lambda: {}, "selectedBackend"), "parakeet"),
            ("a stored backend is read", st(lambda: {"selectedBackend": "whisper"},
                                            "selectedBackend"), "whisper"),
            ("the pre-#3735 backend spelling reads as Whisper, as the app decodes it",
             st(lambda: {"selectedBackend": "whisperKit"}, "selectedBackend"), "whisper"),
            ("an unknown backend string is the default, as the app treats it",
             st(lambda: {"selectedBackend": "turbo"}, "selectedBackend"), "parakeet"),
            ("a stored Bool is read", st(lambda: {"fillerRemovalEnabled": False},
                                         "fillerRemovalEnabled"), False),
            ("a missing Bool is its default", st(lambda: {}, "wordCorrectionEnabled"), True),
            ("a stored microphone UID is read",
             st(lambda: {"preferredInputDeviceIDOverride": "X"}, "preferredInputDeviceIDOverride"), "X"),
        ]
        for why, read, key in (
            ("a domain that cannot be read refuses", lambda: (_ for _ in ()).throw(OSError("exit 1")),
             "selectedBackend"),
            ("an integer where a Bool is stored refuses", lambda: {"fillerRemovalEnabled": 1},
             "fillerRemovalEnabled"),
            ("a number where a String is stored refuses", lambda: {"selectedBackend": 3},
             "selectedBackend"),
        ):
            try:
                st(read, key)
                rows.append((why, "no refusal", "PreferenceError"))
            except sn.PreferenceError:
                rows.append((why, "PreferenceError", "PreferenceError"))

    blocks.append(("Stored settings: the shared domain, the app's own fallbacks, refusals", block_11))

    def block_12(rows):
        # Wrapped tabs can also be direct children of the strip.
        f = FakeSettings(strip_width=300, strip_group=False)
        _nav(f, "Dictation Settings", "Clipboard")
        rows.append(("a wrapped tab directly under the group is selected without scrolling",
                     (f.scrolls, f.remembered_tab), (0, "Clipboard")))

    blocks.append(('Direct wrapped tabs remain reachable', block_12))

    def block_13(rows):
        # Scan statuses.
        probes = {"yes": lambda: True, "no": lambda: False, "unknown": lambda: None,
                  "boom": lambda: 1 / 0}
        rows += [
            ("a missing required control is FAIL", sn.absent_status(None, probes), "FAIL"),
            ("a missing control whose condition holds is FAIL", sn.absent_status("yes", probes), "FAIL"),
            ("a missing control whose condition is false is N/A", sn.absent_status("no", probes), "N/A"),
            ("an unknown condition is BLOCKED, not skipped", sn.absent_status("unknown", probes),
             "BLOCKED"),
            ("an unprobed condition is BLOCKED", sn.absent_status("never-defined", probes), "BLOCKED"),
            ("a probe that raises is BLOCKED", sn.absent_status("boom", probes), "BLOCKED"),
            ("one FAIL makes the row FAIL", sn.row_status(["OK", "N/A", "FAIL", "BLOCKED"]), "FAIL"),
            ("BLOCKED without FAIL makes the row BLOCKED", sn.row_status(["OK", "BLOCKED"]), "BLOCKED"),
            ("OK and N/A make an OK row", sn.row_status(["OK", "N/A"]), "OK"),
            ("the scan covers 17 release surfaces",
             len(sn.SCAN), 17),
            ("every Dictation tab is scanned explicitly",
             sorted(t for p, t, _ in sn.SCAN if p == "Dictation Settings" and t), sorted(sn.TABS["Dictation Settings"])),
            ("every release page is scanned",
             sorted({p for p, _, _ in sn.SCAN}), sorted(sn.PAGES)),
        ]
    blocks.append(('Scan statuses', block_13))

    for name, block in blocks:
        try:
            block(rows)
        except Exception as e:  # noqa: BLE001 - reported as a failing row
            rows.append((f"block '{name}' runs to its end", f"raised {type(e).__name__}: {e}",
                         "no exception"))
    rows += scan_cases()
    rows += coverage_cases()
    rows += pr3_cases()
    return rows


# ── Scan readers on modelled rows ───────────────────────────────────────────

def _window(content, sidebar_value="Not selected"):
    """An app tree with the real sidebar and `content` as the window's content."""
    rows = [el("AXButton", desc=p, value=sidebar_value) for p in sn.SIDEBAR_LABELS]
    return el("AXApplication", children=[el("AXWindow", frame={"x": 0, "y": 0, "width": 900,
                                                                "height": 900}, children=[
        el("AXGroup", children=rows), el("AXGroup", children=list(content))])])


def _f(y, h=20, x=300, w=100):
    return {"x": x, "y": y, "width": w, "height": h}


def _ax_plain():
    return sn.AX(get_attr=lambda e, k: e.get(k) if isinstance(e, dict) else None,
                 children=lambda e: e.get("AXChildren") or [],
                 press=lambda e: e["_press"]() if e.get("_press") else False,
                 frame=lambda e: e.get("_frame"), sleep=lambda s: None,
                 clock=_Clock())


class _Clock:
    def __init__(self):
        self.t = 0.0

    def __call__(self):
        self.t += 0.2
        return self.t


def _info(title, y):
    return el("AXButton", desc=f"About {title}", frame=_f(y, 16, x=420, w=16))


def _flat_rows():
    """Rows SwiftUI flattened into one container: each row's "?", text and control are
    siblings, told apart only by their vertical band."""
    return [
        el("AXStaticText", value="Spoken punctuation", frame=_f(100)),
        _info("Spoken punctuation", 100),
        el("AXCheckBox", desc="Spoken punctuation", value="On", frame=_f(108, 22, x=700, w=38)),
        el("AXStaticText", value="Unload model after", frame=_f(160)),
        _info("Unload model after", 160),
        el("AXPopUpButton", value="Never", frame=_f(166, 22, x=650, w=120)),
        el("AXStaticText", value="Media during dictation", frame=_f(220)),
        _info("Media during dictation", 220),
    ] + [el("AXButton", desc=f"{o}, {sym}", value=("selected" if o == "Lower" else ""),
            frame=_f(226, 26, x=500 + i * 60, w=56))
         for i, (o, sym) in enumerate([("Continue", "play.fill"), ("Lower", "speaker.wave.1"),
                                      ("Mute", "speaker.slash"), ("Pause", "pause.circle")])]


def _grouped(title, control, y=100):
    return el("AXGroup", frame=_f(y, 50, x=300, w=500), children=[
        el("AXStaticText", value=title, frame=_f(y)), _info(title, y), control])


def scan_cases():
    rows = []
    ax = _ax_plain()

    def run(content, kind, spec, hooks=None):
        root = _window(content)
        return sn.scan_control(ax, root, kind, spec, {"root_of": lambda: root, **(hooks or {})})

    # Grouped rows: ownership is the row's subtree.
    got = run([_grouped("Unload model after", el("AXPopUpButton", value="Never", frame=_f(106)))],
              "picker", "Unload model after")
    rows.append(("a picker inside its row group is read", got,
                 ("OK", "picker:Unload model after=Never")))
    # Codex's probe: a switch near the label and no picker must not read as the picker.
    got = run([el("AXGroup", children=[_grouped("Unload model after", el("AXStaticText",
                                                                         value="(none)")),
                                      el("AXCheckBox", desc="Spoken punctuation", value="1",
                                         frame=_f(110, x=700))])],
              "picker", "Unload model after")
    rows.append(("a row with no picker FAILs even with a switch nearby",
                 (got[0], "0 AXPopUpButton" in got[1]), ("FAIL", True)))
    got = run([_grouped("Unload model after", el("AXCheckBox", desc="x", value="1"))],
              "picker", "Unload model after")
    rows.append(("a wrong-role control in the row FAILs",
                 (got[0], "0 AXPopUpButton" in got[1]), ("FAIL", True)))
    got = run([_grouped("Unload model after", el("AXGroup", children=[
        el("AXPopUpButton", value="Never", frame=_f(106)),
        el("AXPopUpButton", value="Always", frame=_f(106, x=420))]))],
        "picker", "Unload model after")
    rows.append(("two pickers in one row FAIL as ambiguous",
                 (got[0], "2 AXPopUpButton" in got[1]), ("FAIL", True)))
    got = run([_grouped("Unload model after", el("AXPopUpButton", value="", frame=_f(106)))],
              "picker", "Unload model after")
    rows.append(("a picker with no readable value FAILs",
                 (got[0], "unreadable" in got[1]), ("FAIL", True)))
    got = run([], "picker", "Unload model after")
    rows.append(("a row that is not on the page is absent (its condition decides)", got[0], None))

    # Flattened rows: ownership is the band from this "?" to the next one.
    got = run(_flat_rows(), "picker", "Unload model after")
    rows.append(("in flattened rows the picker in its band is read", got,
                 ("OK", "picker:Unload model after=Never")))
    flat_no_popup = [e for e in _flat_rows() if e["AXRole"] != "AXPopUpButton"]
    flat_no_popup.append(el("AXPopUpButton", value="Decoy", frame=_f(226, 22, x=820, w=60)))
    got = run(flat_no_popup, "picker", "Unload model after")
    rows.append(("a picker in the NEXT row's band is not this row's (FAIL)",
                 (got[0], "0 AXPopUpButton" in got[1]), ("FAIL", True)))
    got = run(_flat_rows(), "segments", ("Media during dictation",
                                         ("Continue", "Lower", "Mute", "Pause")))
    rows.append(("icon segments ('Lower, speaker.wave.1') are read by option name", got,
                 ("OK", "segments:Media during dictation=Lower, speaker.wave.1")))
    bad = [dict(e, AXValue="") if e.get("AXValue") == "selected" else e for e in _flat_rows()]
    got = run(bad, "segments", ("Media during dictation", ("Continue", "Lower", "Mute", "Pause")))
    rows.append(("an option group with nothing selected FAILs", got[0], "FAIL"))
    missing = [e for e in _flat_rows() if not str(e.get("AXDescription", "")).startswith("Mute")]
    got = run(missing, "segments", ("Media during dictation",
                                    ("Continue", "Lower", "Mute", "Pause")))
    rows.append(("an option group missing an option FAILs", got[0], "FAIL"))
    got = run([e for e in _flat_rows() if e.get("_frame") and e["_frame"]["y"] < 150]
              + [_info("Unload model after", 160)], "picker", "Unload model after")
    rows.append(("a flattened row with no control in its band FAILs",
                 (got[0], "0 AXPopUpButton" in got[1]), ("FAIL", True)))
    unframed = [dict(e, _frame=None) if e["AXRole"] == "AXPopUpButton" else e for e in _flat_rows()]
    got = run(unframed, "picker", "Unload model after")
    rows.append(("a candidate without a readable frame FAILs, never guessed",
                 (got[0], "no readable frame" in got[1]), ("FAIL", True)))

    # Pause duration as production lays it out: title, then the slider, then the short line
    # with its "?" BELOW the slider; the rows above and below hold decoy sliders.
    def pause_rows(grouped):
        prev = [el("AXStaticText", value="Stop recording on silence", frame=_f(40)),
                _info("Stop recording on silence", 40),
                el("AXSlider", value=9, frame=_f(48, 20, x=600))]
        row = [el("AXStaticText", value="Pause duration", frame=_f(100)),
               el("AXSlider", value=1.5, frame=_f(124, 20, x=360, w=300)),
               el("AXStaticText", value="How long a pause ends the recording.", frame=_f(152)),
               _info("Pause duration", 152)]
        nxt = [el("AXStaticText", value="Remove filler words", frame=_f(200)),
               _info("Remove filler words", 200),
               el("AXSlider", value=7, frame=_f(206, 20, x=600))]
        if grouped:
            return [el("AXGroup", children=prev, frame=_f(30, 50, w=500)),
                    el("AXGroup", children=row, frame=_f(95, 80, w=500)),
                    el("AXGroup", children=nxt, frame=_f(190, 50, w=500))]
        return prev + row + nxt
    for shape in ("grouped", "flattened"):
        got = run(pause_rows(shape == "grouped"), "slider", "Pause duration")
        rows.append((f"Pause duration's slider ABOVE its \"?\" is read ({shape} rows, decoys "
                     "above and below)", got, ("OK", "slider:Pause duration=1.5")))

    # Sockets: numbered options or one popup.
    sockets = [el("AXButton", desc=f"Input {i}", value=("selected" if i == 2 else ""),
                  frame=_f(106, x=500 + i * 60, w=56)) for i in (1, 2, 3)]
    got = run([_grouped("Mic is on", el("AXGroup", children=sockets))], "segments",
              ("Mic is on", None))
    rows.append(("numbered socket options read the selected one", got,
                 ("OK", "segments:Mic is on=Input 2")))
    got = run([_grouped("Mic is on", el("AXPopUpButton", value="Input 7", frame=_f(106)))],
              "segments",
              ("Mic is on", None))
    rows.append(("more than six sockets read through their popup", got,
                 ("OK", "segments:Mic is on=Input 7")))

    # Slider.
    got = run([_grouped("Pause duration", el("AXSlider", value=1.5, frame=_f(110)))], "slider",
              "Pause duration")
    rows.append(("the row's slider is read", got, ("OK", "slider:Pause duration=1.5")))
    # Switches: the style's spoken On/Off and the classic 1/0 both read.
    got = run([el("AXCheckBox", desc="Smart insertion", value="Off")], "toggle", "Smart insertion")
    rows.append(("a switch reading 'Off' is OFF", got, ("OK", "toggle:Smart insertion=OFF")))
    got = run([el("AXCheckBox", desc="Show app in Dock, When off, the Dock icon...", value=1)],
              "toggle^", "Show app in Dock")
    rows.append(("a two-line switch label is matched by its first line", got[0], "OK"))
    got = run([el("AXCheckBox", desc="Smart insertion", value="maybe")], "toggle",
              "Smart insertion")
    rows.append(("a switch with an unreadable value FAILs", got[0], "FAIL"))
    got = run([el("AXCheckBox", desc="Smart insertion", value="On"),
               el("AXCheckBox", desc="Smart insertion", value="On")], "toggle", "Smart insertion")
    rows.append(("two switches with one name FAIL as ambiguous", got[0], "FAIL"))
    got = run([el("AXButton", desc="Vocabulary Packs"), el("AXStaticText", value="x")], "named",
              "Vocabulary Packs")
    rows.append(("a text anchor is never satisfied by a button of that name", got[0], None))

    # The heading is distinct from the Bluetooth transport badge. A saved device and the
    # current headset may have the same display name. Neither consent switch is pressed.
    headings = [el("AXHeading", desc="INPUT & BEHAVIOR"), el("AXHeading", desc="BLUETOOTH")]
    label = "Fast Bluetooth Mode"
    tips = "Show Bluetooth tips"
    guide = ("Learn more", "Using a Bluetooth microphone?")
    actions = []

    def headset(name="", value="Off"):
        return dict(el("AXCheckBox", desc=label + name, value=value,
                       press=lambda: actions.append("headset")), AXEnabled=bool(name))

    choices = [headset(", Studio"), headset(", Studio", "On")]
    for why, nodes, want in [
        ("no device leaves a disabled switch", headings + [headset()], "OK"),
        ("unavailable switch cannot be enabled", headings + [dict(headset(), AXEnabled=True)], "FAIL"),
        ("a saved switch remains usable", headings + [dict(choices[-1], AXEnabled=False)], "FAIL"),
        ("one unreadable saved choice fails", headings + choices + [headset(", A", "?")], "FAIL"),
        ("a transport badge cannot replace a heading", headings[:1] +
         [el("AXStaticText", value="Bluetooth")] + choices, "FAIL"),
        ("Bluetooth follows Input & Behavior", headings[::-1] + choices, "FAIL"),
        ("no inline headset control", headings + [el("AXPopover", children=choices)], None),
    ]:
        rows.append((why, run(nodes, "headsets", label)[0], want))

    class Pop:
        def __init__(self, closes=True, wrapped=True, titles=1, old_toggle=False, advice=True):
            self.open, self.closes, self.wrapped = False, closes, wrapped
            self.titles, self.old_toggle, self.advice, self.cancels = titles, old_toggle, advice, 0

        def root(self):
            kids = headings + choices + [el("AXCheckBox", desc=tips, value="On"),
                    el("AXButton", desc="Learn more", press=lambda: setattr(self, "open", True))]
            if self.open:
                body = [el("AXStaticText", value=guide[1]) for _ in range(self.titles)]
                if self.advice:
                    body.append(el("AXStaticText", value="Your choice for Media during dictation still applies."))
                if self.old_toggle:
                    body.append(el("AXCheckBox", desc=tips, value=1))
                kids += [el("AXPopover", children=body)] if self.wrapped else body
            return _window(kids)

        def cancel(self, e):
            self.cancels += 1
            if self.closes:
                self.open = False

    def cycle(name, before):
        actions.append((name, before))
        return "OK", name

    pop = Pop()
    controls = next(cs for p, t, cs in sn.SCAN if (p, t) == M)
    bt = [c for c in controls if c[0] in ("headsets", "guide") or c[1] == tips]
    checked = sn.scan_surface(ax, pop.root, bt, {}, {"cycle": cycle, "cancel": pop.cancel})
    rows.append(("only the direct tips switch is cycled, even with two headset choices",
                 (checked, actions, pop.cancels, pop.open),
                 ([("OK", "headsets:2 choices, 1 on (read only)"), ("OK", tips),
                   ("OK", f"guide:{guide[1]} (closed)")], [(tips, "ON")], 1, False)))
    rows.append(("a tips switch in the old guide cannot be cycled",
                 run(headings + [el("AXPopover", children=[el("AXCheckBox", desc=tips, value=1)])],
                     "toggle", tips)[0], None))

    def pop_run(pop):
        try:
            got = sn.scan_control(ax, pop.root(), "guide", guide,
                                  {"root_of": pop.root, "cancel": pop.cancel})[0]
        except sn.ScanStop:
            got = "STOP"
        return got, pop.cancels, pop.open
    for why, pop, want in [
        ("the guide must have its own title", Pop(titles=0), ("FAIL", 1, False)),
        ("two guide titles fail and close", Pop(titles=2), ("FAIL", 1, False)),
        ("a title alone fails and closes", Pop(advice=False), ("FAIL", 1, False)),
        ("the guide contains no switches", Pop(old_toggle=True), ("FAIL", 1, False)),
        ("a popover that will not close stops the scan", Pop(closes=False), ("STOP", 1, True)),
        ("no recognisable popover appearing stops the scan", Pop(wrapped=False),
         ("STOP", 0, True)),
    ]:
        rows.append((why, pop_run(pop), want))

    # A stop ends the surface: no later control on it is read or pressed.
    pop = Pop(wrapped=False)
    later = []
    root = pop.root

    def root_with_later():
        r = root()
        r["AXChildren"][0]["AXChildren"][1]["AXChildren"].append(
            el("AXButton", desc="Later", press=lambda: later.append("pressed")))
        return r
    try:
        sn.scan_surface(ax, root_with_later, [("guide", guide, None), ("button", "Later", None)],
                        {}, {"cancel": pop.cancel})
        got = "returned"
    except sn.ScanStop:
        got = "stopped"
    rows.append(("a scan stop propagates out of the surface before its next control",
                 (got, later), ("stopped", [])))

    # The language button by its template, the comparison link, the Model popup.
    got = run([el("AXButton", desc="Change dictation language: English (United States), from your Mac")],
              "prefix", sn.PREVIEW_LANGUAGE)
    rows.append(("the preview language button is found by its template's fixed start", got[0], "OK"))
    got = run([el("AXLink", desc="Compare engines, arrow.up.right")], "link", "Compare engines")
    rows.append(("the comparison link is found without being pressed", got[0], "OK"))
    got = run([el("AXStaticText", value="Model"), el("AXPopUpButton", title="Model", value="gpt-5")],
              "popup", "Model")
    rows.append(("the Model popup is read, not the card title of the same name", got,
                 ("OK", "popup:Model=gpt-5")))

    # The persistent preview cards and their footer must be inspected without a press.
    def preview_rows(selected=("Apple",), cards=sn.PREVIEW_CARDS,
                     footer=(("AXMenuButton", "Manage Universal"),)):
        presses = []

        def root():
            kids = [el("AXButton", desc=c, value="Selected" if c in selected else "",
                       press=lambda c=c: presses.append(c)) for c in cards]
            kids += [el(role, desc=name, press=lambda name=name: presses.append(name))
                     for role, name in footer]
            return _window(kids)

        manifest = [("preview_cards", sn.PREVIEW_CARDS, None),
                    ("preview_action", sn.UNIVERSAL_ACTIONS, "universal_engine_built")]
        out = sn.scan_surface(ax, root, manifest, {"universal_engine_built": lambda: True}, {})
        return [s for s, _ in out], presses

    rows += [
        ("the current preview engine and menu are read without pressing either",
         preview_rows(), (["OK", "OK"], [])),
        ("Universal can be selected with a pop-up management button",
         preview_rows(("Universal",), footer=(("AXPopUpButton", "Manage Universal"),)),
         (["OK", "OK"], [])),
        ("two Selected engines fail", preview_rows(sn.PREVIEW_CARDS), (["FAIL", "OK"], [])),
        ("no Selected engine fails", preview_rows(()), (["FAIL", "OK"], [])),
        ("a missing engine card fails", preview_rows(cards=("Apple",)), (["FAIL", "OK"], [])),
        ("a missing Universal action fails", preview_rows(footer=()), (["OK", "FAIL"], [])),
        ("an unrelated Remove button is not model management",
         preview_rows(footer=(("AXButton", "Remove"),)), (["OK", "FAIL"], [])),
        ("conflicting download actions fail",
         preview_rows(footer=(("AXButton", "Cancel"), ("AXButton", "Resume"))),
         (["OK", "FAIL"], [])),
    ]
    for action in sn.UNIVERSAL_ACTIONS:
        rows.append((f"Universal {action} is observed without a press",
                     preview_rows(footer=(("AXButton", action),)), (["OK", "OK"], [])))

    # The speech model card: every row read without pressing one, Remove a model walked, closed.
    def card_scan(setup=None, edit=None, sticky_close=False):
        f = FakeSettings()
        f.page, f.remembered_tab = "Dictation Settings", "Engine"
        if setup:
            setup(f)
        sax = f.ax()

        def root():
            r = f.root()
            kids = r["AXChildren"][0]["AXChildren"][1]["AXChildren"]
            if edit:
                edit(kids)
            if sticky_close:
                for k in kids:
                    if k.get("AXDescription") == "Close":
                        k["_press"] = lambda: True
            return r
        try:
            got = sn.scan_control(sax, root(), "speech_model", None, {"root_of": root})
        except sn.ScanStop:
            got = ("STOP", "")
        rows_pressed = [p for p in f.presses if p.startswith("row:")]
        return got[0], f.list_mode, f.presses, rows_pressed

    def strip_action(name):
        def edit(kids):
            for k in kids:
                if k.get("AXDescription") == name and k.get("AXValue", "").endswith(", Use"):
                    k["AXValue"] = k["AXValue"][: -len(", Use")]
        return edit

    def retitle(kids):
        for k in kids:
            if k.get("AXRole") == "AXStaticText" and k.get("AXValue") == "Parakeet Ultra":
                k["AXValue"] = "Whisper"

    def odd_action(kids):
        for k in kids:
            if k.get("AXDescription") == "Whisper" and k.get("AXValue", "").endswith(", Use"):
                k["AXValue"] = k["AXValue"][: -len("Use")] + "Remove"

    rows += [
        ("the speech model card is read, Remove a model walked, and closed with no row pressed",
         card_scan(), ("OK", None, ["change", "remove-a-model", "back", "close"], [])),
        ("with no model in use the card reads Choose and every row has an action",
         card_scan(lambda f: (setattr(f, "in_use", None), f.models.update({"Parakeet Ultra": "none",
                                                                           "Whisper": "none"}))),
         ("OK", None, ["change", "close"], [])),
        ("two rows without an action beside one In use FAIL, closed",
         card_scan(edit=strip_action("Whisper")),
         ("FAIL", None, ["change", "close"], [])),
        ("a card that names another model than the row in use FAILs",
         card_scan(edit=retitle), ("FAIL", None, ["change", "close"], [])),
        ("a Remove action in the pick list FAILs", card_scan(edit=odd_action),
         ("FAIL", None, ["change", "close"], [])),
        ("a Close that does nothing stops the scan", card_scan(sticky_close=True),
         ("STOP", "choose", ["change", "remove-a-model", "back"], [])),
    ]

    # Dictionary sections: each is selected and read, then the first one is selected again.
    class Dict:
        def __init__(self, anchors=True):
            self.section, self.anchors, self.presses = "Vocabulary Packs", anchors, []

        def root(self):
            rail = [el("AXButton", desc=s, value=("Selected" if s == self.section else
                                                   "Not selected"),
                       press=(lambda s=s: (self.presses.append(s),
                                           setattr(self, "section", s))))
                    for s in sn.DICTIONARY_SECTIONS]
            body = {"Your Words": el("AXButton", desc="Add word"),
                    "Vocabulary Packs": el("AXStaticText", value="VOCABULARY PACKS"),
                    "Self-Learning": el("AXCheckBox", desc="Learn new words", value="1"),
                    "Contacts": el("AXCheckBox", desc="Keep in sync on launch", value="0"),
                    "Help": el("AXStaticText", value="Highlight a word")}[self.section]
            kids = [el("AXCheckBox", desc="Enable Dictionary", value="1"),
                    el("AXGroup", desc="Dictionary section", children=rail)]
            return _window(kids + ([body] if self.anchors else []))
    d = Dict()
    surface = [c for p, _, c in sn.SCAN if p == "Dictionary"][0]
    out = sn.scan_surface(ax, d.root, surface, {}, {})
    rows.append(("every Dictionary section is selected and read, then the first one again",
                 ([s for s, _ in out], d.presses, d.section),
                 (["OK"] * 7, ["Your Words", "Vocabulary Packs", "Self-Learning", "Contacts",
                               "Help", "Vocabulary Packs"], "Vocabulary Packs")))
    d = Dict(anchors=False)
    out = sn.scan_surface(ax, d.root, surface, {}, {})
    rows.append(("a selected section that shows nothing FAILs, and the first is selected again",
                 [s for s, _ in out][1:], ["FAIL"] * 5 + ["OK"]))

    class StuckDict(Dict):
        """Refuses to go back to the first section."""
        def root(self):
            r = Dict.root(self)
            if self.section != "Vocabulary Packs":
                for b in r["AXChildren"][0]["AXChildren"][1]["AXChildren"][1]["AXChildren"]:
                    if b["AXDescription"] == "Vocabulary Packs":
                        b["_press"] = lambda: None
            return r
    d = StuckDict()
    out = sn.scan_surface(ax, d.root, surface, {}, {})
    rows.append(("a restore that does not land is a FAIL row, not a quiet OK",
                 (out[-1][0], d.section), ("FAIL", "Help")))

    class UnreadDict(Dict):
        def root(self):
            r = Dict.root(self)
            for b in r["AXChildren"][0]["AXChildren"][1]["AXChildren"][1]["AXChildren"]:
                b["AXValue"] = ""
            return r
    d = UnreadDict()
    out = sn.scan_surface(ax, d.root, surface, {}, {})
    rows.append(("an unreadable section selection changes no section (BLOCKED)",
                 ([s for s, _ in out][1:], d.presses), (["BLOCKED"] * 5, [])))
    return rows


# ── Coverage: the PR1 inventory against the manifest ───────────────────────

# Every interactive row of inventory 05 sections 1, 3-5, 7 (pill position), 8-10 and the §21
# Dictionary and DEBUG Diagnostics surfaces, written from that inventory (not from SCAN): each
# must be scanned (surface, kind, spec) or exempted by key in `SCAN_EXEMPT`.
E, M, L, P, C, K = (("Dictation Settings", t) for t in sn.TABS["Dictation Settings"])
INVENTORY = [
    ("1 speech model list (behind Change)", E, ("speech_model", None)),
    ("1 Remove a model (inside the list)", E, ("speech_model", None)),
    ("1 Language", E, ("button", "Language")),
    ("1 Stop recording on silence", E, ("toggle", "Stop recording on silence")),
    ("1 Pause duration", E, ("slider", "Pause duration")),
    ("1 Faster Transcription", E, ("toggle", "Faster Transcription")),
    ("1 per-engine ? help", None, "info-buttons"),
    ("1 Remove filler words", E, ("toggle", "Remove filler words (um, uh, hmm...)")),
    ("1 Convert spoken emoji", E, ("toggle", sn.EMOJI_TITLE)),
    ("1 Spoken punctuation", E, ("toggle", "Spoken punctuation")),
    ("1 Unload model after", E, ("picker", "Unload model after")),
    ("3 Input device", M, ("input", sn.INPUT_DEVICE)),
    ("3 Input socket", M, ("segments", ("Mic is on", None))),
    ("4 Media during dictation", M, ("segments", ("Media during dictation",
                                                 ("Continue", "Lower", "Mute", "Pause")))),
    ("3 Microphone readiness", M, ("segments", ("Microphone readiness",
                                               ("Off", "10 sec", "30 sec", "60 sec", "Always")))),
    ("3 Always warning", None, "readiness-always-warning"),
    ("4 Media warnings", None, "media-mode-warnings"),
    ("3 Fast Bluetooth Mode", M, ("headsets", "Fast Bluetooth Mode")),
    ("3 Show Bluetooth tips", M, ("toggle", "Show Bluetooth tips")),
    ("3 Bluetooth Learn more", M, ("guide", ("Learn more", "Using a Bluetooth microphone?"))),
    ("5 Language button", L, ("prefix", sn.PREVIEW_LANGUAGE)),
    ("5 Live Preview toggle", L, ("toggle", "Show words while you speak")),
    ("5 Browse downloads", L, ("button", "Browse downloads")),
    ("5 Learn more / Compare engines", L, ("link", "Compare engines")),
    ("5 Apple / Universal cards", L, ("preview_cards", sn.PREVIEW_CARDS)),
    ("5 Universal footer actions", L, ("preview_action", sn.UNIVERSAL_ACTIONS)),
    ("5 Install new languages", L, ("one_of", sn.INSTALL_ROW_TITLES)),
    ("7 Pill position", P, ("segments", ("Position on screen", ("Top", "Bottom")))),
    ("8 design tiles", P, ("cards", "pill")),
    ("8 greyed reasons", None, "pill-greyed-reason"),
    ("8 Configure Live Preview", P, ("button", "Configure Live Preview")),
    ("9 Recording chimes", C, ("toggle", "Recording chimes")),
    ("9 per-card Preview", C, ("button", "Preview Air Glint")),
    ("9 pairing cards", C, ("cards", "chime")),
    ("10 Auto-copy", K, ("toggle", "Auto-copy to clipboard")),
    ("10 Restore clipboard", K, ("toggle", "Restore clipboard after paste")),
    ("10 Smart insertion", K, ("toggle", "Smart insertion")),
    ("10 Read selections", K, ("toggle", "Read selections through the clipboard")),
    ("21 Enable Dictionary", ("Dictionary", None), ("toggle", "Enable Dictionary")),
    ("21 Your Words", ("Dictionary", None), ("section", ("Your Words", "button", "Add word"))),
    ("21 Vocabulary Packs", ("Dictionary", None),
     ("section", ("Vocabulary Packs", "named", "Vocabulary Packs"))),
    ("21 Self-Learning", ("Dictionary", None),
     ("section", ("Self-Learning", "toggle", "Learn new words"))),
    ("21 Contacts", ("Dictionary", None),
     ("section", ("Contacts", "toggle", "Keep in sync on launch"))),
    ("21 Help", ("Dictionary", None), ("section", ("Help", "named", "Highlight a word"))),
] + [(f"21 Diagnostics {label}", ("Diagnostics", None), (kind, label)) for kind, label in [
    ("toggle", "Enable debug mode"), ("toggle", "Use tuned on-device adapter (PoC)"),
    ("named", "Log Level"), ("named", "Simulate AI polish state"),
    ("button", "Restart Onboarding…"), ("toggle", "Save dictation audio for debugging"),
    ("button", "Open Log Directory"), ("button", "Copy Log Path"), ("button", "Clear Logs"),
    ("button", "Open Console.app"), ("button", "Run ASR Benchmark"),
    ("button", "Run Pipeline Benchmark")]]


def coverage_cases():
    manifest = {(p, t, k, spec) for p, t, cs in sn.SCAN + sn.SCAN_DEBUG for k, spec, _ in cs}
    missing = []
    for row, surface, want in INVENTORY:
        if surface is None:
            if want not in sn.SCAN_EXEMPT:
                missing.append(f"{row}: exemption {want!r} not recorded")
        elif (surface[0], surface[1], want[0], want[1]) not in manifest:
            missing.append(f"{row}: {surface} {want} not scanned")
    used = {key for _, s, key in INVENTORY if s is None}
    order = _capture_before_routing()
    conditions = {c for _, _, cs in sn.SCAN + sn.SCAN_DEBUG for _, _, c in cs if c}
    return [
        ("every PR1 inventory row is scanned or exempted with a reason", missing, []),
        ("every exemption is one an inventory row uses", sorted(set(sn.SCAN_EXEMPT) - used), []),
        ("each microphone caller captures the app's choice before it switches any audio",
         order, []),
        ("the Diagnostics inventory has its 12 controls", sum(
            1 for _, s, _ in INVENTORY if s == ("Diagnostics", None)), 12),
        ("the conditions the manifest names", sorted(conditions), sorted([
            "apple_packs_shown", "debug_mode_on", "model_in_use", "model_picker_shown",
            "polish_enabled", "multi_input_device", "pill_holds_words", "preview_language_shown",
            "preview_needs_language", "universal_engine_built", "vad_auto_stop"])),
    ]



def _capture_before_routing():
    """Problems with the callers' order, read from their source: `AudioRoute.__init__` must
    capture the app's choice and switch nothing; the switching happens in `apply`. Since #3990
    the tracked `silent_audio.AudioRoute` captures through the door (`check_owner`,
    `AppMic.read`, `check_restorable`, which refuses an unrestorable original); the #1946
    helper lives in the main checkout, still captures through the picker
    (`read_input_choice`), and is checked when present."""
    import ast
    import os
    here = os.path.dirname(os.path.abspath(__file__))
    paths = [os.path.join(here, "silent_audio.py")]
    band = os.path.join(os.path.dirname(os.path.dirname(here)), "docs", "feature-requests",
                        "issue-1946-artifacts", "2026-09-08-live-uat-background-band.py")
    if os.path.exists(band):
        paths.append(band)
    problems = []
    for path in paths:
        tree = ast.parse(open(path).read())
        cls = next((n for n in ast.walk(tree) if isinstance(n, ast.ClassDef)
                    and n.name == "AudioRoute"), None)
        if cls is None:
            problems.append(f"{os.path.basename(path)}: no AudioRoute")
            continue
        methods = {f.name: ast.unparse(f) for f in cls.body if isinstance(f, ast.FunctionDef)}
        init, apply_ = methods.get("__init__", ""), methods.get("apply", "")
        tracked = path == paths[0]
        captures = (("check_owner", "AppMic.read", "check_restorable") if tracked
                    else ("read_input_choice",))
        if not all(token in init for token in captures):
            problems.append(f"{os.path.basename(path)}: __init__ does not capture the choice")
        if "'-s'" in init or "select_input" in init or ".set(" in init:
            problems.append(f"{os.path.basename(path)}: __init__ switches audio")
        if "'-s'" not in apply_:
            problems.append(f"{os.path.basename(path)}: apply does not do the switching")
    return problems


def pr3_cases():
    """PR3 harness contracts on literal trees, independent of SCAN's manifest."""
    rows = []
    for german in (False, True):
        translations = {
            "Change paste last dictation keybind": "Tastenkürzel zum Einfügen ändern",
            "Paste last dictation keybind": "Tastenkürzel zum Einfügen des letzten Diktats",
            "Paste last dictation": "Letztes Diktat einfügen",
            "Reset keybind to default": "Tastenkürzel zurücksetzen",
            "About %@": "Über %@", "Apple Intelligence": "Apple Intelligence",
            "Selected": "Ausgewählt", "Not selected": "Nicht ausgewählt",
            "Trigger": "Auslöser", "Text to paste": "Einzufügender Text",
        } if german else {}
        ax = _ax_plain()
        ax.terms = lambda text: [text] + ([translations[text]] if text in translations else [])
        tr = lambda text: translations.get(text, text)
        label = "Change paste last dictation keybind"
        title = "Paste last dictation"
        field = el("AXButton", desc=tr("Paste last dictation keybind"), value="⌃⌘ V", frame=_f(30))
        action = el("AXButton", desc=tr(label), frame=_f(30, x=500))
        reset = el("AXButton", desc=tr("Reset keybind to default"), frame=_f(65))
        other_reset = el("AXButton", desc=tr("Reset keybind to default"), frame=_f(66))
        info = el("AXButton", desc=tr("About %@").replace("%@", tr(title)), frame=_f(20))
        other_info = el("AXButton", desc=tr("About %@").replace("%@", "Copy last dictation"),
                        frame=_f(60, x=10))
        group = el("AXGroup", children=[info, field, action, reset])
        root = _window([group, el("AXGroup", children=[other_info, other_reset])])
        rows.append((f"PR3 {german}: readable field wins over same-label Change",
                     sn.keybind_control(ax, root, label) is field, True))
        rows.append((f"PR3 {german}: Reset stays inside the recorder row",
                     sn.keybind_control(ax, root, label, reset=True) is reset, True))
        # Founder 2026-10-03: the field is the one target; a separate Change is a regression.
        rows.append((f"PR3 {german}: a separate Change beside the field fails",
                     sn.scan_control(ax, root, "keybind", label, {})[0], "FAIL"))
        group["AXChildren"].remove(reset)
        rows.append((f"PR3 {german}: absent own Reset never borrows another row's",
                     sn.keybind_control(ax, root, label, reset=True), None))
        group["AXChildren"].remove(action)
        rows.append((f"PR3 {german}: the field alone is the keybind control",
                     sn.scan_control(ax, root, "keybind", label, {})[0], "OK"))
        # SwiftUI may flatten recorder rows into one container; only the band separates them.
        flat_reset = el("AXButton", desc=tr("Reset keybind to default"), frame=_f(65))
        next_info = el("AXButton", desc=tr("About %@").replace("%@", "Copy last dictation"),
                       frame=_f(120, x=10))
        next_reset = el("AXButton", desc=tr("Reset keybind to default"), frame=_f(160))
        flat = el("AXGroup", children=[info, field, flat_reset, next_info, next_reset])
        flat_root = _window([flat])
        rows.append((f"PR3 {german}: flattened rows: Reset is this row's own",
                     sn.keybind_control(ax, flat_root, label, reset=True) is flat_reset, True))
        flat["AXChildren"].remove(flat_reset)
        rows.append((f"PR3 {german}: flattened rows: no own Reset never borrows the next row's",
                     sn.keybind_control(ax, flat_root, label, reset=True), None))
        chosen = {"name": "Ollama", "open": False}
        def provider_row(name):
            return el("AXButton", desc=tr(name) + ", on this Mac",
                      press=lambda: chosen.update(name=name, open=False))
        def card():
            menu = ([el("AXPopover", children=[provider_row("Apple Intelligence"),
                                               provider_row("Ollama")])]
                    if chosen["open"] else [])
            return el("AXButton", desc=tr(sn.POLISH_CARD),
                      value=tr(chosen["name"]) + ", on this Mac, Status: Ready",
                      children=menu, press=lambda: chosen.update(open=True))
        root_of = lambda: _window([card()])
        rows.append((f"PR3 {german}: the card names the chosen provider",
                     sn.current_provider(ax, root_of()), "Ollama"))
        sn.select_provider(ax, root_of, "Apple Intelligence")
        rows.append((f"PR3 {german}: Apple selection is observed before diagnostics",
                     chosen["name"], "Apple Intelligence"))
        sn.select_provider(ax, root_of, "Ollama")
        rows.append((f"PR3 {german}: original provider is restored", chosen["name"], "Ollama"))
        stale_open = {"open": False}
        def stale_card():
            menu = ([el("AXPopover", children=[el("AXButton", desc=tr("Apple Intelligence")
                                                  + ", on this Mac")])]
                    if stale_open["open"] else [])
            return el("AXButton", desc=tr(sn.POLISH_CARD), value=tr("Ollama") + ", your own setup",
                      children=menu, press=lambda: stale_open.update(open=True))
        try:
            sn.select_provider(ax, lambda: _window([stale_card()]), "Apple Intelligence",
                               timeout=0.2)
            got = "returned"
        except sn.NavigationError:
            got = "refused"
        rows.append((f"PR3 {german}: a press that does not select Apple refuses", got, "refused"))
        trigger = el("AXTextField", desc=tr("Trigger"))
        text = el("AXTextArea", desc=tr("Text to paste"))
        sheet = el("AXSheet", children=[trigger, text])
        controls = sn.snippet_edit_controls(ax, sheet)
        rows.append((f"PR3 {german}: snippet reads Trigger and Text to paste inside its sheet",
                     (controls["Trigger"] is trigger, controls["Text to paste"] is text),
                     (True, True)))
        try:
            sn.snippet_edit_controls(ax, el("AXSheet", children=[el("AXTextField", desc="Snippet")]))
            got = "returned"
        except sn.ControlError:
            got = "refused"
        rows.append((f"PR3 {german}: old snippet editor labels are refused", got, "refused"))
    state = {"open": False}
    def opener(): state["open"] = True
    def cancel(): state["open"] = False
    def root_of():
        return _window([el("AXButton", desc="Add snippet", press=opener)] + ([
            el("AXSheet", children=[el("AXTextField", desc="Trigger"),
                el("AXTextArea", desc="Text to paste"), el("AXButton", desc="Cancel", press=cancel),
                el("AXButton", desc="Add snippet")])] if state["open"] else []))
    ax = _ax_plain()
    result = sn.scan_control(ax, root_of(), "snippet_sheet", "Add snippet", {"root_of": root_of})
    rows.append(("PR3: snippet scan reads the new draft then cancels", result[0], "OK"))
    rows.append(("PR3: snippet scan observes the sheet closed", state["open"], False))
    state["open"] = True
    try:
        sn.scan_control(ax, root_of(), "snippet_sheet", "Add snippet", {"root_of": root_of})
        got = "returned"
    except sn.ScanStop:
        got = "refused"
    rows.append(("PR3: an existing draft is neither edited nor dismissed", (got, state["open"]),
                 ("refused", True)))
    return rows



# ── Leaving AI Polish (#3438) ─────────────────────────────────────────────────
# These model the leave question's tree; they certify the instrument, not the native alert.

def _on_ai_polish(question, **kw):
    f = FakeSettings(**kw)
    f.page = "AI Polish"
    f.leave_question = question
    return f


def leave_raising_cases():
    def no_answer():
        f = _on_ai_polish("actionable")
        try:
            _nav(f, "History")
        finally:
            assert f.asking == "History" and not any(p.startswith("leave:") for p in f.presses), \
                "the question was answered or dismissed without a caller's answer"

    def stay_is_not_success():
        f = _on_ai_polish("actionable")
        try:
            _nav(f, "History", leave_answer="finish_setup")
        finally:
            assert f.page == "AI Polish" and f.asking is None, "the stay was not observed"

    def informational_refuses_leave_anyway():
        _nav(_on_ai_polish("informational"), "History", leave_answer="leave_anyway")

    def actionable_refuses_ok():
        _nav(_on_ai_polish("actionable"), "History", leave_answer="ok")

    def two_questions():
        f = _on_ai_polish("actionable")
        f.duplicate_question = True
        _nav(f, "History", leave_answer="leave_anyway")

    def unknown_answer():
        f = _on_ai_polish("actionable")
        try:
            _nav(f, "History", leave_answer="close")
        finally:
            assert f.presses == [], "a press happened before the unknown answer was refused"

    def go_back_not_offered():
        _nav(_on_ai_polish("actionable"), "History", leave_answer=("go_back", "Gemini"))

    def replaced_question():
        f = _on_ai_polish("actionable")
        f.replace_question_at_read = 2   # after navigation met it (read 1), at the recheck
        try:
            _nav(f, "History", leave_answer="leave_anyway")
        finally:
            assert not any(p.startswith("leave:") for p in f.presses), \
                "a replaced question received a press"

    return [
        ("#3438 leaving AI Polish with no answer refuses and presses nothing in the question",
         no_answer, sn.LeaveDialogRequired),
        ("#3438 Finish setup is an observed stay, never a navigation success",
         stay_is_not_success, sn.LeaveDeclined),
        ("#3438 the informational notice only takes OK", informational_refuses_leave_anyway,
         sn.NavigationError),
        ("#3438 OK is not an answer to the actionable question", actionable_refuses_ok,
         sn.NavigationError),
        ("#3438 two leave questions on screen refuse", two_questions, sn.NavigationError),
        ("#3438 an unknown answer refuses before any press", unknown_answer, sn.RouteError),
        ("#3438 Go back that the question does not offer refuses", go_back_not_offered,
         sn.NavigationError),
        ("#3438 a question replaced after navigation met it is never answered",
         replaced_question, sn.NavigationError),
    ]


def leave_valued_cases():
    rows = []
    # Ordinary navigation away from AI Polish (set up, no question) is unchanged.
    f = _on_ai_polish(None)
    rows.append(("#3438 no question: leaving AI Polish lands as before",
                 (_nav(f, "History").page, f.page), ("History", "History")))
    for german in (False, True):
        f = _on_ai_polish("actionable", german=german)
        r = _nav(f, "History", leave_answer="leave_anyway")
        rows.append((f"#3438 {'German' if german else 'English'}: Leave anyway reaches the page",
                     (r.page, f.page, f.presses[-1]), ("History", "History", "leave:leave_anyway")))
    # #4016: preserve the 26 title and recognize the new 27+ title through the real navigator.
    for german, title in ((False, "Apple Intelligence is turned off"),
                          (True, "Apple Intelligence is turned off"),
                          (False, "Apple Intelligence wasn't enabled"),
                          (True, "Apple Intelligence wasn't enabled")):
        f = _on_ai_polish("actionable", german=german)
        f.leave_title = title
        try:
            r = _nav(f, "History", leave_answer="leave_anyway")
            got = (r.page, f.page, f.presses[-1])
        except sn.NavigationError as error:
            got = str(error)
        rows.append((f"#4016 {'German' if german else 'English'}: {title} can leave",
                     got, ("History", "History", "leave:leave_anyway")))
    f = _on_ai_polish("actionable")
    f.go_back_provider = "Gemini"
    r = _nav(f, "Keybinds", leave_answer=("go_back", "Gemini"))
    rows.append(("#3438 Go back restores the provider and reaches the page",
                 (r.page, f.provider), ("Keybinds", "Gemini")))
    f = _on_ai_polish("informational")
    r = _nav(f, "History", leave_answer="ok")
    rows.append(("#3438 the informational notice: OK reaches the page", r.page, "History"))
    f = _on_ai_polish("actionable")
    f.remembered_tab = "Chimes"
    r = _nav(f, "Dictation Settings", "Clipboard", leave_answer="leave_anyway")
    rows.append(("#3438 an explicit tab still lands after the question", (r.page, r.tab),
                 ("Dictation Settings", "Clipboard")))
    f = _on_ai_polish("actionable")
    f.remembered_tab = "Chimes"
    r = _nav(f, "Dictation Settings", leave_answer="leave_anyway")
    rows.append(("#3438 the remembered tab is kept after the question", r.shown_tab, "Chimes"))
    # Another alert with an OK button is not the question: navigation proceeds untouched.
    f = _on_ai_polish(None)
    f.unrelated_sheet = True
    rows.append(("#3438 an unrelated alert is never taken for the question",
                 (sn.leave_dialog(f.ax(), f.root()), _nav(f, "History").page), (None, "History")))
    # Another alert offering "Leave anyway" under a different title is not the question.
    f = _on_ai_polish(None)
    f.unrelated_leave_sheet = True
    rows.append(("#3438 an unrelated 'Leave anyway' alert is never taken or pressed",
                 (sn.leave_dialog(f.ax(), f.root()), _nav(f, "History").page,
                  "unrelated:leave" in f.presses), (None, "History", False)))
    # #4473: the question is the app's own card, a plain group (not an AXSheet) carrying the
    # identifier `polishSetup.leaveCard`. Only that identifier makes the group the question.
    def card_tree(identifier):
        card = el("AXGroup", children=[
            el("AXStaticText", value="Finish AI polish setup"),
            el("AXButton", desc="Finish setup"), el("AXButton", desc="Leave anyway")])
        if identifier is not None:
            card["AXIdentifier"] = identifier
        return el("AXApplication", children=[el("AXWindow", children=[card])]), card
    root, card = card_tree("polishSetup.leaveCard")
    found = sn.leave_dialog(_ax_plain(), root)
    rows.append(("#4473 the identified card group is found as the actionable question",
                 (found[0], found[1] is card) if found else None, ("actionable", True)))
    root, _ = card_tree(None)
    rows.append(("#4473 the same group without the identifier is not the question",
                 sn.leave_dialog(_ax_plain(), root), None))
    root, _ = card_tree("something.else")
    rows.append(("#4473 a group with another identifier is not the question",
                 sn.leave_dialog(_ax_plain(), root), None))
    # A History list longer than the bound is not searched for the sidebar: navigation works
    # from History with thousands of dictations (the founder's Mac on 2026-10-04).
    f = FakeSettings()
    f.long_list_rows = sn.LONG_LIST_CHILDREN + 1
    rows.append(("a long content list is skipped by the sidebar search",
                 (_nav(f, "Keybinds").page, f.page), ("Keybinds", "Keybinds")))
    # Every whole-window search walks past the long list's rows too (scan, controls, sheets).
    f = FakeSettings()
    f.long_list_rows = sn.LONG_LIST_CHILDREN + 1
    walked = list(f.ax().walk(f.root()))
    rows.append(("a whole-window walk does not enter a long list's rows",
                 sum(1 for e in walked if e.get("AXRole") == "AXRow"), 0))
    # The bound is what decides: the same decoy in a SHORT list is searched, and two
    # sidebars are refused rather than guessed.
    f = FakeSettings()
    f.long_list_rows = sn.LONG_LIST_CHILDREN
    try:
        _nav(f, "Keybinds")
        refused = False
    except sn.NavigationError:
        refused = True
    rows.append(("a list at the bound is still searched (two sidebars refused)", refused, True))
    # Not leaving AI Polish: a question can never be consumed by another route.
    f = FakeSettings()
    f.leave_question = "actionable"
    rows.append(("#3438 moving between other pages never meets the question",
                 _nav(f, "Keybinds").page, "Keybinds"))
    return rows + leave_matrix_rows()


# ── The leave route matrix (#3435 plan §3.4, #4333) ─────────────────────────────
# One row per (matrix row x answer class): leaving ("leave_anyway"), staying ("finish_setup")
# and no answer. Cards are drawn as the app draws them: modal groups carrying the scope suffix.

def _outcome(fn):
    """What `navigate` concluded, as a comparable tuple."""
    try:
        r = fn()
        return ("route", r.page, r.tab, r.shown_tab)
    except sn.LeaveDeclined as e:
        return ("declined", e.place)
    except sn.LeaveDialogRequired as e:
        return ("required", e.scope, "already used" in str(e))
    except sn.NavigationError as e:
        for why in ("does not say which setup", "stay not observable while search results are open",
                    "departure not observable while search results are open",
                    "left no guarded place", "leave questions on screen"):
            if why in str(e):
                return ("refused", why)
        return ("refused", str(e))


def _summaries(question="actionable", card="card"):
    """On EnviousMeet > Summaries with its summary engine unfinished."""
    f = FakeSettings()
    f.page, f.meet_tab, f.leave_question, f.card = "EnviousMeet", "Summaries", question, card
    f.guards = {"meetingSummary"}
    f.leave_title = "Finish summary setup"
    return f


def _pending(f, page, tab=None):
    """The question is already on screen, raised by the app's own navigation toward `page`."""
    f._ask(page, tab, f._guarded_here())
    return f


ANSWERS = (("leaving", "leave_anyway"), ("staying", "finish_setup"), ("no answer", None))


def leave_matrix_rows():
    rows = []
    declined_meet = ("declined", "EnviousMeet > Summaries")
    required_meet = ("required", "meetingSummary", False)
    # O1: AI Polish's own card (suffixed, modal), a sidebar press away.
    for name, answer in ANSWERS:
        f = _on_ai_polish("actionable")
        f.card = "card"
        want = {"leave_anyway": ("route", "History", None, None),
                "finish_setup": ("declined", "AI Polish"),
                None: ("required", "dictation", False)}[answer]
        rows.append((f"§3.4 O1 card, {name}", _outcome(lambda: _nav(f, "History",
                     leave_answer=answer)), want))
    # O2: EnviousMeet > Summaries, a sidebar press to another page.
    for name, answer in ANSWERS:
        f = _summaries()
        want = {"leave_anyway": ("route", "History", None, None),
                "finish_setup": declined_meet, None: required_meet}[answer]
        rows.append((f"§3.4 O2 Summaries to History, {name}",
                     _outcome(lambda: _nav(f, "History", leave_answer=answer)), want))
    # O3: a tab press from Summaries to another EnviousMeet tab.
    for name, answer in ANSWERS:
        f = _summaries()
        want = {"leave_anyway": ("route", "EnviousMeet", "General", "General"),
                "finish_setup": declined_meet, None: required_meet}[answer]
        rows.append((f"§3.4 O3 Summaries to General, {name}",
                     _outcome(lambda: _nav(f, "EnviousMeet", "General", leave_answer=answer)),
                     want))
    # #4333 as reported: a card with no scope suffix (any build since #4473) raised by the
    # navigator's own press; the place it pressed away from names it.
    f = _summaries(card="plain")
    rows.append(("§3.4 O2 #4333: an unsuffixed Summaries card after the navigator's press",
                 _outcome(lambda: _nav(f, "History", leave_answer="leave_anyway")),
                 ("route", "History", None, None)))
    # Each informational summary notice (download, check, getting ready) takes OK and leaves.
    for index, form in enumerate(("download", "check", "getting ready")):
        f = _summaries("informational")
        f.info_message = index
        rows.append((f"§3.4 O2 the summary {form} notice: OK reaches the page",
                     _outcome(lambda: _nav(f, "History", leave_answer="ok")),
                     ("route", "History", None, None)))
    # O4: a question after a press that left no guarded place is never answered (refused
    # before the answer is consulted, so one answer covers the row).
    f = FakeSettings()
    f.card, f.leave_question, f.card_on_any_press = "card", "actionable", True
    rows.append(("§3.4 O4 unexplained question",
                 (_outcome(lambda: _nav(f, "Keybinds", leave_answer="leave_anyway")),
                  any(p.startswith("leave:") for p in f.presses)),
                 (("refused", "left no guarded place"), False)))
    # P1: a Summaries question already on screen; the request is elsewhere.
    for name, answer in ANSWERS:
        f = _pending(_summaries(), "History")
        want = {"leave_anyway": ("route", "Keybinds", None, None),
                "finish_setup": declined_meet, None: required_meet}[answer]
        rows.append((f"§3.4 P1 pending Summaries question, request Keybinds, {name}",
                     _outcome(lambda: _nav(f, "Keybinds", leave_answer=answer)), want))
    # r8: a stay behind open search results is not observable; the search is left alone.
    for row, page, tab in (("P1", "Keybinds", None), ("P2", "EnviousMeet", "Summaries")):
        f = _pending(_summaries(), "History")
        f.search_query = "keyboard"
        got = _outcome(lambda: _nav(f, page, tab, leave_answer="finish_setup"))
        rows.append((f"§3.4 {row} r8: Finish setup behind open search results",
                     (got, f.search_query, f.presses), (("refused",
                      "stay not observable while search results are open"), "keyboard", ["leave:finish_setup"])))
    # Review r2: a kept query whose results panel is closed hides nothing; an unreadable
    # sidebar after Finish setup is waited out, never taken for the search panel.
    f = _pending(_summaries(), "History")
    f.search_query, f.search_dismissed = "keyboard", True
    f.answer_keeps_place, f.blank_sidebar_reads = True, 2
    rows.append(("§3.4 P2 a dismissed search panel does not block observing the stay",
                 _outcome(lambda: _nav(f, "EnviousMeet", "Summaries", leave_answer="finish_setup")),
                 ("route", "EnviousMeet", "Summaries", "Summaries")))
    # Review r3: the same with the sidebar briefly absent from the tree (query still held).
    f = _pending(_summaries(), "History")
    f.search_query, f.search_dismissed = "keyboard", True
    f.answer_keeps_place, f.absent_sidebar_reads = True, 6
    rows.append(("§3.4 P2 a settling tree with a kept query is waited out, not taken for search",
                 _outcome(lambda: _nav(f, "EnviousMeet", "Summaries", leave_answer="finish_setup")),
                 ("route", "EnviousMeet", "Summaries", "Summaries")))
    # Review r5: a search result named like a page is not the sidebar.
    f = _pending(_summaries(), "History")
    f.search_query, f.search_results = "dictionary", ["Dictionary"]
    rows.append(("§3.4 P1 r8: a page-named search result is not taken for the sidebar",
                 _outcome(lambda: _nav(f, "Keybinds", leave_answer="finish_setup")),
                 ("refused", "stay not observable while search results are open")))
    # Review r5/r6: Open EnviousWispr over search results on Summaries raises the Summaries
    # question (it asks for History); it is answered once, the committed navigation ends the
    # search, and the request is reached. Two questions on the first read refuse.
    f = _summaries()
    f.search_query = "keyboard"
    got = _outcome(lambda: _nav(f, "Keybinds", leave_answer="leave_anyway",
                                open_settings=lambda: f._ask("History", None, f._guarded_here())))
    rows.append(("§3.4 a question raised by Open EnviousWispr is answered",
                 (got, [p for p in f.presses if p.startswith("leave:")], f.search_query),
                 (("route", "Keybinds", None, None), ["leave:leave_anyway"], "")))
    f = _summaries()
    f.search_query, f.duplicate_reads = "keyboard", 1
    got = _outcome(lambda: _nav(f, "Keybinds", leave_answer="leave_anyway",
                                open_settings=lambda: f._ask("History", None, f._guarded_here())))
    rows.append(("§3.4 X two questions after Open EnviousWispr refuse",
                 (got, any(p.startswith("leave:") for p in f.presses)),
                 (("refused", "leave questions on screen"), False)))
    # r7: a pending AI Polish question whose title names no place (Apple Intelligence), toward a
    # page with a remembered tab; the request is another tab of that page. Never predicted.
    f = _on_ai_polish("actionable")
    f.card, f.leave_title, f.app_tab = "card", "Apple Intelligence is turned off", "Privacy"
    _pending(f, "App Settings")
    rows.append(("§3.4 P1 r7: pending card, request another tab of its destination",
                 _outcome(lambda: _nav(f, "App Settings", "Appearance", leave_answer="leave_anyway")),
                 ("route", "App Settings", "Appearance", "Appearance")))
    # P2: the request is the guarded place itself; a stay is then the route.
    for name, answer in ANSWERS:
        f = _pending(_summaries(), "History")
        want = {"leave_anyway": ("route", "EnviousMeet", "Summaries", "Summaries"),
                "finish_setup": ("route", "EnviousMeet", "Summaries", "Summaries"),
                None: required_meet}[answer]
        rows.append((f"§3.4 P2 pending Summaries question, request Summaries, {name}",
                     _outcome(lambda: _nav(f, "EnviousMeet", "Summaries", leave_answer=answer)),
                     want))
    f = _pending(_summaries(), "History")
    rows.append(("§3.4 P2 page-only EnviousMeet: a stay keeps Summaries shown",
                 _outcome(lambda: _nav(f, "EnviousMeet", leave_answer="finish_setup")),
                 ("route", "EnviousMeet", None, "Summaries")))
    f = _on_ai_polish("actionable")
    f.card = "card"
    _pending(f, "History")
    rows.append(("§3.4 P2 pending AI Polish question, request AI Polish, staying",
                 _outcome(lambda: _nav(f, "AI Polish", leave_answer="finish_setup")),
                 ("route", "AI Polish", None, None)))
    # Review r1: an older build's question sheet BESIDE a readable sidebar is still checked
    # first, so an already-selected request never reports success with the question open.
    f = _pending(_summaries(card=None), "History")
    rows.append(("§3.4 P0 a pending sheet beside the sidebar is checked before the route",
                 (_outcome(lambda: _nav(f, "EnviousMeet", "Summaries")), f.presses),
                 (("refused", "does not say which setup"), [])))
    # Review r1: after a leaving answer, an unreadable sidebar is never proof of departure.
    f = _pending(_summaries(), "History")
    f.answer_keeps_place, f.blank_sidebar_reads = True, 2
    got = _outcome(lambda: _nav(f, "Keybinds", leave_answer="leave_anyway"))
    rows.append(("§3.4 P1 an unreadable sidebar after Leave anyway does not count as left",
                 (got[0], f.presses), ("refused", ["leave:leave_anyway"])))
    # Review r1: the app retargeted the pending card to the guarded place itself.
    f = _on_ai_polish("actionable")
    f.card = "card"
    _pending(f, "AI Polish")
    rows.append(("§3.4 P2 a card retargeted to AI Polish: Leave anyway reaches AI Polish",
                 _outcome(lambda: _nav(f, "AI Polish", leave_answer="leave_anyway")),
                 ("route", "AI Polish", None, None)))
    # Review r4: a question appearing between the first look and the sidebar read is answered,
    # never opened over (Open EnviousWispr would replace its pending destination).
    f = _summaries()
    f.ask_at_read = 2
    opened = []
    got = _outcome(lambda: _nav(f, "Keybinds", leave_answer="leave_anyway",
                                open_settings=lambda: opened.append(True)))
    rows.append(("§3.4 P1 a question appearing before the sidebar read is answered, not opened over",
                 (got, opened), (("route", "Keybinds", None, None), [])))
    # Review r4: a question closed by the person before the press is never reported answered.
    f = _pending(_summaries(), "History")
    f.search_query, f.dismiss_at_read = "keyboard", 2
    got = _outcome(lambda: _nav(f, "Keybinds", leave_answer="finish_setup"))
    rows.append(("§3.4 P1 a question closed before the press is not reported as answered",
                 (got[0], "not observable" in str(got[1]), [p for p in f.presses if "leave:" in p]),
                 ("refused", False, [])))
    # Matrix G1: an older build's sheet appearing beside a readable sidebar between the first
    # look and the sidebar read is seen, never left on screen behind a success.
    f = _summaries(card=None)
    f.ask_at_read = 2
    rows.append(("§3.4 P0 a sheet appearing beside the sidebar after the first look refuses",
                 _outcome(lambda: _nav(f, "EnviousMeet", "Summaries")),
                 ("refused", "does not say which setup")))
    # Matrix G3: after an answer the sidebar comes back over several reads; it is waited for.
    f = _pending(_summaries(), "History")
    f.flicker_sidebar_reads = 8
    rows.append(("§3.4 P1 the sidebar coming back slowly after an answer is waited for",
                 _outcome(lambda: _nav(f, "Keybinds", leave_answer="leave_anyway")),
                 ("route", "Keybinds", None, None)))
    # Matrix G2: a question beside a landed page after an unguarded press is still refused,
    # and two questions on the first look after a press are never narrowed to one later.
    f = FakeSettings()
    f.leave_question, f.card_on_any_press, f.card_and_land = "actionable", True, True
    rows.append(("§3.4 O4 a question beside the landed page after an unguarded press refuses",
                 (_outcome(lambda: _nav(f, "Keybinds", leave_answer="leave_anyway")),
                  any(p.startswith("leave:") for p in f.presses)),
                 (("refused", "left no guarded place"), False)))
    f = _summaries()
    f.duplicate_reads = 1
    rows.append(("§3.4 X two questions on the first look after a press refuse",
                 (_outcome(lambda: _nav(f, "History", leave_answer="leave_anyway")),
                  any(p.startswith("leave:") for p in f.presses)),
                 (("refused", "leave questions on screen"), False)))
    # Gate r1: a card that stops naming its place between first look and the press is a
    # changed question, never answered.
    f = _pending(_summaries(), "History")
    f.drop_suffix_at_read = 2
    got = _outcome(lambda: _nav(f, "Keybinds", leave_answer="leave_anyway"))
    rows.append(("§3.4 a card whose place changed before the press is not answered",
                 (got[0], "changed before it was answered" in str(got[1]), f.presses),
                 ("refused", True, [])))
    # P0: a pending card that does not name its place (a Dev build older than #4333); refused
    # before the answer is consulted.
    f = _pending(_summaries(card="plain"), "History")
    rows.append(("§3.4 P0 unsuffixed pending card",
                 (_outcome(lambda: _nav(f, "Keybinds", leave_answer="leave_anyway")), f.presses),
                 (("refused", "does not say which setup"), [])))
    # One answer per call: after P1's answer, a second question from the follow-up press
    # (AI Polish's answer lands on EnviousMeet > Summaries, also unfinished) is not answered.
    f = _on_ai_polish("actionable")
    f.card, f.meet_tab, f.guards = "card", "Summaries", {"dictation", "meetingSummary"}
    _pending(f, "EnviousMeet")
    rows.append(("§3.4 leave_answer is used once per call",
                 (_outcome(lambda: _nav(f, "EnviousMeet", "General", leave_answer="leave_anyway")),
                  [p for p in f.presses if p.startswith("leave:")]),
                 (("required", "meetingSummary", True), ["leave:leave_anyway"])))
    # X: two cards on screen refuse.
    f = _summaries()
    f.duplicate_question = True
    rows.append(("§3.4 X two Summaries questions refuse",
                 (_outcome(lambda: _nav(f, "History", leave_answer="leave_anyway")),
                  any(p.startswith("leave:") for p in f.presses)),
                 (("refused", "leave questions on screen"), False)))
    return rows


if __name__ == "__main__":
    raise SystemExit(sn._self_test())
