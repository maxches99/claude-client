import Foundation

/// Validates the JSON Schema subset supported by the MCP form editor. Unknown constraints fail closed.
public enum MCPFormValidator {
    public static func validate(_ value: JSONValue, schema: JSONValue, path: String = "$", depth: Int = 0) -> String? {
        guard depth < 32, let fields = schema.object else { return "\(path): unsupported schema" }
        let allowed: Set<String> = ["$schema", "title", "description", "type", "properties", "required", "additionalProperties", "items", "minItems", "maxItems", "uniqueItems", "minLength", "maxLength", "pattern", "format", "minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum", "multipleOf", "enum", "const", "default", "oneOf", "anyOf", "allOf", "enumNames", "readOnly", "writeOnly", "examples"]
        if let unknown = fields.keys.first(where: { !allowed.contains($0) }) { return "\(path): unsupported constraint \(unknown)" }
        if let c = fields["const"], value != c { return "\(path): value does not match the required constant" }
        if let choices = fields["enum"]?.array, !choices.contains(value) { return "\(path): value is not an allowed option" }
        for key in ["allOf", "anyOf", "oneOf"] {
            if let branches = fields[key]?.array {
                let matches = branches.filter { validate(value, schema: $0, path: path, depth: depth + 1) == nil }.count
                if (key == "allOf" && matches != branches.count) || (key == "anyOf" && matches == 0) || (key == "oneOf" && matches != 1) { return "\(path): value does not match \(key)" }
            }
        }
        if let types = fields["type"]?.array {
            guard types.compactMap(\.string).contains(where: { matches(value, type: $0) }) else { return "\(path): incorrect value type" }
        } else if let type = fields["type"]?.string, !matches(value, type: type) { return "\(path): expected \(type)" }
        if let object = value.object {
            let properties = fields["properties"]?.object ?? [:]
            for name in (fields["required"]?.array ?? []).compactMap(\.string) where object[name] == nil { return "\(path).\(name): required" }
            for (key, child) in object {
                if let childSchema = properties[key] ?? (fields["additionalProperties"]?.object == nil ? nil : fields["additionalProperties"]) {
                    if let error = validate(child, schema: childSchema, path: "\(path).\(key)", depth: depth + 1) { return error }
                } else if fields["additionalProperties"]?.bool == false { return "\(path).\(key): unexpected field" }
            }
        }
        if let array = value.array {
            if let min = fields["minItems"]?.int, array.count < min { return "\(path): too few items" }
            if let max = fields["maxItems"]?.int, array.count > max { return "\(path): too many items" }
            if fields["uniqueItems"]?.bool == true && Set(array).count != array.count { return "\(path): items must be unique" }
            if let items = fields["items"] { for (i, child) in array.enumerated() { if let error = validate(child, schema: items, path: "\(path)[\(i)]", depth: depth + 1) { return error } } }
        }
        if let text = value.string {
            if let min = fields["minLength"]?.int, text.count < min { return "\(path): text is too short" }
            if let max = fields["maxLength"]?.int, text.count > max { return "\(path): text is too long" }
            if let pattern = fields["pattern"]?.string, text.range(of: pattern, options: .regularExpression) == nil { return "\(path): text does not match pattern" }
            if let format = fields["format"]?.string {
                switch format {
                case "uri": if URL(string: text)?.scheme == nil { return "\(path): invalid URI" }
                case "email": if !text.contains("@") || text.contains(" ") { return "\(path): invalid email" }
                case "date":
                    let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"; f.isLenient = false
                    if f.date(from: text).map({ f.string(from: $0) != text }) ?? true { return "\(path): invalid date" }
                case "date-time": if ISO8601DateFormatter().date(from: text) == nil { return "\(path): invalid date-time" }
                default: return "\(path): unsupported format \(format)"
                }
            }
        }
        if let n = value.double {
            if let min = fields["minimum"]?.double, n < min { return "\(path): below minimum" }
            if let max = fields["maximum"]?.double, n > max { return "\(path): above maximum" }
            if let min = fields["exclusiveMinimum"]?.double, n <= min { return "\(path): below exclusive minimum" }
            if let max = fields["exclusiveMaximum"]?.double, n >= max { return "\(path): above exclusive maximum" }
            if let step = fields["multipleOf"]?.double, (step <= 0 || abs(n / step - (n / step).rounded()) > 1e-9) { return "\(path): invalid multiple" }
        }
        return nil
    }
    private static func matches(_ value: JSONValue, type: String) -> Bool {
        switch type {
        case "object": return value.object != nil
        case "array": return value.array != nil
        case "string": return value.string != nil
        case "boolean": return value.bool != nil
        case "number": return value.double != nil
        case "integer": return value.double.map { $0.isFinite && $0.rounded() == $0 } ?? false
        case "null": return value.isNull
        default: return false
        }
    }
}
