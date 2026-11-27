//
//  UpdatesWidget.swift
//  FeatherWidget
//

import SwiftUI
import WidgetKit

@main
struct FeatherWidgets: WidgetBundle {
	var body: some Widget {
		UpdatesWidget()
		SettingsGuideLiveActivity()
		TaskProgressLiveActivity()
	}
}

struct UpdatesWidget: Widget {
	var body: some WidgetConfiguration {
		StaticConfiguration(kind: "Updates", provider: UpdatesProvider()) { entry in
			UpdatesWidgetView(snapshot: entry.snapshot, date: entry.date)
		}
		.configurationDisplayName("Updates")
		.description("Shows available app updates.")
		.supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
	}
}

struct UpdatesEntry: TimelineEntry {
	var date = Date()
	let snapshot: UpdateWidgetSnapshot?
}

struct UpdatesProvider: TimelineProvider {
	func placeholder(in context: Context) -> UpdatesEntry {
		UpdatesEntry(snapshot: UpdateWidgetSnapshot(
			apps: [
				.init(name: "Feather", localVersion: "2.4", remoteVersion: "2.5"),
				.init(name: "YouTube", localVersion: "19.48.2", remoteVersion: "20.01.1"),
				.init(name: "Spotify", localVersion: "9.0.12", remoteVersion: "9.0.20")
			],
			checkedAt: Date()
		))
	}

	func getSnapshot(in context: Context, completion: @escaping (UpdatesEntry) -> Void) {
		completion(context.isPreview ? placeholder(in: context) : UpdatesEntry(snapshot: .load()))
	}

	func getTimeline(in context: Context, completion: @escaping (Timeline<UpdatesEntry>) -> Void) {
		let snapshot = UpdateWidgetSnapshot.load()
		let now = Date()
		var dates = [now]

		if let checkedAt = snapshot?.checkedAt {
			let steps = (1..<60).map { Double($0) * 60 } + (1...24).map { Double($0) * 3600 }
			dates += steps.map { checkedAt.addingTimeInterval($0) }.filter { $0 > now }
		}

		completion(Timeline(
			entries: dates.map { UpdatesEntry(date: $0, snapshot: snapshot) },
			policy: .after((dates.last ?? now).addingTimeInterval(3600))
		))
	}
}

struct UpdatesWidgetView: View {
	let snapshot: UpdateWidgetSnapshot?
	var date = Date()

	@Environment(\.widgetFamily) private var _family

	private var _palette: _Palette {
		_Palette(hex: snapshot?.tint)
	}

	var body: some View {
		Group {
			if let snapshot, _hasList(snapshot), _family == .systemMedium {
				_medium(snapshot)
			} else if let snapshot, _hasList(snapshot), _family == .systemLarge {
				_large(snapshot)
			} else {
				_small
			}
		}
		.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
		.widgetBackground(Color(uiColor: .systemBackground))
	}

	private func _hasList(_ snapshot: UpdateWidgetSnapshot) -> Bool {
		!snapshot.apps.isEmpty || !(snapshot.library ?? []).isEmpty
	}

	private func _listed(_ snapshot: UpdateWidgetSnapshot) -> [UpdateWidgetSnapshot.App] {
		snapshot.apps.isEmpty ? snapshot.library ?? [] : snapshot.apps
	}

	@ViewBuilder
	private func _mark(_ snapshot: UpdateWidgetSnapshot) -> some View {
		if snapshot.apps.isEmpty {
			_check
		} else {
			_IconFan(apps: Array(snapshot.apps.prefix(3)), palette: _palette)
		}
	}

	private var _check: some View {
		Image(systemName: "checkmark")
			.font(.system(size: 32, weight: .semibold, design: .rounded))
			.foregroundStyle(_palette.accent)
			.padding(.top, 4)
			.padding(.leading, -3)
	}

	private func _medium(_ snapshot: UpdateWidgetSnapshot) -> some View {
		HStack(alignment: .top, spacing: 16) {
			VStack(alignment: .leading, spacing: 0) {
				_mark(snapshot)
				Spacer(minLength: 0)
				_title(snapshot)
				_checked(snapshot)
					.padding(.top, 1)
			}
			.frame(width: 104, alignment: .leading)
			.frame(maxHeight: .infinity, alignment: .leading)

			_UpdateList(apps: _listed(snapshot), limit: 4, tileSize: nil, upToDate: snapshot.apps.isEmpty, palette: _palette)
				.frame(maxHeight: .infinity)
		}
	}

	private func _large(_ snapshot: UpdateWidgetSnapshot) -> some View {
		VStack(alignment: .leading, spacing: 14) {
			HStack(alignment: .bottom, spacing: 14) {
				_mark(snapshot)
					.frame(width: _tileSize, height: _tileSize, alignment: .bottomLeading)
				VStack(alignment: .leading, spacing: 1) {
					_title(snapshot)
					_checked(snapshot)
				}
			}

			_UpdateList(apps: _listed(snapshot), limit: 6, tileSize: 30, upToDate: snapshot.apps.isEmpty, palette: _palette)
		}
		.frame(maxHeight: .infinity, alignment: .top)
	}

	@ViewBuilder
	private func _title(_ snapshot: UpdateWidgetSnapshot) -> some View {
		if snapshot.apps.isEmpty {
			Text("Up to date")
				.font(.system(size: 20, weight: .bold, design: .rounded))
				.lineLimit(1)
				.minimumScaleFactor(0.8)
		} else {
			Text("\(snapshot.apps.count) updates")
				.font(.system(size: 20, weight: .bold, design: .rounded))
				.foregroundStyle(_palette.accent)
				.lineLimit(1)
				.minimumScaleFactor(0.8)
		}
	}

	private func _checked(_ snapshot: UpdateWidgetSnapshot) -> some View {
		Group {
			if date.timeIntervalSince(snapshot.checkedAt) < 60 {
				Text("\(Text(snapshot.checkedAt, style: .relative)) ago")
			} else {
				Text(_relativeFormatter.localizedString(for: snapshot.checkedAt, relativeTo: date))
			}
		}
		.font(.system(.caption, design: .rounded))
		.foregroundStyle(.secondary)
		.lineLimit(1)
	}

	private var _small: some View {
		VStack(alignment: .leading, spacing: 0) {
			if let snapshot, !snapshot.apps.isEmpty {
				_IconFan(apps: Array(snapshot.apps.prefix(3)), palette: _palette)
				Spacer(minLength: 0)
				_title(snapshot)
				Text(verbatim: snapshot.apps.map(\.name).joined(separator: ", "))
					.font(.system(.caption, design: .rounded))
					.foregroundStyle(.secondary)
					.lineLimit(2)
					.padding(.top, 1)
			} else if let snapshot {
				_check
				Spacer(minLength: 0)
				_title(snapshot)
				_checked(snapshot)
					.padding(.top, 1)
			} else {
				Image("Glyph")
					.resizable()
					.scaledToFit()
					.frame(width: 44, height: 44)
					.foregroundStyle(_palette.accent)
					// the glyph has a lot of transparent margin, pull it back to the text edge
					.padding(.leading, -6)
				Spacer(minLength: 0)
				Text("Open Feather to check for updates")
					.font(.system(.subheadline, design: .rounded, weight: .semibold))
					.foregroundStyle(.secondary)
			}
		}
		.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
	}

	private var _relativeFormatter: RelativeDateTimeFormatter {
		let formatter = RelativeDateTimeFormatter()
		formatter.dateTimeStyle = .named
		return formatter
	}
}

// every shade comes from the app's tint
private struct _Palette {
	let tint: UIColor

	init(hex: String?) {
		let value = hex
			.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "#")) }
			.flatMap { UInt64($0.prefix(6), radix: 16) } ?? 0x848EF9
		tint = UIColor(
			red: CGFloat((value >> 16) & 0xff) / 255,
			green: CGFloat((value >> 8) & 0xff) / 255,
			blue: CGFloat(value & 0xff) / 255,
			alpha: 1
		)
	}

	var brand: Color { Color(uiColor: tint) }
	/// Text and symbols, deepened on light backgrounds and softened on dark ones.
	var accent: Color { _shade(light: { ($0 * 1.15, $1 * 0.85) }, dark: { ($0 * 0.75, $1 * 1.05) }) }
	var shadow: Color { _shade(light: { s, _ in (s * 0.5, 0.24) }, dark: { s, _ in (s * 0.5, 0.24) }) }

	/// Maps the tint's saturation and brightness to a new pair for each appearance.
	private func _shade(
		light: @escaping (CGFloat, CGFloat) -> (CGFloat, CGFloat),
		dark: @escaping (CGFloat, CGFloat) -> (CGFloat, CGFloat)
	) -> Color {
		let tint = tint
		return Color(uiColor: UIColor { traits in
			var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
			tint.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)

			let shade = traits.userInterfaceStyle == .dark ? dark : light
			let (newSaturation, newBrightness) = shade(saturation, brightness)
			return UIColor(hue: hue, saturation: min(newSaturation, 1), brightness: min(newBrightness, 1), alpha: 1)
		})
	}
}

private let _tileSize: CGFloat = 44

private struct _UpdateList: View {
	let apps: [UpdateWidgetSnapshot.App]
	let limit: Int
	let tileSize: CGFloat?
	var upToDate = false
	let palette: _Palette

	private var _shown: [UpdateWidgetSnapshot.App] {
		Array(apps.prefix(apps.count > limit ? limit - 1 : limit))
	}

	var body: some View {
		VStack(alignment: .leading, spacing: 0) {
			ForEach(Array(_shown.enumerated()), id: \.offset) { index, app in
				if index > 0 {
					Spacer(minLength: 0).frame(maxHeight: tileSize == nil ? 8 : 6)
				}
				_row(app)
			}
			if apps.count > _shown.count {
				Spacer(minLength: 0).frame(maxHeight: 8)
				Text("+\(apps.count - _shown.count) more")
					.font(.system(.caption, design: .rounded, weight: .medium))
					.foregroundStyle(.secondary)
					.padding(.leading, tileSize.map { $0 + 10 } ?? 0)
			}
			Spacer(minLength: 0)
		}
		.frame(maxWidth: .infinity, alignment: .leading)
	}

	private func _row(_ app: UpdateWidgetSnapshot.App) -> some View {
		HStack(spacing: 10) {
			if let tileSize {
				_AppTile(app: app, palette: palette, size: tileSize)
			}
			Text(verbatim: app.name)
				.font(.system(.subheadline, design: .rounded, weight: .semibold))
				.lineLimit(1)
			Spacer(minLength: 4)
			_version(app)
				.font(.system(.caption, design: .rounded, weight: .medium))
				.monospacedDigit()
				.lineLimit(1)
				.layoutPriority(1)
		}
	}

	private func _version(_ app: UpdateWidgetSnapshot.App) -> Text {
		if upToDate {
			return Text(verbatim: app.localVersion ?? "").foregroundColor(.secondary)
		}
		let to = Text(verbatim: app.remoteVersion ?? "").foregroundColor(palette.accent)
		guard let from = app.localVersion, tileSize != nil else { return to }
		return Text(verbatim: "\(from) \u{2192} ").foregroundColor(.secondary) + to
	}
}

/// App icons tilted around a pivot below them, like a fanned feather.
private struct _IconFan: View {
	let apps: [UpdateWidgetSnapshot.App]
	let palette: _Palette

	// distance from the tile centre down to the pivot the fan rotates around
	private let _pivot: CGFloat = 120

	private var _angles: [Double] {
		switch apps.count {
		case 1: [0]
		case 2: [-8, 8]
		default: [-14, 0, 14]
		}
	}

	/// How far the leftmost tile reaches past the frame, so the fan lines up with the text below.
	private var _overhang: CGFloat {
		let angle = (_angles.map(abs).max() ?? 0) * .pi / 180
		guard angle > 0 else { return 0 }
		return _pivot * sin(angle) + _tileSize / 2 * (cos(angle) + sin(angle) - 1)
	}

	var body: some View {
		ZStack {
			ForEach(Array(apps.enumerated()), id: \.offset) { index, app in
				_AppTile(app: app, palette: palette)
					.rotationEffect(
						.degrees(_angles[index]),
						anchor: UnitPoint(x: 0.5, y: 0.5 + _pivot / _tileSize)
					)
			}
		}
		.frame(width: _tileSize, height: _tileSize)
		.padding(.leading, _overhang)
		.padding(.top, 2)
	}
}

private struct _AppTile: View {
	let app: UpdateWidgetSnapshot.App
	let palette: _Palette
	var size: CGFloat = _tileSize

	private var _shape: RoundedRectangle {
		RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
	}

	var body: some View {
		Group {
			if let icon = app.icon.flatMap({ UIImage(data: $0, scale: 3) }) {
				Image(uiImage: icon)
					.resizable()
			} else {
				palette.brand.overlay(
					Text(verbatim: String(app.name.prefix(1)))
						.font(.system(size: size * 0.45, weight: .bold, design: .rounded))
						.foregroundStyle(.white)
				)
			}
		}
		.frame(width: size, height: size)
		.clipShape(_shape)
		.overlay(_shape.strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
		.shadow(color: palette.shadow.opacity(0.18), radius: 3, y: 1)
	}
}

private extension View {
	@ViewBuilder
	func widgetBackground(_ color: Color) -> some View {
		if #available(iOS 17.0, *) {
			containerBackground(color, for: .widget)
		} else {
			padding().background(color)
		}
	}
}
