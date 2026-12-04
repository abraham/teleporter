import Foundation

public enum JSONMergePatchError: Error, Equatable, Sendable {
    case invalidJSON(String)
}

/// Exact RFC 7396 JSON Merge Patch implementation used for F-Droid Index v2 incremental diffs.
public enum JSONMergePatch {
    public static func apply(target targetData: Data, patch patchData: Data) throws -> Data {
        let targetObj: Any
        do {
            targetObj = try JSONSerialization.jsonObject(with: targetData, options: [.fragmentsAllowed])
        } catch {
            throw JSONMergePatchError.invalidJSON("Target JSON decode failed: \(error.localizedDescription)")
        }

        let patchObj: Any
        do {
            patchObj = try JSONSerialization.jsonObject(with: patchData, options: [.fragmentsAllowed])
        } catch {
            throw JSONMergePatchError.invalidJSON("Patch JSON decode failed: \(error.localizedDescription)")
        }

        let merged = merge(target: targetObj, patch: patchObj)
        guard JSONSerialization.isValidJSONObject(merged) else {
            throw JSONMergePatchError.invalidJSON("Merged value is not a valid top-level JSON object or array")
        }
        return try JSONSerialization.data(withJSONObject: merged, options: [.sortedKeys])
    }

    public static func merge(target: Any, patch: Any) -> Any {
        guard let patchDict = patch as? [String: Any] else {
            return patch
        }

        var result = (target as? [String: Any]) ?? [:]
        for (key, value) in patchDict {
            if value is NSNull {
                result.removeValue(forKey: key)
            } else if let existing = result[key] {
                result[key] = merge(target: existing, patch: value)
            } else {
                result[key] = merge(target: [String: Any](), patch: value)
            }
        }
        return result
    }
}
