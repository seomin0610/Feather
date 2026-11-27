//
//  MarkdownTextView.swift
//  Feather
//

import SwiftUI
import NukeUI

struct MarkdownTextView: View {
	private let _blocks: [Block]
	private let _repository: GitHubRepository?

	init(_ markdown: String, repository: GitHubRepository? = nil) {
		_blocks = Self.parse(markdown)
		_repository = repository
	}

	var body: some View {
		VStack(alignment: .leading, spacing: 12) {
			ForEach(Array(_blocks.enumerated()), id: \.offset) { _, block in
				_view(for: block)
			}
		}
		.frame(maxWidth: .infinity, alignment: .leading)
	}

	enum Block {
		case heading(level: Int, text: String)
		case paragraph(String)
		case list(items: [ListItem])
		case quote([String])
		case code(language: String?, text: String)
		case table(header: [String], rows: [[String]])
		case image(URL, alt: String)
		case rule
	}

	struct ListItem {
		let indent: Int
		let number: Int?
		let checked: Bool?
		let text: String
	}

	@ViewBuilder
	private func _view(for block: Block) -> some View {
		switch block {
		case .heading(let level, let text):
			VStack(alignment: .leading, spacing: 6) {
				_inline(text)
					.font(_headingFont(level))
					.fontWeight(.bold)
				if level <= 2 {
					Divider()
				}
			}
			.padding(.top, level <= 2 ? 6 : 2)

		case .paragraph(let text):
			_inline(text)

		case .list(let items):
			VStack(alignment: .leading, spacing: 6) {
				ForEach(Array(items.enumerated()), id: \.offset) { _, item in
					HStack(alignment: .firstTextBaseline, spacing: 8) {
						_marker(for: item)
						_inline(item.text)
					}
					.padding(.leading, CGFloat(item.indent) * 18)
				}
			}

		case .quote(let lines):
			HStack(spacing: 10) {
				RoundedRectangle(cornerRadius: 1.5)
					.fill(Color.secondary.opacity(0.4))
					.frame(width: 3)
				VStack(alignment: .leading, spacing: 6) {
					ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
						_inline(line)
					}
				}
				.foregroundStyle(.secondary)
			}
			.fixedSize(horizontal: false, vertical: true)

		case .code(_, let text):
			ScrollView(.horizontal, showsIndicators: false) {
				Text(text)
					.font(.system(.footnote, design: .monospaced))
					.padding(12)
			}
			.background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

		case .table(let header, let rows):
			ScrollView(.horizontal, showsIndicators: false) {
				_table(header: header, rows: rows)
			}

		case .image(let url, let alt):
			LazyImage(url: url) { state in
				if let image = state.image {
					image.resizable().aspectRatio(contentMode: .fit)
				} else if state.error != nil {
					Label(alt.isEmpty ? url.lastPathComponent : alt, systemImage: "photo")
						.font(.footnote)
						.foregroundStyle(.secondary)
				} else {
					ProgressView()
						.frame(maxWidth: .infinity, minHeight: 80)
				}
			}
			.frame(maxWidth: .infinity, alignment: .leading)
			.clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

		case .rule:
			Divider()
		}
	}

	@ViewBuilder
	private func _marker(for item: ListItem) -> some View {
		if let checked = item.checked {
			Image(systemName: checked ? "checkmark.square.fill" : "square")
				.foregroundStyle(checked ? Color.accentColor : .secondary)
		} else if let number = item.number {
			Text("\(number).")
				.monospacedDigit()
				.foregroundStyle(.secondary)
		} else {
			Text(item.indent == 0 ? "•" : "◦")
				.foregroundStyle(.secondary)
		}
	}

	private func _table(header: [String], rows: [[String]]) -> some View {
		let columns = max(header.count, rows.map(\.count).max() ?? 0)
		return Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
			GridRow {
				ForEach(0..<columns, id: \.self) { column in
					_inline(column < header.count ? header[column] : "")
						.fontWeight(.semibold)
				}
			}
			Divider()
			ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
				GridRow {
					ForEach(0..<columns, id: \.self) { column in
						_inline(column < row.count ? row[column] : "")
					}
				}
			}
		}
		.font(.footnote)
		.padding(12)
		.background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
	}

	private func _headingFont(_ level: Int) -> Font {
		switch level {
		case 1: return .title2
		case 2: return .title3
		case 3: return .headline
		default: return .subheadline
		}
	}

	private func _inline(_ text: String) -> Text {
		let prepared = Self._linkify(text, repository: _repository)
		let attributed = (try? AttributedString(
			markdown: prepared,
			options: .init(
				allowsExtendedAttributes: true,
				interpretedSyntax: .inlineOnlyPreservingWhitespace,
				failurePolicy: .returnPartiallyParsedIfPossible
			)
		)) ?? AttributedString(text)
		return Text(attributed)
	}
}

extension MarkdownTextView {
	static func parse(_ markdown: String) -> [Block] {
		let lines = _stripHTML(markdown)
			.replacingOccurrences(of: "\r\n", with: "\n")
			.components(separatedBy: "\n")

		var blocks: [Block] = []
		var paragraph: [String] = []
		var index = 0

		func flushParagraph() {
			let text = paragraph.joined(separator: " ").trimmingCharacters(in: .whitespaces)
			if !text.isEmpty { blocks.append(.paragraph(text)) }
			paragraph.removeAll()
		}

		while index < lines.count {
			let line = lines[index]
			let trimmed = line.trimmingCharacters(in: .whitespaces)

			if trimmed.isEmpty {
				flushParagraph()
				index += 1
				continue
			}

			if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
				flushParagraph()
				let fence = String(trimmed.prefix(3))
				let language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
				var code: [String] = []
				index += 1
				while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
					code.append(lines[index])
					index += 1
				}
				index += 1
				blocks.append(.code(language: language.isEmpty ? nil : language, text: code.joined(separator: "\n")))
				continue
			}

			if let heading = _heading(trimmed) {
				flushParagraph()
				blocks.append(heading)
				index += 1
				continue
			}

			if !paragraph.isEmpty, trimmed.allSatisfy({ $0 == "=" }) || (trimmed.count >= 2 && trimmed.allSatisfy({ $0 == "-" })) {
				let text = paragraph.joined(separator: " ")
				paragraph.removeAll()
				blocks.append(.heading(level: trimmed.first == "=" ? 1 : 2, text: text))
				index += 1
				continue
			}

			if _isRule(trimmed) {
				flushParagraph()
				blocks.append(.rule)
				index += 1
				continue
			}

			if let image = _image(trimmed) {
				flushParagraph()
				blocks.append(image)
				index += 1
				continue
			}

			if trimmed.hasPrefix(">") {
				flushParagraph()
				var quoted: [String] = []
				while index < lines.count {
					let current = lines[index].trimmingCharacters(in: .whitespaces)
					guard current.hasPrefix(">") else { break }
					quoted.append(String(current.dropFirst()).trimmingCharacters(in: .whitespaces))
					index += 1
				}
				let cleaned = quoted.map {
					$0.replacingOccurrences(of: #"^\[!(\w+)\]$"#, with: "**$1**", options: .regularExpression)
				}.filter { !$0.isEmpty }
				blocks.append(.quote(cleaned))
				continue
			}

			if
				trimmed.hasPrefix("|") || trimmed.contains(" | "),
				index + 1 < lines.count,
				_isTableSeparator(lines[index + 1])
			{
				flushParagraph()
				let header = _cells(trimmed)
				var rows: [[String]] = []
				index += 2
				while index < lines.count {
					let current = lines[index].trimmingCharacters(in: .whitespaces)
					guard current.contains("|"), !current.isEmpty else { break }
					rows.append(_cells(current))
					index += 1
				}
				blocks.append(.table(header: header, rows: rows))
				continue
			}

			if _listItem(line) != nil {
				flushParagraph()
				var items: [ListItem] = []
				while index < lines.count {
					let current = lines[index]
					if let item = _listItem(current) {
						items.append(item)
					} else if
						!current.trimmingCharacters(in: .whitespaces).isEmpty,
						current.hasPrefix("  ") || current.hasPrefix("\t"),
						let last = items.popLast()
					{
						items.append(ListItem(
							indent: last.indent,
							number: last.number,
							checked: last.checked,
							text: last.text + " " + current.trimmingCharacters(in: .whitespaces)
						))
					} else {
						break
					}
					index += 1
				}
				blocks.append(.list(items: items))
				continue
			}

			paragraph.append(trimmed)
			index += 1
		}

		flushParagraph()
		return blocks
	}

	private static func _heading(_ line: String) -> Block? {
		let hashes = line.prefix { $0 == "#" }.count
		guard (1...6).contains(hashes) else { return nil }
		let rest = line.dropFirst(hashes)
		guard rest.isEmpty || rest.first == " " else { return nil }
		var text = rest.trimmingCharacters(in: .whitespaces)
		while text.hasSuffix("#") { text.removeLast() }
		return .heading(level: hashes, text: text.trimmingCharacters(in: .whitespaces))
	}

	private static func _isRule(_ line: String) -> Bool {
		let compact = line.replacingOccurrences(of: " ", with: "")
		guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else { return false }
		return compact.allSatisfy { $0 == first }
	}

	private static func _image(_ line: String) -> Block? {
		let groups = _groups(of: #"^!\[([^\]]*)\]\(([^)\s]+)(?:\s+"[^"]*")?\)$"#, in: line)
		guard
			groups.count == 2,
			let url = URL(string: groups[1]),
			url.scheme == "https"
		else {
			return nil
		}
		return .image(url, alt: groups[0])
	}

	private static func _groups(of pattern: String, in text: String) -> [String] {
		guard
			let regex = try? NSRegularExpression(pattern: pattern),
			let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
		else {
			return []
		}
		return (1..<match.numberOfRanges).map { index in
			Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
		}
	}

	private static func _listItem(_ line: String) -> ListItem? {
		let expanded = line.replacingOccurrences(of: "\t", with: "    ")
		let spaces = expanded.prefix { $0 == " " }.count
		let body = expanded.dropFirst(spaces)

		var number: Int?
		var text: Substring

		if let first = body.first, "-*+".contains(first), body.dropFirst().first == " " {
			text = body.dropFirst(2)
		} else if let digits = Optional(body.prefix(while: { $0.isASCII && $0.isNumber })), (1...9).contains(digits.count),
				  let marker = body.dropFirst(digits.count).first, marker == "." || marker == ")",
				  body.dropFirst(digits.count + 1).first == " " {
			number = Int(digits)
			text = body.dropFirst(digits.count + 2)
		} else {
			return nil
		}

		var checked: Bool?
		if text.hasPrefix("[ ] ") {
			checked = false
			text = text.dropFirst(4)
		} else if text.lowercased().hasPrefix("[x] ") {
			checked = true
			text = text.dropFirst(4)
		}

		return ListItem(
			indent: min(spaces / 2, 4),
			number: number,
			checked: checked,
			text: text.trimmingCharacters(in: .whitespaces)
		)
	}

	private static func _isTableSeparator(_ line: String) -> Bool {
		let trimmed = line.trimmingCharacters(in: .whitespaces)
		guard trimmed.contains("-") else { return false }
		return trimmed.allSatisfy { "|-: ".contains($0) }
	}

	private static func _cells(_ line: String) -> [String] {
		var trimmed = line.trimmingCharacters(in: .whitespaces)
		if trimmed.hasPrefix("|") { trimmed.removeFirst() }
		if trimmed.hasSuffix("|") { trimmed.removeLast() }
		return trimmed.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
	}

	private static func _stripHTML(_ text: String) -> String {
		var result = text
		let replacements: [(String, String)] = [
			(#"<!--[\s\S]*?-->"#, ""),
			(#"<img[^>]*src=\"([^\"]+)\"[^>]*>"#, "\n![]($1)\n"),
			(#"<br\s*/?>"#, "\n"),
			(#"</?(b|strong)>"#, "**"),
			(#"</?(i|em)>"#, "*"),
			(#"</?code>"#, "`"),
			(#"<a[^>]*href=\"([^\"]+)\"[^>]*>([\s\S]*?)</a>"#, "[$2]($1)"),
			(#"<h([1-6])[^>]*>([\s\S]*?)</h\1>"#, "\n## $2\n"),
			(#"</?(p|div|details|summary|picture|source|sub|sup|center)[^>]*>"#, "\n"),
		]
		for (pattern, template) in replacements {
			result = result.replacingOccurrences(
				of: pattern,
				with: template,
				options: [.regularExpression, .caseInsensitive]
			)
		}
		return result
	}

	fileprivate static func _linkify(_ text: String, repository: GitHubRepository?) -> String {
		var output = ""
		var cursor = text.startIndex

		func convert(_ chunk: Substring) -> String {
			var chunk = String(chunk)
			chunk = chunk.replacingOccurrences(
				of: #"(?<![\w(<\[])(https?://[^\s)<>\]]+)"#,
				with: "[$1]($1)",
				options: .regularExpression
			)
			chunk = chunk.replacingOccurrences(
				of: #"(?<![\w/@\[])@([A-Za-z0-9](?:[A-Za-z0-9-]{0,38}))\b"#,
				with: "[@$1](https://github.com/$1)",
				options: .regularExpression
			)
			if let repository {
				chunk = chunk.replacingOccurrences(
					of: #"(?<![\w/&\[])#(\d+)\b"#,
					with: "[#$1](https://github.com/\(repository.slug)/issues/$1)",
					options: .regularExpression
				)
			}
			return chunk
		}

		let protected = try? NSRegularExpression(pattern: #"(`[^`]*`|\[[^\]]*\]\([^)]*\)|<[^>]+>)"#)
		let matches = protected?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? []
		for match in matches {
			guard let range = Range(match.range, in: text) else { continue }
			output += convert(text[cursor..<range.lowerBound])
			output += text[range]
			cursor = range.upperBound
		}
		output += convert(text[cursor...])
		return output
	}
}
