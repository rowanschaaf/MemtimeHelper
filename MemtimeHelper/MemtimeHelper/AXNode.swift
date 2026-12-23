import ApplicationServices

/// Minimal abstraction over the Accessibility attributes the Claude title walk
/// needs. Live code uses `AXElementNode` (backed by a real `AXUIElement`);
/// tests use an in-memory fake so the walk can be exercised without a running
/// app. Keep this surface as small as the walk requires.
protocol AXNode {
    var role: String? { get }
    var title: String? { get }
    var desc: String? { get }
    var children: [AXNode] { get }
    var parent: AXNode? { get }
}

/// `AXNode` backed by a real `AXUIElement`.
struct AXElementNode: AXNode {
    let element: AXUIElement

    var role: String? { attr(kAXRoleAttribute as String) }
    var title: String? { attr(kAXTitleAttribute as String) }
    var desc: String? { attr(kAXDescriptionAttribute as String) }

    var children: [AXNode] {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &ref) == .success,
              let kids = ref as? [AXUIElement] else { return [] }
        return kids.map { AXElementNode(element: $0) }
    }

    var parent: AXNode? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &ref) == .success,
              ref != nil else { return nil }
        return AXElementNode(element: (ref as! AXUIElement))  // swiftlint:disable:this force_cast
    }

    private func attr(_ a: String) -> String? {
        var r: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, a as CFString, &r) == .success else { return nil }
        return r as? String
    }
}

/// Finds the anchor of each Claude conversation pane and extracts the
/// conversation title from it.
///
/// The anchor and the title location have changed across Claude versions:
///
///   - ≤ Apr 2026: anchor is `AXPopUpButton desc="Session actions"`. The title
///     is a titled `AXButton`, a direct sibling of the anchor.
///   - Jun 2026 (1.14271.0): same anchor. The title button moved into a
///     *sibling* group one level up: [title, toggles…, project popup] and
///     [Terminal, Diff, Preview, Session actions].
///   - Oct 2026 (2.19675.0): "Session actions" is gone. The title button has
///     no `title`; its `desc` is "{title}, rename session". That button is
///     the anchor, and the title comes from its own `desc`.
///   - Nov 2026 (5.1231.2): the rename button is gone. The header is an
///     `AXToolbar desc="Session tools"`; that toolbar is the anchor, and the
///     title is the first `AXHeading` inside it.
///   - Chat and Cowork (Claude 5): the header is an `AXToolbar desc="Page
///     tools"`, and its button desc is "{title}, rename chat". That button is
///     the anchor.
///   - Dec 2026 (19.39161.4): a conversation opens as a thread pane in a
///     region titled "{title}". Its header is an `AXToolbar desc="{title}
///     controls"` holding `AXHeading title="{title}"`. That toolbar is the
///     anchor. There is no rename button: the only one left is "{project},
///     rename project", in the project page's "Page tools".
///   - Dec 2026, Browser pane open (dumped 2026-12-22, same version): the
///     thread header moves into the "Browser" dialog. The toolbar holds
///     `AXPopUpButton title="{title}"` instead of a heading, and the region
///     "{title}" is its sibling. The window and page titles are the bare
///     project name.
///
/// Views with no anchor (artifact pages, for example) fall back to
/// `pageTitle(inWindow:)`: the page's web area is titled "{title} - Claude".
///
/// For the "Session actions" anchor, walk up from the anchor and, at each
/// ancestor, search its subtree for the first `AXButton` with a non-empty
/// title. Both climb and descent are depth-bounded so we never wander out of
/// the header into chat content or the sidebar.
///
/// Sidebar rows carry neither anchor. They have status-prefixed titles and
/// "More options for {title}" popups.
enum ClaudeTitle {
    private static let renameSuffixes = [", rename session", ", rename chat"]
    private static let pageSuffixes = [" - Claude Code", " - Claude"]
    /// Page titles that name a view, not a conversation.
    private static let viewTitles: Set<String> = ["Settings", "New chat", "New task"]
    /// The page web area sits 9 levels below the window in the 2026-11-25
    /// dumps. The bound keeps the search out of conversation content.
    private static let pageSearchDepth = 10
    private static let controlsSuffix = " controls"
    private static let renameProjectSuffix = ", rename project"
    /// The project page header sits 27 levels below the window in the
    /// 2026-12-20 dump.
    private static let projectSearchDepth = 30

    static func isAnchor(_ node: AXNode) -> Bool {
        isSessionToolbar(node)
            || threadToolbarTitle(node) != nil
            || isRenameButton(node)
            || (node.role == "AXPopUpButton" && node.desc == "Session actions")
    }

    static func extract(fromAnchor anchor: AXNode, maxClimb: Int = 4, maxDescend: Int = 6) -> String? {
        if isSessionToolbar(anchor) {
            return firstHeadingTitle(in: anchor, maxDepth: 3)
        }
        if let title = threadToolbarTitle(anchor) {
            return title
        }
        if let desc = anchor.desc, anchor.role == "AXButton",
           let suffix = renameSuffixes.first(where: { desc.hasSuffix($0) }) {
            let title = String(desc.dropLast(suffix.count))
            return title.isEmpty ? nil : title
        }

        var node: AXNode? = anchor.parent
        var climb = 0
        while let current = node, climb < maxClimb {
            if let title = firstButtonTitle(in: current, maxDepth: maxDescend) {
                return title
            }
            node = current.parent
            climb += 1
        }
        return nil
    }

    private static func isRenameButton(_ node: AXNode) -> Bool {
        guard node.role == "AXButton", let desc = node.desc else { return false }
        return renameSuffixes.contains { desc.hasSuffix($0) }
    }

    private static func isSessionToolbar(_ node: AXNode) -> Bool {
        node.role == "AXToolbar" && (node.desc == "Session tools" || node.title == "Session tools")
    }

    /// The title named by a thread pane's toolbar, "{title} controls", when
    /// the toolbar holds a title node with that same title and a region
    /// named for it is an ancestor or a sibling.
    ///
    /// - Thread pane beside a project page (2026-12-20): the title node is
    ///   an `AXHeading`, and the region "{title}" is the toolbar's parent.
    ///   The pane's other "{title} controls" toolbar holds only tabs, so it
    ///   never anchors.
    /// - Thread header in the Browser dialog (2026-12-22): the title node is
    ///   an `AXPopUpButton title="{title}"`, with no heading, and the region
    ///   "{title}" is the toolbar's sibling.
    ///
    /// An artifact panel's toolbar ("{artifact} controls") sits in a region
    /// named "Artifact panel: {artifact}", so it never anchors.
    private static func threadToolbarTitle(_ node: AXNode) -> String? {
        guard node.role == "AXToolbar",
              let label = node.desc ?? node.title, label.hasSuffix(controlsSuffix) else { return nil }
        let title = String(label.dropLast(controlsSuffix.count))
        guard !title.isEmpty,
              hasTitleNode(titled: title, in: node, maxDepth: 2),
              hasAncestor(named: title, from: node, maxClimb: 3)
                || hasSiblingRegion(named: title, of: node) else { return nil }
        return title
    }

    private static let titleNodeRoles: Set<String> = ["AXHeading", "AXPopUpButton"]

    private static func hasTitleNode(titled title: String, in node: AXNode, maxDepth: Int) -> Bool {
        if maxDepth < 0 { return false }
        if let role = node.role, titleNodeRoles.contains(role),
           (node.title ?? node.desc) == title { return true }
        return node.children.contains { hasTitleNode(titled: title, in: $0, maxDepth: maxDepth - 1) }
    }

    private static func hasAncestor(named name: String, from node: AXNode, maxClimb: Int) -> Bool {
        var current = node.parent
        var climb = 0
        while let ancestor = current, climb < maxClimb {
            if ancestor.title == name || ancestor.desc == name { return true }
            current = ancestor.parent
            climb += 1
        }
        return false
    }

    /// A sibling `AXGroup` (the region) titled for the conversation. Other
    /// roles, such as a web area named like the artifact, never count.
    private static func hasSiblingRegion(named name: String, of node: AXNode) -> Bool {
        guard let parent = node.parent else { return false }
        return parent.children.contains {
            $0.role == "AXGroup" && ($0.title == name || $0.desc == name)
        }
    }

    /// The conversation named by the page title, "{title} - Claude". Used
    /// when no pane anchor exists. Returns nil for views that name no
    /// conversation, so the time stays visibly unattributed.
    ///
    /// A project page names the project, not a conversation, in both its
    /// page and window titles (19.39161.4). It has a "{project}, rename
    /// project" button, and reads as nil.
    static func pageTitle(inWindow window: AXNode) -> String? {
        if hasRenameProjectButton(in: window, maxDepth: projectSearchDepth) { return nil }
        guard let page = firstSuffixedWebAreaTitle(in: window, maxDepth: pageSearchDepth),
              let suffix = pageSuffixes.first(where: { page.hasSuffix($0) }) else { return nil }
        let title = String(page.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
        return title.isEmpty || viewTitles.contains(title) ? nil : title
    }

    private static func hasRenameProjectButton(in node: AXNode, maxDepth: Int) -> Bool {
        if maxDepth < 0 { return false }
        if node.role == "AXButton",
           (node.desc ?? node.title)?.hasSuffix(renameProjectSuffix) == true { return true }
        return node.children.contains { hasRenameProjectButton(in: $0, maxDepth: maxDepth - 1) }
    }

    private static func firstSuffixedWebAreaTitle(in node: AXNode, maxDepth: Int) -> String? {
        if maxDepth < 0 { return nil }
        if node.role == "AXWebArea", let title = node.title,
           pageSuffixes.contains(where: { title.hasSuffix($0) }) {
            return title
        }
        for child in node.children {
            if let title = firstSuffixedWebAreaTitle(in: child, maxDepth: maxDepth - 1) {
                return title
            }
        }
        return nil
    }

    private static func firstHeadingTitle(in node: AXNode, maxDepth: Int) -> String? {
        if maxDepth < 0 { return nil }
        if node.role == "AXHeading", let title = node.title ?? node.desc, !title.isEmpty {
            return title
        }
        for child in node.children {
            if let title = firstHeadingTitle(in: child, maxDepth: maxDepth - 1) {
                return title
            }
        }
        return nil
    }

    private static func firstButtonTitle(in node: AXNode, maxDepth: Int) -> String? {
        if maxDepth < 0 { return nil }
        if node.role == "AXButton", let title = node.title, !title.isEmpty {
            return title
        }
        for child in node.children {
            if let title = firstButtonTitle(in: child, maxDepth: maxDepth - 1) {
                return title
            }
        }
        return nil
    }
}
