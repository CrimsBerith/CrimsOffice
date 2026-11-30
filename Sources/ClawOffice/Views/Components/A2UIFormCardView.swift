import SwiftUI

struct A2UIFormCardView: View {
    let spec: A2UIFormSpec
    let onSubmit: (String) -> Void

    @State private var textValues: [String: String] = [:]
    @State private var boolValues: [String: Bool] = [:]
    @State private var multiValues: [String: Set<String>] = [:]
    @State private var submitted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "rectangle.and.pencil.and.ellipsis")
                    .foregroundStyle(.cyan)
                Text(spec.title)
                    .font(.callout.bold())
                Spacer()
                if submitted {
                    Text("Gönderildi ✓")
                        .font(.caption2.bold())
                        .foregroundStyle(.green)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .liquidGlassCapsule(tint: .green, interactive: false)
                }
            }

            if !spec.description.isEmpty {
                Text(spec.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ForEach(spec.fields) { field in
                VStack(alignment: .leading, spacing: 4) {
                    if field.type == "toggle" {
                        Toggle(field.label, isOn: Binding(
                            get: { boolValues[field.id] ?? (field.defaultValue.lowercased() == "true") },
                            set: { boolValues[field.id] = $0 }
                        ))
                        .controlSize(.small)
                        .font(.caption)
                    } else if field.type == "select", !field.options.isEmpty {
                        Picker(field.label, selection: Binding(
                            get: { textValues[field.id] ?? (field.options.contains(field.defaultValue) ? field.defaultValue : (field.options.first ?? "")) },
                            set: { textValues[field.id] = $0 }
                        )) {
                            ForEach(field.options, id: \.self) { opt in
                                Text(opt).tag(opt)
                            }
                        }
                        .font(.caption)
                    } else if field.type == "radio", !field.options.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(field.label)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(field.options, id: \.self) { opt in
                                let selected = (textValues[field.id] ?? (field.options.contains(field.defaultValue) ? field.defaultValue : (field.options.first ?? ""))) == opt
                                Button {
                                    textValues[field.id] = opt
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                                            .font(.caption)
                                            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                                        Text(opt)
                                            .font(.caption)
                                            .foregroundStyle(.primary)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    } else if field.type == "multiselect", !field.options.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(field.label)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(field.options, id: \.self) { opt in
                                let currentSet = multiValues[field.id] ?? Set(
                                    field.defaultValue.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                                )
                                let checked = currentSet.contains(opt)
                                Button {
                                    var next = currentSet
                                    if checked {
                                        next.remove(opt)
                                    } else {
                                        next.insert(opt)
                                    }
                                    multiValues[field.id] = next
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: checked ? "checkmark.square.fill" : "square")
                                            .font(.caption)
                                            .foregroundStyle(checked ? Color.accentColor : Color.secondary)
                                        Text(opt)
                                            .font(.caption)
                                            .foregroundStyle(.primary)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    } else if field.type == "textarea" {
                        Text(field.label + (field.required ? " *" : ""))
                            .font(.caption.weight(.medium))
                        TextEditor(text: Binding(
                            get: { textValues[field.id] ?? field.defaultValue },
                            set: { textValues[field.id] = $0 }
                        ))
                        .font(.system(size: 11.5))
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 54, maxHeight: 90)
                        .padding(4)
                        .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                    } else {
                        Text(field.label + (field.required ? " *" : ""))
                            .font(.caption.weight(.medium))
                        TextField(field.defaultValue.isEmpty ? field.label : field.defaultValue, text: Binding(
                            get: { textValues[field.id] ?? field.defaultValue },
                            set: { textValues[field.id] = $0 }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                    }
                }
            }

            HStack {
                Spacer()
                Button(submitted ? "Tekrar Gönder" : spec.submitLabel) {
                    var payload: [String: Any] = ["formId": spec.formId]
                    var answerMap: [String: Any] = [:]
                    for f in spec.fields {
                        if f.type == "toggle" {
                            answerMap[f.id] = boolValues[f.id] ?? (f.defaultValue.lowercased() == "true")
                        } else if f.type == "multiselect", !f.options.isEmpty {
                            let defaults = Set(f.defaultValue.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
                            answerMap[f.id] = Array(multiValues[f.id] ?? defaults).sorted()
                        } else if (f.type == "select" || f.type == "radio"), !f.options.isEmpty {
                            answerMap[f.id] = textValues[f.id] ?? (f.options.contains(f.defaultValue) ? f.defaultValue : (f.options.first ?? ""))
                        } else {
                            answerMap[f.id] = textValues[f.id] ?? f.defaultValue
                        }
                    }
                    payload["answers"] = answerMap
                    let jsonText: String = {
                        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
                           let str = String(data: data, encoding: .utf8) {
                            return str
                        }
                        return "{}"
                    }()
                    submitted = true
                    onSubmit("[A2UI FORM YANITI: \(spec.title)]\n```json\n\(jsonText)\n```")
                }
                .liquidGlassButton(prominent: true, tint: .cyan)
                .controlSize(.small)
            }
        }
        .padding(12)
        .liquidGlassCard(cornerRadius: 12, tint: .cyan, interactive: false)
    }
}
