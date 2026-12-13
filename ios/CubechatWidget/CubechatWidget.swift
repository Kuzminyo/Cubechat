import SwiftUI
import WidgetKit

// The home-screen widgets (docs/superpowers/specs/2026-12-13-home-widget-design.md):
//
// - the map, 2×2: the person it follows — you, or a friend chosen in the
//   map's friends sheet — at the middle of a picture of the map, edge to edge;
// - the walkie-talkie: a button that opens the radio, and the groups and
//   contacts under it, each opening the radio tuned to it.
//
// Both draw only from what the app leaves in the App Group container
// (CubechatHomeWidgetPlugin in Runner). Nothing here touches the network,
// and no timeline refreshes itself — the app reloads them when something
// changes. A widget cannot scroll on iPhone, so the walkie-talkie lists what
// fits; on Android the same list scrolls.

private let appGroup = "group.app.cubechat"
private let folder = "home_widget"

/// The default theme's bgDeep, #06140D — the Android widgets' colour too.
private let cardColor = Color(red: 6 / 255, green: 20 / 255, blue: 13 / 255)
private let brandColor = Color(red: 31 / 255, green: 107 / 255, blue: 71 / 255)

private func widgetDirectory() -> URL? {
  FileManager.default
    .containerURL(forSecurityApplicationGroupIdentifier: appGroup)?
    .appendingPathComponent(folder, isDirectory: true)
}

private func readJSON(_ name: String) -> [String: Any]? {
  guard let dir = widgetDirectory(),
    let data = try? Data(contentsOf: dir.appendingPathComponent(name))
  else { return nil }
  return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

private func link(_ path: String, _ query: [String: String] = [:]) -> URL {
  var components = URLComponents()
  components.scheme = "cubechat"
  components.host = "widget"
  components.path = "/" + path
  if !query.isEmpty {
    components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
  }
  return components.url ?? URL(string: "cubechat://widget/\(path)")!
}

extension View {
  /// iOS 17 wants the background declared as the widget's container, and
  /// adds its own margins inside it; before 17 the background is simply the
  /// view's, and [padded] stands in for the margins a list needs.
  @ViewBuilder
  fileprivate func widgetBackground<B: View>(_ background: B, padded: Bool = false) -> some View {
    if #available(iOSApplicationExtension 17.0, *) {
      containerBackground(for: .widget) { background }
    } else {
      self.padding(padded ? 12 : 0).background(background)
    }
  }
}

// MARK: - Map

struct MapEntry: TimelineEntry {
  let date: Date
  let name: String
  let focus: String
  let empty: String
  let at: Date?
  let picture: UIImage?
}

struct MapProvider: TimelineProvider {
  func placeholder(in context: Context) -> MapEntry {
    MapEntry(date: Date(), name: "", focus: "", empty: "", at: nil, picture: nil)
  }

  func getSnapshot(in context: Context, completion: @escaping (MapEntry) -> Void) {
    completion(load())
  }

  func getTimeline(in context: Context, completion: @escaping (Timeline<MapEntry>) -> Void) {
    completion(Timeline(entries: [load()], policy: .never))
  }

  private func load() -> MapEntry {
    let json = readJSON("map.json") ?? [:]
    let millis = (json["at"] as? NSNumber)?.doubleValue ?? 0
    var picture: UIImage?
    if let dir = widgetDirectory() {
      picture = UIImage(contentsOfFile: dir.appendingPathComponent("map.png").path)
    }
    return MapEntry(
      date: Date(),
      name: json["name"] as? String ?? "",
      focus: json["focus"] as? String ?? "",
      empty: json["empty"] as? String ?? "",
      at: millis > 0 ? Date(timeIntervalSince1970: millis / 1000) : nil,
      picture: picture
    )
  }
}

struct MapWidgetView: View {
  let entry: MapEntry

  var body: some View {
    ZStack(alignment: .bottomLeading) {
      if entry.picture == nil {
        VStack(spacing: 6) {
          Image(systemName: "map")
            .font(.system(size: 26, weight: .semibold))
          Text(entry.empty.isEmpty ? "CubeChat" : entry.empty)
            .font(.system(size: 12))
            .multilineTextAlignment(.center)
            .opacity(0.7)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(12)
      }
      if let caption = caption {
        caption
          .font(.system(size: 11, weight: .medium))
          .lineLimit(1)
          .padding(.horizontal, 7)
          .padding(.vertical, 3)
          .background(Capsule().fill(Color.black.opacity(0.6)))
          .padding(8)
      }
    }
    .foregroundColor(.white)
    .widgetURL(link("map", entry.focus.isEmpty ? [:] : ["focus": entry.focus]))
    .widgetBackground(background)
  }

  /// "Anna · 14:32", with the date too once it is not today: a position from
  /// yesterday read as a time alone would look current.
  private var caption: Text? {
    guard let at = entry.at else {
      return entry.name.isEmpty ? nil : Text(entry.name)
    }
    let time = Calendar.current.isDateInToday(at)
      ? Text(at, style: .time)
      : Text(at, format: .dateTime.day().month(.abbreviated).hour().minute())
    return entry.name.isEmpty ? time : Text(entry.name + " · ") + time
  }

  @ViewBuilder private var background: some View {
    if let picture = entry.picture {
      Image(uiImage: picture)
        .resizable()
        .aspectRatio(contentMode: .fill)
    } else {
      cardColor
    }
  }
}

struct CubechatMapWidget: Widget {
  var body: some WidgetConfiguration {
    StaticConfiguration(kind: "CubechatWidget", provider: MapProvider()) { entry in
      MapWidgetView(entry: entry)
    }
    .configurationDisplayName("CubeChat")
    .description("The map, centred on you or on a friend")
    .supportedFamilies([.systemSmall])
    // The picture is the whole widget: no system margins around it on iOS 17.
    .contentMarginsDisabled()
  }
}

// MARK: - Walkie-talkie

struct RadioItem: Hashable {
  let kind: String
  let id: String
  let name: String
}

struct RadioEntry: TimelineEntry {
  let date: Date
  let title: String
  let empty: String
  let items: [RadioItem]
}

struct RadioProvider: TimelineProvider {
  func placeholder(in context: Context) -> RadioEntry {
    RadioEntry(date: Date(), title: "Walkie-talkie", empty: "", items: [])
  }

  func getSnapshot(in context: Context, completion: @escaping (RadioEntry) -> Void) {
    completion(load())
  }

  func getTimeline(in context: Context, completion: @escaping (Timeline<RadioEntry>) -> Void) {
    completion(Timeline(entries: [load()], policy: .never))
  }

  private func load() -> RadioEntry {
    let json = readJSON("radio.json") ?? [:]
    let raw = json["items"] as? [[String: Any]] ?? []
    let items = raw.compactMap { item -> RadioItem? in
      guard let id = item["id"] as? String, !id.isEmpty else { return nil }
      return RadioItem(
        kind: item["kind"] as? String ?? "",
        id: id,
        name: item["name"] as? String ?? ""
      )
    }
    let title = json["title"] as? String ?? ""
    return RadioEntry(
      date: Date(),
      title: title.isEmpty ? "Walkie-talkie" : title,
      empty: json["empty"] as? String ?? "",
      items: items
    )
  }
}

struct RadioWidgetView: View {
  @Environment(\.widgetFamily) private var family
  let entry: RadioEntry

  /// What fits under the button. A widget does not scroll on iPhone.
  private var rows: Int {
    switch family {
    case .systemSmall: return 2
    case .systemMedium: return 2
    default: return 7
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Link(destination: link("radio")) {
        HStack(spacing: 8) {
          Image(systemName: "antenna.radiowaves.left.and.right")
            .font(.system(size: 16, weight: .semibold))
          Text(entry.title)
            .font(.system(size: 15, weight: .bold))
            .lineLimit(1)
          Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(height: 40)
        .background(
          RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color.white.opacity(0.12))
        )
      }
      if entry.items.isEmpty {
        Text(entry.empty)
          .font(.system(size: 12))
          .opacity(0.7)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .multilineTextAlignment(.center)
      } else {
        ForEach(entry.items.prefix(rows), id: \.self) { item in
          Link(destination: link("radio", [item.kind == "group" ? "group" : "contact": item.id])) {
            row(item)
          }
        }
        Spacer(minLength: 0)
      }
    }
    .foregroundColor(.white)
    .widgetURL(link("radio"))
    .widgetBackground(cardColor, padded: true)
  }

  private func row(_ item: RadioItem) -> some View {
    HStack(spacing: 8) {
      ZStack {
        Circle().fill(brandColor)
        if item.kind == "group" {
          Image(systemName: "person.3.fill")
            .font(.system(size: 9, weight: .semibold))
        } else {
          Text(String(item.name.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased())
            .font(.system(size: 12, weight: .bold))
        }
      }
      .frame(width: 24, height: 24)
      Text(item.name)
        .font(.system(size: 13))
        .lineLimit(1)
      Spacer(minLength: 0)
    }
    .frame(height: 28)
  }
}

struct CubechatRadioWidget: Widget {
  var body: some WidgetConfiguration {
    StaticConfiguration(kind: "CubechatRadioWidget", provider: RadioProvider()) { entry in
      RadioWidgetView(entry: entry)
    }
    .configurationDisplayName("CubeChat")
    .description("Walkie-talkie: your groups and contacts")
    .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
  }
}

@main
struct CubechatWidgets: WidgetBundle {
  var body: some Widget {
    CubechatMapWidget()
    CubechatRadioWidget()
  }
}
