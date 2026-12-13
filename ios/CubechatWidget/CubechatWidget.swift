import SwiftUI
import WidgetKit

// The home-screen widget: the map picture the app last took, and four buttons
// (docs/superpowers/specs/2026-12-13-home-widget-design.md).
//
// Draws only from what the app leaves in the App Group container
// (CubechatHomeWidgetPlugin in Runner): `state.json` with the labels in the
// app's language, and `map.png`. The time on the picture is the file's own
// modification date, formatted by the system. Nothing here touches the
// network, and the timeline never refreshes itself — the app reloads it when
// something changes.

private let appGroup = "group.app.cubechat"
private let folder = "home_widget"

/// The default theme's bgDeep, #06140D — the Android widget's colour too.
private let cardColor = Color(red: 6 / 255, green: 20 / 255, blue: 13 / 255)

struct WidgetLabels {
  var radio = "Radio"
  var airdrop = "AirDrop"
  var qr = "QR"
  var map = "Map"
}

struct CubechatEntry: TimelineEntry {
  let date: Date
  let labels: WidgetLabels
  let map: UIImage?
  let mapTakenAt: Date?
}

struct CubechatProvider: TimelineProvider {
  func placeholder(in context: Context) -> CubechatEntry {
    CubechatEntry(date: Date(), labels: WidgetLabels(), map: nil, mapTakenAt: nil)
  }

  func getSnapshot(in context: Context, completion: @escaping (CubechatEntry) -> Void) {
    completion(load())
  }

  func getTimeline(in context: Context, completion: @escaping (Timeline<CubechatEntry>) -> Void) {
    completion(Timeline(entries: [load()], policy: .never))
  }

  private func load() -> CubechatEntry {
    var labels = WidgetLabels()
    var map: UIImage?
    var takenAt: Date?
    if let dir = FileManager.default
      .containerURL(forSecurityApplicationGroupIdentifier: appGroup)?
      .appendingPathComponent(folder, isDirectory: true)
    {
      if let data = try? Data(contentsOf: dir.appendingPathComponent("state.json")),
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
      {
        if let v = json["radio"] as? String, !v.isEmpty { labels.radio = v }
        if let v = json["airdrop"] as? String, !v.isEmpty { labels.airdrop = v }
        if let v = json["qr"] as? String, !v.isEmpty { labels.qr = v }
        if let v = json["map"] as? String, !v.isEmpty { labels.map = v }
      }
      let mapURL = dir.appendingPathComponent("map.png")
      if let image = UIImage(contentsOfFile: mapURL.path) {
        map = image
        takenAt = (try? FileManager.default.attributesOfItem(atPath: mapURL.path))?[.modificationDate]
          as? Date
      }
    }
    return CubechatEntry(date: Date(), labels: labels, map: map, mapTakenAt: takenAt)
  }
}

private func link(_ action: String) -> URL {
  URL(string: "cubechat://widget/\(action)")!
}

struct CubechatWidgetView: View {
  @Environment(\.widgetFamily) private var family
  let entry: CubechatEntry

  var body: some View {
    Group {
      if family == .systemSmall {
        top.widgetURL(link(entry.map == nil ? "open" : "map"))
      } else {
        VStack(spacing: 8) {
          Link(destination: link(entry.map == nil ? "open" : "map")) { top }
          HStack(spacing: 6) {
            button("radio", "antenna.radiowaves.left.and.right", entry.labels.radio)
            button("airdrop", "dot.radiowaves.left.and.right", entry.labels.airdrop)
            button("qr", "qrcode", entry.labels.qr)
            button("map", "map", entry.labels.map)
          }
          .frame(height: 52)
        }
      }
    }
    .foregroundColor(.white)
    .cardBackground()
  }

  @ViewBuilder private var top: some View {
    if let map = entry.map {
      Image(uiImage: map)
        .resizable()
        .aspectRatio(contentMode: .fill)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(alignment: .topTrailing) {
          if let taken = entry.mapTakenAt {
            Text(taken, style: .time)
              .font(.system(size: 11, weight: .medium))
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(Capsule().fill(Color.black.opacity(0.6)))
              .padding(6)
          }
        }
    } else {
      HStack(spacing: 8) {
        Image(systemName: "cube.fill")
          .font(.system(size: 20, weight: .semibold))
        Text("CubeChat")
          .font(.system(size: 16, weight: .bold))
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  private func button(_ action: String, _ symbol: String, _ label: String) -> some View {
    Link(destination: link(action)) {
      VStack(spacing: 2) {
        Image(systemName: symbol)
          .font(.system(size: 16, weight: .semibold))
        Text(label)
          .font(.system(size: 10))
          .lineLimit(1)
          .minimumScaleFactor(0.7)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(
        RoundedRectangle(cornerRadius: 12, style: .continuous)
          .fill(Color.white.opacity(0.12))
      )
    }
  }
}

extension View {
  /// iOS 17 wants the background declared as the widget's container, and
  /// adds its own margins around the content; before 17 both are the view's.
  @ViewBuilder
  fileprivate func cardBackground() -> some View {
    if #available(iOSApplicationExtension 17.0, *) {
      containerBackground(cardColor, for: .widget)
    } else {
      padding(12).background(cardColor)
    }
  }
}

@main
struct CubechatWidget: Widget {
  var body: some WidgetConfiguration {
    StaticConfiguration(kind: "CubechatWidget", provider: CubechatProvider()) { entry in
      CubechatWidgetView(entry: entry)
    }
    .configurationDisplayName("CubeChat")
    .description("Map and quick actions")
    .supportedFamilies([.systemSmall, .systemMedium])
  }
}
