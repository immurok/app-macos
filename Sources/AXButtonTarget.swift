import ApplicationServices
import Foundation
import AuthInjectionKit

enum AXButtonTarget {
    static func attribute(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, key as CFString, &value) == .success else { return nil }
        return value
    }

    static func text(_ node: AXUIElement, _ key: String) -> String? {
        guard let value = attribute(node, key) as? String,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    static func scope(of node: AXUIElement) -> AXUIElement? {
        var current = node
        for _ in 0..<32 {
            guard let role = text(current, kAXRoleAttribute) else { return nil }
            if isBoundary(role) { return current }
            guard let parent = attribute(current, kAXParentAttribute),
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
            current = parent as! AXUIElement
        }
        return nil
    }

    private static func isBoundary(_ role: String) -> Bool {
        role == "AXWindow" || role == "AXSheet" || role == "AXWebArea"
    }

    static func supportsPress(_ node: AXUIElement) -> Bool {
        var actions: CFArray?
        return AXUIElementCopyActionNames(node, &actions) == .success &&
            (actions as? [String])?.contains(kAXPressAction) == true
    }

    static func describe(_ node: AXUIElement, role: String) -> ButtonTarget? {
        let target = ButtonTarget(role: role, identifier: text(node, kAXIdentifierAttribute),
                                  label: text(node, kAXTitleAttribute) ?? text(node, kAXDescriptionAttribute))
        return target.isValid ? target : nil
    }

    /// Require a complete scan and a unique match. Disabled buttons may enable after filling.
    static func resolve(_ target: ButtonTarget, in root: AXUIElement, field: AXUIElement?,
                        fieldID: String?) -> AXUIElement? {
        var pid: pid_t = 0
        guard target.isValid, AXUIElementGetPid(root, &pid) == .success else { return nil }
        var stack = [root]
        var found: AXUIElement?
        var foundField = false
        var count = 0
        let deadline = CFAbsoluteTimeGetCurrent() + AXAppProbe.scanTimeBudget
        while let node = stack.popLast() {
            count += 1
            guard count <= 1024, CFAbsoluteTimeGetCurrent() < deadline else { return nil }
            let snapshot = AXNode.snapshot(node)
            guard let role = snapshot.role else { return nil }
            if isBoundary(role) && !CFEqual(root, node) { continue }
            if snapshot.isSecureField {
                if let field, !CFEqual(field, node) { continue }
                if let fieldID, text(node, kAXIdentifierAttribute) != fieldID { continue }
                guard !foundField else { return nil }
                foundField = true
                continue
            }
            if role == target.role, describe(node, role: role) == target, supportsPress(node) {
                var owner: pid_t = 0
                guard found == nil, AXUIElementGetPid(node, &owner) == .success, owner == pid,
                      let scope = scope(of: node), CFEqual(scope, root) else { return nil }
                found = node
            }
            stack.append(contentsOf: snapshot.children)
        }
        guard foundField, CFAbsoluteTimeGetCurrent() < deadline else { return nil }
        return found
    }
}
