import XCTest
@testable import MemtimeHelper

/// In-memory `AXNode` for exercising the title walk without a live app.
/// `parent` is weak (to avoid retain cycles with the strong `children`), so a
/// test MUST keep a strong reference to the tree root for the duration of the
/// assertion — `withExtendedLifetime(root)` below does that.
private final class FakeAXNode: AXNode {
    var role: String?
    var title: String?
    var desc: String?
    private(set) var children: [AXNode] = []
    private weak var parentNode: FakeAXNode?
    var parent: AXNode? { parentNode }

    init(role: String? = nil, title: String? = nil, desc: String? = nil) {
        self.role = role
        self.title = title
        self.desc = desc
    }

    @discardableResult
    func adding(_ kids: FakeAXNode...) -> FakeAXNode {
        for kid in kids {
            kid.parentNode = self
            children.append(kid)
        }
        return self
    }
}

final class ClaudeTitleTests: XCTestCase {

    /// Claude 2.19675.0 (Oct 2026) pane header. The "Session actions" popup is
    /// gone, and the title button has no `title` attribute. The title is in
    /// its `desc`, as "{title}, rename session".
    private func makeV2Header(renameDesc: String) -> (root: FakeAXNode, rename: FakeAXNode, moreOptions: FakeAXNode) {
        let rename = FakeAXNode(role: "AXButton", desc: renameDesc)
        let moreOptions = FakeAXNode(role: "AXPopUpButton", desc: "More options for Fix title extraction")
        let root = FakeAXNode(role: "AXGroup").adding(
            FakeAXNode(role: "AXGroup").adding(
                FakeAXNode(role: "AXCheckBox", desc: "Remote Control"),
                rename,
                moreOptions,
                FakeAXNode(role: "AXPopUpButton", title: "MemtimeHelper")
            ),
            FakeAXNode(role: "AXGroup").adding(
                FakeAXNode(role: "AXCheckBox", desc: "Terminal"),
                FakeAXNode(role: "AXCheckBox", desc: "Changes"),
                FakeAXNode(role: "AXCheckBox", desc: "Browser"),
                FakeAXNode(role: "AXPopUpButton", desc: "View options"),
                FakeAXNode(role: "AXButton", desc: "Close split view")
            )
        )
        return (root, rename, moreOptions)
    }

    func test_isAnchor_acceptsRenameSessionButton_v2Layout() {
        let header = makeV2Header(renameDesc: "Fix title extraction, rename session")
        withExtendedLifetime(header.root) {
            XCTAssertTrue(ClaudeTitle.isAnchor(header.rename))
        }
    }

    func test_extract_v2Layout_titleFromRenameSessionButtonDesc() {
        let header = makeV2Header(renameDesc: "Fix title extraction, rename session")
        withExtendedLifetime(header.root) {
            XCTAssertEqual(ClaudeTitle.extract(fromAnchor: header.rename), "Fix title extraction")
        }
    }

    /// A rename button with an empty title must not produce an empty title.
    /// WorkspaceObserver writes every non-nil result to Memtime.
    func test_extract_v2Layout_returnsNil_whenTitleIsEmpty() {
        let header = makeV2Header(renameDesc: ", rename session")
        withExtendedLifetime(header.root) {
            XCTAssertNil(ClaudeTitle.extract(fromAnchor: header.rename))
        }
    }

    /// Older Claude versions anchor on the "Session actions" popup. Keep
    /// accepting it so an older Claude still works.
    func test_isAnchor_acceptsLegacySessionActionsPopup() {
        XCTAssertTrue(ClaudeTitle.isAnchor(FakeAXNode(role: "AXPopUpButton", desc: "Session actions")))
    }

    /// The sidebar has one "More options for {title}" popup and one status-
    /// prefixed button per session. Neither may anchor a pane, or the monitor
    /// reports a sidebar row instead of the open conversation.
    func test_isAnchor_rejectsSidebarRowsAndPaneMoreOptions() {
        let header = makeV2Header(renameDesc: "Fix title extraction, rename session")
        withExtendedLifetime(header.root) {
            XCTAssertFalse(ClaudeTitle.isAnchor(header.moreOptions))
            XCTAssertFalse(ClaudeTitle.isAnchor(FakeAXNode(role: "AXButton", title: "Idle Fix title extraction")))
            XCTAssertFalse(ClaudeTitle.isAnchor(FakeAXNode(role: "AXButton", desc: "Close split view")))
        }
    }

    /// Claude 1.14271.0 (Jun 2026): the header splits into two sibling groups —
    /// the title button is no longer a sibling of the "Session actions" popup.
    /// This is the layout that broke real title tracking on 2026-06-18.
    func test_extract_newLayout_titleInSiblingGroup() {
        let sessionActions = FakeAXNode(role: "AXPopUpButton", desc: "Session actions")
        let root = FakeAXNode(role: "AXGroup").adding(
            FakeAXNode(role: "AXGroup").adding(
                FakeAXNode(role: "AXButton", title: "Claude entry attribution loss"),
                FakeAXNode(role: "AXCheckBox", desc: "Remote Control"),
                FakeAXNode(role: "AXPopUpButton", title: "MemtimeHelper")
            ),
            FakeAXNode(role: "AXGroup").adding(
                FakeAXNode(role: "AXCheckBox", desc: "Terminal"),
                FakeAXNode(role: "AXCheckBox", desc: "Diff"),
                FakeAXNode(role: "AXCheckBox", desc: "Preview"),
                sessionActions
            )
        )

        withExtendedLifetime(root) {
            XCTAssertEqual(ClaudeTitle.extract(fromAnchor: sessionActions), "Claude entry attribution loss")
        }
    }

    /// ≤ Apr 2026: title was a direct sibling of the popup. The walk must stay
    /// backward-compatible so an older Claude keeps working.
    func test_extract_oldLayout_titleIsDirectSibling() {
        let sessionActions = FakeAXNode(role: "AXPopUpButton", desc: "Session actions")
        let root = FakeAXNode(role: "AXGroup").adding(
            FakeAXNode(role: "AXPopUpButton", title: "pattern-marketing-automation"),
            FakeAXNode(role: "AXButton", title: "Continue CRM migration to Attio platform"),
            sessionActions
        )

        withExtendedLifetime(root) {
            XCTAssertEqual(ClaudeTitle.extract(fromAnchor: sessionActions),
                           "Continue CRM migration to Attio platform")
        }
    }

    /// A pane with no titled button near the anchor (e.g. launcher home) must
    /// return nil — never a stray button or a false positive.
    func test_extract_returnsNil_whenNoTitledButtonInHeader() {
        let sessionActions = FakeAXNode(role: "AXPopUpButton", desc: "Session actions")
        let root = FakeAXNode(role: "AXGroup").adding(
            FakeAXNode(role: "AXCheckBox", desc: "Terminal"),
            sessionActions
        )

        withExtendedLifetime(root) {
            XCTAssertNil(ClaudeTitle.extract(fromAnchor: sessionActions))
        }
    }

    /// The depth bounds must keep the walk inside the header: a button buried
    /// far below the anchor's ancestry (chat content) must not be picked up.
    func test_extract_doesNotReachDeepButtonsOutsideHeader() {
        var deepChain = FakeAXNode(role: "AXGroup").adding(
            FakeAXNode(role: "AXButton", title: "Copy message")
        )
        for _ in 0..<8 {
            deepChain = FakeAXNode(role: "AXGroup").adding(deepChain)
        }
        let sessionActions = FakeAXNode(role: "AXPopUpButton", desc: "Session actions")
        let root = FakeAXNode(role: "AXGroup").adding(
            FakeAXNode(role: "AXGroup").adding(sessionActions),
            deepChain
        )

        withExtendedLifetime(root) {
            XCTAssertNil(ClaudeTitle.extract(fromAnchor: sessionActions))
        }
    }

    /// Claude 5.1231.2 (dumped 2026-11-12) pane header. The rename button is
    /// gone. The header is an `AXToolbar` "Session tools", and the title is an
    /// `AXHeading` in its first group.
    private func makeV5Header(heading: String) -> (root: FakeAXNode, toolbar: FakeAXNode) {
        let toolbar = FakeAXNode(role: "AXToolbar", title: "Session tools", desc: "Session tools").adding(
            FakeAXNode(role: "AXGroup").adding(
                FakeAXNode(role: "AXHeading", title: heading, desc: heading),
                FakeAXNode(role: "AXPopUpButton", title: "More options for \(heading)",
                           desc: "More options for \(heading)")
            ),
            FakeAXNode(role: "AXGroup").adding(
                FakeAXNode(role: "AXCheckBox", title: "Session rail", desc: "Session rail"),
                FakeAXNode(role: "AXCheckBox", title: "Terminal", desc: "Terminal"),
                FakeAXNode(role: "AXPopUpButton", title: "View options", desc: "View options")
            )
        )
        let root = FakeAXNode(role: "AXGroup").adding(toolbar)
        return (root, toolbar)
    }

    func test_isAnchor_acceptsSessionToolsToolbar_v5Layout() {
        let header = makeV5Header(heading: "COS: Timesheet Helper")
        withExtendedLifetime(header.root) {
            XCTAssertTrue(ClaudeTitle.isAnchor(header.toolbar))
        }
    }

    func test_extract_v5Layout_titleFromHeadingInSessionTools() {
        let header = makeV5Header(heading: "COS: Timesheet Helper")
        withExtendedLifetime(header.root) {
            XCTAssertEqual(ClaudeTitle.extract(fromAnchor: header.toolbar), "COS: Timesheet Helper")
        }
    }

    /// WorkspaceObserver writes every non-nil result, so an empty heading
    /// must read as nil.
    func test_extract_v5Layout_returnsNil_whenHeadingIsEmpty() {
        let header = makeV5Header(heading: "")
        withExtendedLifetime(header.root) {
            XCTAssertNil(ClaudeTitle.extract(fromAnchor: header.toolbar))
        }
    }

    /// The sidebar has headings too ("Pinned", one per project group). They
    /// sit outside any "Session tools" toolbar, so they must never anchor.
    func test_isAnchor_rejectsSidebarHeadingsAndOtherToolbars() {
        XCTAssertFalse(ClaudeTitle.isAnchor(FakeAXNode(role: "AXHeading", title: "Pinned")))
        XCTAssertFalse(ClaudeTitle.isAnchor(FakeAXNode(role: "AXToolbar", title: "Formatting")))
    }

    // MARK: - Chat and Cowork (Claude 5, Nov 2026)

    /// Chat and Cowork conversations have no "Session tools" toolbar. The
    /// header is a "Page tools" toolbar whose button desc is
    /// "{title}, rename chat" (AX dumps of 2026-11-25).
    func test_isAnchor_acceptsRenameChatButton() {
        XCTAssertTrue(ClaudeTitle.isAnchor(
            FakeAXNode(role: "AXButton", desc: "Test for Timesheet Helper, rename chat")))
    }

    func test_extract_titleFromRenameChatButtonDesc() {
        let button = FakeAXNode(role: "AXButton", desc: "Test for Timesheet Helper, rename chat")
        XCTAssertEqual(ClaudeTitle.extract(fromAnchor: button), "Test for Timesheet Helper")
    }

    func test_extract_returnsNil_whenRenameChatTitleIsEmpty() {
        XCTAssertNil(ClaudeTitle.extract(fromAnchor: FakeAXNode(role: "AXButton", desc: ", rename chat")))
    }

    // MARK: - Thread panes (Claude 19.39161.4, Dec 2026)

    /// A conversation opened from a project page (AX dump of 2026-12-20). The
    /// project page is the "Primary pane"; the conversation is a sibling
    /// region titled "{title}" with two "{title} controls" toolbars. Only the
    /// second holds the `AXHeading`. No button carries ", rename chat".
    private func makeThreadPane(title: String) -> (root: FakeAXNode, tabsToolbar: FakeAXNode, headerToolbar: FakeAXNode) {
        let tabsToolbar = FakeAXNode(role: "AXToolbar", title: "\(title) controls", desc: "\(title) controls").adding(
            FakeAXNode(role: "AXGroup").adding(FakeAXNode(role: "AXGroup").adding(
                FakeAXNode(role: "AXTabGroup", title: "Pane tabs", desc: "Pane tabs"))),
            FakeAXNode(role: "AXGroup").adding(FakeAXNode(role: "AXGroup").adding(
                FakeAXNode(role: "AXPopUpButton", title: "Expand", desc: "Expand"))))
        let headerToolbar = FakeAXNode(role: "AXToolbar", title: "\(title) controls", desc: "\(title) controls").adding(
            FakeAXNode(role: "AXButton", title: "Back", desc: "Back"),
            FakeAXNode(role: "AXPopUpButton", title: "Connected", desc: "Connected"),
            FakeAXNode(role: "AXHeading", title: title).adding(FakeAXNode(role: "AXButton", title: title)),
            FakeAXNode(role: "AXGroup").adding(FakeAXNode(role: "AXGroup").adding(
                FakeAXNode(role: "AXPopUpButton", title: "More options", desc: "More options"))))
        let primary = FakeAXNode(role: "AXGroup", title: "Primary pane", desc: "Primary pane").adding(
            FakeAXNode(role: "AXToolbar", title: "Page tools", desc: "Page tools").adding(
                FakeAXNode(role: "AXHeading", title: "Pattern", desc: "Pattern").adding(
                    FakeAXNode(role: "AXButton", title: "Pattern, rename project",
                               desc: "Pattern, rename project"))))
        let thread = FakeAXNode(role: "AXGroup", title: title, desc: title).adding(
            FakeAXNode(role: "AXGroup").adding(tabsToolbar, FakeAXNode(role: "AXButton", title: "Move Thread")),
            headerToolbar)
        let root = FakeAXNode(role: "AXGroup").adding(primary, thread)
        return (root, tabsToolbar, headerToolbar)
    }

    func test_isAnchor_acceptsThreadHeaderToolbar() {
        let pane = makeThreadPane(title: "Fix Timesheet Helper missing Claude titles")
        withExtendedLifetime(pane.root) {
            XCTAssertTrue(ClaudeTitle.isAnchor(pane.headerToolbar))
        }
    }

    func test_extract_titleFromThreadHeaderToolbar() {
        let pane = makeThreadPane(title: "Fix Timesheet Helper missing Claude titles")
        withExtendedLifetime(pane.root) {
            XCTAssertEqual(ClaudeTitle.extract(fromAnchor: pane.headerToolbar),
                           "Fix Timesheet Helper missing Claude titles")
        }
    }

    /// The pane's other "{title} controls" toolbar holds tabs, not the
    /// heading. It must not anchor, or one pane counts as two.
    func test_isAnchor_rejectsThreadTabsToolbar() {
        let pane = makeThreadPane(title: "Fix Timesheet Helper missing Claude titles")
        withExtendedLifetime(pane.root) {
            XCTAssertFalse(ClaudeTitle.isAnchor(pane.tabsToolbar))
        }
    }

    /// The project's "rename project" button names the project, never the
    /// conversation, so it must not anchor.
    func test_isAnchor_rejectsRenameProjectButton() {
        XCTAssertFalse(ClaudeTitle.isAnchor(
            FakeAXNode(role: "AXButton", title: "Pattern, rename project", desc: "Pattern, rename project")))
    }

    /// An artifact panel also has a "{artifact} controls" toolbar with a
    /// heading, but its region is "Artifact panel: {artifact}" (dump of
    /// 2026-11-25). The artifact name is not the conversation.
    func test_isAnchor_rejectsArtifactPanelToolbar() {
        let toolbar = FakeAXNode(role: "AXToolbar", title: "Work Journal controls", desc: "Work Journal controls")
            .adding(FakeAXNode(role: "AXGroup").adding(FakeAXNode(role: "AXHeading", title: "Work Journal")))
        let root = FakeAXNode(role: "AXGroup", title: "Artifact panel: Work Journal").adding(
            FakeAXNode(role: "AXGroup").adding(FakeAXNode(role: "AXGroup").adding(toolbar)))
        withExtendedLifetime(root) {
            XCTAssertFalse(ClaudeTitle.isAnchor(toolbar))
        }
    }

    /// Thread header in the Browser dialog (AX dump of 2026-12-22, same
    /// Claude version). The toolbar names the conversation in a popup, not a
    /// heading, and the region "{title}" is the toolbar's sibling.
    private func makeBrowserThreadHeader(title: String) -> (root: FakeAXNode, toolbar: FakeAXNode) {
        let toolbar = FakeAXNode(role: "AXToolbar", title: "\(title) controls", desc: "\(title) controls").adding(
            FakeAXNode(role: "AXGroup"),
            FakeAXNode(role: "AXGroup"),
            FakeAXNode(role: "AXPopUpButton", title: title).adding(
                FakeAXNode(role: "AXGroup").adding(FakeAXNode(role: "AXStaticText", title: title))),
            FakeAXNode(role: "AXGroup").adding(
                FakeAXNode(role: "AXPopUpButton", title: "More options", desc: "More options"),
                FakeAXNode(role: "AXButton", title: "Close", desc: "Close")))
        let root = FakeAXNode(role: "AXGroup", title: "Browser", desc: "Browser").adding(
            FakeAXNode(role: "AXGroup").adding(
                toolbar,
                FakeAXNode(role: "AXGroup", title: title).adding(
                    FakeAXNode(role: "AXGroup", title: "Thread messages"))))
        return (root, toolbar)
    }

    func test_extract_titleFromThreadToolbarInBrowserDialog() {
        let header = makeBrowserThreadHeader(title: "Fix Timesheet Helper missing Claude titles")
        withExtendedLifetime(header.root) {
            XCTAssertTrue(ClaudeTitle.isAnchor(header.toolbar))
            XCTAssertEqual(ClaudeTitle.extract(fromAnchor: header.toolbar),
                           "Fix Timesheet Helper missing Claude titles")
        }
    }

    /// Without a region named for it, a "{title} controls" toolbar is not a
    /// thread header, even when it holds a popup with that title.
    func test_isAnchor_rejectsControlsToolbarWithoutMatchingRegion() {
        let toolbar = FakeAXNode(role: "AXToolbar", desc: "Work Journal controls").adding(
            FakeAXNode(role: "AXPopUpButton", title: "Work Journal"))
        let root = FakeAXNode(role: "AXGroup", title: "Artifact panel: Work Journal").adding(
            FakeAXNode(role: "AXGroup").adding(toolbar, FakeAXNode(role: "AXWebArea", title: "Work Journal")))
        withExtendedLifetime(root) {
            XCTAssertFalse(ClaudeTitle.isAnchor(toolbar))
        }
    }

    // MARK: - Page title fallback

    /// The window holds two web areas: an untitled one for the sidebar and a
    /// titled one, "{conversation} - Claude", for the page. The depth matches
    /// the 2026-11-25 dumps: the titled web area is 7 levels below the window.
    private func makeWindow(pageTitle: String?, artifactTitle: String? = nil) -> FakeAXNode {
        let page = FakeAXNode(role: "AXWebArea", title: pageTitle)
        if let artifactTitle {
            page.adding(FakeAXNode(role: "AXGroup").adding(
                FakeAXNode(role: "AXWebArea", title: artifactTitle)))
        }
        return FakeAXNode(role: "AXWindow", title: "Claude").adding(
            FakeAXNode(role: "AXGroup", title: "Claude").adding(
                FakeAXNode(role: "AXGroup").adding(
                    FakeAXNode(role: "AXGroup").adding(
                        FakeAXNode(role: "AXGroup").adding(
                            FakeAXNode(role: "AXGroup").adding(
                                FakeAXNode(role: "AXGroup").adding(
                                    FakeAXNode(role: "AXScrollArea").adding(
                                        FakeAXNode(role: "AXWebArea")))),
                            FakeAXNode(role: "AXGroup").adding(
                                FakeAXNode(role: "AXGroup").adding(
                                    FakeAXNode(role: "AXScrollArea").adding(page))))))))
    }

    func test_pageTitle_stripsTheClaudeSuffix() {
        let window = makeWindow(pageTitle: "Test for Timesheet Helper - Claude")
        XCTAssertEqual(ClaudeTitle.pageTitle(inWindow: window), "Test for Timesheet Helper")
    }

    func test_pageTitle_stripsTheClaudeCodeSuffix() {
        let window = makeWindow(pageTitle: "State of the industry report - AB#26449 - Claude Code")
        XCTAssertEqual(ClaudeTitle.pageTitle(inWindow: window), "State of the industry report - AB#26449")
    }

    /// An artifact page keeps its conversation's page title. The artifact's
    /// own web area ("Work Journal") has no suffix and must not win.
    func test_pageTitle_ignoresAnArtifactWebAreaInsideThePage() {
        let window = makeWindow(pageTitle: "Review Paradiv and Agent Desktop - Claude",
                                artifactTitle: "Work Journal")
        XCTAssertEqual(ClaudeTitle.pageTitle(inWindow: window), "Review Paradiv and Agent Desktop")
    }

    /// Views that name no conversation must read as nil, so the window title
    /// applies and the time stays visibly unattributed.
    func test_pageTitle_returnsNil_forViewsThatNameNoConversation() {
        for title in ["Claude", "Settings - Claude", "New chat - Claude", "New task - Claude",
                      " - Claude", "Claude Code"] {
            XCTAssertNil(ClaudeTitle.pageTitle(inWindow: makeWindow(pageTitle: title)), title)
        }
    }

    func test_pageTitle_returnsNil_withoutATitledWebArea() {
        XCTAssertNil(ClaudeTitle.pageTitle(inWindow: makeWindow(pageTitle: nil)))
    }

    /// The search is depth-bounded so it never reads web areas deep inside
    /// the conversation content.
    func test_pageTitle_returnsNil_whenTheWebAreaIsTooDeep() {
        var node = FakeAXNode(role: "AXWebArea", title: "Deep page - Claude")
        let deep = node
        for _ in 0..<12 { node = FakeAXNode(role: "AXGroup").adding(node) }
        withExtendedLifetime(deep) {
            XCTAssertNil(ClaudeTitle.pageTitle(inWindow: node))
        }
    }

    /// A project page with no thread open names the project in its page
    /// title ("{project} - Claude Code"). That is not a conversation, so it
    /// reads as nil.
    func test_pageTitle_returnsNil_onAProjectPage() {
        let window = makeWindow(pageTitle: "Pattern - Claude Code")
        let header = FakeAXNode(role: "AXToolbar", title: "Page tools").adding(
            FakeAXNode(role: "AXHeading", title: "Pattern").adding(
                FakeAXNode(role: "AXButton", title: "Pattern, rename project", desc: "Pattern, rename project")))
        window.adding(header)
        XCTAssertNil(ClaudeTitle.pageTitle(inWindow: window))
    }
}
