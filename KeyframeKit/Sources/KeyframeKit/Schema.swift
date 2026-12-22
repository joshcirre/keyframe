import Foundation

public typealias JSONObject = [String: Any]

/// The part of JSON Schema the tools use. It describes a tool to an agent, and checks what the
/// agent sends, so that a misspelled field is reported and not ignored.
public indirect enum Schema {
    case string(String)
    case choice([String], String)
    case number(String)
    case integer(String)
    case array(Schema, String)
    case object([Field], String)

    public struct Field {
        public let name: String
        public let schema: Schema
        public let isRequired: Bool

        static func required(_ name: String, _ schema: Schema) -> Field { Field(name: name, schema: schema, isRequired: true) }
        static func optional(_ name: String, _ schema: Schema) -> Field { Field(name: name, schema: schema, isRequired: false) }
    }

    public var json: JSONObject {
        switch self {
        case .string(let text): return ["type": "string", "description": text]
        case .choice(let values, let text): return ["type": "string", "enum": values, "description": text]
        case .number(let text): return ["type": "number", "description": text]
        case .integer(let text): return ["type": "integer", "description": text]
        case .array(let item, let text): return ["type": "array", "items": item.json, "description": text]
        case .object(let fields, let text):
            var json: JSONObject = [
                "type": "object",
                "properties": Dictionary(uniqueKeysWithValues: fields.map { ($0.name, $0.schema.json) }),
                "additionalProperties": false
            ]
            if !text.isEmpty { json["description"] = text }
            let required = fields.filter(\.isRequired).map(\.name)
            if !required.isEmpty { json["required"] = required }
            return json
        }
    }

    func check(_ value: Any, at path: String = "") throws {
        func expect(_ isValid: Bool, _ kind: String) throws {
            guard isValid else { throw LibraryError("\(path) must be \(kind).") }
        }
        // JSON true and false arrive as numbers too
        let number = (value as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0.doubleValue }

        switch self {
        case .string: try expect(value is String, "text")
        case .choice(let values, _):
            try expect((value as? String).map(values.contains) ?? false, "one of \(values.joined(separator: ", "))")
        case .number: try expect(number != nil, "a number")
        case .integer: try expect(number.map { $0 == $0.rounded() && abs($0) < 1e9 } ?? false, "a whole number")
        case .array(let item, _):
            guard let values = value as? [Any] else { return try expect(false, "a list") }
            for (index, value) in values.enumerated() { try item.check(value, at: "\(path)[\(index)]") }
        case .object(let fields, _):
            guard let object = value as? JSONObject else { return try expect(false, "an object") }
            let prefix = path.isEmpty ? "" : path + "."
            for key in object.keys.sorted() where !fields.contains(where: { $0.name == key }) {
                let names = fields.map(\.name).joined(separator: ", ")
                throw LibraryError("There is no field \(prefix)\(key). " + (names.isEmpty ? "It takes none." : "Fields: \(names)."))
            }
            for field in fields {
                switch object[field.name] {
                case nil where field.isRequired, is NSNull where field.isRequired:
                    throw LibraryError("\(prefix)\(field.name) is required.")
                case nil, is NSNull: continue
                case let value?: try field.schema.check(value, at: prefix + field.name)
                }
            }
        }
    }
}
